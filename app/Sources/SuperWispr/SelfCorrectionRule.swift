import Foundation
import TellCore

/// Hebel 6: Die häufige Selbstkorrektur „X, nein (warte) Y“ mit gleichem Typ regelbasiert auflösen (Stufe 0, < 1 ms),
/// statt dafür Apple Intelligence (~600 ms) zu fragen. Typen: Uhrzeit, Wochentag, relativer Tag, Monat, Quartal,
/// Zahl mit gleicher Einheit, Glossar-Name. Nur eindeutige Fälle: X steht direkt vor dem Marker, Y direkt dahinter,
/// beide vom selben Typ, und danach ist kein weiterer Korrektur-Marker mehr übrig. Sonst `nil` (das Modell entscheidet).
/// Präposition: „um 14 Uhr, nein warte, um 15 Uhr“ → „um 15 Uhr“; „für Q3, nein Q4“ → „für Q4“.
enum SelfCorrectionRule {
    private static let preps = "am|um|im|ab|bis|für|von|vom|zum|zur|nach|vor|in|an|seit|gegen|ca\\.|etwa"
    /// Marker zwischen X und Y: nur Komma/Leerzeichen davor, optional „äh“, dann nein/nee/… und optional „warte“
    private static let marker = #"(?:\s*,\s*|\s+)(?:(?:äh|ähm),?\s+)?(?:nein|nee|ach nee|ach ne|oder nein|sorry|quatsch|korrektur|warte)(?:,?\s+warte)?\s*[,:]?\s+"#

    private static let units = "%|Prozent|€|Euro|Minuten|Stunden|Tage|Wochen|Monate|Jahre|km|kg|Leute|Personen|Stück|Seiten|Punkte"
    /// Typ → Muster für X und Y (ohne Präposition). Gruppe `u` = Einheit (muss bei Zahlen gleich sein).
    private static let types: [(name: String, pattern: String)] = [
        ("uhrzeit", #"\d{1,2}(?:[:.]\d{2})?\s?Uhr(?:\s\d{1,2}(?![\d:.]))?|\d{1,2}:\d{2}"#),
        ("wochentag", #"(?:Montag|Dienstag|Mittwoch|Donnerstag|Freitag|Samstag|Sonntag)(?:abend|morgen|mittag|nachmittag|vormittag)?"#),
        ("tag", #"heute|morgen|übermorgen|gestern|vorgestern"#),
        ("monat", #"Januar|Februar|März|April|Mai|Juni|Juli|August|September|Oktober|November|Dezember"#),
        ("quartal", #"Q[1-4]"#),
        ("zahl", #"\d+(?:[.,]\d+)?(?:\s?(?<u>"# + units + #"))?"#),
    ]

    private static let compiled: [(name: String, rx: NSRegularExpression)] = types.map { t in
        (t.name, regex(t.pattern.replacingOccurrences(of: "(?<u>", with: "(?<ua>"),
                       t.pattern.replacingOccurrences(of: "(?<u>", with: "(?<ub>")))
    }

    private static func regex(_ a: String, _ b: String) -> NSRegularExpression {
        let p = #"(?<![\p{L}\p{N}])(?<p1>(?:"# + preps + #")\s+)?(?<a>"# + a + #")(?<m>"# + marker + #")(?<p2>(?:"# + preps
            + #")\s+)?(?<b>"# + b + #")(?![\p{L}\p{N}])"#
        return try! NSRegularExpression(pattern: p, options: [.caseInsensitive])
    }

    /// Einmal pro Prozess: Muster kompilieren und den ICU-Matcher einmal laufen lassen (Kaltstart raus aus dem Diktat)
    static func warmUp() { _ = warmed }
    private static let warmed: Bool = {
        let t0 = Date()
        _ = resolve("um 14 Uhr, nein warte, um 15 Uhr")
        stats.markWarm(ms: Date().timeIntervalSince(t0) * 1000)
        return true
    }()

    /// Zähler für den Selftest (Regel einmal pro Politur, vorgewärmt), ohne Einfluss auf das Ergebnis
    final class Stats: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0, warm = false, coldMs = 0.0
        func count() { lock.withLock { calls += 1 } }
        func markWarm(ms: Double) { lock.withLock { warm = true; coldMs = ms } }
        /// Dauer des Kaltstarts (Kompilieren + erster Lauf)
        var warmUpMs: Double { lock.withLock { coldMs } }
        var resolveCalls: Int { lock.withLock { calls } }
        var isWarm: Bool { lock.withLock { warm } }
    }
    static let stats = Stats()

    /// Aufgelöster Text oder nil (nicht eindeutig, kein Marker, Schutzregel verletzt)
    static func resolve(_ raw: String, names: [String] = []) -> String? {
        stats.count()
        guard ContentGuard.hasSelfCorrection(raw) else { return nil }
        var rules = compiled
        let nameAlt = names.filter { $0.count >= 3 }.sorted { $0.count > $1.count }
            .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        if !nameAlt.isEmpty { rules.append(("name", regex(nameAlt, nameAlt))) }
        var text = raw
        var changed = false
        // höchstens so viele Durchgänge wie Marker (jeder löst einen)
        for _ in 0..<4 {
            guard let (range, replacement) = firstMatch(in: text, rules: rules) else { break }
            text = (text as NSString).replacingCharacters(in: range, with: replacement)
            changed = true
        }
        guard changed, !ContentGuard.hasSelfCorrection(text) else { return nil }
        guard ContentGuard.validatePolish(raw: raw, polished: text) == nil else { return nil }
        return text
    }

    private static func firstMatch(in text: String, rules: [(name: String, rx: NSRegularExpression)]) -> (NSRange, String)? {
        let ns = text as NSString
        var best: (NSRange, String)?
        for (name, rx) in rules {
            for m in rx.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if name == "zahl" {
                    let ua = m.range(withName: "ua"), ub = m.range(withName: "ub")
                    let a = ua.location == NSNotFound ? "" : ns.substring(with: ua).lowercased()
                    let b = ub.location == NSNotFound ? "" : ns.substring(with: ub).lowercased()
                    guard a == b else { continue }
                }
                let p1 = m.range(withName: "p1"), p2 = m.range(withName: "p2")
                let prep = p2.location != NSNotFound ? ns.substring(with: p2)
                    : (p1.location != NSNotFound ? ns.substring(with: p1) : "")
                let rep = prep + ns.substring(with: m.range(withName: "b"))
                if best == nil || m.range.location < best!.0.location { best = (m.range, rep) }
                break
            }
        }
        return best
    }
}
