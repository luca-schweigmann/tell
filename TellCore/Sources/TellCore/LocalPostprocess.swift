import Foundation

/// Nachbearbeitung direkt in der App, in purem Swift (kein Daemon, kein Python, kein Netz, kein Modell).
/// Deterministisch und schnell: Aliase, Zögerlaute, Stotter-Schleifen, Kontext-Disambiguierung, Begriffs-Snapping.
/// Alles andere bleibt Zeichen für Zeichen stehen.
public enum LocalPostprocess {
    // MARK: Zögerlaute

    /// ähm, äh, öhm, öh, ehm, uhm, mhm, hm(m) samt gedehnter Formen; Satzzeichen direkt dahinter gehören zum Treffer.
    /// Nicht als Teil eines Worts, Pfads oder einer Adresse. Bewusst ohne „um“, „eh“, „er“ (deutsche Wörter).
    private static let fillerRegex = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_/\\@'’-])(?<!\p{L}\.)(?:ä+h+m*|ö+h+m*|ehm+|uhm+|umm+|mhm+|h+mm*)(?![\p{L}\p{N}_/\\@'’-]|\.[\p{L}\p{N}])([ \t]*(?:[,;:.!?…]+))?"#,
        options: [.caseInsensitive])

    private static let sentenceEnd: Set<Character> = [".", "!", "?", "…"]
    private static let softPunct: Set<Character> = [",", ";", ":"]

    /// Zögerlaute raus, dann Leerraum aufräumen wie früher der Daemon (`strip_fillers`): doppelte Leerzeichen der
    /// Erkennung zu einem, kein Leerzeichen vor Satzzeichen, kein verwaistes „. “ am Anfang. Anders als der Daemon
    /// bleiben Absätze (`\n\n`) und „.NET“ erhalten.
    public static func stripFillers(_ text: String) -> String {
        trimLeadingPunctuation(tidySpaces(removeFillers(text)))
    }

    /// Läufe aus Leerzeichen/Tabs → ein Leerzeichen; Leerzeichen vor `, . ! ?` weg, wenn danach Leerraum oder Ende kommt
    static func tidySpaces(_ text: String) -> String {
        var dirty = false, prevSpace = false
        for b in text.utf8 {   // schneller Vorab-Test ohne Kopie: fast jedes Diktat ist sauber
            let space = b == 0x20 || b == 0x09
            if prevSpace, space || b == 0x2C || b == 0x2E || b == 0x21 || b == 0x3F { dirty = true; break }
            prevSpace = space
        }
        guard dirty else { return text }
        let u = Array(text.unicodeScalars)
        func hspace(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" }
        var out = String.UnicodeScalarView()
        var i = 0
        while i < u.count {
            let c = u[i]
            if hspace(c) {
                var j = i
                while j < u.count, hspace(u[j]) { j += 1 }
                let next = j < u.count ? u[j] : nil
                let afterNext = j + 1 < u.count ? u[j + 1] : nil
                if let n = next, ",.!?".unicodeScalars.contains(n), afterNext.map({ TextKit.isSpace($0) || ",.!?…".unicodeScalars.contains($0) }) ?? true,
                   !out.isEmpty {
                    i = j; continue   // „Hallo .“ → „Hallo.“, aber „mit .NET“ bleibt
                }
                if j - i >= 2 { out.append(" ") } else { out.append(c) }
                i = j; continue
            }
            out.append(c); i += 1
        }
        return String(out)
    }

    static func removeFillers(_ text: String) -> String {
        let ns = text as NSString
        let matches = fillerRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).filter {
            let word = ns.substring(with: $0.range).prefix { $0.isLetter }
            if word.lowercased() == "hm", ns.substring(to: $0.range.location).trimmingCharacters(in: .whitespaces).last?.isNumber == true {
                return false   // „500 hm“ sind Höhenmeter
            }
            return !(word.count > 1 && word.allSatisfy(\.isUppercase))   // „HM“ ist eine Abkürzung, kein Zögern
        }
        guard !matches.isEmpty else { return text }

        var out = ""
        var cursor = 0
        /// Ein entfernter, großgeschriebener Zögerlaut stand am Satzanfang: nächstes Wort groß
        var capitalizeNext = false

        func append(_ piece: String) {
            var piece = Substring(piece)
            if capitalizeNext, let first = piece.firstIndex(where: { !$0.isWhitespace }) {
                let word = piece[first...].prefix { $0.isLetter }
                // „iPhone“, „macOS“ bleiben, wie sie sind
                if !word.isEmpty, word.allSatisfy(\.isLowercase) {
                    piece = Substring(String(piece[..<first]) + piece[first].uppercased() + String(piece[piece.index(after: first)...]))
                }
                capitalizeNext = false
            }
            out += piece
        }

        for m in matches {
            if m.range.location > cursor {
                append(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
            }
            cursor = max(cursor, m.range.location + m.range.length)
            let punct = m.range(at: 1).location == NSNotFound ? "" : ns.substring(with: m.range(at: 1))

            while out.last == " " || out.last == "\t" { out.removeLast() }
            let sentenceStart = out.last.map { sentenceEnd.contains($0) || $0.isNewline } ?? true
            let first = ns.substring(with: NSRange(location: m.range.location, length: 1))
            if sentenceStart, first != first.lowercased() { capitalizeNext = true }

            let closing = String(punct.filter { sentenceEnd.contains($0) })
            if !closing.isEmpty, !sentenceStart {   // „Das war's, ähm.“ → „Das war's.“
                while let l = out.last, softPunct.contains(l) || l == " " { out.removeLast() }
                if !(out.last.map { sentenceEnd.contains($0) } ?? false) { out += closing }
            }

            // Rest dahinter: Leerraum und verwaiste Kommas schlucken, dann genau ein Leerzeichen setzen
            while cursor < ns.length {
                let c = ns.substring(with: NSRange(location: cursor, length: 1))
                if c == " " || c == "\t" { cursor += 1; continue }
                if sentenceStart, c == "," || c == ";" { cursor += 1; continue }
                break
            }
            if cursor >= ns.length {
                while let l = out.last, softPunct.contains(l) || l == " " { out.removeLast() }
                break
            }
            let next = Character(ns.substring(with: ns.rangeOfComposedCharacterSequence(at: cursor)))
            if sentenceEnd.contains(next) || softPunct.contains(next) {
                // „Das war's, ähm .“ → kein Komma vor dem Satzzeichen
                while let l = out.last, softPunct.contains(l) { out.removeLast() }
            } else if let l = out.last, !l.isNewline, !"([{„\"".contains(l), !next.isNewline {
                out += " "
            }
        }
        if cursor < ns.length { append(ns.substring(from: cursor)) }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Glossar

    /// Optionales lokales Glossar (`{"terms": [...], "aliases": {"gehört": "richtig"}}`). Fehlt oder kaputt -> leer.
    public static func loadGlossary(from url: URL = TellHome.url.appendingPathComponent("data/glossary.json"))
        -> (terms: [String], aliases: [String: String]) {
        guard let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ([], [:]) }
        let terms = (object["terms"] as? [Any])?.compactMap { $0 as? String }.filter { !$0.isEmpty } ?? []
        let aliases = (object["aliases"] as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
        return (terms, aliases.filter { !$0.key.isEmpty && !$0.value.isEmpty })
    }

    private static func key(_ s: String) -> String {
        s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Alias → Zielschreibweise und Begriff → exakte Schreibweise, ohne Groß/Klein, nur an Wortgrenzen, in einem
    /// Durchgang (längster Treffer zuerst, keine Kettenersetzung). Pfade, URLs und Adressen bleiben unberührt.
    public static func snapTerms(_ text: String, terms: [String], aliases: [String: String]) -> String {
        guard !text.isEmpty, !terms.isEmpty || !aliases.isEmpty, let (regex, table) = compiled(terms: terms, aliases: aliases) else { return text }
        let ns = text as NSString
        var out = ""
        var cursor = 0
        for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let canonical = table[key(ns.substring(with: m.range))], !insideAddress(ns, m.range) else { continue }
            out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)) + canonical
            cursor = m.range.location + m.range.length
        }
        return out + ns.substring(from: cursor)
    }

    /// Übersetzt Glossar → ein Muster nur einmal je Glossar (das Glossar ändert sich selten, Diktate sind häufig)
    private final class PatternCache: @unchecked Sendable {
        let lock = NSLock()
        var entries: [(terms: [String], aliases: [String: String], regex: NSRegularExpression, table: [String: String])] = []
    }
    private static let patterns = PatternCache()

    private static func compiled(terms: [String], aliases: [String: String]) -> (NSRegularExpression, [String: String])? {
        patterns.lock.lock(); defer { patterns.lock.unlock() }
        if let hit = patterns.entries.first(where: { $0.terms == terms && $0.aliases == aliases }) { return (hit.regex, hit.table) }
        var table: [String: String] = [:]
        for t in terms where !key(t).isEmpty { table[key(t)] = t }
        for (heard, canonical) in aliases where !key(heard).isEmpty { table[key(heard)] = canonical }
        guard !table.isEmpty else { return nil }
        let alternatives = table.keys.sorted { $0.count == $1.count ? $0 < $1 : $0.count > $1.count }
            .map { NSRegularExpression.escapedPattern(for: $0).replacingOccurrences(of: " ", with: #"[ \t]+"#) }
        let pattern = #"(?<![\p{L}\p{M}\p{N}_])(?:"# + alternatives.joined(separator: "|") + #")(?![\p{L}\p{M}\p{N}_])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        patterns.entries.append((terms, aliases, regex, table))
        if patterns.entries.count > 8 { patterns.entries.removeFirst() }
        return (regex, table)
    }

    /// Steckt der Treffer in einem größeren Pfad, einer URL, Adresse oder einem Dateinamen („github.com“, „a/b“)?
    private static func insideAddress(_ ns: NSString, _ range: NSRange) -> Bool {
        func isSpace(_ i: Int) -> Bool {
            UnicodeScalar(ns.character(at: i)).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
        }
        var start = range.location, end = range.location + range.length
        while start > 0, !isSpace(start - 1) { start -= 1 }
        while end < ns.length, !isSpace(end) { end += 1 }
        let token = ns.substring(with: NSRange(location: start, length: end - start))
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?…()[]{}\"'„“”‚‘’»«"))
        if token.caseInsensitiveCompare(ns.substring(with: range)) == .orderedSame { return false }
        return token.contains("/") || token.contains("@") || token.contains("\\")
            || token.range(of: #"[\p{L}\p{N}]\.[\p{L}\p{N}]"#, options: .regularExpression) != nil
    }

    /// Nur gelernte Aliase („gehört“ → Schreibweise), ohne Begriffs-Snapping
    public static func applyAliases(_ text: String, aliases: [String: String]) -> String {
        snapTerms(text, terms: [], aliases: aliases)
    }

    // MARK: Stotter-Schleifen

    /// Port von `postprocess.collapse_repetition_loops`: dasselbe Wort ≥ 4× direkt hintereinander (Groß/Klein und
    /// `. , ! ? ; : …` dazwischen egal) → einmal, erste Schreibweise, dahinter das letzte Satzzeichen der Schleife.
    /// 2× („sehr sehr gut“) und 3× („weiter, weiter, weiter“) bleiben als Betonung. Nie: Ziffern, Zahlwörter null–neun
    /// (auch englisch), `---`, Bindestrich-, Pfad- und Code-Tokens. Leerraum und Umbrüche bleiben sonst, wie sie sind.
    private static let loopRegex = try! NSRegularExpression(
        pattern: #"(?<![^\s"'„“‚‘»«(\[])([\p{L}\p{Nl}\p{No}]+)(?:[.,!?;:…]*\s+(?:[.,!?;:…]+\s+)*\1(?=[.,!?;:…]*(?:[\s"'“”‘’»«)\]]|$))){3,}(?:\s+[.,!?;:…]+(?!\S)|[.,!?;:…])*"#,
        options: [.caseInsensitive])
    private static let loopMarks = try! NSRegularExpression(pattern: #"[.,!?;:…]+"#)
    private static let numberWords: Set<String> = Set(
        "null eins zwei zwo drei vier fünf sechs sieben acht neun zero one two three four five six seven eight nine".split(separator: " ").map(String.init))

    public static func collapseLoops(_ text: String) -> (text: String, loops: Int) {
        guard !text.isEmpty else { return (text, 0) }
        let ns = text as NSString
        let matches = loopRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (text, 0) }
        var out = "", cursor = 0, count = 0
        for m in matches {
            let whole = ns.substring(with: m.range)
            let word = ns.substring(with: m.range(at: 1))
            var replacement = whole
            if TextKit.isAlphaString(word), !numberWords.contains(TextKit.casefold(word)) {
                count += 1
                let marks = loopMarks.matches(in: whole, range: NSRange(location: 0, length: (whole as NSString).length))
                replacement = word + (marks.last.map { (whole as NSString).substring(with: $0.range) } ?? "")
            }
            out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)) + replacement
            cursor = m.range.location + m.range.length
        }
        return (out + ns.substring(from: cursor), count)
    }

    // MARK: Ganzer Weg

    /// Die App begrenzt Rücknahmen auf das aktuelle Prosa-Diktat. Headless
    /// für den A/B-Lauf auf test400 mit SUPERWISPR_BACKTRACK=1 einschalten.
    @TaskLocal public static var backtrackEnabled = ProcessInfo.processInfo.environment["SUPERWISPR_BACKTRACK"] == "1"


    /// Das Glossar bestimmt die Schreibweise, nur der aktuelle Kontext liefert Belege.
    /// Überschneidungen bleiben auch nach Ausschöpfen des Zusatzbudgets sichtbar.
    public static func knownTerms(glossary: [String], screen: [String]) -> (known: [String], screen: [String]) {
        guard !screen.isEmpty else { return (glossary, []) }
        let canonical = Dictionary(glossary.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>(), extra: [String] = [], evidence: [String] = []
        for term in screen where LocalGlossaryStore.validTerm(term) {
            let key = term.lowercased()
            guard seen.insert(key).inserted else { continue }
            if let known = canonical[key] {
                evidence.append(known)
            } else if extra.count < 18 {
                extra.append(term)
                evidence.append(term)
            }
        }
        return (glossary + extra, evidence)
    }

    public struct Result: Sendable, Equatable {
        public var text: String
        /// eingerastete Begriffe (Textreihenfolge, je einmal), inkl. Kontext-Disambiguierung
        public var snapped: [String]
        /// eingeklappte Stotter-Schleifen
        public var loops: Int
    }

    /// Der ganze deterministische Weg, wie früher der Roh-Modus des Daemons (`server.polish(raw_mode=True)`):
    /// gelernte Aliase → Zögerlaute raus → Stotter-Schleifen (ab 4×) → Kontext-Disambiguierung (Claude/Cloud …)
    /// → Begriffe einrasten (Glossar + Bildschirm). Läuft in deutlich unter 1 ms je Diktat, jede Länge vollständig.
    public static func run(_ text: String, terms: [String] = [], aliases: [String: String] = [:], screenTerms: [String] = []) -> Result {
        let (known, screen) = knownTerms(glossary: terms, screen: screenTerms)
        let source = backtrackEnabled
            ? Backtrack.resolve(text, protectedTerms: known + Array(aliases.keys) + Array(aliases.values))
            : text
        var t = stripFillers(applyAliases(source, aliases: aliases))
        let (collapsed, loops) = collapseLoops(t)
        t = collapsed
        let d = ContextDisambiguator.apply(t, screenTerms: screen)
        let s = TermSnapper.snap(d.text, terms: known, screen: screen, aliases: aliases)
        t = s.text
        // Begriffe mit Punkt („Next.js“) kann das Wort-Snapping nicht treffen: exakte Schreibweise wie bisher
        let dotted = known.filter { $0.contains(".") }
        if !dotted.isEmpty { t = snapTerms(t, terms: dotted, aliases: [:]) }
        var snapped = d.changed
        for x in s.snapped where !snapped.contains(x) { snapped.append(x) }
        return Result(text: t, snapped: snapped, loops: loops)
    }

    /// Verwaiste Satzzeichen am Anfang („. Warte“, „, und dann“) aus der Erkennung weg; „.NET“ und „…“ vor einem Wort bleiben
    static func trimLeadingPunctuation(_ text: String) -> String {
        var rest = Substring(text)
        while let f = rest.first, f == "." || f == "," { rest = rest.dropFirst() }
        guard rest.startIndex != text.startIndex, let next = rest.first, next == " " || next == "\t" else { return text }
        return String(rest.drop { $0 == " " || $0 == "\t" })
    }

    public static func process(_ text: String, terms: [String] = [], aliases: [String: String] = [:], screenTerms: [String] = []) -> String {
        run(text, terms: terms, aliases: aliases, screenTerms: screenTerms).text
    }
}
