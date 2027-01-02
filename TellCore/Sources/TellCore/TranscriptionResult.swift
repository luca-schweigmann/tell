import Foundation

// Einheitliches Ergebnis einer Erkennung und die Regeln darum, für Mac und iOS. `tell-core-rs` rechnet dasselbe in
// `asr/outcome.rs` (Windows, Linux, Android); Tabellen, Schwellen und Fälle stehen in `contract/asr-outcome-v1.json`,
// beide Seiten testen gegen diese Datei.
//
// 1. Fremde Schrift heißt „nicht verstanden“: Der Text wird nicht eingefügt, die Aufnahme bleibt. Kein zweiter Lauf in
//    einer geratenen Sprache, der erfand auf verrauschten Kurzclips nur neuen Text.
// 2. Kommt für die Länge zu wenig Text zurück, wird einmal an den Sprechpausen geteilt und stückweise neu erkannt
//    (`PauseRerun`). Das längere Ergebnis gilt.
// 3. Eine gewählte Sprache geht fest an die Engine, mehrere als `auto` mit den erlaubten Schriften, keine als `auto`
//    ohne Sperre (`LanguageSelection`).

/// Ergebnis jeder Erkennung, gleich für alle Engines und Plattformen
public struct TranscriptionResult: Equatable, Sendable {
    public enum Status: String, Sendable {
        case ok
        /// Es wurde gesprochen, aber das Modell hat es nicht verstanden: nichts einfügen, Aufnahme behalten
        case notUnderstood
        case silent
        case error
    }

    /// nur bei `ok` gefüllt
    public var text: String
    /// nur, wenn die Engine eine liefert (Parakeet), nie ein erfundener Wert
    public var confidence: Float?
    public var status: Status
    public var reason: String?

    public init(text: String, confidence: Float? = nil, status: Status, reason: String? = nil) {
        self.text = text
        self.confidence = confidence
        self.status = status
        self.reason = reason
    }

    public static func failed(_ error: any Error) -> Self { .init(text: "", status: .error, reason: error.localizedDescription) }

    /// `speech`: Enthält die Aufnahme Sprache? Wird nur bei leerem Text gefragt.
    public static func judge(_ recognized: String, confidence: Float? = nil, languages: LanguageSelection,
                             speech: () -> Bool) -> Self {
        let text = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return speech() ? .init(text: "", status: .notUnderstood, reason: "kein Text")
                : .init(text: "", status: .silent, reason: "keine Sprache")
        }
        if let script = languages.foreignScript(in: text) {
            return .init(text: "", confidence: confidence, status: .notUnderstood, reason: "fremde Schrift (\(script))")
        }
        return .init(text: text, confidence: confidence, status: .ok)
    }
}

/// Gewählte Diktiersprachen (Grundcodes wie `de`), in der Reihenfolge der Wahl. Leer = automatisch, ohne Schrift-Sperre.
public struct LanguageSelection: Hashable, Sendable {
    public static let auto = "auto"
    /// Die 14 Sprachen von Cohere Transcribe 2.0 Nano. Alle gewählt heißt dasselbe wie automatisch.
    public static let offered = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]

    public let codes: [String]

    /// Liest die bisherige Einzelwahl (`auto`, `de`) und die Liste (`de,en`). `auto` in der Liste oder nichts heißt
    /// automatisch. Regionen zählen nicht (`de-DE` = `de`).
    public init(_ stored: String?) {
        self.init((stored ?? "").split(separator: ",").map(String.init))
    }

    public init(_ items: [String] = []) {
        var codes: [String] = []
        for item in items {
            let code = item.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix { $0 != "-" && $0 != "_" }.lowercased()
            if code == Self.auto { self.codes = []; return }
            if !code.isEmpty, !codes.contains(code) { codes.append(code) }
        }
        self.codes = Self.offered.allSatisfy(codes.contains) ? [] : codes
    }

    /// Gespeicherte Form: `auto`, `de` oder `de,en`
    public var stored: String { codes.isEmpty ? Self.auto : codes.joined(separator: ",") }

    /// Was die Engine bekommt: genau eine gewählte Sprache fest, sonst `auto`
    public var engineLanguage: String { codes.count == 1 ? codes[0] : Self.auto }

    /// Dieselbe Wahl mit einer Sprache mehr oder weniger. Ohne die letzte gilt wieder automatisch.
    public func toggling(_ code: String) -> Self {
        .init(codes.contains(code) ? codes.filter { $0 != code } : codes + [code])
    }

    /// Erlaubte Schriften neben Latein; nil = keine Sperre (nichts gewählt oder eine unbekannte Sprache dabei)
    public var scripts: [String]? {
        guard !codes.isEmpty else { return nil }
        var out: [String] = []
        for code in codes {
            guard let scripts = Self.scripts(of: code) else { return nil }
            for script in scripts where !out.contains(script) { out.append(script) }
        }
        return out
    }

    /// Erste Schrift im Text, die zu keiner gewählten Sprache passt. Latein gehört immer dazu (Marken, Fachwörter), und
    /// ein einzelner griechischer Buchstabe ist ein Formelzeichen (π, Δt, Ω).
    public func foreignScript(in text: String) -> String? {
        scripts.flatMap { Self.foreignScript(in: text, allowed: $0) }
    }

    /// Dieselbe Regel für eine fertige Liste erlaubter Schriften: So sperrt `CohereMetal` fremde Tokens schon beim Dekodieren.
    public static func foreignScript(in text: String, allowed: [String]) -> String? {
        var greek = false
        for scalar in text.unicodeScalars {
            let script = Self.script(of: scalar)
            let again = greek
            greek = script == "greek"
            if let script, !allowed.contains(script), script != "greek" || again { return script }
        }
        return nil
    }

    // MARK: Schriften

    struct Script {
        let name: String
        let ranges: [ClosedRange<UInt32>]
    }

    static func script(of scalar: Unicode.Scalar) -> String? {
        guard scalar.value >= 0x370 else { return nil }
        return table.first { $0.ranges.contains { $0.contains(scalar.value) } }?.name
    }

    /// Alles außer Latein. Zeichen ohne Eintrag (Latein, Ziffern, Satzzeichen, Emoji) sind immer erlaubt.
    static let table: [Script] = [
        Script(name: "greek", ranges: [0x0370...0x03FF, 0x1F00...0x1FFF]),
        Script(name: "cyrillic", ranges: [0x0400...0x052F, 0x1C80...0x1C8F, 0x2DE0...0x2DFF, 0xA640...0xA69F]),
        Script(name: "armenian", ranges: [0x0531...0x058A, 0xFB13...0xFB17]),
        Script(name: "hebrew", ranges: [0x0591...0x05F4, 0xFB1D...0xFB4F]),
        Script(name: "arabic", ranges: [0x0620...0x065F, 0x066E...0x06D3, 0x06D5...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFC]),
        Script(name: "devanagari", ranges: [0x0900...0x0963, 0x0966...0x097F, 0xA8E0...0xA8FF]),
        Script(name: "bengali", ranges: [0x0980...0x09FF]),
        Script(name: "gurmukhi", ranges: [0x0A00...0x0A7F]),
        Script(name: "gujarati", ranges: [0x0A80...0x0AFF]),
        Script(name: "tamil", ranges: [0x0B80...0x0BFF]),
        Script(name: "telugu", ranges: [0x0C00...0x0C7F]),
        Script(name: "kannada", ranges: [0x0C80...0x0CFF]),
        Script(name: "malayalam", ranges: [0x0D00...0x0D7F]),
        Script(name: "sinhala", ranges: [0x0D80...0x0DFF]),
        Script(name: "thai", ranges: [0x0E01...0x0E3A, 0x0E40...0x0E5B]),
        Script(name: "lao", ranges: [0x0E81...0x0EDF]),
        Script(name: "myanmar", ranges: [0x1000...0x109F]),
        Script(name: "georgian", ranges: [0x10A0...0x10FF, 0x1C90...0x1CBF, 0x2D00...0x2D2F]),
        Script(name: "ethiopic", ranges: [0x1200...0x139F]),
        Script(name: "khmer", ranges: [0x1780...0x17FF]),
        Script(name: "hangul", ranges: [0x1100...0x11FF, 0x3130...0x318F, 0xA960...0xA97F, 0xAC00...0xD7FF]),
        Script(name: "hiragana", ranges: [0x3041...0x309F]),
        Script(name: "katakana", ranges: [0x30A1...0x30FA, 0x30FC...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D]),
        Script(name: "han", ranges: [0x2E80...0x2FDF, 0x3005...0x3007, 0x3100...0x312F, 0x31A0...0x31BF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFF]),
    ]

    /// Schriften einer Sprache neben Latein; nil = unbekannte Sprache, dann wird nichts gesperrt
    static func scripts(of code: String) -> [String]? {
        switch code {
        case "de", "en", "es", "fr", "it", "nl", "pl", "pt", "vi", "sv", "da", "no", "nb", "nn", "fi", "is", "et", "lv", "lt", "cs", "sk", "sl", "hr", "bs", "hu", "ro", "tr", "sq", "ca", "eu", "gl", "af", "sw", "id", "ms", "tl", "fil", "ga", "cy", "mt", "lb": []
        case "ru", "uk", "bg", "be", "mk", "sr", "kk": ["cyrillic"]
        case "el": ["greek"]
        case "hy": ["armenian"]
        case "he", "yi": ["hebrew"]
        case "ar", "fa", "ur": ["arabic"]
        case "hi", "mr", "ne": ["devanagari"]
        case "bn": ["bengali"]
        case "pa": ["gurmukhi"]
        case "gu": ["gujarati"]
        case "ta": ["tamil"]
        case "te": ["telugu"]
        case "kn": ["kannada"]
        case "ml": ["malayalam"]
        case "si": ["sinhala"]
        case "th": ["thai"]
        case "lo": ["lao"]
        case "my": ["myanmar"]
        case "ka": ["georgian"]
        case "am": ["ethiopic"]
        case "km": ["khmer"]
        case "ko": ["hangul", "han"]
        case "ja": ["hiragana", "katakana", "han"]
        case "zh", "yue": ["han"]
        default: nil
        }
    }
}

/// Zweiter Lauf an den Sprechpausen: Bei einem Sprachwechsel zwischen zwei Sätzen verlieren Cohere und Parakeet oft einen
/// ganzen Satz. Normale Diktate laufen genau einmal.
public enum PauseRerun {
    public static let minSeconds = 4.0
    public static let minCharsPerSecond = 8.0
    static let frameMs = 20
    /// laut = 10 dB über dem Grundrauschen (10-%-Perzentil) und über −45 dBFS, wie `SpeechGate`
    static let floorQuantile = 0.1
    /// Bei kurzen Pausen liegt das 10-%-Perzentil schon in der Sprache. Deshalb höchstens 10 dB unter dem lauten Pegel (90 %).
    static let loudQuantile = 0.9
    static let marginDb: Float = 10
    static let minDb: Float = -45
    /// 300 ms Ruhe zwischen zwei lauten Stellen
    static let pauseFrames = 15
    /// kein Stück unter 1 s
    static let minPieceFrames = 50

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Zu wenig Text für die Länge? Bei fremder Schrift nie: Das ist „nicht verstanden“.
    public static func isNeeded(text: String, seconds: Double, languages: LanguageSelection) -> Bool {
        seconds >= minSeconds && Double(trimmed(text).unicodeScalars.count) < minCharsPerSecond * seconds
            && languages.foreignScript(in: text) == nil
    }

    /// Schnitte (Rahmen-Index) in der Mitte jeder Sprechpause; Stücke unter `minPieceFrames` bleiben beim Nachbarn
    static func cuts(_ db: [Float]) -> [Int] {
        guard !db.isEmpty else { return [] }
        let sorted = db.sorted()
        func level(_ quantile: Double) -> Float { sorted[Int(Double(db.count - 1) * quantile)] }
        let threshold = max(min(level(floorQuantile) + marginDb, level(loudQuantile) - marginDb), minDb)
        var cuts: [Int] = [], lastCut = 0, lastLoud: Int?
        for (i, value) in db.enumerated() where value > threshold {
            if let loud = lastLoud {
                let quiet = i - loud - 1
                let cut = loud + 1 + quiet / 2
                if quiet >= pauseFrames, cut - lastCut >= minPieceFrames, db.count - cut >= minPieceFrames {
                    cuts.append(cut)
                    lastCut = cut
                }
            }
            lastLoud = i
        }
        return cuts
    }

    /// Stücke verbinden; sie gelten nur, wenn sie mehr Text ergeben und keine fremde Schrift hineinbringen
    static func choose(first: String, pieces: [String], languages: LanguageSelection) -> String {
        let joined = pieces.map(trimmed).filter { !$0.isEmpty }.joined(separator: " ")
        let longer = joined.unicodeScalars.count > trimmed(first).unicodeScalars.count
        return longer && languages.foreignScript(in: joined) == nil ? joined : first
    }

    /// Text nach dem zweiten Lauf. `timedOut`: Er hing über die Frist hinaus, `text` ist der erste. Seine Erkennung rechnet
    /// vielleicht noch, das nächste Diktat gehört darum an ein frisches Modell.
    public struct Rerun: Equatable, Sendable {
        public var text: String
        public var timedOut: Bool

        public init(text: String, timedOut: Bool = false) {
            self.text = text
            self.timedOut = timedOut
        }
    }

    /// Übliche Frist des zweiten Laufs in Sekunden: weit über jeder echten Erkennung, weit unter der Geduld eines Nutzers
    public static func budget(audioSeconds: Double) -> Double { min(5 + 0.25 * audioSeconds, 30) }

    /// `first`: Text des ganzen Durchgangs, `samples`: 16 kHz mono. Erkennt bei zu wenig Text einmal an den Sprechpausen
    /// geteilt neu. Scheitert ein Stück oder läuft `budget` (Sekunden, `.infinity`: der Aufrufer hat eine eigene Frist) ab,
    /// gilt der erste Text, auch wenn `recognize` auf keinen Abbruch hört: Der zweite Lauf kann ein Diktat nur ergänzen,
    /// nie kosten. Nur ein Abbruch des Aufrufers wirft, sofort und immer `CancellationError`.
    public static func complete(_ first: String, samples: [Float], languages: LanguageSelection, budget: Double,
                                recognize: @escaping @Sendable ([Float]) async throws -> String) async throws -> Rerun {
        // Kein `SpeechGate` davor: Es misst nur gegen das Grundrauschen und hält Sprache mit kurzen Pausen für Stille.
        // Ob überhaupt Ton da ist, sagen schon die Schnitte (`minDb`), genau wie in `with_pause_rerun`.
        guard budget > 0, isNeeded(text: first, seconds: Double(samples.count) / 16_000, languages: languages) else { return Rerun(text: first) }
        let cuts = Self.cuts(SpeechGate.frameDb(samples))
        guard !cuts.isEmpty else { return Rerun(text: first) }
        let run = await SecondRun.run(budget: budget) { () async -> [String]? in
            var pieces: [String] = [], start = 0
            for end in cuts.map({ $0 * SpeechGate.frame }) + [samples.count] {
                guard !Task.isCancelled, let piece = try? await recognize(Array(samples[start..<end])) else { return nil }
                pieces.append(piece)
                start = end
            }
            return pieces
        }
        switch run {
        case .cancelled: throw CancellationError()
        case .timedOut: return Rerun(text: first, timedOut: true)
        case .finished(let pieces): return Rerun(text: pieces.map { choose(first: first, pieces: $0, languages: languages) } ?? first)
        }
    }

    /// Wartet auf den zweiten Lauf, die Frist oder den Abbruch des Aufrufers, was zuerst kommt; alles Spätere verfällt.
    private final class SecondRun: @unchecked Sendable {
        enum End: Sendable { case finished([String]?), timedOut, cancelled }

        private let lock = NSLock()
        private var end: End?
        private var waiting: CheckedContinuation<End, Never>?

        /// Die Arbeit läuft in einer eigenen Aufgabe und die Frist auf einer eigenen Queue: Core ML rechnet synchron und
        /// kann den Thread der Aufgabe blockieren.
        static func run(budget: Double, _ work: @escaping @Sendable () async -> [String]?) async -> End {
            let race = SecondRun()
            let task = Task { race.finish(.finished(await work())) }
            return await withTaskCancellationHandler {
                if budget.isFinite {
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + budget) {
                        if race.finish(.timedOut) { task.cancel() }
                    }
                }
                return await withCheckedContinuation { race.wait($0) }
            } onCancel: {
                if race.finish(.cancelled) { task.cancel() }
            }
        }

        private func wait(_ continuation: CheckedContinuation<End, Never>) {
            let end = lock.withLock { () -> End? in
                if self.end == nil { waiting = continuation }
                return self.end
            }
            if let end { continuation.resume(returning: end) }
        }

        /// true, wenn dieses Ende zählt
        @discardableResult
        private func finish(_ end: End) -> Bool {
            let (first, continuation) = lock.withLock { () -> (Bool, CheckedContinuation<End, Never>?) in
                guard self.end == nil else { return (false, nil) }
                self.end = end
                defer { waiting = nil }
                return (true, waiting)
            }
            continuation?.resume(returning: end)
            return first
        }
    }
}
