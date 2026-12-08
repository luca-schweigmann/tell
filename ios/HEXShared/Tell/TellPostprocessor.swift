import Foundation
import TellCore

/// Deterministic, zero-network, SQLite-free TellCore postprocessing for iOS dictations
/// (both in-app and in-keyboard):
/// 1. `TellCore.LocalPostprocess` (German fillers `ähm`/`äh`, stutter-loop collapse ≥4×,
///    context disambiguation, glossary aliases & exact term casing, punctuation spacing).
/// 2. German spoken punctuation & number formatting (`Punkt`, `Komma`, `Fragezeichen`,
///    `Ausrufezeichen`, `Neuer Absatz`, `Neue Zeile`, German number + unit normalization).
/// 3. `TellSnippetBook` expansion (triggers → multi-line or formatted replacement text).
nonisolated enum TellPostprocessor {
    private static let germanSpokenPunctuationRules: [(regex: NSRegularExpression, replacement: String, trimsPrecedingSpace: Bool)] = [
        (try! NSRegularExpression(pattern: #"(?i)(?:^|\s+)neuer\s+absatz(?:\s*[.,;:!?])?(?=\s|$)"#), "\n\n", true),
        (try! NSRegularExpression(pattern: #"(?i)(?:^|\s+)neue\s+zeile(?:\s*[.,;:!?])?(?=\s|$)"#), "\n", true),
        (try! NSRegularExpression(pattern: #"(?i)\s+fragezeichen(?=\s|[.,!?]|$)"#), "?", true),
        (try! NSRegularExpression(pattern: #"(?i)\s+ausrufezeichen(?=\s|[.,!?]|$)"#), "!", true),
        (try! NSRegularExpression(pattern: #"(?i)\s+doppelpunkt(?=\s|[.,!?]|$)"#), ":", true),
        (try! NSRegularExpression(pattern: #"(?i)\s+semikolon(?=\s|[.,!?]|$)"#), ";", true),
        (try! NSRegularExpression(pattern: #"(?i)\s+komma(?=\s|$)"#), ",", true),
    ]

    private static let germanNumberWords: [String: String] = [
        "null": "0", "eins": "1", "zwei": "2", "zwo": "2", "drei": "3", "vier": "4",
        "fünf": "5", "sechs": "6", "sieben": "7", "acht": "8", "neun": "9",
        "zehn": "10", "elf": "11", "zwölf": "12", "dreizehn": "13", "vierzehn": "14",
        "fünfzehn": "15", "sechzehn": "16", "siebzehn": "17", "achtzehn": "18", "neunzehn": "19",
        "zwanzig": "20", "dreißig": "30", "vierzig": "40", "fünfzig": "50",
        "sechzig": "60", "siebzig": "70", "achtzig": "80", "neunzig": "90",
        "hundert": "100", "tausend": "1000",
    ]

    private static let germanUnitNumberRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(null|eins|zwei|zwo|drei|vier|fünf|sechs|sieben|acht|neun|zehn|elf|zwölf|dreizehn|vierzehn|fünfzehn|sechzehn|siebzehn|achtzehn|neunzehn|zwanzig|dreißig|vierzig|fünfzig|sechzig|siebzig|achtzig|neunzig|hundert|tausend)\s+(prozent|euro|minuten|minute|stunden|stunde|uhr|grad|meter|kilometer|kilogramm|gramm)\b"#
    )

    static func isGerman(_ language: String) -> Bool {
        Locale(identifier: language).language.languageCode?.identifier == "de"
    }

    /// Stage 1 (pre-formatter): TellCore deterministic cleanup — fillers, stutter loops,
    /// context disambiguation, aliases, exact term casing, and German spoken punctuation/numbers.
    static func preFormat(
        _ text: String,
        language: String,
        terms: [String] = [],
        aliases: [String: String] = [:]
    ) -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        var result = LocalPostprocess.process(text, terms: terms, aliases: aliases)
        if isGerman(language) {
            result = applyGermanNumbers(result)
            result = applyGermanSpokenPunctuation(result)
        }
        return result
    }

    /// Stage 2 (post-formatter): Snippet expansion + final glossary casing guarantee.
    /// Running snippets after `TranscriptFormatter` keeps multi-line snippets and exact casing intact.
    static func postFormat(
        _ text: String,
        terms: [String] = [],
        aliases: [String: String] = [:],
        snippets: [TellSnippet] = []
    ) -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        var result = text
        if !snippets.isEmpty {
            result = TellSnippetBook(snippets: snippets).expand(in: result)
        }
        if !terms.isEmpty || !aliases.isEmpty {
            result = LocalPostprocess.snapTerms(result, terms: terms, aliases: aliases)
        }
        return result
    }

    /// Full one-shot convenience wrapper (used by tests and standalone postprocessing).
    static func process(
        _ text: String,
        language: String = "de-DE",
        terms: [String] = [],
        aliases: [String: String] = [:],
        snippets: [TellSnippet] = []
    ) -> String {
        let pre = preFormat(text, language: language, terms: terms, aliases: aliases)
        return postFormat(pre, terms: terms, aliases: aliases, snippets: snippets)
    }

    static func applyGermanSpokenPunctuation(_ text: String) -> String {
        var out = text
        for rule in germanSpokenPunctuationRules {
            let ns = out as NSString
            let range = NSRange(location: 0, length: ns.length)
            out = rule.regex.stringByReplacingMatches(in: out, range: range, withTemplate: rule.replacement)
        }
        // Clean stray spaces around newlines and punctuation after spoken commands.
        out = out.replacingOccurrences(of: #"[ \t]*\n[ \t]*"#, with: "\n", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return LocalPostprocess.stripFillers(out)
    }

    static func applyGermanNumbers(_ text: String) -> String {
        let ns = text as NSString
        let matches = germanUnitNumberRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var out = ""
        var cursor = 0
        for match in matches {
            let word = ns.substring(with: match.range(at: 1)).lowercased()
            let unit = ns.substring(with: match.range(at: 2))
            guard let digits = germanNumberWords[word] else { continue }
            let formattedUnit: String
            switch unit.lowercased() {
            case "prozent": formattedUnit = "%"
            case "euro": formattedUnit = "€"
            default: formattedUnit = unit
            }
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            out += "\(digits) \(formattedUnit)"
            cursor = match.range.location + match.range.length
        }
        return out + ns.substring(from: cursor)
    }
}
