import Foundation
import Testing
@testable import TellCore
@testable import TellMCP
@testable import TellMeetings

@Suite("tell-mcp: JSON-RPC 2.0 über stdio, Privacy-Guard")
struct MCPServerTests {
    static func meetings() -> [Meeting] {
        var p = SyntheticMeeting.make(profile: .privat); p.id = "privat-1"; p.title = "Podcast Vorbesprechung"
        p.markers.append(TimelineMarker(kind: .highlight, t: 61, detail: "Starttermin"))
        var k = SyntheticMeeting.make(profile: .point); k.id = "point-1"; k.title = "Jour fixe Trainerteam"
        k.startedAt = p.startedAt.addingTimeInterval(-3_600)
        return [k, p]
    }

    static func tempShares() -> AgentShareStore {
        AgentShareStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("tell-mcp-\(UUID().uuidString)/agent-shares.json"))
    }

    /// Eintrag von Hand in die Freigabe-Datei (wie ein manipuliertes oder altes Journal): umgeht `canShare`
    static func forceShare(_ store: AgentShareStore, _ m: Meeting) throws {
        var all = store.all()
        all.removeAll { $0.meetingID == m.id }
        all.append(AgentShare(meetingID: m.id, sharedAt: Date(), revokedAt: nil, revision: 1, fingerprint: AgentShareStore.fingerprint(m)))
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try MeetingArchive.encoder.encode(AgentShareStore.File(shares: all)).write(to: store.url)
    }

    /// Standard: nur `privat-1` ist freigegeben (POINT nicht, und nicht freigebbar)
    static func server(protected: Bool = false, shares: AgentShareStore? = nil, meetings list: [Meeting]? = nil) -> MCPServer {
        let store = shares ?? { let s = tempShares(); _ = s.share(meetings().first { $0.id == "privat-1" }!); return s }()
        let all = list ?? meetings()
        return MCPServer(config: .init(includeProtected: protected, meetings: { all },
                                       glossary: { LocalGlossaryData(terms: ["POINT", "Nordstern"], aliases: ["pointe": "POINT"]) },
                                       shares: store, enricher: ExtractiveEnricher()))
    }

    static func rpc(_ s: MCPServer, _ method: String, _ params: [String: Any]? = nil, id: Any? = 1) async throws -> [String: Any] {
        var msg: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let id { msg["id"] = id }
        if let params { msg["params"] = params }
        let line = String(decoding: try JSONSerialization.data(withJSONObject: msg), as: UTF8.self)
        let raw = await s.handle(line: line)
        let reply = try #require(raw)
        #expect(!reply.contains("\n"), "eine Antwort = eine Zeile")
        let obj = try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any]
        return try #require(obj)
    }

    /// Tool-Fehler (`isError: true`) mit maschinenlesbarem `structuredContent`
    static func callError(_ s: MCPServer, _ tool: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let r = try await rpc(s, "tools/call", ["name": tool, "arguments": args])
        let result = try #require(r["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
        let text = try #require(((result["content"] as? [[String: Any]])?.first?["text"]) as? String)
        let structured = try #require(result["structuredContent"] as? [String: Any])
        #expect(text.hasPrefix("\(structured["error"] as? String ?? "?"):"), "Text beginnt mit dem Fehlercode")
        return structured
    }

    static func call(_ s: MCPServer, _ tool: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let r = try await rpc(s, "tools/call", ["name": tool, "arguments": args])
        let result = try #require(r["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == false)
        let structured = try #require(result["structuredContent"] as? [String: Any])
        // Textinhalt ist dasselbe JSON (für Clients ohne structuredContent)
        let text = try #require(((result["content"] as? [[String: Any]])?.first?["text"]) as? String)
        let parsed = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        let fromText = try #require(parsed)
        #expect(NSDictionary(dictionary: fromText) == NSDictionary(dictionary: structured))
        return structured
    }

    @Test("initialize: Protokollversion des Clients, Tools-Fähigkeit, Server-Info; Notification ohne Antwort; ping")
    func handshake() async throws {
        let s = Self.server()
        let r = try await Self.rpc(s, "initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]])
        let result = try #require(r["result"] as? [String: Any])
        #expect(r["id"] as? Int == 1 && r["jsonrpc"] as? String == "2.0")
        #expect(result["protocolVersion"] as? String == "2025-06-18")
        #expect((result["serverInfo"] as? [String: Any])?["name"] as? String == "tell-mcp")
        #expect((result["capabilities"] as? [String: Any])?["tools"] != nil)
        let unknown = try await Self.rpc(s, "initialize", ["protocolVersion": "1999-01-01"], id: "x")
        #expect((unknown["result"] as? [String: Any])?["protocolVersion"] as? String == MCPServer.protocolVersions[0] && unknown["id"] as? String == "x")
        let note = await s.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        #expect(note == nil)
        let ping = try await Self.rpc(s, "ping")
        #expect(ping["result"] != nil)
    }

    @Test("Fehler nach JSON-RPC: Parse -32700, unbekannte Methode -32601, fehlende Parameter -32602, unbekanntes Meeting als Tool-Fehler")
    func errors() async throws {
        let s = Self.server()
        let raw = await s.handle(line: "{kaputt")
        let line = try #require(raw)
        let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        let parse = try #require(obj)
        #expect((parse["error"] as? [String: Any])?["code"] as? Int == -32700 && parse["id"] is NSNull)
        let r1 = try await Self.rpc(s, "resources/list")
        #expect((r1["error"] as? [String: Any])?["code"] as? Int == -32601)
        let r2 = try await Self.rpc(s, "tools/call", ["name": "tell_get_meeting", "arguments": [:]])
        #expect((r2["error"] as? [String: Any])?["code"] as? Int == -32602)
        let r3 = try await Self.rpc(s, "tools/call", ["name": "tell_delete_all"])
        #expect((r3["error"] as? [String: Any])?["code"] as? Int == -32602)
        let missing = try await Self.rpc(s, "tools/call", ["name": "tell_get_meeting", "arguments": ["id": "gibt-es-nicht"]])
        #expect((missing["result"] as? [String: Any])?["isError"] as? Bool == true)
        let badDate = try await Self.rpc(s, "tools/call", ["name": "tell_list_meetings", "arguments": ["since": "gestern"]])
        #expect((badDate["error"] as? [String: Any])?["code"] as? Int == -32602)
    }

    @Test("tools/list: fünf Meeting-, vier Clip- und zwei Agent-Tools, nur lesend, saubere Schemas ohne Freigabe-Schalter für Agents")
    func toolList() async throws {
        let r = try await Self.rpc(Self.server(), "tools/list")
        let tools = try #require((r["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.compactMap { $0["name"] as? String } == ["tell_list_meetings", "tell_get_meeting", "tell_search_meetings", "tell_quote", "tell_get_glossary",
                                                            "tell_list_clips", "tell_search_clips", "tell_get_clip_frame",
                                                            "tell_get_clip", "tell_list_snippets", "tell_search_dictations", "tell_search"])
        for t in tools {
            let schema = try #require(t["inputSchema"] as? [String: Any])
            #expect(schema["type"] as? String == "object" && schema["additionalProperties"] as? Bool == false)
            #expect((t["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true)
            let props = schema["properties"] as? [String: Any] ?? [:]
            #expect(props.keys.allSatisfy { !$0.contains("protected") }, "Agent darf sich nicht selbst freischalten")
        }
        let search = try #require(tools.first { $0["name"] as? String == "tell_search_meetings" })
        #expect(((search["inputSchema"] as? [String: Any])?["required"] as? [String]) == ["query"])
        let quote = try #require(tools.first { $0["name"] as? String == "tell_quote" })
        #expect(((quote["inputSchema"] as? [String: Any])?["required"] as? [String]) == ["meeting_id", "segment_id"])
        let names = Set(tools.compactMap { $0["name"] as? String })
        #expect(names.allSatisfy { !$0.contains("share") && !$0.contains("revoke") }, "Freigabe schreibt nur Mensch, App oder CLI, nie ein Tool")
    }

    @Test("Privacy-Guard: nicht freigegebene Meetings (auch POINT) sind unsichtbar: nicht in Listen, Suche, Zählern; Zugriff = not_found")
    func guardDefault() async throws {
        let s = Self.server()
        let list = try await Self.call(s, "tell_list_meetings")
        let rows = try #require(list["meetings"] as? [[String: Any]])
        #expect(rows.compactMap { $0["id"] as? String } == ["privat-1"] && list["total"] as? Int == 1)
        #expect(rows.first?["title"] as? String == "Podcast Vorbesprechung" && rows.first?["withheld"] as? Bool == false)
        let missing = try await Self.callError(s, "tell_get_meeting", ["id": "point-1"])
        #expect(missing["error"] as? String == "not_found" && missing["meeting"] as? String == "point-1")
        let dump = String(decoding: try JSONSerialization.data(withJSONObject: missing), as: UTF8.self)
        for secret in ["Jour fixe", "Budget", "Euro"] { #expect(!dump.contains(secret), "\(secret) geleakt") }
        // nicht freigegeben, geschützt und unbekannt sehen gleich aus
        let unknown = try await Self.callError(s, "tell_get_meeting", ["id": "gibt-es-nicht"])
        #expect(NSDictionary(dictionary: unknown.merging(["meeting": "point-1"]) { _, b in b }) == NSDictionary(dictionary: missing))
        let hits = try await Self.call(s, "tell_search_meetings", ["query": "Budget"])
        #expect(hits["withheld_meetings"] == nil, "kein Zähler darf ein verborgenes Meeting verraten")
        #expect((hits["hits"] as? [[String: Any]])?.isEmpty == false)
        #expect((hits["hits"] as? [[String: Any]])?.allSatisfy { $0["meeting_id"] as? String == "privat-1" } == true)
        let onlyPoint = try await Self.call(s, "tell_list_meetings", ["profile": "point"])
        #expect((onlyPoint["meetings"] as? [[String: Any]])?.isEmpty == true && onlyPoint["total"] as? Int == 0)
        let q = try await Self.callError(s, "tell_quote", ["meeting_id": "point-1", "segment_id": "s02"])
        #expect(q["error"] as? String == "not_found")
    }

    @Test("Manipulierter Freigabe-Eintrag für POINT greift ohne --include-protected nie (Liste, Suche, get, quote)")
    func manipulatedProtectedEntry() async throws {
        let shares = Self.tempShares()
        let point = try #require(Self.meetings().first { $0.id == "point-1" })
        try Self.forceShare(shares, point)
        #expect(shares.isShared("point-1"), "Eintrag ist da, die Datei lässt sich von Hand schreiben")
        let s = Self.server(shares: shares)
        let list = try await Self.call(s, "tell_list_meetings")
        #expect(list["total"] as? Int == 0 && (list["meetings"] as? [[String: Any]])?.isEmpty == true)
        let hits = try await Self.call(s, "tell_search_meetings", ["query": "Budget"])
        #expect(hits["count"] as? Int == 0 && hits["withheld_meetings"] == nil)
        #expect(try await Self.callError(s, "tell_get_meeting", ["id": "point-1"])["error"] as? String == "not_found")
        #expect(try await Self.callError(s, "tell_quote", ["meeting_id": "point-1", "segment_id": "s02"])["error"] as? String == "not_found")
        // widerrufener Handeintrag verrät ebenfalls nichts (kein access_revoked für ein geschütztes Meeting)
        shares.revoke("point-1")
        #expect(try await Self.callError(s, "tell_get_meeting", ["id": "point-1"])["error"] as? String == "not_found")
        // Auch mit altem Startflag und aktivem Eintrag bleibt das lokale Meeting gesperrt.
        try Self.forceShare(shares, point)
        let local = Self.server(protected: true, shares: shares)
        #expect(try await Self.call(local, "tell_list_meetings")["total"] as? Int == 0)
        // das Flag allein genügt nicht: ohne Freigabe bleibt auch POINT unsichtbar
        let flagOnly = Self.server(protected: true, shares: Self.tempShares())
        #expect(try await Self.call(flagOnly, "tell_list_meetings")["total"] as? Int == 0)
    }

    @Test("Nur Standard mit Freigabe: ganzes Meeting mit Hybrid-Notizen, Zitat-Belegen, Momenten, Transkript")
    func authorized() async throws {
        let shares = Self.tempShares()
        for m in Self.meetings() { try Self.forceShare(shares, m) }
        let s = Self.server(protected: true, shares: shares)
        #expect(try await Self.callError(s, "tell_get_meeting", ["id": "point-1"])["error"] as? String == "not_found")
        let full = try await Self.call(s, "tell_get_meeting", ["id": "privat-1"])
        #expect(full["withheld"] as? Bool == false && full["title"] as? String == Self.meetings().first { $0.id == "privat-1" }?.title)
        let bullets = try #require(full["hybrid_notes"] as? [[String: Any]])
        let evidence = bullets.flatMap { ($0["claims"] as? [[String: Any]]) ?? [] }.flatMap { ($0["evidence"] as? [[String: Any]]) ?? [] }
        #expect(!evidence.isEmpty && evidence.allSatisfy { ($0["quote"] as? String)?.isEmpty == false && $0["segment_id"] is String })
        #expect((full["transcript"] as? [[String: Any]])?.isEmpty == false)
        let short = try await Self.call(s, "tell_get_meeting", ["id": "privat-1", "include_transcript": false])
        #expect(short["transcript"] == nil && short["notes"] != nil)
        let h = try #require((short["highlights"] as? [[String: Any]])?.first)
        #expect(h["label"] as? String == "Starttermin" && (h["context"] as? [[String: Any]])?.isEmpty == false)
        let hits = try await Self.call(s, "tell_search_meetings", ["query": "budget", "fields": ["transcript"], "limit": 3])
        let list = try #require(hits["hits"] as? [[String: Any]])
        #expect(list.count <= 3 && !list.isEmpty && hits["withheld_meetings"] == nil)
        #expect(list.allSatisfy { $0["field"] as? String == "transcript" && $0["ref_id"] is String && $0["t"] is Double && ($0["quote"] as? String)?.lowercased().contains("budget") == true })
    }

    @Test("tell_quote: Antwort im Astra-Vertrag; Belege und Treffer tragen dieselbe tell://-Adresse; unbekanntes Segment = not_found")
    func quoteAndPlayback() async throws {
        let s = Self.server()
        let q = try await Self.call(s, "tell_quote", ["meeting_id": "privat-1", "segment_id": "s02"])
        #expect(q["schema"] as? Int == 1 && q["kind"] as? String == "meeting.quote" && q["source"] as? String == "transcript")
        #expect(q["meeting"] as? String == "privat-1" && q["segment"] as? String == "s02" && q["revision"] as? Int == 1)
        #expect(q["start_ms"] as? Int == 20_000 && q["end_ms"] as? Int == 32_000)
        #expect(q["channel"] as? String == "system" && q["speaker_label"] as? String == "Gegenüber")
        #expect(q["text"] as? String == SyntheticMeeting.budgetSentence)
        #expect(q["playback"] as? String == "tell://meeting/privat-1/s02?rev=1")
        let unknownSeg = try await Self.callError(s, "tell_quote", ["meeting_id": "privat-1", "segment_id": "s99"])
        #expect(unknownSeg["error"] as? String == "not_found")
        for bad: [String: Any] in [["meeting_id": "privat-1"], ["segment_id": "s02"], [:]] {
            let r = try await Self.rpc(s, "tools/call", ["name": "tell_quote", "arguments": bad])
            #expect((r["error"] as? [String: Any])?["code"] as? Int == -32602)
        }
        // Belege in get_meeting
        let full = try await Self.call(s, "tell_get_meeting", ["id": "privat-1"])
        #expect(full["revision"] as? Int == 1)
        let evidence = (full["hybrid_notes"] as? [[String: Any]] ?? []).flatMap { ($0["claims"] as? [[String: Any]]) ?? [] }
            .flatMap { ($0["evidence"] as? [[String: Any]]) ?? [] }
        #expect(!evidence.isEmpty)
        for e in evidence {
            let seg = try #require(e["segment_id"] as? String)
            #expect(e["playback"] as? String == "tell://meeting/privat-1/\(seg)?rev=1")
        }
        let transcript = try #require(full["transcript"] as? [[String: Any]])
        #expect(transcript.allSatisfy { ($0["playback"] as? String)?.hasPrefix("tell://meeting/privat-1/") == true })
        // Treffer: Transkript hat playback, Titel/Notiz haben keine Segment-Adresse
        let hits = try await Self.call(s, "tell_search_meetings", ["query": "Budget"])
        for h in try #require(hits["hits"] as? [[String: Any]]) {
            if h["field"] as? String == "transcript" { #expect(h["playback"] as? String == "tell://meeting/privat-1/\(h["ref_id"] as? String ?? "")?rev=1") }
            else { #expect(h["playback"] == nil) }
        }
    }

    static let speech = "Wir nehmen vierzehn, ich korrigiere: vierzig Stück."

    /// P0: Freigabe → Suche/Zitat → Widerruf aus „anderem Prozess“ → sofort access_revoked, Suche leer, Liste leer
    @Test("Sofort-Widerruf: Freigabe, Suche, Zitat; zweites privates Meeting nirgends sichtbar; Widerruf über zweite Store-Instanz greift sofort")
    func instantRevocation() async throws {
        var shared = SyntheticMeeting.make(profile: .privat); shared.id = "frei-1"; shared.title = "Hallenplanung"
        shared.segments.append(SyntheticMeeting.them("s10", 400, 408, Self.speech))
        var hidden = SyntheticMeeting.make(profile: .privat); hidden.id = "privat-2"; hidden.title = "Geheimes Vieraugengespräch"
        hidden.segments.append(SyntheticMeeting.me("s10", 400, 408, Self.speech))
        hidden.startedAt = shared.startedAt.addingTimeInterval(7_200)   // neuer: stünde in jeder ungefilterten Liste oben

        let url = Self.tempShares().url
        let app = AgentShareStore(url: url)                 // „Tell-App“ / CLI
        let s = Self.server(shares: AgentShareStore(url: url), meetings: [hidden, shared])   // „tell-mcp“, eigene Instanz
        #expect(app.share(shared) != .failure(.protectedProfile) && app.isShared("frei-1"))

        // 1. Suche findet genau das freigegebene Meeting, mit Zitat-Adresse
        let hits = try await Self.call(s, "tell_search_meetings", ["query": "vierzig"])
        let list = try #require(hits["hits"] as? [[String: Any]])
        #expect(hits["count"] as? Int == 1 && list.count == 1)
        #expect(list[0]["meeting_id"] as? String == "frei-1" && list[0]["ref_id"] as? String == "s10")
        #expect(list[0]["playback"] as? String == "tell://meeting/frei-1/s10?rev=1")
        #expect((list[0]["quote"] as? String)?.contains("vierzig") == true)

        // 2. Zitat
        let q = try await Self.call(s, "tell_quote", ["meeting_id": "frei-1", "segment_id": "s10"])
        #expect((q["text"] as? String)?.contains("vierzig") == true && q["text"] as? String == Self.speech)
        #expect(q["playback"] as? String == "tell://meeting/frei-1/s10?rev=1" && q["revision"] as? Int == 1)
        #expect(q["channel"] as? String == "system" && q["start_ms"] as? Int == 400_000)

        // 3. Das zweite Meeting taucht in keiner Antwort und keinem Zähler auf
        var dumps: [String] = []
        func record(_ o: [String: Any]) throws { dumps.append(String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self)) }
        let all = try await Self.call(s, "tell_list_meetings")
        #expect(all["total"] as? Int == 1 && (all["meetings"] as? [[String: Any]])?.compactMap { $0["id"] as? String } == ["frei-1"])
        try record(all); try record(hits); try record(q)
        try record(try await Self.call(s, "tell_get_meeting", ["id": "frei-1"]))
        try record(try await Self.call(s, "tell_search_meetings", ["query": "Stück", "fields": ["transcript", "title", "note"]]))
        try record(try await Self.call(s, "tell_list_meetings", ["since": "2000-01-01"]))
        #expect(hits["withheld_meetings"] == nil)
        for d in dumps { #expect(!d.contains("privat-2") && !d.contains("Geheimes") && !d.contains("Vieraugen")) }
        let hiddenGet = try await Self.callError(s, "tell_get_meeting", ["id": "privat-2"])
        let hiddenQuote = try await Self.callError(s, "tell_quote", ["meeting_id": "privat-2", "segment_id": "s10"])
        #expect(hiddenGet["error"] as? String == "not_found" && hiddenQuote["error"] as? String == "not_found")

        // 4. Widerruf aus einem anderen Prozess (zweite Store-Instanz auf derselben Datei)
        #expect(AgentShareStore(url: url).revoke("frei-1"))

        // 5. sofort: access_revoked, Suche leer, Liste leer
        let revokedQuote = try await Self.callError(s, "tell_quote", ["meeting_id": "frei-1", "segment_id": "s10"])
        #expect(NSDictionary(dictionary: revokedQuote) == ["error": "access_revoked", "meeting": "frei-1"])
        let revokedGet = try await Self.callError(s, "tell_get_meeting", ["id": "frei-1"])
        #expect(NSDictionary(dictionary: revokedGet) == ["error": "access_revoked", "meeting": "frei-1"])
        let after = try await Self.call(s, "tell_search_meetings", ["query": "vierzig"])
        #expect(after["count"] as? Int == 0 && (after["hits"] as? [[String: Any]])?.isEmpty == true)
        let empty = try await Self.call(s, "tell_list_meetings")
        #expect(empty["total"] as? Int == 0 && (empty["meetings"] as? [[String: Any]])?.isEmpty == true)

        // 6. Wieder freigeben: gleiche Revision, Zugriff wieder da
        #expect(app.share(shared) != .failure(.saveFailed))
        #expect(try await Self.call(s, "tell_quote", ["meeting_id": "frei-1", "segment_id": "s10"])["revision"] as? Int == 1)
    }

    @Test("Revision im Zitat steigt, wenn sich das Meeting nach der Freigabe ändert")
    func revisionInQuote() async throws {
        var m = SyntheticMeeting.make(profile: .privat); m.id = "rev-1"
        let shares = Self.tempShares()
        _ = shares.share(m)
        let s1 = Self.server(shares: shares, meetings: [m])
        #expect(try await Self.call(s1, "tell_quote", ["meeting_id": "rev-1", "segment_id": "s01"])["revision"] as? Int == 1)
        m.segments[0].text += " Nachträglich korrigiert."
        let s2 = Self.server(shares: shares, meetings: [m])
        let q = try await Self.call(s2, "tell_quote", ["meeting_id": "rev-1", "segment_id": "s01"])
        #expect(q["revision"] as? Int == 2 && q["playback"] as? String == "tell://meeting/rev-1/s01?rev=2")
    }

    @Test("Wörterbuch: Begriffe und Korrekturen")
    func glossary() async throws {
        let g = try await Self.call(Self.server(), "tell_get_glossary")
        #expect(g["terms"] as? [String] == ["POINT", "Nordstern"])
        #expect((g["aliases"] as? [[String: Any]])?.first?["fixed"] as? String == "POINT")
    }
}
