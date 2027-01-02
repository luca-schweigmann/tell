import Foundation
import TellCore

/// Exakter Textbeleg für eine Aussage: Zitat-Span aus genau einem Segment, mit Zeit und Sprecher.
public struct Evidence: Codable, Sendable, Hashable {
    public var segmentId: String
    /// Wörtlicher Ausschnitt aus `segment.text`
    public var quote: String
    public var t0: Double
    public var t1: Double
    public var speakerId: String

    public init(segmentId: String, quote: String, t0: Double, t1: Double, speakerId: String) {
        self.segmentId = segmentId; self.quote = quote; self.t0 = t0; self.t1 = t1; self.speakerId = speakerId
    }

    public init(segment: TranscriptSegment, quote: String) {
        self.init(segmentId: segment.id, quote: quote, t0: segment.t0, t1: segment.t1, speakerId: segment.attribution.speakerId)
    }
}

/// Eine extrahierte Aussage (Fakt, Entscheidung, To-do) mit Belegen. Quelle ist entweder das Transkript oder Lucas Notiz.
public struct EvidencedClaim: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case fact, decision, todo }
    public enum Origin: Codable, Sendable, Hashable {
        case transcript
        /// Von Luca selbst getippt: Zahlen darin sind Nutzerquelle und bleiben, wie sie sind
        case userNote(noteId: String)
    }

    public var text: String
    public var kind: Kind
    public var origin: Origin
    public var evidence: [Evidence]
    /// Wenn die Aussage einer Person zugeschrieben wird („Lena sagt …“), muss ein Beleg von ihr stammen
    public var speakerId: String?

    public init(text: String, kind: Kind, origin: Origin = .transcript, evidence: [Evidence], speakerId: String? = nil) {
        self.text = text; self.kind = kind; self.origin = origin; self.evidence = evidence; self.speakerId = speakerId
    }
}

/// Prüft jede Aussage gegen ihren Beleg, nicht nur „steht die Zahl irgendwo im Fenster“.
/// Für jede Zahl der Aussage muss es im Zitat eine Klausel geben mit: gleichem Wert, gleicher Einheit, gemeinsamem
/// Bezugswort (Claim-Binding), gleicher Verneinung und ohne spätere Selbstkorrektur. Beispiel: Aus „15 Euro geplant,
/// 50 Euro beschlossen“ besteht „Beschluss: 50 Euro“, „Beschluss: 15 Euro“ fällt durch (15 steht in der Klausel „geplant“).
public enum NumberGuard {
    public enum Violation: Sendable, Equatable, CustomStringConvertible {
        case missingEvidence
        case unknownSegment(String)
        case quoteNotInSegment(String)
        case quoteOutsideSegmentTime(String)
        case speakerMismatch(String)
        case numberNotInEvidence(String)
        case unitMismatch(String)
        case claimBinding(String)
        case negationMismatch(String)
        case superseded(String)
        case numberNotInNote(String)

        public var description: String {
            switch self {
            case .missingEvidence: "kein Beleg"
            case .unknownSegment(let s): "Segment \(s) fehlt"
            case .quoteNotInSegment(let s): "Zitat steht nicht wörtlich in \(s)"
            case .quoteOutsideSegmentTime(let s): "Zeit passt nicht zu \(s)"
            case .speakerMismatch(let s): "Sprecher passt nicht (\(s))"
            case .numberNotInEvidence(let n): "Zahl \(n) steht nicht im Beleg"
            case .unitMismatch(let n): "Einheit von \(n) passt nicht"
            case .claimBinding(let n): "\(n) gehört im Beleg zu einer anderen Aussage"
            case .negationMismatch(let n): "Verneinung bei \(n) passt nicht"
            case .superseded(let n): "\(n) wurde im Beleg korrigiert"
            case .numberNotInNote(let n): "Zahl \(n) steht nicht in der Notiz"
            }
        }
    }

    // MARK: Zahlen

    struct Quantity: Equatable {
        var value: String
        var unit: String?
        var raw: String
        /// Position im Text (UTF-16) für Klausel-Zuordnung
        var location: Int
    }

    private static let numberRegex = try! NSRegularExpression(
        pattern: #"(€\s*)?(?<![\p{L}\p{N}])(\d{1,3}(?:\.\d{3})+|\d+)(?:[,.](\d+))?(?![\p{N}])(?:\s*(%|€|[\p{L}]+))?"#)

    private static let unitStems: [(String, String)] = [
        ("euro", "EUR"), ("eur", "EUR"), ("€", "EUR"), ("%", "%"), ("prozent", "%"), ("uhr", "UHR"),
        ("stund", "h"), ("std", "h"), ("minut", "min"), ("min", "min"), ("sekund", "s"), ("tag", "d"), ("woch", "w"),
        ("monat", "mo"), ("jahr", "y"), ("leut", "pers"), ("person", "pers"), ("mitglied", "pers"), ("teilnehm", "pers"),
        ("kund", "pers"), ("stück", "stk"), ("km", "km"), ("kg", "kg"), ("mal", "x"), ("termin", "termin"), ("kurs", "kurs"),
    ]

    static func unit(_ token: String) -> String? {
        let t = token.lowercased()
        for (stem, u) in unitStems where t == stem || (stem.count >= 3 && t.hasPrefix(stem)) { return u }
        return nil
    }

    static func quantities(_ s: String) -> [Quantity] {
        let ns = s as NSString
        return numberRegex.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            let intPart = ns.substring(with: m.range(at: 2)).replacingOccurrences(of: ".", with: "")
            let frac = m.range(at: 3).location == NSNotFound ? nil : ns.substring(with: m.range(at: 3))
            var value = intPart
            if let frac, !frac.isEmpty { value += "." + frac }
            var unitToken: String? = m.range(at: 4).location == NSNotFound ? nil : ns.substring(with: m.range(at: 4))
            if m.range(at: 1).location != NSNotFound { unitToken = "€" }
            return Quantity(value: value, unit: unitToken.flatMap(unit), raw: ns.substring(with: m.range), location: m.range.location)
        }
    }

    /// Zahl im Text als anklickbare Stelle (UTF-16-Bereich): Wert, Einheit und genau die Zeichen der Zahl samt
    /// erkannter Einheit („1.500 €“, „18 Uhr“, bei „3 neue“ nur „3“). Gleiche Erkennung wie die Prüfung, keine neue Regel.
    public struct NumberSpan: Sendable, Hashable {
        public var value: String
        public var unit: String?
        public var location: Int
        public var length: Int
        public var text: String
    }

    public static func numberSpans(_ s: String) -> [NumberSpan] {
        let ns = s as NSString
        return numberRegex.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            let q = quantities(ns.substring(with: m.range)).first
            var end = m.range(at: 3).location != NSNotFound ? NSMaxRange(m.range(at: 3)) : NSMaxRange(m.range(at: 2))
            if m.range(at: 4).location != NSNotFound, q?.unit != nil { end = NSMaxRange(m.range(at: 4)) }
            let start = m.range(at: 1).location != NSNotFound ? m.range(at: 1).location : m.range(at: 2).location
            let r = NSRange(location: start, length: end - start)
            return NumberSpan(value: q?.value ?? ns.substring(with: m.range(at: 2)), unit: q?.unit, location: r.location,
                              length: r.length, text: ns.substring(with: r))
        }
    }

    // MARK: Klauseln

    private static let clauseBreak = try! NSRegularExpression(
        pattern: #"[,;:.!?…]|\s(?:aber|sondern|statt|anstatt|stattdessen|jedoch|but|instead)\s"#, options: [.caseInsensitive])
    private static let claimClauseBreak = try! NSRegularExpression(
        pattern: #"[,;.!?…]|\s(?:aber|sondern|statt|anstatt|jedoch|but|instead)\s"#, options: [.caseInsensitive])

    /// Klauseln mit Start-Offset (UTF-16)
    static func clauses(_ s: String, claim: Bool = false) -> [(text: String, start: Int, end: Int)] {
        let ns = s as NSString
        var out: [(String, Int, Int)] = []
        var cursor = 0
        // Dezimal- und Tausenderzeichen zwischen Ziffern trennen keine Klausel
        let breaks = (claim ? claimClauseBreak : clauseBreak).matches(in: s, range: NSRange(location: 0, length: ns.length)).filter { m in
            guard m.range.length == 1 else { return true }
            let c = ns.substring(with: m.range)
            guard c == "," || c == "." else { return true }
            let before = m.range.location > 0 ? ns.substring(with: NSRange(location: m.range.location - 1, length: 1)) : ""
            let after = m.range.location + 1 < ns.length ? ns.substring(with: NSRange(location: m.range.location + 1, length: 1)) : ""
            if before.first?.isNumber == true, after.first?.isNumber == true { return false }
            return !(c == "." && before.first?.isNumber == true && isOrdinal(ns, dot: m.range.location))
        }
        for b in breaks {
            if b.range.location > cursor { out.append((ns.substring(with: NSRange(location: cursor, length: b.range.location - cursor)), cursor, b.range.location)) }
            cursor = b.range.location + b.range.length
        }
        if cursor < ns.length { out.append((ns.substring(from: cursor), cursor, ns.length)) }
        return out.filter { !$0.0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// „vom 3. bis zum 14. Februar“: Punkt nach einer ein- oder zweistelligen Zahl, gefolgt von Monatsname oder Kleinschreibung,
    /// ist ein Ordinalzeichen und keine Satzgrenze (sonst reißt es die Zahl von ihrem Bezugswort)
    static func isOrdinal(_ ns: NSString, dot: Int) -> Bool {
        var start = dot
        while start > 0, ns.substring(with: NSRange(location: start - 1, length: 1)).first?.isNumber == true { start -= 1 }
        guard dot - start <= 2, start == 0 || !(ns.substring(with: NSRange(location: start - 1, length: 1)).first?.isLetter == true) else { return false }
        let rest = ns.substring(from: dot + 1).drop { $0.isWhitespace }
        guard let first = rest.first else { return false }
        let word = rest.prefix { $0.isLetter }.lowercased()
        return first.isLowercase || NoteCondenser.months.contains(word)
    }

    private static let negations = ContentGuard.negations.union(["nichts", "weder", "nirgends", "nix", "kaum"])

    static func isNegation(_ word: String) -> Bool {
        word.hasPrefix("kein") || word.hasPrefix("niemand") || negations.contains(word)
    }

    static func hasNegation(_ s: String) -> Bool {
        TextTools.words(s).contains(where: isNegation)
    }

    static func hasCorrection(_ s: String) -> Bool { ContentGuard.hasSelfCorrection(s) }

    /// Bezugswörter einer Klausel: Inhaltswörter ohne Einheiten
    static func context(_ clause: String) -> [String] {
        TextTools.contentWords(clause).filter { unit($0) == nil }
    }

    static func withoutCorrectionMarkers(_ s: String) -> String {
        ContentGuard.correctionMarkers.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: " ")
    }

    /// Bezugswörter der Klausel `i`. Folgt sie auf „sondern“ („nicht 400 Euro, sondern 350 Euro“) oder auf eine Korrektur
    /// („mit 14 Prozent gerechnet, ach nee, es sind 19 Prozent“), erbt sie die Wörter der Klausel davor: Das Subjekt steht dort.
    static func inheritedContext(_ i: Int, in cs: [(text: String, start: Int, end: Int)], source: String) -> [String] {
        var ctx = context(cs[i].text)
        guard i > 0 else { return ctx }
        var j = i - 1
        let gap = (source as NSString).substring(with: NSRange(location: cs[j].end, length: max(0, cs[i].start - cs[j].end))).lowercased()
        if hasCorrection(cs[j].text), context(withoutCorrectionMarkers(cs[j].text)).isEmpty, j > 0 {
            j -= 1
        } else if !gap.contains("sondern") {
            return ctx
        }
        ctx += context(cs[j].text)
        return ctx
    }

    // MARK: Prüfung

    public static func verify(_ claim: EvidencedClaim, segments: [TranscriptSegment], notes: [MeetingNote] = []) -> [Violation] {
        if case .userNote(let noteId) = claim.origin {
            let note = notes.first { $0.id == noteId }?.text ?? ""
            let have = Set(quantities(note).map(\.value))
            return quantities(claim.text).filter { !have.contains($0.value) }.map { .numberNotInNote($0.raw) }
        }
        guard !claim.evidence.isEmpty else { return [.missingEvidence] }
        var violations: [Violation] = []
        var verbatim = claim.kind == .fact
        for e in claim.evidence {
            guard let seg = segments.first(where: { $0.id == e.segmentId }) else { violations.append(.unknownSegment(e.segmentId)); continue }
            let quote = TextTools.normalizedSpaces(e.quote), text = TextTools.normalizedSpaces(seg.text)
            if quote.isEmpty || text.range(of: quote, options: [.caseInsensitive]) == nil { violations.append(.quoteNotInSegment(seg.id)) }
            if e.t0 < seg.t0 - 0.5 || e.t1 > seg.t1 + 0.5 { violations.append(.quoteOutsideSegmentTime(seg.id)) }
            if e.speakerId != seg.attribution.speakerId { violations.append(.speakerMismatch(seg.id)) }
            verbatim = verbatim && claim.text == e.quote && TextTools.sentences(seg.text).contains(e.quote)
        }
        if let sp = claim.speakerId, !claim.evidence.contains(where: { $0.speakerId == sp }) { violations.append(.speakerMismatch(sp)) }
        guard violations.isEmpty else { return violations }
        // Eine Selbstkorrektur im vollständigen Satz ist mitlesbar. Nur spätere Werte können ihn überholen.
        if verbatim {
            let tails = claim.evidence.map { tail(of: $0, in: segments) }
            guard tails.contains(where: hasCorrection) else { return [] }
            let following = tails.map { clauses($0).prefix(3).map(\.text) }
            for q in quantities(claim.text) where following.allSatisfy({ superseded(q, by: $0) }) {
                violations.append(.superseded(q.raw))
            }
            return violations + weekdayViolations(claim, segments: segments, verbatim: true)
        }

        let claimClauses = clauses(claim.text, claim: true)
        for q in quantities(claim.text) {
            let cc = claimClauses.first { q.location >= $0.start && q.location < $0.end }?.text ?? claim.text
            let ctx = context(cc)
            let claimNeg = hasNegation(cc)
            var best: Violation = .numberNotInEvidence(q.raw)
            var ok = false
            for e in claim.evidence where !ok {
                // Fundstellen zählen nur im Zitat; die Klauseln dahinter (Rest des Segments) dienen dem Blick auf eine Korrektur im nächsten Satz
                let quoteLength = (e.quote as NSString).length
                let full = e.quote + tail(of: e, in: segments)
                let qc = clauses(full)
                for (i, c) in qc.enumerated() where !ok && c.start < quoteLength {
                    for hit in quantities(c.text) where hit.value == q.value && c.start + hit.location < quoteLength {
                        if let u = q.unit, hit.unit != u { best = rank(best, .unitMismatch(q.raw)); continue }
                        if !ctx.isEmpty, TextTools.overlap(ctx, inheritedContext(i, in: qc, source: full)) == 0 { best = rank(best, .claimBinding(q.raw)); continue }
                        if hasNegation(c.text) != claimNeg { best = rank(best, .negationMismatch(q.raw)); continue }
                        if superseded(hit, clauseIndex: i, clauses: qc) { best = rank(best, .superseded(q.raw)); continue }
                        ok = true
                    }
                }
            }
            if !ok { violations.append(best) }
        }
        violations += weekdayViolations(claim, segments: segments)
        return violations
    }

    /// Rest des Segments hinter dem Zitat (höchstens 200 Zeichen). Selbstkorrekturen stehen oft im Satz danach
    /// („Der Workshop soll am Dienstag sein. Warte, am Dienstag ist der Raum belegt, also Donnerstag.“).
    static func tail(of e: Evidence, in segments: [TranscriptSegment]) -> String {
        guard let seg = segments.first(where: { $0.id == e.segmentId }) else { return "" }
        let text = TextTools.normalizedSpaces(seg.text), quote = TextTools.normalizedSpaces(e.quote)
        guard let r = text.range(of: quote, options: .caseInsensitive) else { return "" }
        var rest = String(text[r.upperBound...].prefix(200))
        // Ein Schnitt an der Sprechpause trennt oft Zahl und Selbstkorrektur.
        if rest.count < 200, let next = segments.first(where: {
            $0.id != seg.id && $0.attribution.speakerId == seg.attribution.speakerId && $0.source == seg.source
                && $0.t0 >= seg.t1 && $0.t0 - seg.t1 <= 2 && !$0.isSuspectedEcho
        }), hasCorrection(String(next.text.prefix(48))) {
            rest += " " + next.text.prefix(200 - rest.count)
        }
        return rest
    }

    /// Wochentage verhalten sich wie Zahlen: Der Beleg muss ihn nennen, und er darf dort nicht korrigiert sein
    /// („Dienstag … warte … Donnerstag“). `NumberGuard` kannte bisher nur Ziffern.
    static func weekdayViolations(_ claim: EvidencedClaim, segments: [TranscriptSegment], verbatim: Bool = false) -> [Violation] {
        let claimDays = Set(TextTools.words(claim.text).filter(NoteCondenser.weekdays.contains))
        var out: [Violation] = []
        for day in claimDays.sorted() {
            var found = false, stale = false
            for e in claim.evidence {
                let quoteWords = TextTools.words(e.quote)
                guard quoteWords.contains(day) else { continue }
                found = true
                let full = e.quote + tail(of: e, in: segments)
                let ns = full as NSString
                var from = 0
                while let r = Optional(ns.range(of: day, options: .caseInsensitive, range: NSRange(location: from, length: ns.length - from))), r.location != NSNotFound {
                    from = NSMaxRange(r)
                    guard r.location < (e.quote as NSString).length else { break }
                    let after = ns.substring(from: verbatim ? (e.quote as NSString).length : from)
                    guard let m = ContentGuard.correctionMarkers.firstMatch(in: after, range: NSRange(location: 0, length: (after as NSString).length)) else { continue }
                    let corrected = (after as NSString).substring(from: NSMaxRange(m.range))
                    if TextTools.words(corrected).contains(where: { $0 != day && NoteCondenser.weekdays.contains($0) }) { stale = true }
                }
            }
            let name = day.prefix(1).uppercased() + day.dropFirst()
            if !found { out.append(.numberNotInEvidence(name)) } else if stale { out.append(.superseded(name)) }
        }
        return out
    }

    /// Spezifischster Grund gewinnt (Zahl gefunden, aber falsch gebunden ist aussagekräftiger als „fehlt“)
    private static func rank(_ a: Violation, _ b: Violation) -> Violation {
        func w(_ v: Violation) -> Int {
            switch v {
            case .numberNotInEvidence: 0
            case .unitMismatch: 1
            case .claimBinding: 2
            case .negationMismatch: 3
            case .superseded: 4
            default: 0
            }
        }
        return w(b) > w(a) ? b : a
    }

    /// „15 Euro, nein, 50 Euro“: Nach der Fundstelle folgt ein Korrektur-Marker und dann ein anderer Wert gleicher Einheit.
    static func superseded(_ hit: Quantity, clauseIndex i: Int, clauses: [(text: String, start: Int, end: Int)]) -> Bool {
        let own = clauses[i].text as NSString
        let rest = own.substring(from: min(hit.location + (hit.raw as NSString).length, own.length))
        return superseded(hit, by: [rest] + clauses.dropFirst(i + 1).prefix(3).map(\.text))
    }

    private static func superseded(_ hit: Quantity, by following: [String]) -> Bool {
        var sawMarker = false
        for rest in following {
            if hasCorrection(rest) { sawMarker = true }
            guard sawMarker else { continue }
            if quantities(rest).contains(where: { $0.value != hit.value && ($0.unit == hit.unit || $0.unit == nil || hit.unit == nil) }) {
                return true
            }
        }
        return false
    }
}
