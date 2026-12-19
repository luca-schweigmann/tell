import Foundation
import Testing
@testable import TellClips
@testable import TellCore
@testable import TellMeetings
@testable import TellMCP

/// Ein Datenordner mit je einem Inhalt pro Bereich. Gelesen wird wie im Betrieb: Dateien im Ordner, Abruf über das
/// MCP-Protokoll, die CLI-Suche und den Webhook-Versand. Alles synthetisch.
private struct AgentHome {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tell-agents-\(UUID().uuidString)", isDirectory: true)
    let clips: ClipMCPFixture.Clips
    let archive: MeetingArchive
    let standard: Meeting
    let second: Meeting
    let local: Meeting
    let dictation: DictationHistory.Row
    let shot: DictationHistory.Row

    var access: AgentAccessStore { AgentAccessStore(home: url) }
    var privacy: AgentPrivacyStore { AgentPrivacyStore(home: url) }
    var shares: AgentShareStore { AgentShareStore(url: url.appendingPathComponent("data/meetings/agent-shares.json")) }
    var listsURL: URL { url.appendingPathComponent(MCPAccessSettings.fileName) }

    init() async throws {
        clips = try await ClipMCPFixture.make()
        let history = DictationHistory(url: url.appendingPathComponent("data/history.db"))
        func row(_ text: String) throws -> DictationHistory.Row {
            let id = try #require(history.record(app: "org.test.app", mode: "chat", raw: text, text: text, sttMs: nil, polishMs: nil, ts: 1_800_000_000))
            return try #require(history.row(id: id))
        }
        dictation = try row("Diktat Birke")
        shot = try row("Fenster Birke")
        let shotID = shot.id, shotTime = shot.ts
        try AgentPrivacyStore(home: url).update { $0.appShots[shotID] = shotTime }
        archive = MeetingArchive(dir: url.appendingPathComponent("data/meetings"), keys: InMemoryJournalKey())
        func meeting(_ id: String, _ profile: MeetingPrivacyProfile) -> Meeting {
            var m = SyntheticMeeting.make(profile: profile)
            m.id = id
            m.title = "Runde \(id)"
            m.segments[0].text = "Besprochen Birke \(id)"
            return m
        }
        standard = meeting("m-standard", .privat); second = meeting("m-zweites", .privat); local = meeting("m-lokal", .kunde)
        for m in [standard, second, local] { #expect(archive.save(m)) }
        try Data(#"{"terms":["Birkenhof"],"aliases":{}}"#.utf8).write(to: url.appendingPathComponent("data/glossary.json"))
        try Data(#"{"format":"tell-snippets","snippets":[{"id":"s","trigger":"gruß","text":"Viele Grüße"}]}"#.utf8)
            .write(to: url.appendingPathComponent("data/snippets.json"))
    }

    func server() -> MCPServer {
        var c = MCPLauncher.makeConfig(from: .init(), home: url)
        c.meetings = MCPLauncher.sharedMeetings(MeetingIndex(archive: archive), shares: shares, privacy: privacy, agents: access)
        let store = clips.store
        c.clips = { store.list() }
        c.enricher = ExtractiveEnricher()
        return MCPServer(config: c)
    }

    /// Was ein Agent über alle Werkzeuge zusammen bekommt, je Inhalt ein Wort
    func seen() async throws -> Set<String> {
        let s = server()
        var out: Set<String> = []
        let dictations = try await MCPServerTests.call(s, "tell_search_dictations")["dictations"] as? [[String: Any]] ?? []
        for d in dictations { out.insert(d["type"] as? String == "appshot" ? "appshot" : "diktat") }
        let list = try await MCPServerTests.call(s, "tell_list_meetings")
        for m in list["meetings"] as? [[String: Any]] ?? [] {
            let id = try #require(m["id"] as? String)
            #expect(try await MCPServerTests.call(s, "tell_get_meeting", ["id": id])["transcript"] != nil)
            out.insert(id)
        }
        for id in [standard.id, second.id, local.id] where !out.contains(id) {
            _ = try await MCPServerTests.callError(s, "tell_get_meeting", ["id": id])
        }
        #expect(try await MCPServerTests.call(s, "tell_list_clips")["total"] as? Int == (try await MCPServerTests.call(s, "tell_search_clips", ["query": "Landingpage"])["count"] as? Int))
        if try await MCPServerTests.call(s, "tell_list_clips")["total"] as? Int == 1 { out.insert("video") }
        let words = try await MCPServerTests.call(s, "tell_get_glossary")["terms"] as? [String] == ["Birkenhof"]
        #expect(try await MCPServerTests.call(s, "tell_list_snippets")["count"] as? Int == (words ? 1 : 0))
        if words { out.insert("wörter") }

        // Gemeinsame Suche (dieselbe Funktion bedient `tell search`) zeigt genau dieselben freigegebenen Einträge
        var found: Set<String> = []
        for h in s.searchItems(["limit": 50])["hits"] as? [[String: Any]] ?? [] {
            let id = try #require(h["id"] as? String)
            switch h["type"] as? String {
            case "dictation": found.insert("diktat")
            case "appshot": found.insert("appshot")
            case "clip": found.insert("video")
            default: found.insert(h["scope"] as? String == "excerpt" ? "ausschnitt" : id.split(separator: "/").map(String.init)[1])
            }
        }
        #expect(found.subtracting(["ausschnitt"]) == out.subtracting(["wörter"]))
        let cli = AgentDictations.search(home: url, query: "", range: .all, limit: 10)["count"] as? Int
        #expect(cli == dictations.count)
        return out.union(found)
    }

    /// Welche Webhook-Ereignisse jetzt hinausgingen
    func sent() -> Set<String> {
        let gate = AgentGate.load(home: url)
        var out: Set<String> = []
        for r in [dictation, shot] {
            let key = AgentPrivacy.historyID(r.id, r.ts)
            if gate.event(.dictation, id: String(r.id), key: key) { out.insert(r.id == shot.id ? "appshot" : "diktat") }
        }
        if gate.event(.meeting, id: standard.id, key: nil) { out.insert("meeting") }
        if gate.event(.clip, id: clips.privat.id.uuidString.lowercased(), key: nil) { out.insert("video") }
        return out
    }
}

@Suite("KI-Agents: Hauptschalter, Bereiche, Übernahme alter Stände", .serialized)
struct AgentAccessTests {
    @Test("Frisch installiert: alles aus, auch mit schon angelegtem Wörterbuch")
    func fresh() async throws {
        let h = try await AgentHome()
        #expect(try h.access.settle(connected: { false }) == AgentAccess())
        #expect(try await h.seen().isEmpty && h.sent().isEmpty)
    }

    @Test("Altstand nur Wörter: verbundener Agent liest Wörter und sonst nichts")
    func wordsOnly() async throws {
        let h = try await AgentHome()
        let before = try await h.seen()
        try h.access.settle(connected: { true })
        #expect(before == ["wörter"])
        #expect(try await h.seen() == before && h.sent().isEmpty)
        #expect(h.access.load().captures == .off && h.access.load().meetings == .off)
    }

    @Test("Altstand Diktate an: Diktate und App-Shots wie bisher, Videos und Meetings nicht")
    func dictations() async throws {
        let h = try await AgentHome()
        try MCPAccessSettings(dictations: true).save(to: h.listsURL)
        let before = try await h.seen()
        try h.access.settle(connected: { false })
        #expect(before == ["wörter", "diktat", "appshot"])
        #expect(try await h.seen() == before && h.sent() == ["diktat", "appshot"])
    }

    @Test("Altstand Einzelfreigaben: genau die, Ausschalten beendet sie endgültig")
    func singles() async throws {
        let h = try await AgentHome()
        let key = AgentPrivacy.historyID(h.dictation.id, h.dictation.ts)
        try MCPAccessSettings(dictations: true).save(to: h.listsURL)
        try h.privacy.update { $0.selectedDictations = [key]; $0.clips = [h.clips.privat.id, h.clips.point.id]; try $0.grant(h.second, h.second.segments[0]) }
        _ = h.shares.share(h.standard)
        let before = try await h.seen()
        try h.access.settle(connected: { false })
        #expect(before == ["wörter", "diktat", "video", h.standard.id])
        #expect(try await h.seen() == before)

        for area in [AgentAccess.Area.meetings, .captures, .dictations] { try h.access.set(area, on: false) }
        #expect(try await h.seen() == ["wörter"])
        #expect(try await MCPServerTests.callError(h.server(), "tell_get_meeting", ["id": h.standard.id])["error"] as? String == "access_revoked")
        // eine neue Einzelfreigabe holt die alten nicht zurück
        _ = h.shares.share(h.second)
        for area in [AgentAccess.Area.meetings, .captures, .dictations] { try h.access.openForSingle(area) }
        #expect(try await h.seen() == ["wörter", h.second.id])
    }

    @Test("Altstand „Nur auf diesem Gerät“: auch freigegebene Ausschnitte bleiben gesperrt")
    func deviceOnly() async throws {
        let h = try await AgentHome()
        try MCPAccessSettings(dictations: true).save(to: h.listsURL)
        try h.privacy.update { try $0.grant(h.second, h.second.segments[0]); $0.deviceOnly = true; $0.clips = [h.clips.privat.id] }
        _ = h.shares.share(h.standard)
        let before = try await h.seen()
        try h.access.settle(connected: { true })
        #expect(before.isEmpty)
        #expect(try await h.seen() == before && h.sent().isEmpty)
    }

    @Test("Lokale Meetings: auch ein eingeschalteter Bereich erlaubt keine Ausschnitte")
    func localMeetings() async throws {
        let h = try await AgentHome()
        _ = h.shares.share(h.local)   // scheitert; zur Sicherheit auch von Hand eingetragen
        let hand = AgentShare(meetingID: h.local.id, sharedAt: Date(), revokedAt: nil, revision: 1, fingerprint: "x")
        try MeetingArchive.encoder.encode(AgentShareStore.File(shares: [hand])).write(to: h.shares.url)
        let before = try await h.seen()
        try h.access.settle(connected: { true })
        #expect(before == ["wörter"])
        #expect(try await h.seen() == before)
        try h.access.set(.meetings, on: true)
        #expect(try await h.seen() == ["wörter", h.standard.id, h.second.id])
        #expect(throws: AgentPrivacy.Failure.self) { try h.privacy.update { try $0.grant(h.local, h.local.segments[0]) } }
        #expect(try await h.seen() == ["wörter", h.standard.id, h.second.id])
    }

    @Test("Unlesbarer Altstand oder kaputte Freigabedatei: alles aus",
          arguments: [MCPAccessSettings.fileName, "agent-privacy.json", "data/meetings/agent-shares.json", WebhookConfig.fileName, AgentAccessStore.fileName])
    func unreadable(_ file: String) async throws {
        let h = try await AgentHome()
        try MCPAccessSettings(dictations: true).save(to: h.listsURL)
        _ = h.shares.share(h.standard)
        try Data("{kaputt".utf8).write(to: h.url.appendingPathComponent(file))
        #expect(try h.access.settle(connected: { true }) == AgentAccess())
        #expect(try await h.seen().isEmpty && h.sent().isEmpty)
    }

    @Test("Unreadable exclusions block listing, direct retrieval and search")
    func unreadableShares() async throws {
        let h = try await AgentHome()
        try h.access.update { $0.enabled = true; $0.meetings = .on }
        let server = h.server()
        #expect(!server.visibleMeetings().isEmpty)
        try Data("{".utf8).write(to: h.url.appendingPathComponent("data/meetings/agent-shares.json"))
        #expect(server.visibleMeetings().isEmpty)
        #expect((server.searchItems(["type": "meeting"])["hits"] as? [[String: Any]])?.isEmpty == true)
        _ = try await MCPServerTests.callError(server, "tell_get_meeting", ["id": h.standard.id])
    }

    @Test("Jeder Bereich einzeln an und aus, bei MCP, CLI und API; der Hauptschalter sperrt alles")
    func areas() async throws {
        let h = try await AgentHome()
        try h.access.settle(connected: { false })
        try MCPAccessSettings(dictations: true, appShots: true).save(to: h.listsURL)
        let expected: [(AgentAccess.Area, Set<String>, Set<String>)] = [
            (.dictations, ["diktat"], ["diktat"]), (.meetings, [h.standard.id, h.second.id], ["meeting"]),
            (.captures, ["appshot", "video"], ["appshot", "video"]), (.words, ["wörter"], []),
        ]
        for (area, read, events) in expected {
            try h.access.set(area, on: true)
            #expect(try await h.seen().isEmpty && h.sent().isEmpty, "Hauptschalter aus")
            try h.access.update { $0.enabled = true }
            #expect(try await h.seen() == read, "\(area)")
            #expect(h.sent() == events, "\(area)")
            try h.access.set(area, on: false)
            #expect(try await h.seen().isEmpty && h.sent().isEmpty, "\(area) aus")
            try h.access.update { $0.enabled = false }
        }
    }

    @Test("Ausgenommenes bleibt ausgenommen, solange der Bereich an ist und nach Aus und An")
    func excluded() async throws {
        let h = try await AgentHome()
        try MCPAccessSettings(dictations: true, appShots: true).save(to: h.listsURL)
        try h.access.write(AgentAccess())
        try h.access.update { $0.enabled = true }
        for area in AgentAccess.Area.allCases { try h.access.set(area, on: true) }
        #expect(try await h.seen().count == 6)
        #expect(h.shares.exclude(h.second))
        try h.privacy.update {
            $0.hiddenClips = [h.clips.privat.id]
            $0.hiddenDictations = [AgentPrivacy.historyID(h.shot.id, h.shot.ts)]
        }
        for _ in 0...1 {
            #expect(try await h.seen() == ["diktat", "wörter", h.standard.id])
            for area in AgentAccess.Area.allCases { try h.access.set(area, on: false); try h.access.set(area, on: true) }
        }
    }

    @Test("Bestehende Webhooks laufen nach dem Update weiter, ohne dass Agents mehr sehen")
    func webhooks() async throws {
        let h = try await AgentHome()
        let ep = WebhookEndpoint(id: "w", url: "https://example.org/hook", events: WebhookEvent.subscribable, secretRef: "r")
        try WebhookConfig(endpoints: [ep]).save(to: h.url.appendingPathComponent(WebhookConfig.fileName))
        try h.access.settle(connected: { false })
        #expect(h.sent() == ["meeting", "video"])
        #expect(try await h.seen() == ["wörter"])
        try h.access.set(.meetings, on: false)
        #expect(h.sent() == ["video"])
    }
}
