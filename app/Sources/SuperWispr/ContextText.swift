import Foundation

/// Reine Textfunktionen rund um den Seitenkontext (testbar, ohne AX).
enum ContextText {
    /// Markenförmige Begriffe aus dem Bildschirm-Umfeld (CamelCase, Akronyme, Ziffern, Bindestrich-/Versionsnamen,
    /// mehrteilige Eigennamen wie „Generation AI“). Reihenfolge: Text am Cursor, Fenstertitel, dann sichtbare Texte –
    /// so zählen Projekt- und Markennamen auch bei leerem Eingabefeld. Gehen als Zusatz-Wörterbuch an den Polisher.
    static func terms(from ctx: DictationContext, limit: Int = 18) -> [String] {
        guard !ctx.secure else { return [] }
        let sources: [(text: String?, cursor: Bool)] = [
            ([ctx.before, ctx.after].compactMap { $0 }.joined(separator: " "), true),
            (ctx.windowTitle, false), (ctx.screenSnippet, false),
        ]
        var seen = Set<String>(), out: [String] = []
        for src in sources {
            guard let text = src.text, !text.isEmpty else { continue }
            for t in candidates(in: text, cursor: src.cursor) where seen.insert(t.lowercased()).inserted {
                out.append(t)
                if out.count >= limit { return out }
            }
        }
        return out
    }

    private static let single = try! NSRegularExpression(pattern:
        #"(?<![\w@])([A-Za-zÄÖÜäöü][\w]*[a-zäöü][A-Z][\w]*|[A-ZÄÖÜ]{2,}[\w-]*|[A-Za-z]+\d[\w.-]*|[A-ZÄÖÜ][a-zäöü]+(?:-[A-ZÄÖÜ][\wäöü]+)+)"#)
    /// 2–3 großgeschriebene Wörter (oder Wort + Akronym), z. B. „Generation AI“, „North Star Studio“
    private static let multi = try! NSRegularExpression(pattern:
        #"(?<![\w@-])([A-ZÄÖÜ][a-zäöüß]+|[A-ZÄÖÜ]{2,5})(?: (?:[A-ZÄÖÜ][a-zäöüß]+|[A-ZÄÖÜ]{2,5})){1,2}(?![\w-])"#)

    /// Kandidaten in Textreihenfolge; mehrteilige Namen am Cursor nur mitten im Satz (deutsche Substantive am Satzanfang).
    private static func candidates(in text: String, cursor: Bool) -> [String] {
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        var found: [(Int, String)] = []
        for m in single.matches(in: text, range: all) {
            let t = ns.substring(with: m.range).trimmingCharacters(in: CharacterSet(charactersIn: ".-@"))
            guard t.count >= 3 || t == t.uppercased(), t.count >= 2, t.count <= 32, !stop.contains(t.uppercased()) else { continue }
            found.append((m.range.location, t))
        }
        for m in multi.matches(in: text, range: all) {
            let t = ns.substring(with: m.range)
            let words = t.split(separator: " ").map(String.init)
            guard t.count <= 40, words.contains(where: { $0.dropFirst().contains(where: \.isLowercase) }),
                  !multiStop.contains(words[0].lowercased()), !words.allSatisfy({ multiStop.contains($0.lowercased()) }) else { continue }
            if cursor, atSentenceStart(ns, m.range.location) { continue }
            found.append((m.range.location, t))
        }
        return found.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// Steht vor `loc` nur Leerraum bis zum Textanfang oder einem Satzende?
    private static func atSentenceStart(_ ns: NSString, _ loc: Int) -> Bool {
        var i = loc - 1
        while i >= 0, let u = UnicodeScalar(ns.character(at: i)), CharacterSet.whitespacesAndNewlines.contains(u) { i -= 1 }
        guard i >= 0, let u = UnicodeScalar(ns.character(at: i)) else { return true }
        return ".!?:\n\"„“»«".unicodeScalars.contains(u)
    }

    private static let stop: Set<String> = ["OK", "PS", "CC", "AM", "PM", "IT", "TV", "PDF", "URL", "HTTP", "HTTPS", "WWW"]
    /// Satzanfänge, Artikel, Pronomen, Höflichkeit und UI-Wörter: kein Eigenname
    private static let multiStop: Set<String> = [
        "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer", "ich", "du", "er", "sie", "es",
        "wir", "ihr", "hallo", "hi", "hey", "liebe", "lieber", "sehr", "neue", "neuer", "neues", "neu", "the", "a", "an", "new",
        "this", "that", "in", "im", "am", "um", "mit", "für", "von", "zu", "bei", "auf", "und", "oder", "aber", "wenn", "dann",
        "wie", "was", "wer", "wo", "bitte", "danke", "viele", "grüße", "gruß", "beste", "herzliche", "guten", "morgen", "tag",
        "abend", "datei", "bearbeiten", "ansicht", "fenster", "hilfe", "file", "edit", "view", "window", "help", "ok", "abbrechen",
    ]

    /// Mitten im Satz einfügen: erster Buchstabe klein (außer Marken/Eigennamen-Form), Leerzeichen davor wenn nötig,
    /// Schlusspunkt weg, wenn hinter dem Cursor schon Text weitergeht.
    static func adapt(_ text: String, to ctx: DictationContext) -> String {
        var t = text
        guard !t.isEmpty else { return t }
        if ctx.midSentence, let first = t.split(separator: " ", maxSplits: 1).first, !keepsCase(String(first)) {
            t = t.prefix(1).lowercased() + t.dropFirst()
        }
        let rawAfter = ctx.after ?? ""
        if let c = rawAfter.trimmingCharacters(in: .whitespaces).first, c.isLowercase || c.isNumber, t.hasSuffix("."), !t.hasSuffix("..") {
            t.removeLast()  // Satz geht hinter dem Cursor weiter
        }
        if let c = rawAfter.first, c.isLetter || c.isNumber { t += " " }
        if ctx.needsLeadingSpace, !t.hasPrefix(" "), !(t.first.map { ",.;:!?)".contains($0) } ?? false) { t = " " + t }
        return t
    }

    /// Wort, das seine Großschreibung behalten muss: Akronym, CamelCase, Ziffer, „Ich“-Ausnahme nicht nötig.
    static func keepsCase(_ w: String) -> Bool {
        let letters = w.filter(\.isLetter)
        if letters.count >= 2, letters == letters.uppercased() { return true }
        if w.dropFirst().contains(where: \.isUppercase) { return true }
        return w.contains(where: \.isNumber)
    }

    /// Kurze Anweisung für den Voice-Rewrite? (bei Markierung wird das Diktat als Anweisung gelesen)
    static func looksLikeInstruction(_ s: String) -> Bool { !s.trimmingCharacters(in: .whitespaces).isEmpty }
}
