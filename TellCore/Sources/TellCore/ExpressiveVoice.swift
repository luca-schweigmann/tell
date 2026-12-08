import Foundation

/// „Energie & Dehnung“: gehaltene Ausrufe aus der Stimme in den Text übernehmen („Let's go“ -> „Let's gooooo!“).
/// Rein akustisch (Wortzeiten + Pegel), ohne Sprachmodell. Nur Wörter der festen Liste, nie in Code/Terminal.
public enum ExpressiveVoice {
    /// Wort -> Vokal, der gedehnt wird (hinter seinem ersten Vorkommen). „on“ nur in „come on“.
    public static let stretchVowel: [String: Character] = [
        "go": "o", "ja": "a", "nein": "e", "nee": "e", "ne": "e", "bro": "o", "geil": "e", "nice": "i", "boah": "o",
        "wow": "o", "mega": "e", "krass": "a", "hey": "e", "ey": "e", "alter": "a", "bitte": "i", "so": "o", "lol": "o",
        "yes": "e", "yeah": "e", "no": "o", "please": "e", "on": "o",
    ]

    /// Modus für die Dehnung. T3 Code steht als Editor in der Modus-Tabelle (`.code`), geschrieben wird dort aber in
    /// den Agent-Chat: dort zählt es als Chat. Terminals und echte Editoren bleiben ohne Dehnung.
    public static func mode(_ mode: Mode, bundleID: String?) -> Mode {
        guard mode == .code, let id = bundleID?.lowercased(), id.contains("t3code") || id.contains("t3-code") else { return mode }
        return .chat
    }

    private static let frame = 320              // 20 ms bei 16 kHz
    private static let frameSeconds = 0.02
    private static let minFloor: Float = 0.008
    private static let maxDipFrames = 3         // Konsonant/Atem: bis 60 ms Delle zählt mit
    private static let maxOnsetFrames = 10      // Zeitstempel bis 200 ms vor dem hörbaren Einsatz
    private static let maxWordSeconds = 3.0
    /// Parakeet-Wortende zählt höchstens so weit über die hörbare Spanne hinaus: ohne Token-Dauern reicht es bis zum
    /// nächsten Token, also mitten durch eine Pause
    private static let tokenSlack = 0.15

    public struct Word: Equatable {
        public var key: String
        public var start: Double
        public var end: Double
        public init(key: String, start: Double, end: Double) { self.key = key; self.start = start; self.end = end }
    }

    /// Zusätzliche Vokale je gehaltener Dauer (0 = normal gesprochen).
    public static func extraVowels(duration: Double) -> Int {
        switch duration {
        case ..<0.55: return 0
        case ..<0.85: return 2
        case ..<1.30: return 4
        case ..<1.80: return 6
        default: return 8
        }
    }

    /// Token zu Wörtern (führendes Leerzeichen oder „▁“ = Wortanfang, wie beim Streaming). Satzzeichen verlängern kein Wort.
    public static func words(pieces: [String], tokens: [(start: Double, end: Double, conf: Float)]) -> [Word] {
        var raw: [Word] = []
        for (piece, t) in zip(pieces, tokens) {
            let startsWord = piece.hasPrefix(" ") || piece.hasPrefix("\u{2581}")
            let text = startsWord ? String(piece.dropFirst()) : piece
            let spoken = text.contains { $0.isLetter || $0.isNumber }
            if startsWord || raw.isEmpty { raw.append(Word(key: text, start: t.start, end: t.end)) }
            else {
                raw[raw.count - 1].key += text
                if spoken { raw[raw.count - 1].end = t.end }
            }
        }
        return raw.compactMap { w in
            let key = w.key.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).lowercased()
            return key.isEmpty ? nil : Word(key: key, start: w.start, end: w.end)
        }
    }

    /// Pegel der ganzen Aufnahme: Rahmen-RMS, Rauschgrenze und mittlerer Sprachpegel.
    private struct Levels {
        var rms: [Float]
        var floor: Float
        var speechMedian: Float

        init?(_ samples: [Int16]) {
            let count = samples.count / ExpressiveVoice.frame
            guard count > 0 else { return nil }
            var rms = [Float](repeating: 0, count: count)
            samples.withUnsafeBufferPointer { p in
                for f in 0..<count {
                    var acc: Float = 0
                    for i in (f * ExpressiveVoice.frame)..<((f + 1) * ExpressiveVoice.frame) {
                        let v = Float(p[i]) / 32_768
                        acc += v * v
                    }
                    rms[f] = (acc / Float(ExpressiveVoice.frame)).squareRoot()
                }
            }
            let sorted = rms.sorted()
            // 2,5 × leises Fünftel; gedeckelt, weil bei fast pausenlosem Sprechen auch das leise Fünftel Sprache ist
            let floor = max(ExpressiveVoice.minFloor, min(sorted[count / 5] * 2.5, sorted[count * 95 / 100] * 0.25))
            let speech = sorted.filter { $0 > floor }
            guard !speech.isEmpty else { return nil }
            self.rms = rms
            self.floor = floor
            speechMedian = speech[speech.count / 2]
        }

        /// Zusammenhängende Stimme ab `from` (s), höchstens bis `to`: Dauer und lautester Rahmen.
        func voiced(from: Double, to: Double) -> (seconds: Double, peak: Float) {
            let first = max(0, Int(from / ExpressiveVoice.frameSeconds))
            let last = min(rms.count, Int(to / ExpressiveVoice.frameSeconds))
            var onset: Int?, end = 0, dip = 0, peak: Float = 0
            for f in stride(from: first, to: last, by: 1) {
                if rms[f] > floor {
                    if onset == nil { onset = f }
                    end = f; dip = 0; peak = max(peak, rms[f])
                } else if onset != nil {
                    dip += 1
                    if dip > ExpressiveVoice.maxDipFrames { break }
                } else if f - first >= ExpressiveVoice.maxOnsetFrames {
                    break
                }
            }
            guard let onset else { return (0, 0) }
            return (Double(end - onset + 1) * ExpressiveVoice.frameSeconds, peak)
        }
    }

    /// Freistehende Vorkommen von `key` im Text: nie in „Google“, „going“, „go-Karts“, „go.com“ oder Pfaden.
    private static func occurrences(of key: String, in text: String) -> [Range<String.Index>] {
        let before = key == "on" ? #"(?<=(?<![\p{L}\p{N}])come {1,2})"# : #"(?<![\p{L}\p{M}\p{N}_'’@#/\\.\-])"#
        let pattern = before + NSRegularExpression.escapedPattern(for: key) + #"(?![\p{L}\p{M}\p{N}_'’@/\\]|[.\-][\p{L}\p{N}])"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
    }

    private static func stretch(_ word: Substring, vowel: Character, extra: Int) -> String {
        guard let i = word.firstIndex(where: { $0.lowercased() == String(vowel) }) else { return String(word) }
        let allCaps = word.count >= 2 && word.allSatisfy(\.isUppercase)
        var out = String(word)
        out.insert(contentsOf: String(repeating: allCaps ? vowel.uppercased() : String(vowel), count: extra),
                   at: out.index(out.startIndex, offsetBy: word.distance(from: word.startIndex, to: i) + 1))
        return out
    }

    /// `text` ist der fertige Text, `tokens`/`pieces`/`samples` stammen aus derselben Erkennung. Ersetzt wird nach
    /// Reihenfolge des Vorkommens; passt die Anzahl eines Wortes nicht zum Gesprochenen, bleibt es, wie es ist.
    /// `allowExclamation`: aus, wenn der Satz hinter dem Cursor weitergeht.
    public static func apply(text: String, tokens: [(start: Double, end: Double, conf: Float)], pieces: [String], samples: [Int16],
                      mode: Mode, enabled: Bool = true, allowExclamation: Bool = true) -> String {
        guard enabled, mode != .code, !text.isEmpty, !samples.isEmpty, !tokens.isEmpty, tokens.count == pieces.count else { return text }
        let spoken = words(pieces: pieces, tokens: tokens)
        let candidates = spoken.indices.filter { i in
            let key = spoken[i].key
            return stretchVowel[key] != nil && (key != "on" || (i > 0 && spoken[i - 1].key == "come"))
        }
        guard !candidates.isEmpty, let levels = Levels(samples) else { return text }

        let audioEnd = Double(samples.count) / 16_000
        var heard: [String: [(extra: Int, index: Int)]] = [:]
        var expressiveEnd = false   // letztes Wort gehalten oder laut gerufen
        for i in candidates {
            let w = spoken[i]
            let windowEnd = i + 1 < spoken.count ? spoken[i + 1].start : min(audioEnd, w.start + maxWordSeconds)
            let v = levels.voiced(from: w.start, to: windowEnd)
            let duration = v.seconds == 0 ? 0 : min(maxWordSeconds, max(v.seconds, min(w.end - w.start, v.seconds + tokenSlack)))
            heard[w.key, default: []].append((extraVowels(duration: duration), i))
            if i == spoken.count - 1 {
                expressiveEnd = duration >= 0.65 || (duration >= 0.45 && v.peak >= 1.45 * levels.speechMedian)
            }
        }

        var edits: [(range: Range<String.Index>, word: String)] = []
        var finalWordRange: Range<String.Index>?
        for (key, list) in heard {
            let found = occurrences(of: key, in: text)
            guard found.count == list.count, let vowel = stretchVowel[key] else { continue }
            for (range, item) in zip(found, list) {
                if item.index == spoken.count - 1 { finalWordRange = range }
                if item.extra > 0 { edits.append((range, stretch(text[range], vowel: vowel, extra: item.extra))) }
            }
        }
        edits.sort { $0.range.lowerBound < $1.range.lowerBound }

        // Ausrufezeichen: nur im letzten Satz, wenn dort gedehnt oder am Ende laut gerufen wurde
        var exclaim = false
        if allowExclamation, text.last?.isWhitespace == false {
            let endsWith = { (r: Range<String.Index>) in text[r.upperBound...].allSatisfy { !$0.isLetter && !$0.isNumber } }
            let sameSentence = { (r: Range<String.Index>) in
                text[r.upperBound...].dropLast().range(of: #"[.!?…](\s|$)|\n"#, options: .regularExpression) == nil
            }
            exclaim = edits.last.map { sameSentence($0.range) } == true
                || (expressiveEnd && finalWordRange.map(endsWith) == true)
        }

        var out = text
        for e in edits.reversed() { out.replaceSubrange(e.range, with: e.word) }
        guard exclaim, let last = out.last else { return out }
        if last == ".", !out.hasSuffix("..") {
            out.removeLast()
            out += "!"
        } else if last.isLetter, let r = edits.last?.range ?? finalWordRange, r.upperBound == text.endIndex {
            out += "!"
        }
        return out
    }
}
