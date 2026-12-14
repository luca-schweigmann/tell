import Foundation

/// Lernen aus einer Korrektur („Korrektur melden“ im Verlauf, Auto-Lernen nach dem Einfügen):
/// 1:1-Port von `learning/glossary_learn.extract/learn/changed_words`. Aus (Erkennung, korrigierter Text) entstehen
/// „gehört → Schreibweise“-Paare. Markenförmige Schreibweisen (Ziffer, Bindestrich, CamelCase, Akronym, mehrere
/// großgeschriebene Wörter) werden sofort Alias; ein einzelnes großgeschriebenes Wort, das ähnlich klingt
/// („Fussel“ → „Vercel“), kommt sofort ins Glossar und wird beim zweiten Mal Alias.
public enum CorrectionLearning {
    public struct Mapping: Sendable, Equatable {
        public var heard: String
        public var canonical: String
        public var strong: Bool
    }

    static let common: Set<String> = ["ich", "du", "wir", "der", "die", "das", "und", "oder", "aber", "bitte", "am", "um", "im",
                                      "in", "mit", "für", "auf"]

    /// `_w`: Wörter, die mit einem Wortzeichen beginnen und Punkt/Bindestrich enthalten dürfen
    static func words(_ s: String) -> [String] {
        var out: [String] = [], cur = String.UnicodeScalarView()
        for c in s.unicodeScalars {
            if TextKit.isWord(c) || (!cur.isEmpty && (c == "." || c == "-")) { cur.append(c); continue }
            if !cur.isEmpty { out.append(String(cur)); cur = String.UnicodeScalarView() }
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }

    static func rstrip(_ s: String, _ chars: Set<Character>) -> String {
        var t = Substring(s)
        while let l = t.last, chars.contains(l) { t = t.dropLast() }
        return String(t)
    }

    static func termLike(_ span: String, sentenceStart: Bool) -> Bool {
        let ws = span.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !ws.isEmpty, ws.count <= 4 else { return false }
        if ws.count == 1, ws.contains(where: { common.contains(TextKit.casefold($0)) }) { return false }
        for w in ws {
            let u = Array(w.unicodeScalars)
            if u.contains(where: TextKit.isDecimal) || w.contains("-") { return true }
            if zip(u, u.dropFirst()).contains(where: { "abcdefghijklmnopqrstuvwxyzäöü".unicodeScalars.contains($0)
                && "ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÜ".unicodeScalars.contains($1) }) { return true }
            if u.count >= 2, TextKit.isUpperString(w) { return true }
        }
        return ws.count > 1 && ws.allSatisfy { TextKit.startsUpper($0.unicodeScalars) } && !sentenceStart
    }

    public static func soundsAlike(_ a: String, _ b: String, threshold: Double = 0.6) -> Bool {
        SequenceMatcher.ratio(TermSnapper.phon(a), TermSnapper.phon(b)) >= threshold
    }

    /// `extract(raw, corrected)`: raw = Erkennung (vor der Nachbearbeitung)
    public static func extract(raw: String, corrected: String) -> [Mapping] {
        // Satzpunkte auf beiden Seiten weg: Sonst gilt das letzte Wort („Nachricht.“) immer als geändert und wird gelernt.
        let a = words(raw).map { rstrip($0, ["."]) }, b = words(corrected)
        let al = a.map(TextKit.casefold), bl = b.map { rstrip(TextKit.casefold($0), ["."]) }
        var out: [Mapping] = []
        for op in SequenceMatcher(al, bl).opcodes() where op.tag == .replace {
            let heard = a[op.i1..<op.i2].joined(separator: " ")
            let canon = rstrip(b[op.j1..<op.j2].joined(separator: " "), [".", ","])
            if heard.isEmpty || TextKit.casefold(heard) == TextKit.casefold(canon).replacingOccurrences(of: "-", with: " ") { continue }
            if op.i2 - op.i1 > 5 { continue }
            if termLike(canon, sentenceStart: op.j1 == 0) {
                out.append(Mapping(heard: TextKit.casefold(heard), canonical: canon, strong: true))
            } else if canon.split(whereSeparator: \.isWhitespace).count == 1, TextKit.startsUpper(canon.unicodeScalars),
                      !common.contains(TextKit.casefold(canon)), soundsAlike(heard, canon) {
                out.append(Mapping(heard: TextKit.casefold(heard), canonical: canon, strong: false))
            }
        }
        return out
    }

    /// `changed_words(polished, corrected)`: Wörter, die der Nutzer im eingefügten Text wirklich geändert hat
    public static func changedWords(polished: String, corrected: String) -> Set<String> {
        let a = words(polished).map(TextKit.casefold), b = words(corrected)
        var out = Set<String>()
        for op in SequenceMatcher(a, b.map(TextKit.casefold)).opcodes() where op.tag == .replace || op.tag == .insert {
            for w in b[op.j1..<op.j2] {
                for p in w.split(whereSeparator: { $0 == "-" || $0.isWhitespace }) {
                    let t = TextKit.casefold(String(p)).trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    if !t.isEmpty { out.insert(t) }
                }
            }
        }
        return out
    }
}

extension LocalGlossaryStore {
    /// `glossary_learn.learn`: Glossar + Aliase aktualisieren und die Korrektur für späteres Training in
    /// `<home>/data/corrections.jsonl` anhängen. `onlyUserChanges` (Auto-Lernen): nur Begriffe, die Wörter berühren,
    /// die der Nutzer im eingefügten Text geändert hat.
    @discardableResult
    public func learnCorrection(raw: String, polished: String, corrected: String, onlyUserChanges: Bool = false,
                                mode: String = "default", app: String? = nil) -> [Learned] {
        var found = CorrectionLearning.extract(raw: raw, corrected: corrected)
        if onlyUserChanges {
            let changed = CorrectionLearning.changedWords(polished: polished, corrected: corrected)
            found = found.filter { m in
                !Set(m.canonical.split(whereSeparator: { $0 == "-" || $0.isWhitespace }).map { TextKit.casefold(String($0)) })
                    .isDisjoint(with: changed)
            }
        }
        let learned = apply(found)
        appendCorrection(["ts": Int(Date().timeIntervalSince1970), "raw": raw, "polished": polished, "clean": corrected, "mode": mode,
                          "app": app ?? NSNull(), "glossary": load().terms,
                          "learned": learned.map { ["heard": $0.heard, "canonical": $0.canonical, "alias": $0.aliasSet] }])
        return learned
    }

    public var correctionsURL: URL { url.deletingLastPathComponent().appendingPathComponent("corrections.jsonl") }

    private func appendCorrection(_ row: [String: Any]) {
        guard var line = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        line.append(0x0A)
        let fm = FileManager.default
        let u = correctionsURL
        try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: u.path) { fm.createFile(atPath: u.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        if let h = try? FileHandle(forWritingTo: u) { _ = try? h.seekToEnd(); try? h.write(contentsOf: line); try? h.close() }
    }
}
