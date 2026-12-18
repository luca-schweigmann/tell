import Foundation
import TellShared

/// Deterministic, zero-network, SQLite-free TellCore postprocessing for iOS dictations
/// (both in-app and in-keyboard):
/// 1. `TellCore.LocalPostprocess` (German fillers `ähm`/`äh`, stutter-loop collapse ≥4×,
///    context disambiguation, glossary aliases & exact term casing, punctuation spacing).
/// 2. German spoken punctuation & number formatting (`Punkt`, `Komma`, `Fragezeichen`,
///    `Ausrufezeichen`, `Neuer Absatz`, `Neue Zeile`, German number + unit normalization).
/// 3. `TellSnippetBook` expansion (triggers → multi-line or formatted replacement text).
nonisolated enum TellPostprocessor {
    private struct SpokenRule {
        let trigger: String
        let regex: NSRegularExpression
        let replacement: String
    }

    private static let germanLineBreakRules: [SpokenRule] = [
        SpokenRule(trigger: "absatz", regex: try! NSRegularExpression(pattern: #"(?i)(?:^|\s+)neuer\s+absatz(?:\s*[.,;:!?])?(?=\s|$)"#), replacement: "\n\n"),
        SpokenRule(trigger: "zeile", regex: try! NSRegularExpression(pattern: #"(?i)(?:^|\s+)neue\s+zeile(?:\s*[.,;:!?])?(?=\s|$)"#), replacement: "\n"),
    ]

    private static let germanSpokenPunctuationRules: [SpokenRule] = [
        SpokenRule(trigger: "fragezeichen", regex: try! NSRegularExpression(pattern: #"(?i)\s+fragezeichen(?=\s|[.,!?]|$)"#), replacement: "?"),
        SpokenRule(trigger: "ausrufezeichen", regex: try! NSRegularExpression(pattern: #"(?i)\s+ausrufezeichen(?=\s|[.,!?]|$)"#), replacement: "!"),
        SpokenRule(trigger: "doppelpunkt", regex: try! NSRegularExpression(pattern: #"(?i)\s+doppelpunkt(?=\s|[.,!?]|$)"#), replacement: ":"),
        SpokenRule(trigger: "semikolon", regex: try! NSRegularExpression(pattern: #"(?i)\s+semikolon(?=\s|[.,!?]|$)"#), replacement: ";"),
        SpokenRule(trigger: "komma", regex: try! NSRegularExpression(pattern: #"(?i)\s+komma(?=\s|$)"#), replacement: ","),
    ]

    private static let newlineSpacesRegex = try! NSRegularExpression(pattern: #"[ \t]*\n[ \t]*"#)
    private static let extraNewlinesRegex = try! NSRegularExpression(pattern: #"\n{3,}"#)

    static func isGerman(_ language: String) -> Bool {
        Locale(identifier: language).language.languageCode?.identifier == "de"
    }

    /// Stage 1 (pre-formatter): TellCore deterministic cleanup — fillers, stutter loops,
    /// context disambiguation, aliases, exact term casing, and German spoken punctuation/numbers.
    /// The last four follow their switches (Erweitert › „Von dir geändert“).
    static func preFormat(
        _ text: String,
        language: String,
        terms: [String] = [],
        aliases: [String: String] = [:],
        trimsFillers: Bool = true,
        numbers: Bool = true,
        lineBreaks: Bool = true,
        punctuation: Bool = true,
        livePreview: String? = nil
    ) -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        // `LocalPostprocess.process` already repairs hybrid German numbers and strips fillers;
        // only the live-preview match needs a second pass, and only when a preview exists.
        var result = LocalPostprocess.process(text, terms: terms, aliases: aliases, fillers: trimsFillers)
        if isGerman(language) {
            if let livePreview {
                result = GermanHybridNumberRepair.repair(result, livePreview: livePreview)
            }
            if numbers { result = applyGermanNumbers(result) }
            let rules = (lineBreaks ? germanLineBreakRules : []) + (punctuation ? germanSpokenPunctuationRules : [])
            if !rules.isEmpty { result = applyGermanSpoken(rules, to: result) }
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
        snippets: [TellSnippet] = [],
        livePreview: String? = nil
    ) -> String {
        let pre = preFormat(text, language: language, terms: terms, aliases: aliases, livePreview: livePreview)
        return postFormat(pre, terms: terms, aliases: aliases, snippets: snippets)
    }

    private static func applyGermanSpoken(_ rules: [SpokenRule], to text: String) -> String {
        var out = text
        var lowered = out.lowercased()
        for rule in rules where lowered.contains(rule.trigger) {
            let ns = out as NSString
            let range = NSRange(location: 0, length: ns.length)
            out = rule.regex.stringByReplacingMatches(in: out, range: range, withTemplate: rule.replacement)
            lowered = out.lowercased()
        }
        // Clean stray spaces around newlines and collapse blank-line runs.
        if out.contains("\n") {
            out = newlineSpacesRegex.stringByReplacingMatches(
                in: out, range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "\n"
            )
            out = extraNewlinesRegex.stringByReplacingMatches(
                in: out, range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "\n\n"
            )
        }
        return out
    }

    /// Konvertiert vollständige deutsche Zahlenspannen vor Einheiten wertbasiert
    /// („drei Komma fünf Euro“ → „3,50 €“, „zwei hundert Euro“ → „200 €“).
    /// Läuft vor den gesprochenen Satzzeichen, damit das `Komma` in Dezimalzahlen
    /// als Dezimalkomma erkannt und nicht zuerst zu `, ` wird.
    static func applyGermanNumbers(_ text: String) -> String {
        GermanNumberNormalizer.normalize(text)
    }
}
