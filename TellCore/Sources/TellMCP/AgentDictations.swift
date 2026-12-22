import Foundation
import SQLite3
import TellCore
import TellMeetings

/// Diktatverlauf für Agents: eine Stelle für `tell_search_dictations` (MCP) und `tell history` (CLI), damit beide dieselbe
/// Freigabe und dieselben Filter durchsetzen. Standard aus: erst `"dictations": true` in `mcp-access.json` gibt ihn frei.
/// Dann fallen Diktate aus geschützten Apps und solche, die Kunde oder ein eigenes Lokal-Label nennen, immer heraus.
public enum AgentDictations {
    public static let offHint = "Diktatverlauf für Agents ist aus. Einschalten in Tell unter Einstellungen › KI-Agents › Diktate. Im Modus „Alles nur auf diesem Mac“ bleibt der Verlauf für Agents gesperrt. Diktate haben kein eigenes Datenschutzprofil."

    public typealias TimeRange = DictationHistory.TimeRange

    /// Ungültige Zeitangabe: nennt nur den Parameter, nie den Wert
    public struct InvalidBound: Error, Sendable, Equatable {
        public let param: String
    }

    /// `since`/`until` als ISO 8601 (`2026-12-09`, `2026-12-09T08:00:00Z`) oder relativ (`30m`, `24h`, `7d`, `2w`, gerechnet ab `now`).
    /// Ein Datum ohne Uhrzeit gilt in UTC; als `until` schließt es den ganzen Tag ein. Alles andere: nil.
    static func bound(_ raw: String, isUntil: Bool, now: Date = Date()) -> MCPValidation.DateBound? {
        let s = MCPValidation.trim(raw)
        if let m = s.wholeMatch(of: #/^(\d{1,5})([mhdwMHDW])$/#), let n = Double(m.1), n >= 1 {
            let unit: Double = switch m.2.lowercased() { case "m": 60; case "h": 3600; case "d": 86_400; default: 604_800 }
            return MCPValidation.DateBound(date: now.addingTimeInterval(-n * unit), exclusive: false)
        }
        return MCPValidation.dateBound(s, endOfDay: isUntil)
    }

    /// Beide Grenzen prüfen (CLI). Eine ungültige Angabe wirft, sie wird nie still ignoriert.
    public static func range(since: String?, until: String?, now: Date = Date()) throws -> DictationHistory.TimeRange {
        var r = DictationHistory.TimeRange()
        if let since {
            guard let b = bound(since, isUntil: false, now: now) else { throw InvalidBound(param: "since") }
            r.since = b.date
        }
        if let until {
            guard let b = bound(until, isUntil: true, now: now) else { throw InvalidBound(param: "until") }
            r.until = b.date
            r.untilExclusive = b.exclusive
        }
        return r
    }

    static func isPrivateMode(_ mode: String?) -> Bool {
        ["incognito", "inkognito", "password", "passwordfield", "secure", "private"].contains(mode?.lowercased() ?? "")
    }

    /// Geschützte Diktate: aus ausgeschlossenen Apps oder mit Kunde bzw. eigenem Lokal-Label in Rohtext, Text oder Korrektur.
    /// Eine Stelle für Agent-Verlauf (`search`) und Webhooks (`WebhookPermit`), damit beide nie auseinanderlaufen.
    struct ProtectionFilter: Sendable {
        let apps: Set<String>
        let labels: [[String]]

        init(access: MCPAccessSettings) {
            apps = Set((MCPAccessSettings.passwordApps + access.protectedApps).map { $0.lowercased() })
            // Label und Diktat gleich zerlegen und ganze Wortfolgen vergleichen (`Projekt-Nord` trifft „Projekt-Nord“ und „Projekt Nord“)
            labels = (MCPAccessSettings.builtinLabels + access.protectedLabels).map(MCPTokens.of).filter { !$0.isEmpty }
        }

        func blocks(_ row: DictationHistory.Row) -> Bool {
            AgentDictations.isPrivateMode(row.mode) || blocks(app: row.app, variants: [row.raw, row.text, row.corrected])
        }

        func blocks(app: String?, variants: [String?]) -> Bool {
            apps.contains((app ?? "").lowercased()) || variants.compactMap { $0 }.contains(where: isProtected)
        }

        func isProtected(_ text: String) -> Bool {
            let tokens = MCPTokens.of(text)
            return labels.contains { MCPTokens.contains(tokens, $0) }
        }
    }

    /// Antwort für `tell_search_dictations` und `tell history --json` (ohne `ok`). `fetch` wird nur bei erteilter Freigabe
    /// aufgerufen, ohne sie bleibt die Datenbank ungelesen.
    public static func search(gate: AgentGate, query rawQuery: String, range: DictationHistory.TimeRange, limit rawLimit: Int,
                              app: String? = nil, type: String? = nil,
                              historyURL: URL? = nil, fetch: (String, DictationHistory.TimeRange, Int) -> [DictationHistory.Row]) -> [String: Any] {
        guard gate.readsHistory else {
            return ["enabled": false, "count": 0, "dictations": [[String: Any]](), "hint": offHint]
        }
        let query = MCPValidation.trim(rawQuery)
        let limit = min(50, max(1, rawLimit))
        let words = MeetingSearch.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        let shield = ProtectionFilter(access: gate.lists)
        let iso = ISO8601DateFormatter()
        var out: [[String: Any]] = []
        func consider(_ item: Candidate) {
            if isPrivateMode(item.mode) { return }
            let id = AgentPrivacy.historyID(item.id, item.ts)
            let kind = gate.privacy.appShots[item.id] == item.ts || item.mode == "appshot" ? "appshot" : "dictation"
            guard item.ts.isFinite, range.contains(item.ts), gate.history(id, appShot: kind == "appshot"),
                  app == nil || app?.lowercased() == item.app?.lowercased(), type == nil || type == kind else { return }
            let text = (item.corrected ?? item.text ?? item.raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !shield.blocks(app: item.app, variants: [item.raw, item.text, item.corrected]) else { return }
            if !words.isEmpty {
                let folded = MeetingSearch.fold(text)
                guard words.allSatisfy(folded.contains) else { return }
            }
            var d: [String: Any] = ["id": item.id, "item_id": "\(kind)/\(id)", "type": kind, "at_unix": item.ts,
                                    "at": iso.string(from: Date(timeIntervalSince1970: item.ts)), "text": text]
            if let app = item.app { d["app"] = app }
            if let mode = item.mode { d["mode"] = mode }
            out.append(d)
        }
        if let historyURL {
            scan(historyURL, range: range, app: app) { row in
                consider(row)
                return out.count < limit
            }
        } else {
            // Injizierte Verlaufslieferanten (z. B. In-Memory-Tests).
            for row in fetch("", range, Int.max).sorted(by: { $0.ts == $1.ts ? $0.id > $1.id : $0.ts > $1.ts }) {
                consider(Candidate(id: row.id, ts: row.ts, app: row.app, mode: row.mode,
                                   raw: row.raw, text: row.text, corrected: row.corrected))
                if out.count == limit { break }
            }
        }
        var result: [String: Any] = ["enabled": true, "count": out.count, "dictations": out]
        if !gate.isOpen(.dictations) { result["hint"] = offHint }
        if !query.isEmpty { result["query"] = query }
        if let since = range.since { result["since"] = iso.string(from: since) }
        if let until = range.until { result["until"] = iso.string(from: until) }
        return result
    }

    /// CLI: nur lesen. Gleiche Freigabe (`<home>/mcp-access.json`) wie der MCP-Server, ohne vorhandenen Verlauf wird nie eine
    /// Datenbank angelegt.
    public static func search(home: URL, query: String, range: DictationHistory.TimeRange, limit: Int, app: String? = nil) -> [String: Any] {
        search(gate: .load(home: home), query: query, range: range, limit: limit, app: app,
                      historyURL: home.appendingPathComponent("data/history.db")) { _, _, _ in [] }
    }

    private struct Candidate {
        let id: Int
        let ts: Double
        let app, mode, raw, text, corrected: String?
    }

    /// Die normale History öffnet schreibbar und legt Tabellen an. Agenten bekommen
    /// einen reinen Lesecursor. Erst Zeitraum/App in SQL, dann Akzente und Schutz je
    /// Zeile prüfen, bis das Limit erreicht ist. Keine feste Grenze für ältere Treffer.
    private static func scan(_ url: URL, range: TimeRange, app: String?, visit: (Candidate) -> Bool) {
        var db: OpaquePointer?
        defer { if let db { sqlite3_close_v2(db) } }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return }
        let until = range.untilExclusive ? "<" : "<="
        let sql = """
            SELECT id,ts,app,mode,raw,text,corrected FROM dictations
            WHERE (?1 IS NULL OR ts >= ?1) AND (?2 IS NULL OR ts \(until) ?2)
              AND (?3 IS NULL OR app = ?3 COLLATE NOCASE)
            ORDER BY ts DESC, id DESC
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        if let since = range.since { sqlite3_bind_double(statement, 1, since.timeIntervalSince1970) }
        if let until = range.until { sqlite3_bind_double(statement, 2, until.timeIntervalSince1970) }
        if let app {
            guard sqlite3_bind_text(statement, 3, app, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { return }
        }
        func string(_ i: Int32) -> String? {
            guard let p = sqlite3_column_text(statement, i) else { return nil }
            let bytes = UnsafeBufferPointer(start: p, count: Int(sqlite3_column_bytes(statement, i)))
            return String(decoding: bytes, as: UTF8.self)
        }
        while sqlite3_step(statement) == SQLITE_ROW {
            let item = Candidate(id: Int(sqlite3_column_int64(statement, 0)), ts: sqlite3_column_double(statement, 1),
                                 app: string(2), mode: string(3), raw: string(4), text: string(5), corrected: string(6))
            if !visit(item) { break }
        }
    }
}
