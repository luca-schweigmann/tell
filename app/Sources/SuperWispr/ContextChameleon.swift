import Foundation
import TellCore

/// Kontext-Chamäleon: dieselben gesprochenen Wörter, je Ziel die passende Form. Feste Schalter statt Prompt, unter 1 ms,
/// deterministisch. Geändert werden nur Satzzeichen, Zeilenumbrüche und ausdrücklich gesprochene Form-Befehle
/// („neue Zeile“, „erstens … zweitens“, „Überschrift“) – nie ein Inhaltswort (0 WER-Verlust, Selftest prüft das).
enum StyleProfile: String, CaseIterable, Sendable {
    /// unbekannte App, mehrzeiliges Feld: unverändert
    case standard
    /// Slack, WhatsApp, iMessage …: einzelner Satz ohne Schlusspunkt, Absatz nur auf „neue Zeile“
    case chat
    /// Mail: Anrede und Gruß auf eigener Zeile, wenn gesprochen
    case mail
    /// Cursor, T3 Code, Xcode: unverändert (Bezeichner kommen aus Glossar und Bildschirm)
    case code
    /// Terminal: roh, kein Schlusspunkt
    case terminal
    /// Obsidian, Notizen, Notion: „erstens, zweitens“ wird Liste, „Überschrift X“ wird Markdown-Überschrift
    case notes
    /// Einzeiliges Feld (Suche, URL-Leiste, Betreff): kein Zeilenumbruch, kein Schlusspunkt
    case singleLine

    /// Wort im Verlauf und in der Pille, wenn die Form etwas geändert hat
    var title: String {
        switch self {
        case .standard: return "Standard"
        case .chat: return "Chat"
        case .mail: return "Mail"
        case .code: return "Code"
        case .terminal: return "Terminal"
        case .notes: return "Notiz"
        case .singleLine: return "Einzeilig"
        }
    }

    /// Kurze Zeile in der Pille nach dem Einfügen (nur wenn sich wirklich etwas geändert hat)
    var pillLabel: String {
        switch self {
        case .chat: return "Als Chat-Zeile"
        case .mail: return "Als Mail gesetzt"
        case .terminal: return "Roh fürs Terminal"
        case .notes: return "Als Notiz gesetzt"
        case .singleLine: return "Einzeilig, ohne Punkt"
        case .standard, .code: return "Eingefügt"
        }
    }
}

enum ContextChameleon {
    /// Feldform schlägt App: ein einzeiliges Feld bleibt einzeilig, auch in Mail (Betreff) oder Slack (Suche).
    static func profile(mode: Mode, bundleID: String?, singleLineField: Bool?) -> StyleProfile {
        if singleLineField == true { return .singleLine }
        if ModeTable.isTerminal(bundleID) { return .terminal }
        switch mode {
        case .chat: return .chat
        case .email: return .mail
        case .code: return .code
        case .notes: return .notes
        case .default: return .standard
        }
    }

    static func apply(_ text: String, _ p: StyleProfile) -> String {
        guard !text.isEmpty else { return text }
        switch p {
        case .standard, .code:
            return text
        case .chat:
            return dropFinalPeriodIfSingleSentence(lineCommands(text))
        case .terminal:
            return dropFinalPeriodIfSingleSentence(text)
        case .singleLine:
            let flat = text.replacingOccurrences(of: #"\s*\n+\s*"#, with: " ", options: .regularExpression)
            return dropFinalPeriodIfSingleSentence(flat.trimmingCharacters(in: .whitespaces))
        case .mail:
            return mailLayout(lineCommands(text))
        case .notes:
            return notesLayout(lineCommands(text))
        }
    }

    // MARK: Bausteine

    /// Ein Satz ohne inneres Satzende: Schlusspunkt weg. „…“, „?“ und „!“ bleiben, Abkürzungen („z. B.“) auch.
    static func dropFinalPeriodIfSingleSentence(_ t: String) -> String {
        let s = t.trimmingCharacters(in: .whitespaces)
        guard s.hasSuffix("."), !s.hasSuffix(".."), !s.hasSuffix("…") else { return t }
        let body = String(s.dropLast())
        // inneres Satzende (Punkt/!/? gefolgt von Leerraum und Großbuchstabe) oder Zeilenumbruch: mehrere Sätze
        if body.range(of: #"[.!?]\s+\p{Lu}"#, options: .regularExpression) != nil || body.contains("\n") { return t }
        // Abkürzung am Ende („usw.“, „z. B.“, „ca.“): Punkt gehört zum Wort
        if let last = body.split(separator: " ").last, abbreviations.contains(String(last).lowercased() + ".") { return t }
        return body
    }

    private static let abbreviations: Set<String> = ["usw.", "bzw.", "ca.", "etc.", "z.", "b.", "d.", "h.", "ggf.", "inkl.", "evtl.", "vgl.", "nr.", "dr.", "str."]

    /// „neue Zeile“ → Zeilenumbruch, „neuer Absatz“ → Leerzeile. Satzzeichen, die der Polierer davor gesetzt hat, fallen weg.
    static func lineCommands(_ t: String) -> String {
        guard t.range(of: #"(?i)\bneue[rn]?\s+(zeile|absatz)\b"#, options: .regularExpression) != nil else { return t }
        var out = t
        out = replace(out, #"(?i)[,;]?\s*\bneue[rn]?\s+absatz\b[.,:;]?\s*"#, "\n\n")
        out = replace(out, #"(?i)[,;]?\s*\bneue\s+zeile\b[.,:;]?\s*"#, "\n")
        // Großschreibung nach dem Umbruch (Satzanfang)
        out = capitalizeAfterNewlines(out)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let greeting = #"^((?:hallo|hi|hey|moin|servus|liebe[rs]?|sehr\s+geehrte[rs]?|guten\s+(?:morgen|tag|abend)|dear|hello)\b[^,.!?\n]{0,40}),\s+"#
    /// Grußformel nur als eigener Satz am Ende („… Zahlen. Viele Grüße, Luca.“), nie mitten im Satz („Sag ihm schöne Grüße.“)
    private static let signOff = #"([.!?])\s+((?:viele|liebe|beste|schöne|herzliche|freundliche|sonnige)\s+grüße|mit\s+freundlichen\s+grüßen|grüße|lg|vg|best|cheers|bis\s+bald)\b,?\s*(\p{Lu}[\p{L}\-]*(?:\s+\p{Lu}[\p{L}\-]*)?)?[.!]?$"#

    /// Anrede auf eigene Zeile (mit Leerzeile), Grußformel und Name auf eigene Zeilen. Nur wenn gesprochen.
    static func mailLayout(_ t: String) -> String {
        var out = t
        if let re = try? NSRegularExpression(pattern: greeting, options: [.caseInsensitive]),
           let m = re.firstMatch(in: out, range: NSRange(location: 0, length: (out as NSString).length)) {
            let ns = out as NSString
            let head = ns.substring(with: m.range(at: 1))
            var rest = ns.substring(from: m.range.location + m.range.length)
            rest = rest.prefix(1).uppercased() + rest.dropFirst()
            out = head + ",\n\n" + rest
        }
        if let re = try? NSRegularExpression(pattern: signOff, options: [.caseInsensitive]),
           let m = re.firstMatch(in: out, range: NSRange(location: 0, length: (out as NSString).length)), m.range.location > 0 {
            let ns = out as NSString
            let ending = ns.substring(to: m.range(at: 1).location + m.range(at: 1).length).trimmingCharacters(in: .whitespaces)
            var formula = ns.substring(with: m.range(at: 2))
            formula = formula.prefix(1).uppercased() + formula.dropFirst()
            let name = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)) : nil
            out = ending + "\n\n" + formula + (name.map { "\n" + $0 } ?? "")
        }
        return out
    }

    private static let ordinals = ["erstens", "zweitens", "drittens", "viertens", "fünftens", "sechstens", "siebtens", "achtens", "neuntens", "zehntens"]

    /// „Überschrift Wochenplan.“ → „# Wochenplan“. „Erstens A, zweitens B …“ → nummerierte Liste (ab zwei Punkten).
    static func notesLayout(_ t: String) -> String {
        var out = t
        if let re = try? NSRegularExpression(pattern: #"^(?:überschrift)[:,]?\s+([^\n.:!?]+)[.:!?]?\s*"#, options: [.caseInsensitive]),
           let m = re.firstMatch(in: out, range: NSRange(location: 0, length: (out as NSString).length)) {
            let ns = out as NSString
            var title = ns.substring(with: m.range(at: 1))
            title = title.prefix(1).uppercased() + title.dropFirst()
            let rest = ns.substring(from: m.range.location + m.range.length).trimmingCharacters(in: .whitespacesAndNewlines)
            out = "# " + title + (rest.isEmpty ? "" : "\n" + rest)
        }
        return numberedList(out)
    }

    static func numberedList(_ t: String) -> String {
        let ns = t as NSString
        var hits: [NSRange] = []
        var next = 0
        for (n, word) in ordinals.enumerated() {
            guard let re = try? NSRegularExpression(pattern: #"(?i)\b"# + word + #"\b[,:]?\s*"#) else { break }
            let from = n == 0 ? 0 : (hits.last.map { $0.location + $0.length } ?? 0)
            guard from < ns.length, let m = re.firstMatch(in: t, range: NSRange(location: from, length: ns.length - from)) else { break }
            hits.append(m.range)
            next = n + 1
        }
        guard next >= 2 else { return t }
        var items: [String] = []
        for (i, r) in hits.enumerated() {
            let start = r.location + r.length
            let end = i + 1 < hits.count ? hits[i + 1].location : ns.length
            var item = ns.substring(with: NSRange(location: start, length: max(0, end - start)))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
            if item.hasSuffix("."), !item.hasSuffix("..") { item.removeLast() }
            item = item.prefix(1).uppercased() + item.dropFirst()
            items.append("\(i + 1). \(item)")
        }
        var intro = ns.substring(to: hits[0].location).trimmingCharacters(in: .whitespacesAndNewlines)
        if !intro.isEmpty, let last = intro.last, ",;".contains(last) { intro.removeLast() }
        let headingIntro = intro.split(separator: "\n").last?.hasPrefix("#") ?? false
        if !intro.isEmpty, !headingIntro, let last = intro.last, !":.!?\n".contains(last) { intro += ":" }
        return (intro.isEmpty ? "" : intro + "\n") + items.joined(separator: "\n")
    }

    // MARK: Hilfen

    private static func replace(_ s: String, _ pattern: String, _ with: String) -> String {
        s.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
    }

    private static func capitalizeAfterNewlines(_ s: String) -> String {
        var out = ""
        var upNext = false
        for ch in s {
            if ch == "\n" { upNext = true; out.append(ch); continue }
            if upNext, ch.isLetter { out += String(ch).uppercased(); upNext = false; continue }
            if !ch.isWhitespace { upNext = false }
            out.append(ch)
        }
        return out
    }

    /// Inhaltswörter (klein, ohne Satzzeichen): Grundlage des 0-WER-Beweises im Selftest.
    static func contentWords(_ s: String) -> [String] {
        let commands: Set<String> = Set(ordinals + ["überschrift"])
        var words = SnippetEngine.tokens(s).map(\.word)
        // Form-Befehle zählen nicht als Inhalt
        var out: [String] = []
        var i = 0
        while i < words.count {
            let w = words[i]
            if ["neue", "neuer", "neuen"].contains(w), i + 1 < words.count, ["zeile", "absatz"].contains(words[i + 1]) { i += 2; continue }
            if commands.contains(w) { i += 1; continue }
            if Int(w) != nil { i += 1; continue }   // „1.“ der Liste (Zahlen zählen auf beiden Seiten nicht)
            out.append(w); i += 1
        }
        words = out
        return words
    }
}
