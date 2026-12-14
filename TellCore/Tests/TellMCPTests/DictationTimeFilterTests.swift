import Foundation
import Testing
@testable import TellCore
@testable import TellMCP
@testable import TellMeetings

/// Diktat-History für Agents: `since`/`until` in `tell_search_dictations` und dieselbe Logik für `tell history`
@Suite("Diktat-Zeitfilter · tell_search_dictations und tell history", .serialized)
struct DictationTimeFilterTests {
    static func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
    static func ts(_ s: String) -> Double { date(s).timeIntervalSince1970 }

    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func hit() { lock.lock(); n += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    /// Feste Zeitpunkte um den 9. Dezember 2026 (UTC)
    static func fixture() -> (history: DictationHistory, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-dict-\(UUID().uuidString)", isDirectory: true)
        let history = DictationHistory(url: root.appendingPathComponent("data/history.db"))
        let rows: [(String, String, String)] = [
            ("2026-12-08T23:59:59Z", "com.apple.Notes", "Gestern Abend Yoga notiert."),
            ("2026-12-09T00:00:00Z", "com.apple.Notes", "Mitternacht Yoga Idee."),
            ("2026-12-09T08:00:00Z", "com.apple.mail", "Morgens Yoga Termin bestätigen."),
            ("2026-12-09T08:30:00Z", "com.bank.app", "Geschützte App Yoga Überweisung."),
            ("2026-12-09T09:00:00Z", "com.apple.Notes", "Angebot für den Kunde Yoga."),
            ("2026-12-09T09:30:00Z", "com.apple.Notes", "Projekt Phoenix Yoga Zahlen."),
            ("2026-12-10T00:00:00Z", "com.apple.Notes", "Nächster Tag Yoga plan."),
        ]
        for (t, app, text) in rows {
            history.record(app: app, mode: "notes", raw: text, text: text, sttMs: nil, polishMs: nil, ts: ts(t))
        }
        return (history, root)
    }

    static func server(_ history: DictationHistory, access: MCPAccessSettings, calls: Calls = Calls()) -> MCPServer {
        MCPServer(config: .init(meetings: { [] }, glossary: { LocalGlossaryData() }, enricher: ExtractiveEnricher(),
                                access: { access },
                                dictations: { q, r, n in calls.hit(); return history.search(q, range: r, limit: n) }))
    }

    static let open = MCPAccessSettings(dictations: true, protectedApps: ["com.bank.app"], protectedLabels: ["Phoenix"])

    static func texts(_ r: [String: Any]) -> [String] { (r["dictations"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String } }

    // MARK: Zeitgrenzen

    @Test("since ist einschließlich, until mit Uhrzeit einschließlich, until als Datum schließt den ganzen Tag (UTC) ein")
    func boundaries() async throws {
        let (h, _) = Self.fixture()
        let s = Self.server(h, access: Self.open)
        let since = try await MCPServerTests.call(s, "tell_search_dictations", ["since": "2026-12-09T00:00:00Z"])
        #expect(Self.texts(since) == ["Nächster Tag Yoga plan.", "Morgens Yoga Termin bestätigen.", "Mitternacht Yoga Idee."], "\(Self.texts(since))")
        #expect(since["since"] as? String == "2026-12-09T00:00:00Z" && since["until"] == nil)

        let justAfter = try await MCPServerTests.call(s, "tell_search_dictations", ["since": "2026-12-09T00:00:01Z", "until": "2026-12-09T08:00:00Z"])
        #expect(Self.texts(justAfter) == ["Morgens Yoga Termin bestätigen."], "until mit Uhrzeit schließt den Zeitpunkt selbst ein")

        let day = try await MCPServerTests.call(s, "tell_search_dictations", ["since": "2026-12-09", "until": "2026-12-09"])
        #expect(Self.texts(day) == ["Morgens Yoga Termin bestätigen.", "Mitternacht Yoga Idee."], "ganzer Tag, nächster Mitternacht-Eintrag nicht: \(Self.texts(day))")
        #expect(day["until"] as? String == "2026-12-10T00:00:00Z")

        let before = try await MCPServerTests.call(s, "tell_search_dictations", ["until": "2026-12-08"])
        #expect(Self.texts(before) == ["Gestern Abend Yoga notiert."])

        // Aliase wie bei den Meeting-Tools
        let alias = try await MCPServerTests.call(s, "tell_search_dictations", ["from": "2026-12-09T08:00:00Z", "to": "2026-12-09T08:00:00Z"])
        #expect(Self.texts(alias) == ["Morgens Yoga Termin bestätigen."])
    }

    @Test("Relative Angaben: 24h, 7d, 30m, 2w rechnen ab jetzt; Parser mit festem now")
    func relative() async throws {
        let now = Self.date("2026-12-09T12:00:00Z")
        func b(_ s: String, until: Bool = false) -> Date? { AgentDictations.bound(s, isUntil: until, now: now)?.date }
        #expect(b("24h") == Self.date("2026-12-08T12:00:00Z"))
        #expect(b("7d") == Self.date("2026-12-02T12:00:00Z"))
        #expect(b("30m") == Self.date("2026-12-09T11:30:00Z"))
        #expect(b("2w") == Self.date("2026-11-25T12:00:00Z"))
        #expect(b(" 24H ") == Self.date("2026-12-08T12:00:00Z"))
        #expect(AgentDictations.bound("1d", isUntil: true, now: now)?.exclusive == false)
        for bad in ["", "0h", "-1d", "24", "h", "1.5h", "24x", "7 d", "gestern", "2026-02-30", "2026-12-09T08:00", "999999d"] {
            #expect(AgentDictations.bound(bad, isUntil: false, now: now) == nil, "\(bad)")
        }

        // end-to-end gegen echte Uhr: ein Diktat von vor 1 Stunde und eines von vor 30 Stunden
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-dict-rel-\(UUID().uuidString)", isDirectory: true)
        let h = DictationHistory(url: root.appendingPathComponent("data/history.db"))
        let t = Date().timeIntervalSince1970
        h.record(app: nil, mode: nil, raw: "alt", text: "Alt Yoga.", sttMs: nil, polishMs: nil, ts: t - 30 * 3600)
        h.record(app: nil, mode: nil, raw: "neu", text: "Frisch Yoga.", sttMs: nil, polishMs: nil, ts: t - 3600)
        let s = Self.server(h, access: Self.open)
        #expect(Self.texts(try await MCPServerTests.call(s, "tell_search_dictations", ["since": "24h"])) == ["Frisch Yoga."])
        #expect(Self.texts(try await MCPServerTests.call(s, "tell_search_dictations", ["since": "7d"])) == ["Frisch Yoga.", "Alt Yoga."])
        #expect(Self.texts(try await MCPServerTests.call(s, "tell_search_dictations", ["until": "24h"])) == ["Alt Yoga."])
    }

    @Test("Kombination mit query und limit")
    func withQueryAndLimit() async throws {
        let (h, _) = Self.fixture()
        let s = Self.server(h, access: Self.open)
        let r = try await MCPServerTests.call(s, "tell_search_dictations", ["query": "yoga termin", "since": "2026-12-09"])
        #expect(Self.texts(r) == ["Morgens Yoga Termin bestätigen."])
        let one = try await MCPServerTests.call(s, "tell_search_dictations", ["since": "2026-12-08", "limit": 1])
        #expect(Self.texts(one) == ["Nächster Tag Yoga plan."])
    }

    @Test("Zeitraum erreicht auch Diktate hinter den 2000 neuesten (Filter läuft in der Datenbank)")
    func olderThanScanWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-dict-old-\(UUID().uuidString)", isDirectory: true)
        let h = DictationHistory(url: root.appendingPathComponent("data/history.db"))
        let base = Self.ts("2026-01-01T00:00:00Z")
        h.record(app: nil, mode: nil, raw: "a", text: "Uralt Eintrag Eins.", sttMs: nil, polishMs: nil, ts: base)
        h.record(app: nil, mode: nil, raw: "b", text: "Uralt Eintrag Zwei.", sttMs: nil, polishMs: nil, ts: base + 60)
        for i in 0..<2100 {
            h.record(app: nil, mode: nil, raw: "n", text: "Neu \(i)", sttMs: nil, polishMs: nil, ts: Self.ts("2026-12-01T00:00:00Z") + Double(i))
        }
        let s = Self.server(h, access: Self.open)
        let r = try await MCPServerTests.call(s, "tell_search_dictations", ["until": "2026-01-02", "limit": 50])
        #expect(Self.texts(r) == ["Uralt Eintrag Zwei.", "Uralt Eintrag Eins."], "\(Self.texts(r))")
    }

    // MARK: Ungültige Eingabe: fail-closed

    @Test("Ungültige Zeitangaben werden abgelehnt, nie still ignoriert, und die Datenbank wird nicht gelesen")
    func invalidInput() async throws {
        let (h, _) = Self.fixture()
        let calls = Calls()
        let s = Self.server(h, access: Self.open, calls: calls)
        let secret = "Müller-vertraulich"
        for (key, value) in [("since", "gestern"), ("until", "morgen"), ("since", "24x"), ("since", "0h"), ("until", "2026-02-30"),
                             ("since", "2026-12-09T08:00"), ("since", secret), ("until", "-7d")] as [(String, Any)] {
            let r = try await MCPServerTests.rpc(s, "tools/call", ["name": "tell_search_dictations", "arguments": [key: value]])
            let error = try #require(r["error"] as? [String: Any], "\(key)=\(value)")
            #expect(error["code"] as? Int == -32602)
            let message = try #require(error["message"] as? String)
            #expect(message.contains(key) && message.contains("Gültige Parameter") && message.contains("7d"))
            #expect(!message.contains(secret), "der ungültige Wert wird nie zurückgespiegelt")
        }
        // falscher Typ
        for value: Any in [5, true, ["7d"]] {
            let r = try await MCPServerTests.rpc(s, "tools/call", ["name": "tell_search_dictations", "arguments": ["since": value]])
            #expect((r["error"] as? [String: Any])?["code"] as? Int == -32602, "\(value)")
        }
        #expect(calls.count == 0)
    }

    @Test("Relative Kurzform gilt nur für Diktate, die Meeting-Tools bleiben bei ISO 8601")
    func relativeOnlyForDictations() async throws {
        let s = MCPServerTests.server()
        let r = try await MCPServerTests.rpc(s, "tools/call", ["name": "tell_list_meetings", "arguments": ["since": "7d"]])
        #expect((r["error"] as? [String: Any])?["code"] as? Int == -32602)
    }

    @Test("Schema nennt since und until, additionalProperties bleibt false")
    func schema() throws {
        let tool = try #require(MCPServer.agentTools.first { $0["name"] as? String == "tell_search_dictations" })
        let schema = try #require(tool["inputSchema"] as? [String: Any])
        let props = try #require(schema["properties"] as? [String: Any])
        #expect(Set(props.keys) == ["query", "since", "until", "limit", "app"] && schema["additionalProperties"] as? Bool == false)
        #expect(!(tool["description"] as? String ?? "").contains("—"))
    }

    // MARK: Datenschutz unverändert

    @Test("Opt-in aus: auch mit since/until enabled=false, 0 Einträge, Datenbank ungelesen")
    func optInOff() async throws {
        let (h, _) = Self.fixture()
        let calls = Calls()
        let s = Self.server(h, access: MCPAccessSettings(dictations: false), calls: calls)
        for args: [String: Any] in [["since": "2026-12-09"], ["since": "24h", "until": "2026-12-10"], ["query": "Yoga", "since": "7d"]] {
            let r = try await MCPServerTests.call(s, "tell_search_dictations", args)
            #expect(r["enabled"] as? Bool == false && r["count"] as? Int == 0 && Self.texts(r).isEmpty)
            #expect((r["hint"] as? String)?.contains("Einstellungen › KI-Agents") == true)
        }
        #expect(calls.count == 0)
    }

    @Test("Geschützte Apps, Kunde und eigene Labels fallen auch im Zeitraum heraus")
    func protectionStillApplies() async throws {
        let (h, _) = Self.fixture()
        let s = Self.server(h, access: Self.open)
        let r = try await MCPServerTests.call(s, "tell_search_dictations", ["since": "2026-12-09", "until": "2026-12-09"])
        let shown = Self.texts(r)
        #expect(shown == ["Morgens Yoga Termin bestätigen.", "Mitternacht Yoga Idee."], "\(shown)")
        #expect(!shown.contains { $0.contains("Kunde") || $0.contains("Phoenix") || $0.contains("Überweisung") })
        // auch eng auf genau den Zeitpunkt eines geschützten Diktats bleibt es leer
        let exact = try await MCPServerTests.call(s, "tell_search_dictations", ["since": "2026-12-09T09:00:00Z", "until": "2026-12-09T09:00:00Z"])
        #expect(Self.texts(exact).isEmpty && exact["enabled"] as? Bool == true)
    }

    // MARK: Gemeinsamer Kern für die CLI

    @Test("AgentDictations.search(home:) liest die Freigabe aus dem Home und legt nie eine Datenbank an")
    func homeSearch() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tell-dict-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let db = home.appendingPathComponent("data/history.db")

        // aus (Datei fehlt): Hinweis, keine Datenbank
        let off = AgentDictations.search(home: home, query: "", range: .all, limit: 10)
        #expect(off["enabled"] as? Bool == false && off["count"] as? Int == 0 && (off["hint"] as? String)?.contains("Datenschutz") == true)
        #expect(!FileManager.default.fileExists(atPath: db.path))

        // an, aber kein Verlauf: leer, weiterhin keine Datenbank
        try MCPAccessSettings(dictations: true).save(to: home.appendingPathComponent(MCPAccessSettings.fileName))
        let empty = AgentDictations.search(home: home, query: "", range: .all, limit: 10)
        #expect(empty["enabled"] as? Bool == true && empty["count"] as? Int == 0)
        #expect(!FileManager.default.fileExists(atPath: db.path), "Lesen legt nie eine Datenbank an")

        // kaputte Freigabe: fail-closed
        try Data("kaputt".utf8).write(to: home.appendingPathComponent(MCPAccessSettings.fileName))
        #expect(AgentDictations.search(home: home, query: "", range: .all, limit: 10)["enabled"] as? Bool == false)
    }

    @Test("AgentDictations.search(home:) mit Verlauf: Zeitraum, Query, Schutzfilter wie im MCP-Server")
    func homeSearchWithHistory() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tell-dict-home2-\(UUID().uuidString)", isDirectory: true)
        let h = DictationHistory(url: home.appendingPathComponent("data/history.db"))
        for (t, app, text) in [("2026-12-09T08:00:00Z", "com.apple.mail", "Morgens Yoga Termin."),
                               ("2026-12-09T09:00:00Z", "com.bank.app", "Bank Yoga Termin."),
                               ("2026-12-09T10:00:00Z", "com.apple.Notes", "Kunde Yoga Termin."),
                               ("2026-12-08T10:00:00Z", "com.apple.Notes", "Alt Yoga Termin.")] {
            h.record(app: app, mode: nil, raw: text, text: text, sttMs: nil, polishMs: nil, ts: Self.ts(t))
        }
        try MCPAccessSettings(dictations: true, protectedApps: ["com.bank.app"]).save(to: home.appendingPathComponent(MCPAccessSettings.fileName))
        let range = try AgentDictations.range(since: "2026-12-09", until: nil)
        let r = AgentDictations.search(home: home, query: "termin", range: range, limit: 10)
        #expect(Self.texts(r) == ["Morgens Yoga Termin."], "\(Self.texts(r))")
        #expect(throws: AgentDictations.InvalidBound.self) { try AgentDictations.range(since: "kaputt", until: nil) }
        #expect(throws: AgentDictations.InvalidBound(param: "until")) { try AgentDictations.range(since: nil, until: "kaputt") }
    }
}
