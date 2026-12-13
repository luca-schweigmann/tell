import Foundation

/// Eindeutige Rücknahmen im Diktat. Es gibt absichtlich kein Muster für einen
/// beliebigen linken Satzteil. Nur eng begrenzte, typgleiche Angaben oder
/// wiederholte, inhaltsarme Satzanfänge können verschwinden.
enum Backtrack {
    private static let day = "(?:Montag|Dienstag|Mittwoch|Donnerstag|Freitag|Samstag|Sonntag)"
    private static let marker = #"(?:[ \t]*[,–—][ \t]*|[ \t]+)(?:(?:ähm?|öhm|uhm)[, ]+[ \t]*)?(?:nee|nein|ach nee|sorry|korrektur)[,:]?[ \t]+"#
    private static let weekday = try! NSRegularExpression(
        pattern: #"(?<!\S)("# + day + ")" + marker + #"(?:lieber[ \t]+)?(?:(am|ab|bis|für|auf)[ \t]+)?("# + day + #")(?=$|\s|[,!?.](?:\s|$))"#,
        options: .caseInsensitive)
    private static let restart = try! NSRegularExpression(
        pattern: #"(?:^|(?<=\n)|(?<=[.!?]) +)(?<old>(?<start>mach|schreib|nimm|öffne|starte|check|update|deploy|ich möchte|ich will|wir wollen|wir sollten|kannst du|bitte mach)"#
            + #"(?<object> das)?"# + marker + #")\k<start>[ \t]+(?<preference>lieber[ \t]+|doch[ \t]+)?\p{L}"#,
        options: .caseInsensitive)

    private static let contrastWords: Set<String> = [
        "ja", "geht", "passt", "schon", "auch", "vielleicht", "nicht", "eher", "besser", "gern",
        "gerne", "nein", "doch", "okay", "gut", "klar", "eventuell"
    ]

    // „12, nein 13“ ist ohne weiteren Beleg zu riskant. Für diese neuen
    // Klassen müssen Trennzeichen und eindeutiger Marker gemeinsam vorliegen.
    private static let sentenceBlockers = ContentGuard.negations.union(contrastWords).union([
        "aber", "sondern", "außer", "statt", "weder", "noch", "oder", "nichts", "nur", "dagegen", "keines", "keinesfalls"
    ])
    private static let correction = #"[ \t]*[,–—][ \t]*(?i:nee|sorry|korrektur)[,:]?[ \t]+"#
    private static let hour = #"(?:[01]?[0-9]|2[0-3])(?::[0-5][0-9])?[ \t]+(?i:Uhr)"#
    private static let number = #"(?i:null|eins|zwei|drei|vier|fünf|sechs|sieben|acht|neun|zehn|elf|zwölf|dreizehn|vierzehn|fünfzehn|sechzehn|siebzehn|achtzehn|neunzehn|zwanzig)"#
    private static let destination = #"\p{Lu}\p{Ll}{2,23}"#
    private static let typed = try! NSRegularExpression(pattern:
        #"(?<!\S)(?:"# +
        hour + correction + #"(?<newTime>"# + hour + ")" +
        "|" + number + correction + "(?<newWord>" + number + ")" +
        #"|[0-9]{1,3}"# + correction + #"(?<newDigit>[0-9]{1,3})"# +
        #"|(?<prep>[Aa]n|[Ii]n)[ \t]+(?<old>"# + destination + ")" + correction +
        #"(?<newTarget>(?i:\k<prep>)[ \t]+(?<new>"# + destination + "))"
        + #")(?=$|\s|[,!?.](?:\s|$))"#)

    private static func typedRemoval(_ text: String, _ match: NSTextCheckingResult) -> NSRange? {
        let ns = text as NSString
        let prefix = ns.substring(to: match.range.location)
        let tail = ns.substring(from: NSMaxRange(match.range))
        let left = prefix.reversed().prefix { !".!?".contains($0) }.reversed()
        let right = tail.prefix { !".!?".contains($0) }
        let words = (String(left) + " " + right).lowercased().split { !$0.isLetter }
        guard !words.contains(where: { sentenceBlockers.contains(String($0)) }),
              left.split(whereSeparator: \.isWhitespace).last?.contains(where: \.isNumber) != true else { return nil }

        let target = match.range(withName: "newTarget")
        let start: Int
        if target.location != NSNotFound {
            let group = ns.substring(with: match.range(withName: "prep")).lowercased() == "an"
                ? ContextEntities.givenNames : ContextEntities.apps
            let old = ns.substring(with: match.range(withName: "old"))
            let new = ns.substring(with: match.range(withName: "new"))
            guard old != new, group.contains(old), group.contains(new) else { return nil }
            start = target.location
        } else if match.range(withName: "newTime").location != NSNotFound {
            start = match.range(withName: "newTime").location
        } else {
            // Keine Teilangaben (Datum, Bereich, Dezimalzahl, Uhrzeit oder Betrag).
            let next = right.split { !$0.isLetter }.first?.lowercased()
            guard !["uhr", "euro", "cent", "dollar", "prozent", "bis"].contains(next ?? ""),
                  !right.contains(where: { $0.isNumber || "€$%".contains($0) }) else { return nil }
            start = min(match.range(withName: "newWord").location, match.range(withName: "newDigit").location)
        }
        return NSRange(location: match.range.location, length: start - match.range.location)
    }

    static func resolve(_ text: String, protectedTerms: [String]) -> String {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard ContentGuard.correctionMarkers.numberOfMatches(in: text, range: full) == 1 else { return text }
        let remove: NSRange
        if let m = weekday.firstMatch(in: text, range: full) {
            let prefix = ns.substring(to: m.range.location)
            let context = prefix.suffix(100).lowercased().split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last ?? ""
            let before = context.split(whereSeparator: \.isWhitespace).suffix(4)
            let previous = before.last.map(String.init) ?? ""
            guard !before.contains(where: { ContentGuard.negations.contains(String($0)) }),
                  !["außer", "herr", "frau", "familie", "dr", "team"].contains(previous),
                  !previous.contains(where: \.isNumber) else { return text }
            let prep = m.range(at: 2)
            if prep.location != NSNotFound, ns.substring(with: prep).lowercased() != previous { return text }
            let betweenStart = m.range(at: 1).location + m.range(at: 1).length
            let between = ns.substring(with: NSRange(location: betweenStart, length: m.range(at: 3).location - betweenStart))
                .trimmingCharacters(in: .whitespaces)
            let sepBeforeMarker = between.first.map { ",–—-".contains($0) } ?? false
            let commaAfterMarker = between.contains(",")
            let tail = ns.substring(from: m.range.location + m.range.length).trimmingCharacters(in: .whitespacesAndNewlines)
            let continuesSentence = tail.first.map { !".!?".contains($0) } ?? false
            let nextWord = continuesSentence
                ? String(tail.drop(while: { ",–—-".contains($0) || $0.isWhitespace }).prefix(while: \.isLetter)).lowercased()
                : ""
            guard (sepBeforeMarker || !commaAfterMarker || !continuesSentence), !contrastWords.contains(nextWord) else { return text }
            remove = NSRange(location: m.range.location, length: m.range(at: 3).location - m.range.location)
        } else if let m = restart.firstMatch(in: text, range: full) {
            if m.range(withName: "object").location != NSNotFound {
                guard ns.substring(with: m.range(withName: "start")).lowercased() == "mach",
                      m.range(withName: "preference").location != NSNotFound else { return text }
            }
            remove = m.range(withName: "old")
        } else if let m = typed.firstMatch(in: text, range: full), let range = typedRemoval(text, m) {
            remove = range
        } else {
            return text
        }
        let removed = ns.substring(with: remove).lowercased()
        let words = Set(removed.split { !$0.isLetter }.map(String.init))
        let numbers = Set(removed.split { !$0.isNumber }.map(String.init))
        guard words.isDisjoint(with: ContentGuard.negations) else { return text }
        let initials = Set(words.union(numbers).compactMap { $0.unicodeScalars.first })
        for term in protectedTerms {
            let scalars = term.lowercased().unicodeScalars
            // Keine Tokenlisten für die gesamte Glossar-/Alias-Tabelle anlegen.
            var i = scalars.startIndex
            while i < scalars.endIndex {
                let first = scalars[i]
                let start = i
                scalars.formIndex(after: &i)
                if TextKit.isAlpha(first) {
                    while i < scalars.endIndex, TextKit.isAlpha(scalars[i]) { scalars.formIndex(after: &i) }
                    if initials.contains(first), words.contains(String(scalars[start..<i])) { return text }
                } else if TextKit.isNumeric(first) {
                    // „14“ und „14 Uhr“ schützen, aber nicht die Ziffern in „Projekt14“.
                    while i < scalars.endIndex, TextKit.isNumeric(scalars[i]) { scalars.formIndex(after: &i) }
                    if initials.contains(first),
                       start == scalars.startIndex || !TextKit.isAlpha(scalars[scalars.index(before: start)]),
                       i == scalars.endIndex || !TextKit.isAlpha(scalars[i]),
                       numbers.contains(String(scalars[start..<i])) { return text }
                }
            }
        }
        var result = ns.replacingCharacters(in: remove, with: "")
        if ns.substring(with: remove).first?.isUppercase == true,
           let start = Range(NSRange(location: remove.location, length: 1), in: result),
           result[start].first?.isLowercase == true {
            result.replaceSubrange(start, with: result[start].uppercased())
        }
        return ContentGuard.guardViolation(raw: text, polished: result) == nil ? result : text
    }
}
