import Foundation

/// Legt gesprochene Wörter und App-Shot-Ereignisse (Foto, Markierung) auf dieselbe Uhr und setzt kurze Verweise in den
/// Text: „mach das hier (Bild 2, ③) größer“. Rein, ohne UI. Lucas Wortlaut bleibt unverändert, es wird nur eingefügt.
/// Unsicher heißt immer: nur das Bild nennen, nie eine geratene Markierung.
enum AppShotReferences {
    /// Wort der Roherkennung, Sekunden ab Aufnahmebeginn
    struct Word: Sendable, Equatable {
        var text: String
        var start: Double
        var end: Double?
    }
    struct Mark: Sendable, Equatable {
        var number: Int
        var start: Double
        var end: Double
    }
    /// `from` = Moment des Fotos, `to` = Ende der Zeichenphase (nil = bis zum Schluss)
    struct Shot: Sendable, Equatable {
        var number: Int
        var from: Double
        var to: Double?
        var marks: [Mark] = []
    }
    struct Result: Sendable, Equatable {
        var text: String
        /// Markierungen mit eigenem Verweis (Bild, Nummer)
        var linked: [[Int]] = []
        /// Zeiten geschätzt, weil die Erkennung keine Wortzeiten liefert
        var estimated = false
    }

    /// So weit darf ein Zeigewort von der Markierung weg sein (s)
    static let reach = 1.6
    /// Zwei Markierungen fast gleich nah: nicht entscheiden
    static let tie = 0.3

    private static let strong: Set<String> = [
        "hier", "hierhin", "hierher", "hierhinein", "hierrein", "hierdrin", "hierunter", "hierüber", "hierzu", "hiermit", "hierbei",
        "dort", "dorthin", "dahin", "dorthinein", "this", "here", "these",
    ]
    /// nur direkt an einer Markierung ein Zeigewort, sonst ein Füllwort oder ein gewöhnlicher Begleiter
    private static let weak: Set<String> = [
        "da", "dieser", "diese", "dieses", "diesen", "diesem", "that", "those", "there",
    ]
    private static let weakReach = 0.7

    static func circled(_ n: Int) -> String {
        guard (1...50).contains(n) else { return "(\(n))" }
        let base = n <= 20 ? 0x2460 + n - 1 : (n <= 35 ? 0x3251 + n - 21 : 0x32B1 + n - 36)
        return UnicodeScalar(base).map(String.init) ?? "(\(n))"
    }

    /// `shot` nil = es gibt nur ein Bild, dann genügt die Nummer: „schieb das hier (①)“
    static func label(shot: Int?, marks: [Int] = []) -> String {
        let n = marks.map(circled).joined(separator: " ")
        guard let shot else { return "(\(n))" }
        return marks.isEmpty ? "(Bild \(shot))" : "(Bild \(shot), \(n))"
    }

    static func key(_ s: some StringProtocol) -> String {
        s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    /// Token (führendes Leerzeichen = Wortanfang) zu Wörtern mit Zeiten
    static func words(pieces: [String], times: [(start: Double, end: Double)]) -> [Word] {
        guard pieces.count == times.count else { return [] }
        var out: [Word] = []
        for (p, t) in zip(pieces, times) {
            if p.hasPrefix(" ") || p.hasPrefix("▁") || out.isEmpty {
                out.append(Word(text: p, start: t.start, end: t.end))
            } else {
                out[out.count - 1].text += p
                out[out.count - 1].end = t.end
            }
        }
        return out.filter { !key($0.text).isEmpty }
    }

    private struct Slot { var range: Range<String.Index>; var key: String; var start = 0.0; var end = 0.0 }

    /// Wörter des Endtexts mit Zeiten: gleiche Wörter über die längste gemeinsame Folge, dazwischen gleichmäßig verteilt
    private static func slots(_ text: String, _ words: [Word], duration: Double) -> (slots: [Slot], estimated: Bool) {
        var out: [Slot] = []
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .localized]) { s, r, _, _ in
            let k = key(s ?? "")
            if !k.isEmpty { out.append(Slot(range: r, key: k)) }
        }
        guard !out.isEmpty else { return ([], words.isEmpty) }
        let raw = words.map { (key: key($0.text), w: $0) }
        var anchors: [(slot: Int, word: Int)] = []
        if !raw.isEmpty {
            // höchstens ~20 min Diktat (3.000 Wörter): als flache Tabelle unkritisch
            let n = out.count, m = raw.count
            var table = [UInt16](repeating: 0, count: (n + 1) * (m + 1))
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[i * (m + 1) + j] = out[i].key == raw[j].key
                        ? table[(i + 1) * (m + 1) + j + 1] + 1
                        : max(table[(i + 1) * (m + 1) + j], table[i * (m + 1) + j + 1])
                }
            }
            var i = 0, j = 0
            while i < n, j < m {
                if out[i].key == raw[j].key { anchors.append((i, j)); i += 1; j += 1 }
                else if table[(i + 1) * (m + 1) + j] >= table[i * (m + 1) + j + 1] { i += 1 } else { j += 1 }
            }
        }
        // Ohne Wortzeiten oder ohne Überschneidung: nach Textlänge verteilen, dann gilt nur noch die Bild-Ebene
        guard anchors.count * 3 >= out.count else {
            let total = Double(max(1, text.count))
            for k in out.indices {
                out[k].start = duration * Double(text.distance(from: text.startIndex, to: out[k].range.lowerBound)) / total
                out[k].end = duration * Double(text.distance(from: text.startIndex, to: out[k].range.upperBound)) / total
            }
            return (out, true)
        }
        for a in anchors {
            let w = raw[a.word].w
            let next = a.word + 1 < raw.count ? raw[a.word + 1].w.start : duration
            out[a.slot].start = w.start
            out[a.slot].end = min(max(w.end ?? min(next, w.start + 0.6), w.start + 0.05), max(next, w.start + 0.05))
        }
        var last = -1
        for a in anchors.map(\.slot) + [out.count] {
            if a - last > 1 {
                let from = last >= 0 ? out[last].end : 0, to = a < out.count ? out[a].start : duration
                let step = max(0, to - from) / Double(a - last - 1)
                for (n, k) in ((last + 1)..<a).enumerated() {
                    out[k].start = from + step * Double(n); out[k].end = from + step * Double(n + 1)
                }
            }
            last = a
        }
        return (out, false)
    }

    private static func gap(_ s: Slot, _ m: Mark) -> Double {
        if s.end < m.start { return m.start - s.end }
        if s.start > m.end { return s.start - m.end }
        return 0
    }

    /// Bild, über das Luca zum Zeitpunkt `t` spricht. In der Pause zwischen zwei Bildern das zeitlich nähere.
    private static func shot(at t: Double, _ shots: [Shot]) -> Shot? {
        guard let i = shots.lastIndex(where: { $0.from <= t }) else { return shots.first }
        let s = shots[i]
        if let to = s.to, t > to, i + 1 < shots.count, shots[i + 1].from - t < t - to { return shots[i + 1] }
        return s
    }

    static func annotate(text: String, words: [Word], shots: [Shot], duration: Double) -> Result {
        let shots = shots.sorted { $0.from < $1.from }
        let images = Set(shots.map(\.number))
        guard !shots.isEmpty, images.count > 1 || shots.contains(where: { !$0.marks.isEmpty }) else { return Result(text: text) }
        let (slots, estimated) = Self.slots(text, words, duration: duration)
        guard !slots.isEmpty else { return Result(text: text, estimated: estimated) }

        struct Ref: Equatable { var shot: Int; var marks: [Int] }
        var refs: [Int: [Ref]] = [:]              // hinter Wort i
        var linked = Set<[Int]>()
        func add(_ i: Int, _ r: Ref) {
            var list = refs[i] ?? []
            if let k = list.firstIndex(where: { $0.shot == r.shot }) {
                list[k].marks = Array(Set(list[k].marks + r.marks)).sorted()
            } else { list.append(r) }
            refs[i] = list
        }
        let all = shots.flatMap { s in s.marks.map { (shot: s.number, mark: $0) } }

        // 1) Zeigewörter an ihre Markierung. „das hier“/„hier drin“ zählt einmal, am letzten Wort.
        var pending: [(slot: Int, image: Int, sure: Bool)] = []
        if !estimated {
            for (i, s) in slots.enumerated() {
                let isStrong = strong.contains(s.key)
                guard isStrong || weak.contains(s.key) else { continue }
                let limit = isStrong ? reach : weakReach
                let near = all.map { (shot: $0.shot, mark: $0.mark, d: gap(s, $0.mark)) }.filter { $0.d <= limit }.sorted { $0.d < $1.d }
                guard let best = near.first else {
                    if isStrong, let sh = shot(at: s.start, shots) { pending.append((i, sh.number, true)) }
                    continue
                }
                let rivals = near.dropFirst().filter { $0.d - best.d < tie }
                if rivals.isEmpty {
                    add(i, Ref(shot: best.shot, marks: [best.mark.number])); linked.insert([best.shot, best.mark.number])
                } else if rivals.allSatisfy({ $0.shot == best.shot }) {
                    add(i, Ref(shot: best.shot, marks: []))
                } else if let sh = shot(at: s.start, shots) {
                    add(i, Ref(shot: sh.number, marks: []))
                }
            }
        }

        // „dieses Feld hier“: eine Marke, ein Verweis, am stärkeren Wort
        for i in refs.keys.sorted() where weak.contains(slots[i].key) && refs[i]!.allSatisfy({ !$0.marks.isEmpty }) {
            if (i + 1...i + 3).contains(where: { $0 < slots.count && strong.contains(slots[$0].key) && refs[$0] == refs[i] }) { refs[i] = nil }
        }

        /// Nächstes ruhiges Plätzchen nach `t`: Satzzeichen in Reichweite, sonst das Wortende
        func anchor(_ t: Double, reach: Double = 1.2) -> Int {
            let first = slots.lastIndex { $0.start <= t } ?? 0
            for i in first..<slots.count {
                if i > first, slots[i].start - t > reach { break }
                let after = text[slots[i].range.upperBound...].first
                if after == nil || ".,;:!?".contains(after!) { return i }
                if i + 1 < slots.count, slots[i + 1].start - slots[i].end > 0.35 { return i }
            }
            return first
        }

        // 2) Markierungen ohne Zeigewort: an der Stelle, an der sie entstanden sind
        for e in all where !linked.contains([e.shot, e.mark.number]) && !estimated {
            add(anchor(e.mark.end), Ref(shot: e.shot, marks: [e.mark.number])); linked.insert([e.shot, e.mark.number])
        }

        // 3) Bilder, die sonst nirgends vorkommen. Vor dem ersten Wort heißt: ganz vorn.
        var lead: [Int] = [], before: [Int: [Int]] = [:]
        if images.count > 1 {
            for s in shots where !refs.values.joined().contains(where: { $0.shot == s.number }) {
                if let p = pending.first(where: { $0.image == s.number }) { add(p.slot, Ref(shot: s.number, marks: [])) }
                else if s.from <= slots[0].start + 0.3 { lead.append(s.number) }
                else {
                    // Erst das Foto, dann der Satz dazu: nach einer Satzgrenze gehört das Bild zum folgenden Satz
                    let a = anchor(s.from), after = text[slots[a].range.upperBound...].first
                    let ends = after.map { ".;:!?".contains($0) } ?? false
                    if a + 1 < slots.count, ends || slots[a + 1].start - slots[a].end > 0.35 { before[a + 1, default: []].append(s.number) }
                    else if a > 0, text[slots[a - 1].range.upperBound...].first.map({ ".;:!?".contains($0) }) == true { before[a, default: []].append(s.number) }
                    else { add(a, Ref(shot: s.number, marks: [])) }
                }
            }
            // 4) Zeigewörter ohne Markierung nur, wenn der Text zuletzt von einem anderen Bild sprach
            var current = lead.last
            for i in slots.indices {
                if let b = before[i]?.last { current = b }
                if refs[i] == nil, let p = pending.first(where: { $0.slot == i }), p.image != current {
                    add(i, Ref(shot: p.image, marks: []))
                }
                if let r = refs[i]?.last { current = r.shot }
            }
        }

        var out = text
        for i in Set(refs.keys).union(before.keys).sorted(by: >) {
            let list = (refs[i] ?? []).sorted { $0.shot < $1.shot }
            let labels = list.compactMap { images.count > 1 ? label(shot: $0.shot, marks: $0.marks) : $0.marks.isEmpty ? nil : label(shot: nil, marks: $0.marks) }
            if !labels.isEmpty { out.insert(contentsOf: " " + labels.joined(separator: " "), at: slots[i].range.upperBound) }
            if let b = before[i] { out.insert(contentsOf: b.map { label(shot: $0) }.joined(separator: " ") + " ", at: slots[i].range.lowerBound) }
        }
        if !lead.isEmpty { out = lead.map { label(shot: $0) }.joined(separator: " ") + " " + out }
        return Result(text: out, linked: linked.sorted { $0.lexicographicallyPrecedes($1) }, estimated: estimated)
    }

    /// Nimmt die Verweise wieder heraus (Probe: der Wortlaut bleibt)
    static func stripped(_ s: String) -> String {
        s.replacingOccurrences(of: #" ?\((?:Bild \d+(?:, [①-⑳㉑-㉟㊱-㊿ ()\d]+)?|[①-⑳㉑-㉟㊱-㊿ ]+)\)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}
