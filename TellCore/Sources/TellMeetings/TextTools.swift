import Foundation

/// Kleine, deterministische Textwerkzeuge für Merger, Anker und Guards (keine Modelle, kein Netz).
enum TextTools {
    static let stopwords: Set<String> = [
        "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer", "und", "oder", "aber", "wir",
        "ich", "du", "er", "sie", "es", "ihr", "uns", "euch", "mir", "mich", "dir", "dich", "ist", "sind", "war", "waren",
        "hat", "haben", "habe", "hast", "wird", "werden", "wurde", "auf", "aus", "bei", "mit", "nach", "von", "vor", "zu",
        "zum", "zur", "für", "fuer", "im", "in", "an", "am", "als", "auch", "noch", "so", "dann", "dass", "da", "ja", "nein",
        "mal", "halt", "also", "jetzt", "schon", "nur", "sehr", "ganz", "wie", "was", "wer", "wo", "the", "a", "an", "and",
        "or", "to", "of", "is", "are", "we", "i", "you", "it", "that", "this", "okay", "ok", "genau", "eben", "denn", "doch",
        "über", "ueber", "um", "bis", "pro", "je", "euro", "eur", "prozent", "uhr",
    ]

    static func words(_ s: String) -> [String] {
        s.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    /// Inhaltswörter (≥ 3 Buchstaben, keine Stoppwörter, keine reinen Zahlen)
    static func contentWords(_ s: String) -> [String] {
        words(s).filter { $0.count >= 3 && !stopwords.contains($0) && !$0.allSatisfy(\.isNumber) }
    }

    /// Gleicher Wortstamm: gleich, oder gemeinsamer Anfang ≥ 6 Zeichen („beschluss“ ~ „beschlossen“, nicht „geplant“).
    static func sameStem(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard a.count >= 6, b.count >= 6 else { return false }
        return a.prefix(6) == b.prefix(6)
    }

    static func overlap(_ a: [String], _ b: [String]) -> Int {
        a.reduce(0) { acc, w in acc + (b.contains { sameStem(w, $0) } ? 1 : 0) }
    }

    /// Token-Jaccard auf Wortebene (für Echo-Erkennung)
    static func jaccard(_ a: String, _ b: String) -> Double {
        let x = Set(words(a)), y = Set(words(b))
        guard !x.isEmpty || !y.isEmpty else { return 0 }
        return Double(x.intersection(y).count) / Double(x.union(y).count)
    }

    /// Länge des gemeinsamen Anfangs („start“ und „starttermin“ → 5)
    static func commonPrefix(_ a: String, _ b: String) -> Int {
        zip(a, b).prefix { $0 == $1 }.count
    }

    /// Erster Buchstabe groß, Rest unverändert
    static func capitalizedFirst(_ s: String) -> String {
        guard let f = s.first else { return s }
        return f.uppercased() + s.dropFirst()
    }

    static func normalizedSpaces(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// „mm:ss“ bzw. „h:mm:ss“ für Zitat-Anker
    static func stamp(_ t: Double) -> String {
        let s = max(0, Int(t.rounded(.down)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// Sätze eines Segments (an . ! ? … vor Leerraum oder Ende). „12. Januar“ (Ordinalzahl) und „1.500“ trennen nicht.
    static func sentences(_ s: String) -> [String] {
        var out: [String] = [], cur = ""
        let chars = Array(s)
        for (i, ch) in chars.enumerated() {
            cur.append(ch)
            guard ".!?…".contains(ch) else { continue }
            let next = i + 1 < chars.count ? chars[i + 1] : nil
            let prev = i > 0 ? chars[i - 1] : nil
            let atBoundary = next == nil || next!.isWhitespace
            let ordinal = ch == "." && prev?.isNumber == true
            if atBoundary, !ordinal {
                let t = cur.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { out.append(t) }
                cur = ""
            }
        }
        let t = cur.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { out.append(t) }
        return out
    }
}
