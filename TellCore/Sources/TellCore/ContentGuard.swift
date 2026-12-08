import Foundation

/// Inhalts-Schutz für jede Modell-Politur in der App (Port von `daemon/postprocess.py`): rein, deterministisch, < 1 ms.
/// Eine Politur, die gegen eine Regel verstößt, wird verworfen; der Aufrufer nimmt dann den schnellen Weg
/// (`LocalPostprocess`). Rückgabe immer `nil` = in Ordnung, sonst ein kurzer Grund für Logs und Bench.
public enum ContentGuard {
    /// `NEG` im Daemon
    public static let negations: Set<String> = ["nicht", "kein", "keine", "keinen", "keinem", "keiner", "nie", "niemals", "ohne",
                                         "never", "not", "no", "don't", "dont", "nothing"]

    /// Eindeutige Selbstkorrektur-Marker (`CORR`). Alltagswörter („oder“, „ne“, „lieber“) sind bewusst keine Marker.
    public static let correctionMarkers = try! NSRegularExpression(
        pattern: #"\b(nein|nee|warte|sorry|pardon|korrektur|quatsch|vergiss|ach ne|ach nee|oder besser|oder lieber|oder nein|kommando zurück|wobei nein)\b"#,
        options: [.caseInsensitive])

    /// Wörter direkt vor einem Marker, die eine Korrektur ersetzen darf (`CORRECTED_SPAN`)
    public static let correctedSpan = 6
    /// `LEN_FILLERS`: zählen beim Längen-Schutz nicht als gesprochener Inhalt
    public static let lengthFillers: Set<String> = ["ähm", "äh", "öhm", "ehm", "hm", "hmm", "mhm", "halt", "quasi", "sozusagen", "irgendwie",
                                             "naja", "tja", "eben", "genau", "also", "ja", "okay", "ok"]
    /// Typische Assistenten-Einleitungen kleiner Modelle (nur verboten, wenn das Diktat nicht selbst so beginnt)
    public static let preambles = ["hier ist", "hier sind", "gerne", "sure,", "sure!", "here is", "here's", "natürlich", "als ki", "ich kann",
                            "corrected:", "bereinigter text:", "korrigierter text:", "bereinigt:", "korrigiert:"]

    // MARK: Selbstkorrektur

    public static func hasSelfCorrection(_ raw: String) -> Bool {
        correctionMarkers.firstMatch(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)) != nil
    }

    private static func markerMatches(_ raw: String) -> [(range: NSRange, word: String)] {
        let ns = raw as NSString
        return correctionMarkers.matches(in: raw, range: NSRange(location: 0, length: ns.length))
            .map { ($0.range, ns.substring(with: $0.range).lowercased()) }
    }

    private static func tokens(_ s: String) -> [String] { s.split(whereSeparator: \.isWhitespace).map(String.init) }

    /// `_protected`: was eine Selbstkorrektur nicht entfernen darf – alles außer dem Marker selbst und den 6 Wörtern davor
    /// („vergiss das“ darf den ganzen Text davor zurücknehmen).
    public static func protectedText(_ raw: String) -> String {
        let ms = markerMatches(raw)
        guard let firstMatch = ms.first, let lastMatch = ms.last else { return raw }
        let ns = raw as NSString
        func tokAt(_ pos: Int) -> Int { tokens(ns.substring(to: pos)).count }
        let first = tokAt(firstMatch.range.location)
        let lastEnd = tokAt(lastMatch.range.location + lastMatch.range.length)
        let toks = tokens(raw)
        let before = ms.contains { $0.word == "vergiss" } ? [] : Array(toks.prefix(max(0, first - correctedSpan)))
        let after = lastEnd < toks.count ? Array(toks[lastEnd...]) : []
        return (before + after).joined(separator: " ")
    }

    // MARK: Regeln

    private static let wordRegex = try! NSRegularExpression(pattern: #"[\w']+"#)
    private static let contentWordRegex = try! NSRegularExpression(pattern: #"[\wäöüß]+"#)
    private static let digitsRegex = try! NSRegularExpression(pattern: #"\d+"#)
    private static let thousandsDot = try! NSRegularExpression(pattern: #"(?<=\d)\.(?=\d{3}\b)"#)

    private static func all(_ regex: NSRegularExpression, _ s: String) -> [String] {
        let ns = s as NSString
        return regex.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    /// Zahlen ohne deutschen Tausenderpunkt („1.500“ → „1500“)
    public static func numbers(_ s: String) -> [String] {
        let ns = s as NSString
        let plain = thousandsDot.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        return all(digitsRegex, plain)
    }

    /// `guard_violation`: Verneinungen und Zahlen, die gesagt wurden, müssen die Politur überleben. Eine Selbstkorrektur
    /// nimmt nur ihre eigene Spanne aus, nie den Rest.
    public static func guardViolation(raw: String, polished: String) -> String? {
        let prot = protectedText(raw)
        let rn = all(wordRegex, prot.lowercased()).filter(negations.contains).count
        let pn = all(wordRegex, polished.lowercased()).filter(negations.contains).count
        if pn < rn { return "negation" }
        let rawNums = numbers(prot), polNums = numbers(polished)
        let have = Set(polNums)
        if rawNums.count > polNums.count || rawNums.contains(where: { !have.contains($0) }) { return "number" }
        return nil
    }

    /// `length_violation`: mehr als `maxLoss` der gesprochenen Inhaltswörter verloren oder verdächtig gewachsen.
    /// Jeder Korrektur-Marker erlaubt 4 Wörter mehr (höchstens 2 Marker), „vergiss“ die Hälfte, nie mehr als 50 %.
    public static func lengthViolation(raw: String, polished: String, maxLoss: Double = 0.35) -> String? {
        let rw = all(contentWordRegex, raw.lowercased()).filter { !lengthFillers.contains($0) }
        let pw = all(contentWordRegex, polished.lowercased())
        guard !rw.isEmpty else { return nil }
        let r = Double(rw.count), p = Double(pw.count)
        if p > 1.3 * r + 4 { return "length+" }
        let ms = markerMatches(raw).map(\.word)
        var allowed = maxLoss * r + 4 * Double(min(ms.count, 2))
        if ms.contains("vergiss") { allowed = 0.5 * r }
        allowed = min(allowed, 0.5 * r)
        if r - p > max(allowed, maxLoss * r) { return "length" }
        return nil
    }

    /// Typische Halluzinationen kleiner Modelle: leere Antwort, Codeblock, Assistenten-Einleitung, Prompt-Markup.
    public static func hallucinationViolation(raw: String, polished: String) -> String? {
        let p = polished.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return "leer" }
        if p.contains("```"), !raw.contains("```") { return "codeblock" }
        let lowerP = p.lowercased()
        for tag in ["<transcript", "</transcript", "<selection", "</selection", "<instruction", "</instruction"]
        where lowerP.contains(tag) && !raw.lowercased().contains(tag) { return "markup" }
        let rawStart = LocalPostprocess.stripFillers(raw).lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        for pre in preambles where lowerP.hasPrefix(pre) {
            let bare = pre.trimmingCharacters(in: .punctuationCharacters)
            if !rawStart.hasPrefix(bare) { return "einleitung" }
        }
        return nil
    }

    /// `rewrite_violation`: leeres Ergebnis oder erfundene Zahlen (Übersetzung darf ein Zahlwort in Ziffern wandeln).
    public static func rewriteViolation(source: String, output: String, instruction: String) -> String? {
        guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "leer" }
        let new = Set(all(digitsRegex, output)).subtracting(all(digitsRegex, source)).sorted()
        let translation = instruction.range(of: "englisch|english|deutsch|german", options: [.regularExpression, .caseInsensitive]) != nil
        if !new.isEmpty, !translation { return "neue Zahlen " + new.joined(separator: ",") }
        if translation, new.count > 1 { return "neue Zahlen " + new.joined(separator: ",") }
        return nil
    }

    /// Alle Politur-Prüfungen in fester Reihenfolge: Halluzination → Verneinung/Zahl → Länge.
    public static func validatePolish(raw: String, polished: String) -> String? {
        hallucinationViolation(raw: raw, polished: polished)
            ?? guardViolation(raw: raw, polished: polished)
            ?? lengthViolation(raw: raw, polished: polished)
    }
}
