import Foundation

/// Verankert jede Notizzeile im Transkript. Der Zeitpunkt des ersten Tastendrucks ist der *Suchstart*, keine Grenze:
/// Zuerst das Fenster [t − 120 s, t + 20 s], dann (falls dort nichts passt) das ganze Meeting, sonst bleibt die Notiz allein.
/// Überlappen sich Fenster, gehört ein Segment genau einer Notiz (der zeitlich nächsten danach getippten), nie zweien.
public enum NoteAnchoring {
    public struct Window: Sendable {
        public var before: Double = 120
        public var after: Double = 20
        public init() {}
    }

    public enum Scope: String, Codable, Sendable { case window, global, none }

    public struct Anchor: Codable, Sendable, Equatable {
        public var noteId: String
        public var scope: Scope
        /// Belegsegmente, beste zuerst
        public var segmentIds: [String]
        /// Alle Segmente des Fensters, die dieser Notiz gehören (für Lückenanalyse)
        public var windowSegmentIds: [String]
    }

    public static func anchor(notes: [MeetingNote], segments: [TranscriptSegment], window: Window = Window(),
                              maxEvidence: Int = 6) -> [Anchor] {
        let segs = TurnMerger.effective(segments)
        // 1. Fenster-Zugehörigkeit: Segment → Notiz mit kleinstem Abstand, bevorzugt danach getippt
        var owner: [String: String] = [:]
        for s in segs {
            let mid = (s.t0 + s.t1) / 2
            let candidates = notes.filter { mid >= $0.typedAtOffset - window.before && mid <= $0.typedAtOffset + window.after }
            let best = candidates.min { a, b in
                score(mid: mid, typed: a.typedAtOffset) < score(mid: mid, typed: b.typedAtOffset)
            }
            if let best { owner[s.id] = best.id }
        }
        return notes.map { note in
            let noteWords = TextTools.contentWords(note.text)
            let mine = segs.filter { owner[$0.id] == note.id }
            // Eine reine Preisnotiz („50 €“) hat kein Inhaltswort. Nur im eigenen Zeitfenster
            // und mit passender Einheit verknüpfen, nie über irgendeine gleiche Zahl im Gespräch.
            let ranked: [String]
            if noteWords.isEmpty, let q = NumberGuard.quantities(note.text).first, let unit = q.unit {
                ranked = mine.reversed().compactMap { seg in
                    NumberGuard.quantities(seg.text).contains { $0.value == q.value && $0.unit == unit } ? seg.id : nil
                }
            } else {
                ranked = rank(mine, noteWords)
            }
            if !ranked.isEmpty {
                return Anchor(noteId: note.id, scope: .window, segmentIds: Array(ranked.prefix(maxEvidence)), windowSegmentIds: mine.map(\.id))
            }
            // 2. ganzes Meeting (eine Entscheidung, die drei Minuten später notiert wird)
            let global = rank(segs, noteWords)
            if !global.isEmpty {
                return Anchor(noteId: note.id, scope: .global, segmentIds: Array(global.prefix(maxEvidence)), windowSegmentIds: mine.map(\.id))
            }
            return Anchor(noteId: note.id, scope: .none, segmentIds: [], windowSegmentIds: mine.map(\.id))
        }
    }

    /// Menschen tippen meist kurz *nach* dem Gesagten: Segmente vor dem Tippen zählen voll, danach doppelt so weit weg.
    static func score(mid: Double, typed: Double) -> Double {
        mid <= typed ? typed - mid : 2 * (mid - typed)
    }

    /// Segmente mit Wortüberlapp zur Notiz, bester Überlapp zuerst, bei Gleichstand näher am Ende des Fensters.
    static func rank(_ segs: [TranscriptSegment], _ noteWords: [String]) -> [String] {
        guard !noteWords.isEmpty else { return [] }
        let scored: [(id: String, t0: Double, score: Int)] = segs.map { s in
            (s.id, s.t0, TextTools.overlap(noteWords, TextTools.contentWords(s.text)))
        }
        let hits = scored.filter { $0.score > 0 }
        let sorted = hits.sorted { a, b in a.score == b.score ? a.t0 > b.t0 : a.score > b.score }
        return sorted.map { $0.id }
    }
}
