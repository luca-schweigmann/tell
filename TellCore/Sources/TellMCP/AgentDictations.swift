import Foundation
import TellCore
import TellMeetings

/// Diktatverlauf für Agents: eine Stelle für `tell_search_dictations` (MCP) und `tell history` (CLI), damit beide dieselbe
/// Freigabe und dieselben Filter durchsetzen. Standard aus: erst `"dictations": true` in `mcp-access.json` gibt ihn frei.
/// Dann fallen Diktate aus geschützten Apps und solche, die Kunde oder ein eigenes Lokal-Label nennen, immer heraus.
public enum AgentDictations {
    public static let offHint = "Diktatverlauf für Agents ist aus. Einschalten in Tell unter Datenschutz & Geräte, Geräte & Verbindungen. Diktate tragen kein eigenes Datenschutzprofil, gefiltert wird nur nach ausgeschlossenen Apps, dem Wort Kunde und eigenen Lokal-Labels."

    public typealias TimeRange = DictationHistory.TimeRange

    /// Ungültige Zeitangabe: nennt nur den Parameter, nie den Wert
    public struct InvalidBound: Error, Sendable, Equatable {
        public let param: String
    }

    /// `since`/`until` als ISO 8601 (`2026-12-09`, `2026-12-09T08:00:00Z`) oder relativ (`30m`, `24h`, `7d`, `2w`, gerechnet ab `now`).
    /// Ein Datum ohne Uhrzeit gilt in UTC; als `until` schließt es den ganzen Tag ein. Alles andere: nil.
    static func bound(_ raw: String, isUntil: Bool, now: Date = Date()) -> MCPValidation.DateBound? {
        let s = MCPValidation.trim(raw)
        if let m = s.wholeMatch(of: /^(\d{1,5})([mhdwMHDW])$/), let n = Double(m.1), n >= 1 {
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

    /// Geschützte Diktate: aus ausgeschlossenen Apps oder mit Kunde bzw. eigenem Lokal-Label in Rohtext, Text oder Korrektur.
    /// Eine Stelle für Agent-Verlauf (`search`) und Webhooks (`WebhookPermit`), damit beide nie auseinanderlaufen.
    struct ProtectionFilter: Sendable {
        let apps: Set<String>
        let labels: [[String]]

        init(access: MCPAccessSettings) {
            apps = Set(access.protectedApps.map { $0.lowercased() })
            // Label und Diktat gleich zerlegen und ganze Wortfolgen vergleichen (`Projekt-Nord` trifft „Projekt-Nord“ und „Projekt Nord“)
            labels = (MCPAccessSettings.builtinLabels + access.protectedLabels).map(MCPTokens.of).filter { !$0.isEmpty }
        }

        func blocks(_ row: DictationHistory.Row) -> Bool {
            if apps.contains((row.app ?? "").lowercased()) { return true }
            return [row.raw, row.text, row.corrected].compactMap { $0 }.contains(where: isProtected)
        }

        func isProtected(_ text: String) -> Bool {
            let tokens = MCPTokens.of(text)
            return labels.contains { MCPTokens.contains(tokens, $0) }
        }
    }

    /// Antwort für `tell_search_dictations` und `tell history --json` (ohne `ok`). `fetch` wird nur bei erteilter Freigabe
    /// aufgerufen, ohne sie bleibt die Datenbank ungelesen.
    public static func search(access: MCPAccessSettings, query rawQuery: String, range: DictationHistory.TimeRange, limit rawLimit: Int,
                              fetch: (String, DictationHistory.TimeRange, Int) -> [DictationHistory.Row]) -> [String: Any] {
        guard access.dictations else {
            return ["enabled": false, "count": 0, "dictations": [[String: Any]](), "hint": offHint]
        }
        let query = MCPValidation.trim(rawQuery)
        let limit = min(50, max(1, rawLimit))
        let words = MeetingSearch.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        let shield = ProtectionFilter(access: access)
        let iso = ISO8601DateFormatter()
        var out: [[String: Any]] = []
        // SQL grob über das erste Wort und den Zeitraum, danach streng filtern (alle Wörter ohne Akzente, keine geschützten
        // Einträge, Zeitraum erneut, falls eine Quelle ihn nicht selbst anwendet)
        let first = query.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        for row in fetch(first, range, 2000) {
            guard range.contains(row.ts) else { continue }
            let text = (row.corrected ?? row.text ?? row.raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !shield.blocks(row) else { continue }
            let folded = MeetingSearch.fold(text)
            guard words.allSatisfy(folded.contains) else { continue }
            var d: [String: Any] = ["id": row.id, "at": iso.string(from: Date(timeIntervalSince1970: row.ts)), "text": text]
            if let app = row.app { d["app"] = app }
            if let mode = row.mode { d["mode"] = mode }
            out.append(d)
            if out.count >= limit { break }
        }
        var result: [String: Any] = ["enabled": true, "count": out.count, "dictations": out]
        if !query.isEmpty { result["query"] = query }
        if let since = range.since { result["since"] = iso.string(from: since) }
        if let until = range.until { result["until"] = iso.string(from: until) }
        return result
    }

    /// CLI: nur lesen. Gleiche Freigabe (`<home>/mcp-access.json`) wie der MCP-Server, ohne vorhandenen Verlauf wird nie eine
    /// Datenbank angelegt.
    public static func search(home: URL, query: String, range: DictationHistory.TimeRange, limit: Int) -> [String: Any] {
        let access = MCPAccessSettings.load(from: home.appendingPathComponent(MCPAccessSettings.fileName))
        let history = DictationHistory(url: home.appendingPathComponent("data/history.db"))
        return search(access: access, query: query, range: range, limit: limit) { q, r, n in
            FileManager.default.fileExists(atPath: history.url.path) ? history.search(q, range: r, limit: n) : []
        }
    }
}
