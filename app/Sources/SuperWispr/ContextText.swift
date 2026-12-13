import Foundation
import TellCore

/// Reine Textfunktionen rund um den Seitenkontext (testbar, ohne AX).
enum ContextText {
    /// Starke Cursor-Marken zuerst (auch bei sehr kleinen Limits), danach direkte
    /// Anreden und Chatpartner vor Begriffen aus dem übrigen Fenster.
    static func terms(from ctx: DictationContext, limit: Int = 18) -> [String] {
        guard !ctx.secure, limit > 0 else { return [] }
        let cursor = [ctx.before, ctx.after].compactMap { $0 }.joined(separator: "\n")
        let title = ctx.windowTitle ?? ""
        // AX liefert dieselben Zeilen oft aus mehreren überlappenden Elementen.
        var lines = Set<Substring>()
        let snippet = (ctx.screenSnippet ?? "").split(whereSeparator: \.isNewline)
            .filter { lines.insert($0).inserted }.joined(separator: "\n")
        var seen = Set<String>(), out: [String] = []
        func add(_ terms: @autoclosure () -> [String]) {
            guard out.count < limit else { return }
            for term in terms() where seen.insert(term.lowercased()).inserted {
                out.append(term)
                if out.count == limit { break }
            }
        }
        let cursorTerms = candidates(in: cursor, cursor: true)
        add(Array(cursorTerms.prefix(4)))
        add(addressed(in: cursor))
        add(addressed(in: title, title: true))
        add(addressed(in: snippet))
        add(properNames(in: cursor))
        add(cursorTerms)
        add(candidates(in: title, cursor: false))
        add(properNames(in: title))
        add(properNames(in: snippet))
        add(candidates(in: snippet, cursor: false))
        return out
    }

    private static let name = #"(\p{Lu}\p{Ll}{2,23})(?![\w@/\\-]|\.\w)"#
    private static let address = try! NSRegularExpression(pattern:
        #"(?im:\b(?:hallo|hey|hi|liebe|lieber|herr|frau|chat mit)|^[ \t]*(?:von|an|from|to|cc):)[ \t]+"# + name)
    private static let chatTitle = try! NSRegularExpression(pattern:
        #"^(?:(?:Slack|WhatsApp|Telegram|Signal|Teams)\s+[-–—|]\s+)?"# + name
        + #"(?: \p{Lu}\p{Ll}{2,23})?(?:\s+[-–—|]\s+(?:Slack|WhatsApp|Telegram|Signal|Teams))?$"#)
    private static let proper = try! NSRegularExpression(pattern:
        #"(?<![\w@./\\-])(?:"# + ContextEntities.givenNames.union(tech).sorted().joined(separator: "|")
        + #")(?![\w@/\\-]|\.\w)"#)
    private static let tech: Set<String> = [
        "Claude", "Codex", "Supabase", "Vercel", "Anthropic", "Gemini", "Kubernetes", "Docker", "Stripe"
    ]

    private static func addressed(in text: String, title: Bool = false) -> [String] {
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        var matches = address.matches(in: text, range: all)
        if title, let match = chatTitle.firstMatch(in: text, range: all) { matches.append(match) }
        return matches.compactMap { match in
            let word = ns.substring(with: match.range(at: 1))
            guard !multiStop.contains(word.lowercased()), ContextEntities.acceptsAddressedName(word) else { return nil }
            return word
        }
    }

    private static func properNames(in text: String) -> [String] {
        let ns = text as NSString
        return proper.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let word = ns.substring(with: match.range)
            if tech.contains(word) { return word }
            return atSentenceStart(ns, match.range.location) ? nil : word
        }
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
        var found: [(Int, String)] = [], seen = Set<String>()
        for m in single.matches(in: text, range: all) {
            let t = ns.substring(with: m.range).trimmingCharacters(in: CharacterSet(charactersIn: ".-@"))
            guard seen.insert(t).inserted, (2...32).contains(t.count),
                  t.count >= 3 || t == t.uppercased(), !stop.contains(t.uppercased()) else { continue }
            found.append((m.range.location, t))
        }
        for m in multi.matches(in: text, range: all) {
            let t = ns.substring(with: m.range)
            if cursor, atSentenceStart(ns, m.range.location) { continue }
            guard seen.insert(t).inserted else { continue }
            let words = t.split(separator: " ").map(String.init)
            guard t.count <= 40, words.contains(where: { $0.dropFirst().contains(where: \.isLowercase) }),
                  !multiStop.contains(words[0].lowercased()), !words.allSatisfy({ multiStop.contains($0.lowercased()) }) else { continue }
            found.append((m.range.location, t))
        }
        return found.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// Steht vor `loc` nur Leerraum bis zum Textanfang oder einem Satzende?
    private static func atSentenceStart(_ ns: NSString, _ loc: Int) -> Bool {
        var i = loc - 1
        while i >= 0, let u = UnicodeScalar(ns.character(at: i)), CharacterSet.whitespaces.contains(u) { i -= 1 }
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
