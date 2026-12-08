import Foundation

/// Reine Schnitt- und Zusammenfüge-Regeln der Streaming-Erkennung (testbar, ohne Modell).
/// Ein Stück endet in einer Sprechpause (250 ms leise) mindestens `pauseFrom` nach dem letzten Schnitt; wer lange am
/// Stück spricht, wird im leisesten 120-ms-Tal zwischen `forceFrom` und `forceTo` geschnitten, nie auf einer Silbenspitze.
/// Jedes Stück wird mit Kontext links (schon bestätigtes Audio) und rechts (Audio nach dem Schnitt) erkannt; behalten
/// werden nur Wörter, deren Anfang im eigenen Bereich liegt. So bekommt das Modell an jeder Kante echten Zusammenhang.
public enum StreamCut {
    public static let rate = 16_000
    /// 10-ms-Rahmen für die Energie
    public static let frame = 160

    /// Zum Messen per Umgebung verstellbar (Sekunden): SUPERWISPR_STREAM_<NAME>
    private static func env(_ name: String, _ seconds: Double) -> Int {
        Int((ProcessInfo.processInfo.environment["SUPERWISPR_STREAM_\(name)"].flatMap(Double.init) ?? seconds) * Double(rate))
    }
    /// erst ab 25 s Aufnahme wird geschnitten: Alltagsdiktate (1–25 s) laufen in EINEM Durchgang (50–150 ms),
    /// ohne Schnittkanten („die Die“) und ohne Mini-Rest, auf dem TDT in Schleifen gerät („Bitte. Bitte. Bitte.“)
    public nonisolated(unsafe) static var startAfter = env("START", 25)
    /// so viel unbestätigtes Audio (ohne rechten Kontext) muss vorliegen, bevor ein Schnitt gesucht wird
    public nonisolated(unsafe) static var minPending = env("MIN_PENDING", 12)
    /// Pause frühestens so weit nach dem letzten Schnitt (kein Mini-Stück)
    public nonisolated(unsafe) static var pauseFrom = env("PAUSE_FROM", 10)
    public static let pauseFrames = 25          // 250 ms
    public nonisolated(unsafe) static var pauseRMS: Float = ProcessInfo.processInfo.environment["SUPERWISPR_STREAM_RMS"].flatMap(Float.init) ?? 0.006
    /// ohne Pause: ab `forceAt` am Stück im leisesten Tal zwischen `forceFrom` und `forceTo` schneiden
    public nonisolated(unsafe) static var forceAt = env("FORCE_AT", 15)
    public nonisolated(unsafe) static var forceFrom = env("FORCE_FROM", 12)
    public nonisolated(unsafe) static var forceTo = env("FORCE_TO", 15)
    public static let forceFrames = 12          // 120 ms
    /// Kontext je Stück: links aus dem bestätigten Audio, rechts nach dem Schnitt (Fenster ≤ 2 + 15 + 2 = 19 s)
    public nonisolated(unsafe) static var leftContext = env("LEFT", 2)
    public nonisolated(unsafe) static var rightContext = env("RIGHT", 2)

    /// Schnittpunkt in `pending` (Index ab Anfang von `pending`), nil = weiter sammeln.
    /// Hinter dem Schnitt bleiben immer `reserve` Samples (rechter Kontext).
    public static func cutPoint(_ pending: [Int16], reserve: Int = rightContext) -> Int? {
        let n = pending.count
        guard n - reserve >= minPending else { return nil }
        let frames = n / frame
        let usable = (n - reserve) / frame
        // Präfixsummen der Rahmen-Energie (mittleres Quadrat, normiert auf ±1)
        var prefix = [Double](repeating: 0, count: frames + 1)
        var energy = [Double](repeating: 0, count: frames)
        pending.withUnsafeBufferPointer { p in
            for f in 0..<frames {
                var acc = 0.0
                let base = f * frame
                for i in base..<(base + frame) { let v = Double(p[i]) / 32_768; acc += v * v }
                energy[f] = acc / Double(frame)
                prefix[f + 1] = prefix[f] + energy[f]
            }
        }
        func rms(_ f: Int, _ len: Int) -> Float { Float(((prefix[f + len] - prefix[f]) / Double(len)).squareRoot()) }
        func quietest(from: Int, to last: Int, _ len: Int, below limit: Float?) -> Int? {
            guard last >= from else { return nil }
            var best: (f: Int, r: Float)?
            for f in from...last {
                let r = rms(f, len)
                if let limit, r >= limit { continue }
                if best == nil || r < best!.r { best = (f, r) }
            }
            return best?.f
        }
        // Pause: Schnitt in der Mitte des leisesten 250-ms-Fensters (größter Abstand zu beiden Wörtern)
        if let f = quietest(from: pauseFrom / frame, to: usable - pauseFrames, pauseFrames, below: pauseRMS) {
            return f * frame + pauseFrames * frame / 2
        }
        guard n - reserve >= forceAt else { return nil }
        let last = min(forceTo / frame, usable) - forceFrames
        if let f = quietest(from: forceFrom / frame, to: last, forceFrames, below: nil) {
            // Tal: leisester 10-ms-Rahmen im Fenster
            var best = f
            for g in f..<(f + forceFrames) where energy[g] < energy[best] { best = g }
            return best * frame + frame / 2
        }
        return nil
    }

    /// Ein Token mit Startzeit (s, relativ zum Fenster). Wortanfang = führendes Leerzeichen.
    public struct Piece: Sendable, Equatable {
        public var text: String
        public var start: Double
        public init(text: String, start: Double) { self.text = text; self.start = start }
    }

    /// Nur Wörter, deren Anfang in [from, to) liegt (Satzzeichen hängen am Wort davor), als Text.
    public static func keep(_ pieces: [Piece], from: Double, to: Double?) -> String {
        var words: [(start: Double, text: String)] = []
        for p in pieces {
            if p.text.hasPrefix(" ") || words.isEmpty { words.append((p.start, p.text)) }
            else { words[words.count - 1].text += p.text }
        }
        return words.filter { $0.start >= from && (to == nil || $0.start < to!) }
            .map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Ein Wort mit absoluter Startzeit (s ab Aufnahmebeginn), Text inklusive führendem Leerzeichen und Satzzeichen.
    public struct Word: Sendable, Equatable {
        public var t: Double
        public var text: String
        public var key: String { text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined() }
        public init(t: Double, text: String) { self.t = t; self.text = text }
    }

    /// Token eines Fensters zu Wörtern mit absoluter Zeit (`offset` = Fensteranfang in s).
    public static func words(_ pieces: [Piece], offset: Double) -> [Word] {
        var out: [Word] = []
        for p in pieces {
            if p.text.hasPrefix(" ") || out.isEmpty { out.append(Word(t: offset + p.start, text: p.text)) }
            else { out[out.count - 1].text += p.text }
        }
        return out
    }

    /// Gleiches Wort aus zwei Fenstern höchstens so weit auseinander = dasselbe Wort. 0,35 s: das Zeitraster zweier
    /// Fenster weicht an der Kante mehr ab als ein Encoder-Frame (gemessen „die Die“ am Schnitt).
    public static let sameWordTolerance = 0.35

    /// Kante zwischen bestätigtem Text und neuem Stück am Schnitt `cut` (s):
    /// `spill` = Wörter des vorigen Fensters ab dem Schnitt (dort verworfen), `next` = alle Wörter des neuen Fensters.
    /// Liefert die neuen Wörter ab dem Schnitt, ohne Doppel (beide Fenster sahen das Wort, eins davor, eins danach)
    /// und ohne Lücke (keins der beiden behielt es).
    public static func merge(prev: [Word], spill: [Word], next: [Word], cut: Double) -> [Word] {
        var kept = next.filter { $0.t >= cut }
        let lead = next.filter { $0.t < cut }
        // Doppel: letztes bestätigtes Wort = erstes neues, fast gleiche Zeit
        if let a = prev.last, let b = kept.first, !a.key.isEmpty, a.key == b.key, abs(a.t - b.t) <= sameWordTolerance {
            kept.removeFirst()
        }
        // Lücke: das vorige Fenster sah das Wort hinter dem Schnitt, das neue davor
        if let a = spill.first, let b = lead.last, !a.key.isEmpty, a.key == b.key, abs(a.t - b.t) <= sameWordTolerance,
           prev.last.map({ !($0.key == b.key && abs($0.t - b.t) <= sameWordTolerance) }) ?? true {
            kept.insert(b, at: 0)
        }
        return kept
    }

    /// Wörter zu Text: genau ein Leerzeichen zwischen Wörtern, Satzzeichen bleiben am Wort.
    public static func text(_ words: [Word]) -> String {
        words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
    }

    /// Stücke zu einem Text: getrimmt, leere raus, genau ein Leerzeichen dazwischen.
    public static func join(_ parts: [String]) -> String {
        parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
    }

    /// TDT-Schleife am Äußerungsende: ein Wort ≥ 4× direkt hintereinander (Groß/Klein und Satzzeichen egal,
    /// „bitte. Bitte. Bitte. Bitte“) wird zum ersten Vorkommen („bitte.“). Natürliche Doppelung („sehr sehr“) und
    /// gewollte 3×-Betonung („weiter, weiter, weiter“) bleiben.
    /// Satzzeichen am Ende der Schleife bleiben erhalten („Danke danke danke danke.“ → „Danke.“).
    public static func collapseRepetitionLoops(_ text: String) -> String {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count >= 4 else { return text }
        func key(_ t: String) -> String {
            t.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
        }
        var out: [String] = [], i = 0, changed = false
        while i < tokens.count {
            let k = key(tokens[i])
            var j = i + 1
            while !k.isEmpty, j < tokens.count, key(tokens[j]) == k { j += 1 }
            if j - i >= 4 {
                var first = tokens[i]
                let end = tokens[j - 1].reversed().prefix { !$0.isLetter && !$0.isNumber }
                if first.last.map({ $0.isLetter || $0.isNumber }) == true, !end.isEmpty { first += String(end.reversed()) }
                out.append(first)
                changed = true
            } else {
                out.append(contentsOf: tokens[i..<j])
            }
            i = j
        }
        return changed ? out.joined(separator: " ") : text
    }

    /// Alle Schnitte über eine ganze Aufnahme (Simulation der Schleife im 0,6-s-Takt).
    public static func simulate(_ samples: [Int16], step: Int = rate * 6 / 10) -> [Int] {
        var cuts: [Int] = [], committed = 0, have = 0
        while have < samples.count {
            have = min(samples.count, have + step)
            guard have >= startAfter, let c = cutPoint(Array(samples[committed..<have])) else { continue }
            committed += c
            cuts.append(committed)
        }
        return cuts
    }
}
