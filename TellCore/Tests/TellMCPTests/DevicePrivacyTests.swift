import Foundation
import CryptoKit
import Testing
@testable import TellCore
@testable import TellMeetings
@testable import TellMCP

@Suite("Nur auf diesem Gerät und gemeinsame Suche")
struct DevicePrivacyTests {
    #if os(macOS)
    @Test("CLI widerruft Freigaben auch für unsichtbare Meetings",
          arguments: [MeetingPrivacyProfile.privat, .point, nil])
    func cliRevokeHiddenMeeting(_ profile: MeetingPrivacyProfile?) throws {
        final class TestBundle {}
        let cli = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent().appendingPathComponent("tell-meetings")
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = AgentShareStore(url: home.appendingPathComponent("shares.json"))
        var m = SyntheticMeeting.make(profile: .privat)
        _ = try store.share(m).get()
        if let profile {
            m.profile = profile
            let archive = MeetingArchive(dir: home, keys: InMemoryJournalKey())
            try MeetingArchive.encoder.encode(m).write(to: archive.legacyURL(m.id))
            if profile == .privat { try AgentPrivacyStore(home: home).update { $0.deviceOnly = true } }
        }
        func revoke(_ id: String) throws -> Int32 {
            let process = Process()
            process.executableURL = cli
            process.environment = ["SUPERWISPR_HOME": home.path]
            process.arguments = ["revoke", id, "--dir", home.path, "--shares", store.url.path]
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        #expect(try revoke("../invalid") != 0)
        #expect(store.isShared(m.id))
        #expect(try revoke(m.id) == 0)
        guard case .revoked = store.state(m.id) else { Issue.record("Freigabe blieb aktiv"); return }
    }
    #endif

    @Test("Alte Ausschnittfreigaben öffnen lokale Meetings auch nach Neustart nicht",
          arguments: [MeetingPrivacyProfile.point, .kunde])
    func excerpt(_ profile: MeetingPrivacyProfile) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = AgentPrivacyStore(home: home)
        try store.update { $0.deviceOnly = true }
        let archive = MeetingArchive(dir: home.appendingPathComponent("records"), keys: InMemoryJournalKey())
        let index = MeetingIndex(archive: archive)
        let shares = AgentShareStore(url: home.appendingPathComponent("shares.json"))
        var m = SyntheticMeeting.make(profile: profile)
        m.segments[0].text = "Geheime Personalrunde"
        m.segments[1].text = "Teamprobe am Freitag."
        m.segments[1].t0 = 20.125
        #expect(archive.save(m))
        let server = MCPServer(config: .init(includeProtected: true, meetings: MCPLauncher.sharedMeetings(index, shares: shares, privacy: store),
                                             glossary: { .init() }, shares: shares, privacy: { store.load() }))
        let args = ["type": "meeting", "query": "Teamprobe"]
        let first = try await MCPServerTests.call(server, "tell_search", args)
        #expect(first["count"] as? Int == 0 && index.stats.opened == 0)
        #expect(throws: AgentPrivacy.Failure.self) { try store.update { try $0.grant(m, m.segments[1]) } }
        // Alte Clients konnten auch für lokale Profile einen passenden Beleg schreiben.
        let segment = m.segments[1]
        let fields = [m.id, m.profile.rawValue, String(floor(m.startedAt.timeIntervalSince1970)),
                      segment.id, String(segment.t0.bitPattern), String(segment.t1.bitPattern), segment.text]
        let digest = Data(SHA256.hash(data: try JSONEncoder().encode(fields))).base64EncodedString()
        var legacy = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any])
        legacy["excerpts"] = [m.id: [digest]]
        try JSONSerialization.data(withJSONObject: legacy).write(to: store.url)
        #expect(store.load().excerptMeetings.isEmpty)
        #expect(store.load().sync == "disabled")
        #expect(!String(decoding: try Data(contentsOf: store.url), as: UTF8.self).contains("Teamprobe"))
        let response = try await MCPServerTests.call(server, "tell_search")
        let hits = try #require(response["hits"] as? [[String: Any]])
        #expect(hits.isEmpty)
        #expect(!String(describing: response).contains("Teamprobe"))
        #expect(try await MCPServerTests.call(server, "tell_list_meetings")["total"] as? Int == 0)
        #expect(try await MCPServerTests.callError(server, "tell_get_meeting", ["id": m.id])["error"] as? String == "not_found")
        #expect(try await MCPServerTests.callError(server, "tell_quote", ["meeting_id": m.id, "segment_id": "s01"])["error"] as? String == "not_found")
        #expect(try await MCPServerTests.call(server, "tell_search", ["query": "Personalrunde"])["count"] as? Int == 0)
        let original = m
        m.segments[1].text = "Andere Fassung"
        #expect(archive.save(m))
        #expect(try await MCPServerTests.call(server, "tell_search")["count"] as? Int == 0)
        #expect(archive.save(original))
        #expect(try await MCPServerTests.call(server, "tell_search")["count"] as? Int == 0)
        try AgentPrivacyStore(home: home).update { $0.revokeExcerpts(m.id) }
        #expect(try await MCPServerTests.call(server, "tell_search")["count"] as? Int == 0)
        try Data("invalid".utf8).write(to: store.url)
        #expect(store.load().deviceOnly && store.load().excerptMeetings.isEmpty)
        #expect(throws: (any Error).self) { try store.update { $0.deviceOnly = false } }
    }

    @Test("Gemeinsamer CLI/MCP-Vertrag, App-Shot-Zuordnung, akzentfreie Suche und Einzelwiderruf")
    func search() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = AgentPrivacyStore(home: home)
        let history = DictationHistory(url: home.appendingPathComponent("data/history.db"))
        let ts = 1_800_000_000.125
        let shot = try #require(history.record(app: "org.test.app", mode: "chat", raw: "Büro", text: "Büro Fenster",
                                              sttMs: nil, polishMs: nil, ts: ts))
        history.record(app: "org.test.app", mode: "chat", raw: "Büro", text: "Büro Termin", sttMs: nil, polishMs: nil, ts: ts)
        history.record(app: "org.test.bank", mode: "chat", raw: "Büro", text: "Büro Bank", sttMs: nil, polishMs: nil, ts: ts)
        try MCPAccessSettings(dictations: true, protectedApps: ["org.test.bank"]).save(to: home.appendingPathComponent(MCPAccessSettings.fileName))
        try store.update { $0.appShots[shot] = ts }
        let server = MCPServer(config: MCPLauncher.makeConfig(from: .init(), home: home))
        let args = ["type": "appshot", "app": "ORG.test.APP", "query": "fenster buro", "limit": "1"]
        let result = try await MCPServerTests.call(server, "tell_search", args)
        let cli = try MCPServer.searchItems(home: home, filters: args)
        #expect(NSDictionary(dictionary: result) == NSDictionary(dictionary: cli))
        let hits = try #require(cli["hits"] as? [[String: Any]])
        #expect(hits.count == 1 && hits.first?["at_unix"] as? Double == ts)
        #expect(hits.first?["text"] as? String == "Büro Fenster")
        let all = try MCPServer.searchItems(home: home, filters: [:])
        #expect(all["count"] as? Int == 2)
        #expect(try MCPServer.searchItems(home: home, filters: ["app": "org.test.other"])["count"] as? Int == 0)
        try store.update { $0.selectedDictations = [] }
        #expect(try MCPServer.searchItems(home: home, filters: [:])["count"] as? Int == 0)
        try store.update { $0.selectedDictations?.insert(AgentPrivacy.historyID(shot, ts)) }
        #expect(try MCPServer.searchItems(home: home, filters: [:])["count"] as? Int == 1)
        try store.update { $0.hiddenDictations.insert(AgentPrivacy.historyID(shot, ts)) }
        #expect(try await MCPServerTests.call(server, "tell_search", args)["count"] as? Int == 0)
        #expect(AgentDictations.search(home: home, query: "Fenster", range: .all, limit: 1)["count"] as? Int == 0)
        try store.update { $0.deviceOnly = true }
        #expect(try await MCPServerTests.call(server, "tell_search_dictations")["enabled"] as? Bool == false)
        #expect(try MCPServer.searchItems(home: home, filters: [:])["count"] as? Int == 0)
    }

    @Test("Notizen behalten ID und Zeitanker, gleicher Zeitpunkt sortiert nach ID")
    func notes() async throws {
        var m = SyntheticMeeting.make()
        m.notes = ["b", "a"].map { MeetingNote(id: $0, text: "Birke", typedAtOffset: 3.125) }
        let shares = MCPServerTests.tempShares()
        _ = shares.share(m)
        let server = MCPServerTests.server(shares: shares, meetings: [m])
        let args = ["type": "note", "query": "Birke", "since": ISO8601DateFormatter().string(from: m.startedAt.addingTimeInterval(3))]
        let result = try await MCPServerTests.call(server, "tell_search", args)
        let hits = try #require(result["hits"] as? [[String: Any]])
        #expect(hits.compactMap { $0["id"] as? String } == ["meeting/\(m.id)/note/a", "meeting/\(m.id)/note/b"])
        #expect(hits.first?["at_unix"] as? Double == m.startedAt.timeIntervalSince1970 + 3.125)
    }

    @Test("Widerruf während der Suche verwirft auch bereits ausgewählte Treffer")
    func inFlight() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = AgentPrivacyStore(home: home)
        let m = SyntheticMeeting.make(profile: .privat)
        try store.update { try $0.grant(m, m.segments[0]) }
        let server = MCPServer(config: .init(meetings: {
            try? store.update { $0.revoke(m, m.segments[0]) }
            return [m]
        }, glossary: { .init() }, shares: MCPServerTests.tempShares(), privacy: { store.load() }))
        let result = try await MCPServerTests.call(server, "tell_search")
        #expect(result["count"] as? Int == 0)
    }

    @Test("Fehlerhafte Filter und Selbstfreigabe sind ungültig")
    func validation() {
        for args in [["type": "all"], ["app": ""], ["limit": "51"], ["since": "2026-02-02", "until": "2026-02-01"],
                     ["since": "gestern"], ["include_protected": "true"]] {
            #expect(throws: MCPValidation.Failure.self) { try MCPValidation.normalize("tell_search", args) }
        }
    }
}
