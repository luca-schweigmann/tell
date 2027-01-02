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

    /// Ein alleinstehendes kleingeschriebenes „ä“/„ö“ am Satzanfang vor einem großgeschriebenen Wort
    /// („ä Wieso …“, „ä, Wieso …“): nur der Zögerlaut, das Satzzeichen davor bleibt erhalten.
    private static let bareUmlautSentenceStart = try! NSRegularExpression(
        pattern: #"((?:^|[.!?…]|\n)[ \t]*)([äö])([ \t]*[,;:])?[ \t]*(?=\p{Lu})"#)
    /// Ein alleinstehendes „ä“/„ö“ zwischen zwei Kommas („Wieso, ä, nicht“): das erste Komma bleibt.
    private static let bareUmlautBetweenCommas = try! NSRegularExpression(
        pattern: #"(,)([ \t]*)([äö])([ \t]*,)"#)

    /// Einmal kompiliert statt bei jedem `insideAddress`-Treffer neu (alphabetisches/digitiges Zeichen,
    /// Punkt, Zeichen → Domäne/Dateiendung wie „example.com“ oder „next.js“).
    private static let dotInsideWord = try! NSRegularExpression(pattern: #"[\p{L}\p{N}]\.[\p{L}\p{N}]"#)

    private static let sentenceEnd: Set<Character> = [".", "!", "?", "…"]
    private static let softPunct: Set<Character> = [",", ";", ":"]

    /// Zögerlaute raus, dann Leerraum aufräumen wie früher der Daemon (`strip_fillers`): doppelte Leerzeichen der
    /// Erkennung zu einem, kein Leerzeichen vor Satzzeichen, kein verwaistes „. “ am Anfang. Anders als der Daemon
    /// bleiben Absätze (`\n\n`) und „.NET“ erhalten.
    public static func stripFillers(_ text: String) -> String {
        trimLeadingPunctuation(tidySpaces(removeFillers(text)))
    }

    /// Entfernt nur ein nacktes kleingeschriebenes „ä“/„ö“ in den zwei sicheren Zöger-Kontexten.
    /// Echte Buchstaben-Erwähnungen („Der Buchstabe Ä“, „mit ä und ö“, „das ä in Käse“) bleiben.
    static func removeBareUmlautFillers(_ text: String) -> String {
        guard text.contains("ä") || text.contains("ö") else { return text }
        var out = bareUmlautSentenceStart.stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: (text as NSString).length),
            withTemplate: "$1"
        )
        out = bareUmlautBetweenCommas.stringByReplacingMatches(
            in: out,
            range: NSRange(location: 0, length: (out as NSString).length),
            withTemplate: "$1"
        )
        return out
    }

    /// Apple Speech schrieb im Labor „3,,50 €“: mehrfache Kommas unmittelbar zwischen Ziffern
    /// werden zu genau einem Komma. Normale Kommas und „,, “ außerhalb von Ziffern bleiben.
    private static let repeatedDigitCommas = try! NSRegularExpression(
        pattern: #"(?<=\d),{2,}(?=\d)"#)

    static func collapseRepeatedDigitCommas(_ text: String) -> String {
        guard text.contains(",,") else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return repeatedDigitCommas.stringByReplacingMatches(in: text, range: range, withTemplate: ",")
    }

    /// Läufe aus Leerzeichen/Tabs → ein Leerzeichen; Leerzeichen vor `, . ! ?` weg, wenn danach Leerraum oder Ende kommt
    static func tidySpaces(_ text: String) -> String {
        var dirty = text.contains(",,")
        if !dirty {
            var prevSpace = false
            for b in text.utf8 {   // schneller Vorab-Test ohne Kopie: fast jedes Diktat ist sauber
                let space = b == 0x20 || b == 0x09
                if prevSpace, space || b == 0x2C || b == 0x2E || b == 0x21 || b == 0x3F { dirty = true; break }
                prevSpace = space
            }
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
        return collapseRepeatedDigitCommas(String(out))
    }

    /// Ultra-schneller UTF-8-Vorab-Check: jeder Zögerlaut-Treffer enthält h/H/m/M; nackte Umlaute
    /// („ä Wieso“) hängen an ä/Ä/ö/Ö. Texte ohne diese Bytes sparen die ICU-Regex komplett.
    private static func mayContainFiller(_ text: String) -> Bool {
        var prev: UInt8 = 0
        for b in text.utf8 {
            if b == 0x68 || b == 0x48 || b == 0x6D || b == 0x4D { return true }   // h H m M
            if prev == 0xC3 && (b == 0xA4 || b == 0x84 || b == 0xB6 || b == 0x96) { return true }   // ä Ä ö Ö
            prev = b
        }
        return false
    }

    static func removeFillers(_ text: String) -> String {
        guard mayContainFiller(text) else { return text }
        let ns = text as NSString
        let matches = fillerRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).filter {
            let word = ns.substring(with: $0.range).prefix { $0.isLetter }
            if word.lowercased() == "hm", ns.substring(to: $0.range.location).trimmingCharacters(in: .whitespaces).last?.isNumber == true {
                return false   // „500 hm“ sind Höhenmeter
            }
            if word.count > 1 && word.allSatisfy(\.isUppercase) { return false }   // „HM“ ist eine Abkürzung, kein Zögern
            // Großgeschriebene ASCII-Formen („Ehm“, „Hm“) können Namen sein („Frau Ehm“, „Herr Ehm“). Nur die
            // umlautenden Zögerlaute „Ähm“/„Öhm“ dürfen am Satzanfang groß bleiben.
            if let first = word.first, first.isUppercase, first.unicodeScalars.allSatisfy({ $0.isASCII }) {
                return false
            }
            if insideMailLocalPart(ns, $0.range) { return false }   // E-Mail-Lokalpart (hm+tag@example.com)
            if insideAddress(ns, $0.range) { return false }   // Pfad, URL, Domäne
            return true
        }
        guard !matches.isEmpty else { return removeBareUmlautFillers(text) }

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
        return removeBareUmlautFillers(out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Glossar

    /// Steckt der Treffer in einem E-Mail-Lokalpart (Token mit `@` oder `+`, z. B. „hm+tag@example.com“)?
    private static func insideMailLocalPart(_ ns: NSString, _ range: NSRange) -> Bool {
        func isSpace(_ i: Int) -> Bool {
            UnicodeScalar(ns.character(at: i)).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
        }
        var start = range.location, end = range.location + range.length
        while start > 0, !isSpace(start - 1) { start -= 1 }
        while end < ns.length, !isSpace(end) { end += 1 }
        let token = ns.substring(with: NSRange(location: start, length: end - start))
        return token.contains("@") || token.contains("+")
    }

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
        if token.contains("/") || token.contains("@") || token.contains("\\") { return true }
        return dotInsideWord.firstMatch(in: token, range: NSRange(location: 0, length: (token as NSString).length)) != nil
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

    /// Explizite Custom-Vocabulary nur für diesen Lauf (nil = unverändertes Verhalten). Begriffe und gesprochene
    /// Aliase werden mit den bestehenden Listen zusammengeführt; explizite Argumente gewinnen bei Konflikten.
    /// Jeder Vokabular-Begriff ist zugleich exakt auf seine eigene Schreibweise abgebildet (längere Phrasen zuerst).
    private static func applyingVocabulary(_ vocabulary: CustomVocabulary?, terms: [String], aliases: [String: String])
        -> (terms: [String], aliases: [String: String]) {
        guard let vocabulary, !vocabulary.isEmpty else { return (terms, aliases) }
        var mergedTerms = terms
        var seen = Set(terms.map { LocalGlossaryStore.heardKey($0) })
        for term in vocabulary.terms where seen.insert(LocalGlossaryStore.heardKey(term)).inserted {
            mergedTerms.append(term)
        }
        var mergedAliases = vocabulary.exactMappings
        for (heard, fixed) in aliases { mergedAliases[LocalGlossaryStore.heardKey(heard)] = fixed }
        return (mergedTerms, mergedAliases)
    }

    /// Der ganze deterministische Weg, wie früher der Roh-Modus des Daemons (`server.polish(raw_mode=True)`):
    /// gelernte Aliase → Zögerlaute raus → Stotter-Schleifen (ab 4×) → Kontext-Disambiguierung (Claude/Cloud …)
    /// → Begriffe einrasten (Glossar + Bildschirm). Läuft in deutlich unter 1 ms je Diktat, jede Länge vollständig.
    /// `fillers: false` lässt Zögerlaute stehen (iPhone: „Ähms entfernen“ aus).
    /// `vocabulary` ist opt-in (Default nil) und für A/B-Messungen auf `test400` gedacht.
    public static func run(_ text: String, terms: [String] = [], aliases: [String: String] = [:], screenTerms: [String] = [],
                           fillers: Bool = true, vocabulary: CustomVocabulary? = nil) -> Result {
        let merged = applyingVocabulary(vocabulary, terms: terms, aliases: aliases)
        let allTerms = merged.terms
        let allAliases = merged.aliases
        let (known, screen) = knownTerms(glossary: allTerms, screen: screenTerms)
        let source = backtrackEnabled
            ? Backtrack.resolve(text, protectedTerms: known + Array(allAliases.keys) + Array(allAliases.values))
            : text
        var t = applyAliases(source, aliases: allAliases)
        if fillers { t = stripFillers(t) }
        t = GermanHybridNumberRepair.repair(t)
        let (collapsed, loops) = collapseLoops(t)
        t = collapsed
        let d = ContextDisambiguator.apply(t, screenTerms: screen)
        let s = TermSnapper.snap(d.text, terms: known, screen: screen, aliases: allAliases)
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

    public static func process(_ text: String, terms: [String] = [], aliases: [String: String] = [:], screenTerms: [String] = [],
                               fillers: Bool = true, vocabulary: CustomVocabulary? = nil) -> String {
        run(text, terms: terms, aliases: aliases, screenTerms: screenTerms, fillers: fillers, vocabulary: vocabulary).text
    }
}

/// Repariert kaputte deutsche Hybrid-Zahlen, die Modelle wie Cohere Nano aus Ziffern und
/// Zahlwörtern mischen („15.8undzwanzig“, „4undzwanzig“, „15.800 achtundzwanzig“, „15tausend“).
/// Zwei deterministische Schichten:
/// 1. Live-Preview-Abgleich: Wenn Apple Speech den Satz während der Aufnahme schon sauber in
///    Ziffern schrieb („15.824“), ersetzt der Treffer mit gleichem Kontext bzw. eindeutigem
///    Ziffern-Präfix das kaputte Token exakt.
/// 2. Ohne Preview (App-Diktat, Mac) werden nur eindeutige Muster repariert; mehrdeutige Hybride
///    wie „15.8undzwanzig“ (15.028 oder 15.828?) bleiben unangetastet.
/// Adressen, URLs und Pfade („info@2hundert.de“) bleiben in beiden Schichten unberührt.
public enum GermanHybridNumberRepair {
    private static let tensWords: [String: Int] = [
        "zwanzig": 20, "dreißig": 30, "dreissig": 30, "vierzig": 40,
        "fünfzig": 50, "fuenfzig": 50, "sechzig": 60, "siebzig": 70,
        "achtzig": 80, "neunzig": 90,
    ]

    private static let onesWords: [String: Int] = [
        "ein": 1, "eins": 1, "zwei": 2, "zwo": 2, "drei": 3, "vier": 4,
        "fünf": 5, "fuenf": 5, "sechs": 6, "sieben": 7, "acht": 8, "neun": 9,
    ]

    /// Ziffer(n) mit optionalem . / , direkt verklebt mit deutschem Zahlwort-Suffix.
    private static let hybridRegex = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_])(\d+(?:[.,]\d+)*)(und)?(zwanzig|dreißig|dreissig|vierzig|fünfzig|fuenfzig|sechzig|siebzig|achtzig|neunzig|hundert|tausend)(?![\p{L}\p{N}_])"#,
        options: [.caseInsensitive])

    private static let previewNumberRegex = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_])\d+(?:[.,]\d+)*(?![\p{L}\p{N}_])"#)

    /// Eindeutig: „15.800 4undzwanzig“ / „15.800 8undzwanzig“ / „15.800 achtundzwanzig“.
    private static let baseAndTensRegex = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(\d{1,3})\.(\d)00[ \t]+(?:([1-9])und|(ein|eins|zwei|zwo|drei|vier|fünf|fuenf|sechs|sieben|acht|neun)und)(zwanzig|dreißig|dreissig|vierzig|fünfzig|fuenfzig|sechzig|siebzig|achtzig|neunzig)(?![\p{L}\p{N}])"#,
        options: [.caseInsensitive])

    /// Eindeutig: „2hundert“ -> 200, „15tausend“ -> 15.000. Nicht in „15.8hundert“ hinein.
    private static let magnitudeRegex = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}.,])(\d+)(hundert|tausend)(?![\p{L}\p{N}])"#,
        options: [.caseInsensitive])

    /// Eindeutig: „8undzwanzig“ -> 28, „4undzwanzig“ -> 24. Nicht in „15.8undzwanzig“ hinein.
    private static let onesAndTensRegex = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}.,])([1-9])und(zwanzig|dreißig|dreissig|vierzig|fünfzig|fuenfzig|sechzig|siebzig|achtzig|neunzig)(?![\p{L}\p{N}])"#,
        options: [.caseInsensitive])

    /// Punkt in einer Domäne oder einem Dateinamen; ein Punkt zwischen Ziffern („15.800“) zählt nicht.
    private static let addressDotRegex = try! NSRegularExpression(
        pattern: #"(?<=\p{L})\.(?=[\p{L}\p{N}])|(?<=\p{N})\.(?=\p{L})"#)

    private struct HybridToken {
        let range: NSRange
        let token: String
        let numeric: String
    }

    private struct NumberCandidate {
        let text: String
        let digits: String
        let before: String?
        let after: String?
    }

    /// Repariert Hybrid-Zahlen; `livePreview` ist der letzte saubere Apple-Live-Text, falls vorhanden.
    public static func repair(_ text: String, livePreview: String? = nil) -> String {
        guard !text.isEmpty else { return text }
        var result = replacing(regex: baseAndTensRegex, in: text) { ns, match in
            let hundreds = ns.substring(with: match.range(at: 1))
            let hundredsDigit = ns.substring(with: match.range(at: 2))
            let base = Int(hundreds + hundredsDigit + "00")
            let tens = tensWords[ns.substring(with: match.range(at: 5)).lowercased()] ?? 0
            let ones: Int
            if match.range(at: 3).location != NSNotFound {
                ones = Int(ns.substring(with: match.range(at: 3))) ?? 0
            } else {
                ones = onesWords[ns.substring(with: match.range(at: 4)).lowercased()] ?? 0
            }
            guard let base, tens > 0, ones > 0 else { return nil }
            return formatGerman(base + tens + ones)
        }
        if let preview = livePreview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            result = applyLivePreview(result, preview: preview)
        }
        result = replacing(regex: magnitudeRegex, in: result) { ns, match in
            let suffix = ns.substring(with: match.range(at: 2)).lowercased()
            let multiplier = suffix == "hundert" ? 100 : 1_000
            guard let value = Int(ns.substring(with: match.range(at: 1))) else { return nil }
            let (scaled, overflow) = value.multipliedReportingOverflow(by: multiplier)
            guard !overflow else { return nil }
            return formatGerman(scaled)
        }
        result = replacing(regex: onesAndTensRegex, in: result) { ns, match in
            guard let ones = Int(ns.substring(with: match.range(at: 1))),
                  let tens = tensWords[ns.substring(with: match.range(at: 2)).lowercased()] else { return nil }
            return formatGerman(tens + ones)
        }
        return result
    }

    // MARK: Live-Preview-Abgleich

    private static func applyLivePreview(_ text: String, preview: String) -> String {
        let ns = text as NSString
        let tokens = hybridTokens(in: text)
        guard !tokens.isEmpty else { return text }
        let candidates = numberCandidates(in: preview)
        guard !candidates.isEmpty else { return text }
        var out = ""
        var cursor = 0
        for token in tokens {
            out += ns.substring(with: NSRange(location: cursor, length: token.range.location - cursor))
            if let replacement = liveReplacement(for: token, in: ns, candidates: candidates) {
                out += replacement
            } else {
                out += token.token
            }
            cursor = token.range.location + token.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }

    private static func liveReplacement(
        for token: HybridToken,
        in ns: NSString,
        candidates: [NumberCandidate]
    ) -> String? {
        let prev = usableContextWord(wordBefore(ns, at: token.range.location))
        let next = usableContextWord(wordAfter(ns, at: token.range.location + token.range.length))
        let tokenDigits = String(token.numeric.filter { $0.isNumber })
        func prefixMatch(_ candidate: NumberCandidate) -> Bool {
            tokenDigits.count >= 3 && candidate.digits.hasPrefix(tokenDigits)
        }
        let both = candidates.filter {
            guard let prev, let next,
                  let before = usableContextWord($0.before),
                  let after = usableContextWord($0.after) else { return false }
            return before == prev && after == next
        }
        if both.count == 1 { return both[0].text }
        if both.count > 1 {
            let withPrefix = both.filter(prefixMatch)
            return withPrefix.count == 1 ? withPrefix[0].text : nil
        }
        let one = candidates.filter { candidate in
            let before = usableContextWord(candidate.before)
            let after = usableContextWord(candidate.after)
            return (prev != nil && before == prev) || (next != nil && after == next)
        }
        if one.count == 1 { return one[0].text }
        if one.count > 1 {
            let withPrefix = one.filter(prefixMatch)
            return withPrefix.count == 1 ? withPrefix[0].text : nil
        }
        // Keine Kontextwörter gemeinsam (z. B. Preview anders geglättet): nur eine eindeutige
        // große Zahl mit passendem Ziffern-Präfix wie 15.8 -> 15.824 / 15.828.
        if tokenDigits.count >= 3 {
            let withPrefix = candidates.filter(prefixMatch)
            if withPrefix.count == 1 { return withPrefix[0].text }
        }
        return nil
    }

    private static func hybridTokens(in text: String) -> [HybridToken] {
        let ns = text as NSString
        return hybridRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).filter {
            !insideAddress(ns, $0.range)
        }.map { match in
            HybridToken(
                range: match.range,
                token: ns.substring(with: match.range),
                numeric: ns.substring(with: match.range(at: 1))
            )
        }
    }

    private static func numberCandidates(in preview: String) -> [NumberCandidate] {
        let ns = preview as NSString
        return previewNumberRegex.matches(in: preview, range: NSRange(location: 0, length: ns.length)).map { match in
            let text = ns.substring(with: match.range)
            return NumberCandidate(
                text: text,
                digits: String(text.filter { $0.isNumber }),
                before: wordBefore(ns, at: match.range.location),
                after: wordAfter(ns, at: match.range.location + match.range.length)
            )
        }
    }

    private static func usableContextWord(_ word: String?) -> String? {
        guard let word, word.count >= 2 else { return nil }
        return word
    }

    /// Das letzte Wortstück vor `location`; eine direkt davorstehende Zahl (etwa „15.800“) ist
    /// kein Kontextwort und liefert nil.
    private static func wordBefore(_ ns: NSString, at location: Int) -> String? {
        guard location > 0 else { return nil }
        let chars = Array(ns.substring(to: location))
        var i = chars.count - 1
        while i >= 0, !chars[i].isLetter, !chars[i].isNumber { i -= 1 }
        guard i >= 0, chars[i].isLetter else { return nil }
        let end = i + 1
        while i >= 0, chars[i].isLetter { i -= 1 }
        return String(chars[(i + 1)..<end]).lowercased()
    }

    /// Das erste Wortstück nach `location`; eine direkt folgende Zahl liefert nil.
    private static func wordAfter(_ ns: NSString, at location: Int) -> String? {
        guard location < ns.length else { return nil }
        let chars = Array(ns.substring(from: location))
        var i = 0
        while i < chars.count, !chars[i].isLetter, !chars[i].isNumber { i += 1 }
        guard i < chars.count, chars[i].isLetter else { return nil }
        let start = i
        while i < chars.count, chars[i].isLetter { i += 1 }
        return String(chars[start..<i]).lowercased()
    }

    // MARK: Helfer

    /// Steckt die Zahl in einer E-Mail-Adresse, URL, einem Pfad, einer Domäne oder einem Dateinamen? Anders als bei
    /// `LocalPostprocess.insideAddress` zählt nur, was außerhalb des Treffers steht („15.800 achtundzwanzig€“ ist keine Adresse).
    /// Gleich wie `number_inside_address` in tell-core-rs.
    private static func insideAddress(_ ns: NSString, _ range: NSRange) -> Bool {
        func isSpace(_ i: Int) -> Bool {
            UnicodeScalar(ns.character(at: i)).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
        }
        let matchEnd = range.location + range.length
        var start = range.location, end = matchEnd
        while start > 0, !isSpace(start - 1) { start -= 1 }
        while end < ns.length, !isSpace(end) { end += 1 }
        let outside = ns.substring(with: NSRange(location: start, length: range.location - start))
            + ns.substring(with: NSRange(location: matchEnd, length: end - matchEnd))
        if outside.contains(where: { $0 == "@" || $0 == "/" || $0 == "\\" }) { return true }
        let token = ns.substring(with: NSRange(location: start, length: end - start))
        return addressDotRegex.matches(in: token, range: NSRange(location: 0, length: end - start)).contains {
            !NSLocationInRange(start + $0.range.location, range)
        }
    }

    private static func replacing(
        regex: NSRegularExpression,
        in text: String,
        replacement: (NSString, NSTextCheckingResult) -> String?
    ) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = 0
        for match in matches {
            guard match.range.location >= cursor else { continue }
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            if !insideAddress(ns, match.range), let value = replacement(ns, match) {
                out += value
            } else {
                out += ns.substring(with: match.range)
            }
            cursor = match.range.location + match.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }

    private static func formatGerman(_ value: Int) -> String {
        let digits = String(value)
        guard digits.count > 3 else { return digits }
        let chars = Array(digits)
        var out = ""
        for (index, char) in chars.enumerated() {
            if index > 0, (chars.count - index) % 3 == 0 { out.append(".") }
            out.append(char)
        }
        return out
    }
}

/// Wertbasierter Parser für gesprochene deutsche Zahlenspannen vor Einheiten
/// („drei Komma fünf Euro“ → „3,50 €“, „zwei hundert Euro“ → „200 €“,
/// „fünfzehn tausend achthundert achtundzwanzig Euro“ → „15.828 €“).
///
/// Invariante: Eine zusammenhängende Zahlenspanne wird entweder vollständig und
/// wertgetreu konvertiert oder bleibt komplett unverändert. Bereits formatierte
/// Zahlen, Marken/Codes (`B2B`, `3D`, `4K`, `iPhone 13`, `8fach`, `80er`) und
/// Artikel („ein paar Minuten“, „eine Minute“) bleiben Zeichen für Zeichen stehen.
///
/// Formatierung:
/// - Ganzzahlen: Tausenderpunkt ab 4 Stellen (1000 → „1.000“, 3500 → „3.500“,
///   15828 → „15.828“), konsistent zu `GermanHybridNumberRepair`.
/// - Dezimalzahlen: Dezimalkomma; bei Euro wird eine einzelne Nachkommastelle
///   auf zwei Stellen ergänzt („drei Komma fünf Euro“ → „3,50 €“), andere
///   Einheiten behalten die gesprochenen Nachkommastellen („2,5 %“, „1,5 Stunden“).
/// - Einheiten: `Prozent` → `%`, `Euro` → `€`, alle anderen behalten die
///   gesprochene Groß-/Kleinschreibung (`Minuten`, `Uhr`, `Meter`, …).
public enum GermanNumberNormalizer {
    private enum Atom: Equatable {
        case unit(Int)      // 0…9
        case teen(Int)      // 10…19
        case ten(Int)       // 20…90
        case hundred
        case thousand
        case und
    }

    private struct WordToken {
        let text: String
        let range: Range<String.Index>
        let lower: String
    }

    private struct ParsedNumber {
        let integer: Int
        let fraction: String?

        func formatted(forUnit unit: String) -> String {
            let integerPart = GermanNumberNormalizer.formatInteger(integer)
            guard let fraction else { return integerPart }
            let digits = (unit == "euro" && fraction.count == 1) ? fraction + "0" : fraction
            return integerPart + "," + digits
        }
    }

    private static let units: Set<String> = [
        "prozent", "euro", "cent", "minuten", "minute", "stunden", "stunde",
        "uhr", "grad", "meter", "kilometer", "kilogramm", "gramm", "sekunden", "sekunde",
    ]

    private static let digitWords: [String: Int] = [
        "null": 0, "ein": 1, "eins": 1, "zwo": 2, "zwei": 2, "drei": 3, "vier": 4,
        "fünf": 5, "fuenf": 5, "sechs": 6, "sieben": 7, "acht": 8, "neun": 9,
    ]

    private static let lexemeTable: [(chars: [Character], atom: Atom)] = {
        let pairs: [(String, Atom)] = [
            ("null", .unit(0)), ("ein", .unit(1)), ("eins", .unit(1)),
            ("zwo", .unit(2)), ("zwei", .unit(2)), ("drei", .unit(3)), ("vier", .unit(4)),
            ("fünf", .unit(5)), ("fuenf", .unit(5)), ("sechs", .unit(6)), ("sieben", .unit(7)),
            ("acht", .unit(8)), ("neun", .unit(9)),
            ("zehn", .teen(10)), ("elf", .teen(11)), ("zwölf", .teen(12)), ("zwoelf", .teen(12)),
            ("dreizehn", .teen(13)), ("vierzehn", .teen(14)),
            ("fünfzehn", .teen(15)), ("fuenfzehn", .teen(15)),
            ("sechzehn", .teen(16)), ("siebzehn", .teen(17)),
            ("achtzehn", .teen(18)), ("neunzehn", .teen(19)),
            ("zwanzig", .ten(20)), ("dreißig", .ten(30)), ("dreissig", .ten(30)),
            ("vierzig", .ten(40)), ("fünfzig", .ten(50)), ("fuenfzig", .ten(50)),
            ("sechzig", .ten(60)), ("siebzig", .ten(70)),
            ("achtzig", .ten(80)), ("neunzig", .ten(90)),
            ("hundert", .hundred), ("tausend", .thousand), ("und", .und),
        ]
        return pairs
            .map { (chars: Array($0.0), atom: $0.1) }
            .sorted { $0.chars.count > $1.chars.count }
    }()

    /// Normalisiert vollständige deutsche Zahlwörter vor einer Einheit.
    public static func normalize(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        let text = LocalPostprocess.collapseRepeatedDigitCommas(input)
        let tokens = tokenize(text)
        guard !tokens.isEmpty else { return text }

        var replacements: [(range: Range<String.Index>, text: String)] = []
        for unitIndex in tokens.indices {
            let unitLower = tokens[unitIndex].lower
            guard units.contains(unitLower) else { continue }
            guard let start = spanStart(before: unitIndex, tokens: tokens, text: text) else { continue }
            let spanTokens = tokens[start..<unitIndex].map(\.lower)
            guard let number = parseNumber(spanTokens) else { continue }
            let unitText: String
            switch unitLower {
            case "prozent": unitText = "%"
            case "euro": unitText = "€"
            default: unitText = tokens[unitIndex].text
            }
            let replacement = number.formatted(forUnit: unitLower) + " " + unitText
            replacements.append((
                range: tokens[start].range.lowerBound..<tokens[unitIndex].range.upperBound,
                text: replacement
            ))
        }
        guard !replacements.isEmpty else { return text }

        var out = ""
        var cursor = text.startIndex
        for replacement in replacements where replacement.range.lowerBound >= cursor {
            out += text[cursor..<replacement.range.lowerBound]
            out += replacement.text
            cursor = replacement.range.upperBound
        }
        out += text[cursor...]
        return out
    }

    // MARK: Tokenisierung & Spannen

    private static func tokenize(_ text: String) -> [WordToken] {
        var result: [WordToken] = []
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character.isLetter || character.isNumber {
                let start = index
                var next = text.index(after: index)
                while next < text.endIndex, text[next].isLetter || text[next].isNumber {
                    next = text.index(after: next)
                }
                let raw = String(text[start..<next])
                result.append(WordToken(
                    text: raw,
                    range: start..<next,
                    lower: raw.precomposedStringWithCanonicalMapping.lowercased()
                ))
                index = next
            } else {
                index = text.index(after: index)
            }
        }
        return result
    }

    private static func gap(from lhs: Int, to rhs: Int, tokens: [WordToken], text: String) -> Substring {
        text[tokens[lhs].range.upperBound..<tokens[rhs].range.lowerBound]
    }

    private static func isHorizontalSpace(_ gap: Substring) -> Bool {
        !gap.isEmpty && gap.allSatisfy { $0.isWhitespace && !$0.isNewline }
    }

    /// Geht von der Einheit rückwärts und sammelt die gesamte zusammenhängende
    /// Zahlenspanne (inklusive `Komma`/`und` nur zwischen Zahlwörtern).
    private static func spanStart(before unitIndex: Int, tokens: [WordToken], text: String) -> Int? {
        var index = unitIndex - 1
        guard index >= 0, isHorizontalSpace(gap(from: index, to: index + 1, tokens: tokens, text: text)) else {
            return nil
        }
        var start = unitIndex
        var sawNumber = false
        while index >= 0 {
            guard isHorizontalSpace(gap(from: index, to: index + 1, tokens: tokens, text: text)) else { break }
            let lower = tokens[index].lower
            if lower == "komma" {
                guard index > 0,
                      isNumberish(tokens[index - 1].lower),
                      isHorizontalSpace(gap(from: index - 1, to: index, tokens: tokens, text: text)) else { break }
                start = index
                index -= 1
                continue
            }
            if lower == "und" {
                guard index > 0, sawNumber,
                      isNumberish(tokens[index - 1].lower),
                      isHorizontalSpace(gap(from: index - 1, to: index, tokens: tokens, text: text)) else { break }
                start = index
                index -= 1
                continue
            }
            guard isNumberish(lower) else { break }
            start = index
            sawNumber = true
            index -= 1
        }
        return sawNumber ? start : nil
    }

    private static func isNumberish(_ lower: String) -> Bool {
        guard let atoms = lexemes(lower), !atoms.isEmpty else { return false }
        if atoms.count == 1, case .und = atoms[0] { return false }
        return true
    }

    // MARK: Wertbasierter Parser

    private static func parseNumber(_ tokens: [String]) -> ParsedNumber? {
        let commas = tokens.indices.filter { tokens[$0] == "komma" }
        if commas.isEmpty {
            guard let integer = parseInteger(tokens) else { return nil }
            return ParsedNumber(integer: integer, fraction: nil)
        }
        guard commas.count == 1 else { return nil }
        let comma = commas[0]
        let left = Array(tokens[..<comma])
        let right = Array(tokens[(comma + 1)...])
        guard !left.isEmpty, !right.isEmpty, let integer = parseInteger(left) else { return nil }
        var fraction = ""
        for token in right {
            guard let digit = digitWords[token] else { return nil }
            fraction.append(String(digit))
        }
        guard !fraction.isEmpty else { return nil }
        return ParsedNumber(integer: integer, fraction: fraction)
    }

    private static func lexemes(_ token: String) -> [Atom]? {
        let chars = Array(token)
        guard !chars.isEmpty, chars.allSatisfy(\.isLetter) else { return nil }
        var atoms: [Atom] = []
        var index = 0
        while index < chars.count {
            var matched: (length: Int, atom: Atom)?
            for entry in lexemeTable {
                let length = entry.chars.count
                guard index + length <= chars.count else { continue }
                if Array(chars[index..<(index + length)]) == entry.chars {
                    matched = (length, entry.atom)
                    break
                }
            }
            guard let matched else { return nil }
            atoms.append(matched.atom)
            index += matched.length
        }
        return atoms
    }

    private static func parseInteger(_ tokens: [String]) -> Int? {
        guard !tokens.isEmpty else { return nil }
        var atoms: [Atom] = []
        for token in tokens {
            guard let lexed = lexemes(token), !lexed.isEmpty else { return nil }
            atoms.append(contentsOf: lexed)
        }
        guard !atoms.isEmpty else { return nil }
        if atoms.count == 1, case .unit(0) = atoms[0] { return 0 }

        var index = 0
        var total = 0
        var hadThousand = false
        if case .thousand = atoms[0] {
            total = 1_000
            index = 1
            hadThousand = true
        } else {
            guard let base = parseBelow1000(atoms, 0) else { return nil }
            index = base.next
            if index < atoms.count, case .thousand = atoms[index] {
                guard base.value > 0 else { return nil }
                total = base.value * 1_000
                index += 1
                hadThousand = true
            } else {
                total = base.value
            }
        }
        if index < atoms.count {
            guard hadThousand,
                  let remainder = parseBelow1000(atoms, index),
                  remainder.next == atoms.count else { return nil }
            total += remainder.value
            index = remainder.next
        }
        guard index == atoms.count, total <= 999_999 else { return nil }
        return total
    }

    private static func parseBelow1000(_ atoms: [Atom], _ start: Int) -> (value: Int, next: Int)? {
        guard start < atoms.count else { return nil }
        if case .hundred = atoms[start] {
            var index = start + 1
            var value = 100
            if index < atoms.count, let remainder = parseBelow100(atoms, index) {
                value += remainder.value
                index = remainder.next
            }
            return (value, index)
        }
        if case .unit(let unit) = atoms[start], unit >= 1,
           start + 1 < atoms.count, case .hundred = atoms[start + 1] {
            var index = start + 2
            var value = unit * 100
            if index < atoms.count, let remainder = parseBelow100(atoms, index) {
                value += remainder.value
                index = remainder.next
            }
            return (value, index)
        }
        return parseBelow100(atoms, start)
    }

    private static func parseBelow100(_ atoms: [Atom], _ start: Int) -> (value: Int, next: Int)? {
        guard start < atoms.count else { return nil }
        if case .unit(let unit) = atoms[start], unit >= 1,
           start + 2 < atoms.count,
           case .und = atoms[start + 1],
           case .ten(let ten) = atoms[start + 2] {
            return (ten + unit, start + 3)
        }
        switch atoms[start] {
        case .unit(let unit) where unit >= 1:
            return (unit, start + 1)
        case .teen(let value):
            return (value, start + 1)
        case .ten(let value):
            return (value, start + 1)
        default:
            return nil
        }
    }

    private static func formatInteger(_ value: Int) -> String {
        let digits = String(value)
        guard digits.count > 3 else { return digits }
        let chars = Array(digits)
        var out = ""
        for (index, char) in chars.enumerated() {
            if index > 0, (chars.count - index) % 3 == 0 { out.append(".") }
            out.append(char)
        }
        return out
    }
}
