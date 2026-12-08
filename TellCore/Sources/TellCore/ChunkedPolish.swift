import Foundation

/// Lange Diktate stückweise polieren (AGENTS.md: „Der Polisher kürzt nie still: lange Texte laufen stückweise, ein Stück
/// mit Schutzverletzung kommt unpoliert durch“).
///
/// - `split` schneidet an Absatz- und Satzgrenzen in Stücke bis `maxWords`; ein Satz ohne Satzzeichen wird an
///   Wortgrenzen geteilt. `join(split(t)) == t`, kein Zeichen geht verloren.
/// - `run` poliert die Stücke nacheinander (ein Modellaufruf zur Zeit, wenig Speicher). Jedes Stück hat eine eigene
///   Frist und der ganze Lauf ein Gesamtbudget. Frist, Fehler, Schutzverletzung (`ContentGuard.validatePolish`), ein
///   ganz weggelassener Satz (`missingSentence`), leere Antwort oder aufgebrauchtes Budget: genau dieses Stück kommt
///   unpoliert durch, alle anderen bleiben.
/// - Modellplatz (`ModelSlot`): ein Aufruf, der seine Frist überzieht und das Abbrechen ignoriert, hält den Platz bis
///   zu seinem echten Ende. Solange kommen weitere Stücke sofort unpoliert durch, statt Aufrufe zu stapeln. `slot: nil`,
///   wenn `polish` den Platz selbst dort hält, wo der Modellaufruf wirklich läuft (App: `LocalPolisher.race`).
public enum ChunkedPolish {
    public struct Piece: Sendable, Equatable {
        public var text: String
        /// Leerraum nach dem Stück (Leerzeichen, Zeilenumbruch, Absatz), unverändert beim Zusammensetzen
        public var separator: String
        public init(text: String, separator: String) { self.text = text; self.separator = separator }
        public var words: Int { text.split(whereSeparator: \.isWhitespace).count }
    }

    public struct PieceResult: Sendable, Equatable {
        public var text: String
        public var polished: Bool
        /// warum unpoliert (Frist, Fehler, Schutzregel, Budget, Fast-Path-Grund des Stücks)
        public var reason: String?
        public init(text: String, polished: Bool, reason: String? = nil) { self.text = text; self.polished = polished; self.reason = reason }
    }

    public struct Outcome: Sendable {
        public var text: String
        public var pieces: [PieceResult]
        public var ms: Double
        public var polishedCount: Int { pieces.filter(\.polished).count }
        public var unpolishedCount: Int { pieces.count - polishedCount }
    }

    // MARK: Schneiden

    public static func split(_ text: String, maxWords: Int) -> [Piece] {
        let limit = max(8, maxWords)
        let units = sentences(text)
        let total = units.reduce(0) { $0 + $1.words }
        guard total > limit else {
            let core = text.trimmingTrailingWhitespace()
            return [Piece(text: core, separator: String(text.dropFirst(core.count)))]
        }
        // gleichmäßige Stücke statt 120 + 5 Wörter: Ziel = verbleibende Wörter / verbleibende Stücke
        var chunksLeft = (total + limit - 1) / limit
        var remaining = total
        var out: [Piece] = []
        var cur: [Piece] = []
        var curWords = 0
        func close() {
            guard !cur.isEmpty else { return }
            let body = cur.dropLast().map { $0.text + $0.separator }.joined() + cur.last!.text
            out.append(Piece(text: body, separator: cur.last!.separator))
            remaining -= curWords
            chunksLeft = max(1, chunksLeft - 1)
            cur = []; curWords = 0
        }
        for u in units.flatMap({ hardSplit($0, limit: limit) }) {
            let target = Double(remaining) / Double(chunksLeft)
            if curWords > 0, curWords + u.words > limit
                || abs(Double(curWords) - target) <= abs(Double(curWords + u.words) - target) { close() }
            cur.append(u); curWords += u.words
            let paragraph = u.separator.contains("\n\n") || u.separator.filter { $0 == "\n" }.count >= 2
            if paragraph, Double(curWords) >= target * 0.6 { close() }
        }
        close()
        return out
    }

    public static func join(_ pieces: [Piece]) -> String { pieces.map { $0.text + $0.separator }.joined() }

    /// Sätze mit ihrem nachfolgenden Leerraum. Grenze: Zeilenumbruch, oder `. ! ? …` (auch mit Anführungszeichen/Klammer
    /// danach) plus Leerraum, wenn danach kein Kleinbuchstabe folgt und davor keine reine Zahl steht („am 15. März“).
    static func sentences(_ text: String) -> [Piece] {
        let chars = Array(text)
        var out: [Piece] = []
        var start = 0, i = 0
        // führender Leerraum gehört zu einem leeren ersten Stück (verlustfrei)
        while i < chars.count, chars[i].isWhitespace { i += 1 }
        if i > 0 { out.append(Piece(text: "", separator: String(chars[0..<i]))); start = i }
        let ends: Set<Character> = [".", "!", "?", "…"], closers: Set<Character> = ["\"", "“", "”", "»", "«", "'", ")", "]"]
        while i < chars.count {
            let c = chars[i]
            var boundary = false
            var j = i + 1
            if c.isNewline {
                boundary = true; j = i
            } else if ends.contains(c) {
                while j < chars.count, closers.contains(chars[j]) || ends.contains(chars[j]) { j += 1 }
                if j < chars.count, chars[j].isWhitespace {
                    var k = j
                    while k < chars.count, chars[k].isWhitespace { k += 1 }
                    let next = k < chars.count ? chars[k] : nil
                    var w = i - 1
                    while w >= start, !chars[w].isWhitespace { w -= 1 }
                    let token = chars[(w + 1)..<i]
                    let numeric = !token.isEmpty && token.allSatisfy(\.isNumber)
                    // Abkürzung („z.“, „B.“, „bzw.“, „z.B.“): nur Grenze, wenn danach groß weitergeht und es nicht
                    // eine der bekannten Mitten-Abkürzungen ist
                    let word = String(token).lowercased()
                    let abbreviation = c == "." && (word.count <= 3 || word.contains(".") || Self.abbreviations.contains(word))
                    boundary = !numeric && (!abbreviation || (next.map { $0.isUppercase } ?? true) && !Self.abbreviations.contains(word) && word.count > 1)
                } else if j >= chars.count {
                    boundary = true
                }
            }
            guard boundary else { i += 1; continue }
            var k = j
            while k < chars.count, chars[k].isWhitespace { k += 1 }
            let body = String(chars[start..<j]).trimmingTrailingWhitespace()
            let sepStart = start + body.count
            if !body.isEmpty || !out.isEmpty {
                if body.isEmpty, var last = out.popLast() { last.separator += String(chars[sepStart..<k]); out.append(last) }
                else { out.append(Piece(text: body, separator: String(chars[sepStart..<k]))) }
            }
            start = k; i = k
        }
        if start < chars.count {
            let body = String(chars[start...]).trimmingTrailingWhitespace()
            out.append(Piece(text: body, separator: String(chars[(start + body.count)...])))
        }
        return out
    }

    static let abbreviations: Set<String> = ["z", "b", "bzw", "usw", "etc", "evtl", "ggf", "inkl", "ca", "vgl", "nr", "dr", "u", "a", "d", "h", "o", "s", "zb", "z.b", "u.a", "d.h", "o.ä"]

    /// Ein Satz länger als `limit` (kein Satzzeichen, z. B. rohe Erkennung): an Wortgrenzen teilen, bevorzugt nach Komma
    static func hardSplit(_ p: Piece, limit: Int) -> [Piece] {
        guard p.words > limit else { return [p] }
        let chars = Array(p.text)
        var out: [Piece] = []
        var start = 0, words = 0
        var comma: (at: Int, words: Int)?
        var i = 0
        while i < chars.count {
            if chars[i].isWhitespace, i > start, !chars[i - 1].isWhitespace {
                words += 1
                if chars[i - 1] == "," || chars[i - 1] == ";" { comma = (i, words) }
                if words >= limit {
                    // nach einem Komma im letzten Drittel schneiden, sonst hier
                    let cut = comma.map { words - $0.words <= limit / 3 ? $0.at : i } ?? i
                    var k = cut
                    while k < chars.count, chars[k].isWhitespace { k += 1 }
                    out.append(Piece(text: String(chars[start..<cut]), separator: String(chars[cut..<k])))
                    start = k; i = k
                    words = 0; comma = nil
                    continue
                }
            }
            i += 1
        }
        if start < chars.count { out.append(Piece(text: String(chars[start...]), separator: p.separator)) }
        else if var last = out.popLast() { last.separator += p.separator; out.append(last) }
        return out
    }

    // MARK: Polieren

    /// `polish(stück, frist)` liefert das polierte Stück (oder selbst schon den Rückfall mit Grund). `unpolished` ist der
    /// deterministische Rückfall (Stufe 0). Die Frist je Stück erzwingt `run` selbst, auch wenn `polish` sie ignoriert.
    public static func run(_ raw: String, maxWords: Int, pieceBudgetMs: Double, totalBudgetMs: Double, slot: ModelSlot? = ModelSlot(),
                           unpolished: @escaping @Sendable (String) -> String,
                           polish: @escaping @Sendable (String, Double) async -> PieceResult) async -> Outcome {
        let started = Date()
        func elapsed() -> Double { Date().timeIntervalSince(started) * 1000 }
        let pieces = split(raw, maxWords: maxWords)
        var results: [PieceResult] = []
        for p in pieces {
            guard !p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                results.append(PieceResult(text: p.text, polished: false, reason: "leer")); continue
            }
            let left = totalBudgetMs - elapsed()
            guard left >= minPieceMs else {
                results.append(PieceResult(text: unpolished(p.text), polished: false, reason: "budget")); continue
            }
            let budget = min(pieceBudgetMs, left)
            let text = p.text
            // ein früherer Aufruf läuft noch über seine Frist hinaus: nicht stapeln
            if let slot, await !slot.take(graceMs: 50) {
                results.append(PieceResult(text: unpolished(p.text), polished: false, reason: "modell belegt")); continue
            }
            guard let r = await withDeadline(ms: budget, {
                defer { slot?.release() }   // erst beim echten Ende frei, nicht schon bei der Frist
                return await polish(text, budget)
            }) else {
                results.append(PieceResult(text: unpolished(p.text), polished: false, reason: "frist")); continue
            }
            if r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                results.append(PieceResult(text: unpolished(p.text), polished: false, reason: "leer")); continue
            }
            // zweite Sperre gegen stilles Kürzen, auch wenn der Aufrufer schon geprüft hat
            if r.polished, let v = ContentGuard.validatePolish(raw: p.text, polished: r.text) ?? missingSentence(raw: p.text, polished: r.text) {
                results.append(PieceResult(text: unpolished(p.text), polished: false, reason: v)); continue
            }
            results.append(r)
        }
        let text = zip(pieces, results).map { $0.1.text + $0.0.separator }.joined()
        return Outcome(text: text, pieces: results, ms: elapsed())
    }

    // MARK: Satz-Abdeckung

    /// Ein gesprochener Satz fehlt in der Politur ganz: von seinen Inhaltswörtern (ab 4 Zeichen, ohne Füllwörter) findet
    /// sich weniger als `minSentenceCoverage` an *seiner* Stelle der Politur. Zuordnung in Reihenfolge (längste gemeinsame
    /// Wortfolge, jedes Wort der Politur zählt nur für einen Satz), nicht über die globale Wortmenge: ein gestrichener
    /// Satz, dessen Wörter auch in Nachbarsätzen vorkommen, fällt so trotzdem auf. Die Längenregel lässt 35 % Verlust zu,
    /// also auch einen ganzen Satz ohne Zahl und Verneinung. Sätze mit weniger als 3 Inhaltswörtern und die Spanne einer
    /// Selbstkorrektur zählen nicht. Rückgabe: Grund oder nil.
    public static func missingSentence(raw: String, polished: String) -> String? {
        let units = sentences(ContentGuard.protectedText(raw)).map { contentWords($0.text) }
        let matched = alignedWords(units.flatMap { $0 }, contentWords(polished))
        var offset = 0
        for words in units {
            defer { offset += words.count }
            let unique = Set(words)
            guard unique.count >= 3 else { continue }
            let kept = Set(words.indices.filter { matched.contains(offset + $0) }.map { words[$0] })
            if Double(kept.count) / Double(unique.count) < minSentenceCoverage { return "satz fehlt" }
        }
        return nil
    }

    /// Indizes in `a`, die eine längste gemeinsame Teilfolge mit `b` belegt (Reihenfolge bleibt, jedes Wort einmal)
    static func alignedWords(_ a: [String], _ b: [String]) -> Set<Int> {
        let n = a.count, m = b.count
        guard n > 0, m > 0 else { return [] }
        // dp[i][j] = Länge der gemeinsamen Teilfolge von a[i...] und b[j...]
        var dp = [Int](repeating: 0, count: (n + 1) * (m + 1))
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                dp[i * (m + 1) + j] = a[i] == b[j] ? dp[(i + 1) * (m + 1) + j + 1] + 1
                    : max(dp[(i + 1) * (m + 1) + j], dp[i * (m + 1) + j + 1])
            }
        }
        var out = Set<Int>()
        var i = 0, j = 0
        while i < n, j < m {
            if a[i] == b[j], dp[i * (m + 1) + j] == dp[(i + 1) * (m + 1) + j + 1] + 1 { out.insert(i); i += 1; j += 1 }
            else if dp[(i + 1) * (m + 1) + j] >= dp[i * (m + 1) + j + 1] { i += 1 }
            else { j += 1 }
        }
        return out
    }

    public static let minSentenceCoverage = 0.5

    static func contentWords(_ s: String) -> [String] {
        s.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
            .filter { $0.count >= 4 && !ContentGuard.lengthFillers.contains($0) }
    }

    /// darunter lohnt kein Modellaufruf mehr
    public static let minPieceMs: Double = 40

    /// `work` mit Frist; nil = Frist (die Arbeit wird abgebrochen, das Ergebnis verworfen)
    public static func withDeadline<T: Sendable>(ms: Double, _ work: @escaping @Sendable () async -> T) async -> T? {
        let once = Once()
        return await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            let job = Task.detached(priority: .userInitiated) {
                let v = await work()
                if once.claim() { cont.resume(returning: v) }
            }
            Task.detached {
                try? await Task.sleep(for: .milliseconds(Int(max(1, ms))))
                if once.claim() { job.cancel(); cont.resume(returning: nil) }
            }
        }
    }

    /// Ein Modellaufruf zur Zeit. Frei erst, wenn der Aufruf wirklich zurückkehrt. Ohne Angabe gilt der Platz je Lauf,
    /// die App übergibt `shared` (auch das nächste Diktat stapelt nicht auf einen hängenden Aufruf).
    public final class ModelSlot: @unchecked Sendable {
        public static let shared = ModelSlot()
        private let lock = NSLock()
        private var busy = false
        public init() {}
        public var isBusy: Bool { lock.withLock { busy } }
        func take() -> Bool { lock.withLock { if busy { return false }; busy = true; return true } }
        /// ein gerade per Frist abgebrochener, kooperativer Aufruf gibt den Platz Augenblicke später frei: so lange warten
        public func take(graceMs: Int) async -> Bool {
            let deadline = Date().addingTimeInterval(Double(graceMs) / 1000)
            while !take() {
                guard Date() < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(2))
            }
            return true
        }
        public func release() { lock.withLock { busy = false } }
    }

    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
    }
}

extension String {
    func trimmingTrailingWhitespace() -> String {
        var s = Substring(self)
        while let l = s.last, l.isWhitespace { s = s.dropLast() }
        return String(s)
    }
}
