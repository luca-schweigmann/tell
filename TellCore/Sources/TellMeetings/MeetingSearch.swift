import Foundation
import TellCore

/// Volltextsuche über alle Meetings: Titel, Notizen und Transkript, ohne Groß-/Kleinschreibung und ohne Akzente
/// („Budget“ findet „budget“, „Ubung“ findet „Übung“). Jeder Treffer trägt ein wörtliches Zitat-Snippet mit Zeit und
/// Sprecher, damit App und Agents direkt zur Stelle springen können. Standardmäßig stehen alle Suchwörter im selben Feld.
/// Geschützte Profile (POINT, Kunde) werden ohne `includeProtected` nicht durchsucht: sonst verrät schon die Trefferzahl
/// Inhalt. Die App sucht lokal und darf das, Agents nur mit ausdrücklicher Freigabe.
public enum MeetingSearch {
    public enum Field: String, Sendable, Codable { case title, note, transcript, highlight }

    public struct Hit: Sendable, Equatable, Identifiable {
        public var meetingId: String
        public var meetingTitle: String
        public var startedAt: Date
        public var profile: MeetingPrivacyProfile
        public var field: Field
        /// Segment- bzw. Notiz-ID (nil beim Titel)
        public var refId: String?
        /// Meeting-Sekunde der Stelle (nil beim Titel)
        public var t: Double?
        /// „Du“, „Gegenüber“, „Notiz“ …
        public var speaker: String?
        /// Wörtlicher Ausschnitt rund um den Treffer, Kürzungen mit „…“
        public var snippet: String
        /// Bereich des Treffers im Snippet (für Hervorhebung)
        public var match: Range<Int>
        public var id: String { "\(meetingId)|\(field.rawValue)|\(refId ?? "")|\(match.lowerBound)" }
    }

    public struct Result: Sendable, Equatable {
        public var hits: [Hit]
        /// Meetings, die wegen des Profils nicht durchsucht wurden
        public var withheldMeetings: Int
    }

    public struct Filter: Sendable, Equatable {
        public var profiles: Set<MeetingPrivacyProfile>?
        public var from: Date?
        public var to: Date?
        public var fields: Set<Field>?
        public init(profiles: Set<MeetingPrivacyProfile>? = nil, from: Date? = nil, to: Date? = nil, fields: Set<Field>? = nil) {
            self.profiles = profiles; self.from = from; self.to = to; self.fields = fields
        }
        public static let none = Filter()
    }

    /// Vergleichsform: klein, ohne Akzente/Umlautpunkte, ß bleibt ß-gleich („strasse“ = „straße“)
    public static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "de_DE"))
            .replacingOccurrences(of: "ß", with: "ss")
    }

    static func terms(_ query: String) -> [String] {
        fold(query).split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init).filter { !$0.isEmpty }
    }

    public static func search(_ query: String, in meetings: [Meeting], includeProtected: Bool, filter: Filter = .none,
                              limit: Int = 50, acrossTranscript: Bool = false) -> Result {
        let q = terms(query)
        guard !q.isEmpty else { return Result(hits: [], withheldMeetings: 0) }
        var hits: [Hit] = []
        var withheld = 0
        for m in meetings.sorted(by: { $0.startedAt > $1.startedAt }) {
            if let p = filter.profiles, !p.contains(m.profile) { continue }
            if let f = filter.from, m.startedAt < f { continue }
            if let t = filter.to, m.startedAt > t { continue }
            if MeetingAgentJSON.isProtected(m.profile) && !includeProtected { withheld += 1; continue }
            // Nach dem letzten Treffer nur noch gesperrte Meetings zählen.
            guard hits.count < limit else {
                if includeProtected { break }
                continue
            }
            func want(_ f: Field) -> Bool { hits.count < limit && (filter.fields?.contains(f) ?? true) }
            func add(_ field: Field, ref: String?, t: Double?, speaker: String?, text: String) {
                guard let (snippet, range) = snippet(text, terms: q) else { return }
                hits.append(Hit(meetingId: m.id, meetingTitle: m.title, startedAt: m.startedAt, profile: m.profile, field: field,
                                refId: ref, t: t, speaker: speaker, snippet: snippet, match: range))
            }
            // Direkt in Anzeigereihenfolge sammeln, je Meeting erst Titel, Momente und Notizen.
            if want(.title) { add(.title, ref: nil, t: nil, speaker: nil, text: m.title) }
            if want(.highlight) {
                for (i, h) in m.markers.enumerated() where h.kind == .highlight && !h.detail.isEmpty {
                    guard hits.count < limit else { break }
                    add(.highlight, ref: "h\(i)", t: h.t, speaker: "Marker", text: h.detail)
                }
            }
            if want(.note) {
                for n in m.notes {
                    guard hits.count < limit else { break }
                    add(.note, ref: n.id, t: n.typedAtOffset, speaker: "Notiz", text: n.text)
                }
            }
            if want(.transcript) {
                let segments = TurnMerger.effective(TurnMerger.merge(m.segments))
                let before = hits.count
                for s in segments {
                    guard hits.count < limit else { break }
                    add(.transcript, ref: s.id, t: s.t0, speaker: MeetingAgentJSON.speaker(s), text: s.text)
                }
                // Bei schnellen Sprecherwechseln können die Wörter auf verschiedene Turns fallen.
                // Der Sprung bleibt beim ersten Wort und das Zitat bei genau diesem Sprecher.
                if acrossTranscript, q.count > 1, hits.count == before {
                    let texts = segments.map { fold($0.text) }
                    guard q.allSatisfy({ term in texts.contains { $0.contains(term) } }),
                          let index = texts.firstIndex(where: { $0.contains(q[0]) }) else { continue }
                    let s = segments[index]
                    if let (snippet, range) = snippet(s.text, terms: [q[0]]) {
                        hits.append(Hit(meetingId: m.id, meetingTitle: m.title, startedAt: m.startedAt, profile: m.profile,
                                        field: .transcript, refId: s.id, t: s.t0, speaker: MeetingAgentJSON.speaker(s), snippet: snippet, match: range))
                    }
                }
            }
        }
        return Result(hits: hits, withheldMeetings: withheld)
    }

    /// Ausschnitt um den ersten Begriff, wenn alle Begriffe im Text stehen. Wortgrenzen bleiben ganz.
    static func snippet(_ text: String, terms: [String], radius: Int = 60) -> (String, Range<Int>)? {
        let folded = fold(text)
        guard terms.allSatisfy({ folded.contains($0) }), let first = folded.range(of: terms[0]) else { return nil }
        // fold() kann die Länge ändern (ß → ss); dann auf Zeichenebene des gefalteten Texts arbeiten
        let source = folded.count == text.count ? text : folded
        let chars = Array(source)
        let start = folded.distance(from: folded.startIndex, to: first.lowerBound)
        let end = start + folded.distance(from: first.lowerBound, to: first.upperBound)
        var lo = max(0, start - radius), hi = min(chars.count, end + radius)
        while lo > 0, !chars[lo - 1].isWhitespace { lo -= 1 }
        while hi < chars.count, !chars[hi].isWhitespace { hi += 1 }
        let prefix = lo > 0 ? "… " : "", suffix = hi < chars.count ? " …" : ""
        let body = String(chars[lo..<hi]).trimmingCharacters(in: .whitespacesAndNewlines)
        let lead = String(chars[lo..<hi]).prefix { $0.isWhitespace }.count
        let offset = prefix.count + (start - lo - lead)
        return (prefix + body + suffix, offset..<(offset + end - start))
    }
}
