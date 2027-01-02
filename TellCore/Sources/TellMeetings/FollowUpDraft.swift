import Foundation
import TellCore

/// Mail-Entwurf nach dem Call (T8): Empfänger aus Teilnehmern oder Kalender, Betreff, 3 bis 6 Zeilen. Jede Zeile mit
/// Zahl oder Zusage trägt ihren Beleg (Segment und Zeit), Zeilen ohne Beleg mit Zahl kommen nicht hinein.
/// Tell sendet nie: Der Entwurf wird nur als `mailto:` an die Mail-App übergeben oder kopiert.
public struct FollowUpDraft: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        public var text: String
        public var kind: EvidencedClaim.Kind
        public var evidence: [Evidence]
    }

    public static let minLines = 3
    public static let maxLines = 6

    public var to: [Attendee]
    public var subject: String
    public var greeting: String
    public var intro: String
    public var lines: [Line]
    public var closing: String

    /// Text für Mail und Zwischenablage (ohne Zeitangaben, die stehen nur in Tell)
    public var body: String {
        ([greeting, "", intro, ""] + lines.map { "- \($0.text)" } + ["", closing]).joined(separator: "\n")
    }

    /// `mailto:` mit Empfängern, Betreff und Text. Öffnet nur einen Entwurf, sendet nichts.
    public var mailto: URL? {
        let emails = to.compactMap(\.email).filter { !$0.isEmpty }.map(Self.encode).joined(separator: ",")
        return URL(string: "mailto:\(emails)?subject=\(Self.encode(subject))&body=\(Self.encode(body))")
    }

    static func encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~@")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    public static func make(meeting m: Meeting, summary s: MeetingSummary) -> FollowUpDraft {
        let others = m.attendees.filter { $0.name != m.owner.name && !$0.name.isEmpty }
        let first = { (a: Attendee) in String(a.name.split(separator: " ").first ?? Substring(a.name)) }
        let greeting = switch others.count {
        case 0: "Hallo,"
        case 1: "Hallo \(first(others[0])),"
        default: "Hallo zusammen,"
        }
        let title = m.title.trimmingCharacters(in: .whitespaces).isEmpty ? (m.calendarEventTitle ?? "unser Gespräch") : m.title
        let lines = Self.lines(s)
        return FollowUpDraft(to: others, subject: "Follow-up: \(title)", greeting: greeting,
                             intro: "danke für das Gespräch. Kurz festgehalten:", lines: lines,
                             closing: "Viele Grüße\n\(first(m.owner))")
    }

    /// Beschlüsse zuerst, dann Fakten mit Zahl, dann Zusagen, dann übrige Fakten; höchstens 6, ohne Doppelte.
    static func lines(_ s: MeetingSummary) -> [Line] {
        let claims = s.bullets.flatMap(\.claims) + s.overview
        var out: [Line] = []
        func add(_ l: Line) {
            guard out.count < maxLines, !out.contains(where: { $0.text == l.text }) else { return }
            // jede Zahl braucht einen Beleg mit derselben Zahl
            let spans = NumberGuard.numberSpans(l.text)
            guard HybridSynthesizer.numberLinks(in: l.text, evidence: l.evidence).count == spans.count else { return }
            if l.kind == .todo || !spans.isEmpty { guard !l.evidence.isEmpty else { return } }
            out.append(l)
        }
        for c in claims where c.kind == .decision { add(Line(text: c.text, kind: .decision, evidence: c.evidence)) }
        for c in claims where c.kind == .fact && !NumberGuard.numberSpans(c.text).isEmpty { add(Line(text: c.text, kind: .fact, evidence: c.evidence)) }
        // Zusagen: Lucas eigene in seinen Worten (Mail in der Ich-Form), die des Gegenübers als „Von dir“
        var promised = Set<String>()
        for c in s.todos where c.origin == .transcript {
            guard let e = c.evidence.first, promised.insert(e.segmentId + e.quote).inserted else { continue }
            let own = (c.speakerId ?? e.speakerId) == "owner"
            let text = own ? e.quote : c.text
            add(Line(text: own ? text : "Von dir: \(text)", kind: .todo, evidence: [e]))
        }
        for c in claims where c.kind == .fact && NumberGuard.numberSpans(c.text).isEmpty { add(Line(text: c.text, kind: .fact, evidence: c.evidence)) }
        return out
    }
}
