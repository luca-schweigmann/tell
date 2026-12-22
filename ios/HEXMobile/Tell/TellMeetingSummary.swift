import Foundation
import TellShared

/// Structured notes for one meeting, made on this iPhone. Never part of a `SyncSnapshot`.
nonisolated struct TellMeetingSummary: Codable, Equatable, Sendable {
    struct Line: Codable, Equatable, Sendable {
        var text: String
        /// Transcript moment the line comes from; `nil` for a to-do the user typed.
        var timestamp: String?
    }

    var decisions: [Line] = []
    var todos: [Line] = []
    var points: [Line] = []

    var isEmpty: Bool { decisions.isEmpty && todos.isEmpty && points.isEmpty }
}

/// Summarizes a meeting locally (`D-019` E2/E3), the same way for `Standard` and `Lokal`.
///
/// Apple's on-device model writes the lines where it is available, otherwise Tell picks sentences from the
/// transcript. `NumberGuard` checks every line; one that fails is replaced by the sentence it was based on.
/// Without a `CloudPermit`, `HybridSynthesizer` refuses any enricher that has a network endpoint.
nonisolated struct TellMeetingSummarizer: Sendable {
    let enricher: any NoteEnricher

    /// An iPhone meeting often has no typed notes to enrich, so the transcript is summarized in sections.
    /// The on-device model returns at most three lines per call, so sections are short.
    private static let sectionSeconds = 90.0
    /// Stands in for a typed note. It must not name the topic: `FoundationModelsEnricher` accepts nouns from
    /// the note as support, which can turn a repair price into the price of the machine.
    private static let sectionNote = String(localized: "The most important facts, figures, dates and decisions")

    init(enricher: any NoteEnricher = FoundationModelsEnricher()) {
        self.enricher = enricher
    }

    func summarize(_ meeting: TellMeeting) async throws -> TellMeetingSummary {
        let source = Self.meeting(from: meeting)
        guard let last = source.segments.last else { return TellMeetingSummary() }

        var synthesizer = HybridSynthesizer(enricher: enricher)
        // Notes on the iPhone have no typing time: each may draw on the whole transcript.
        synthesizer.window.before = last.t1
        // Runs first: it throws before any enricher with an endpoint is called.
        let whole = try await synthesizer.synthesize(source)

        var builder = Builder(segments: source.segments)
        for segment in source.segments {
            for decision in try await Self.decisions(in: segment, of: source) { builder.add(decision) }
        }
        (whole.todos + whole.unsure.map(\.claim).filter { $0.kind == .todo }).forEach { builder.add($0) }
        whole.bullets.flatMap(\.claims).forEach { builder.add($0) }

        let sections = Dictionary(grouping: source.segments) { Int($0.t0 / Self.sectionSeconds) }
        let linesPerSection = sections.count > 12 ? 1 : 2
        for (_, segments) in sections.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            var section = source
            section.notes = []
            section.segments = segments
            let note = MeetingNote(id: "section", text: Self.sectionNote, typedAtOffset: 0)
            var claims = try await enricher.enrich(note: note, evidence: segments, meeting: section)
            if claims.isEmpty {
                let topics = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(section).gaps
                let keywords = MeetingNote(id: "topics", text: topics.flatMap(\.keywords).joined(separator: " "), typedAtOffset: 0)
                claims = try await ExtractiveEnricher().enrich(note: keywords, evidence: segments, meeting: section)
            }
            // Open items come from `whole`, which recognizes commitments in every sentence.
            claims.filter { $0.kind != .todo }.prefix(linesPerSection).forEach { builder.add($0) }
        }
        return builder.summary
    }

    /// Every sentence that states a decision, so none depends on the model picking it.
    private static func decisions(in segment: TranscriptSegment, of meeting: Meeting) async throws -> [EvidencedClaim] {
        var extractor = ExtractiveEnricher()
        extractor.maxPerNote = .max
        // A segment used as its own note matches each of its sentences.
        let itself = MeetingNote(id: segment.id, text: segment.text, typedAtOffset: segment.t0)
        return try await extractor.enrich(note: itself, evidence: [segment], meeting: meeting).filter { claim in
            let text = claim.text.lowercased()
            // „Entschieden ist noch nichts“ names a decision without one.
            let isOpen = text.hasSuffix("?") || ["noch nicht", "noch kein", "nichts"].contains { text.contains($0) }
            return claim.kind == .decision && !isOpen
        }
    }

    /// Checks claims, sorts them into the three groups and uses each spoken sentence once.
    private struct Builder {
        let segments: [TranscriptSegment]
        var summary = TellMeetingSummary()
        private var used: [(segment: String, quote: String)] = []

        init(segments: [TranscriptSegment]) {
            self.segments = segments
        }

        mutating func add(_ claim: EvidencedClaim) {
            guard let evidence = claim.evidence.first else {
                // Typed by the user: taken as it is.
                summary.todos.append(.init(text: claim.text))
                return
            }
            let quote = evidence.quote.lowercased().trimmingCharacters(in: .punctuationCharacters)
            guard !used.contains(where: { $0.segment == evidence.segmentId && ($0.quote.contains(quote) || quote.contains($0.quote)) })
            else { return }

            var line = claim
            // Shortening a commitment drops its subordinate clause („klären, ob wir den Parkplatz nutzen dürfen“).
            if claim.kind == .todo, evidence.quote.contains(",") { line.text = evidence.quote }
            if !NumberGuard.verify(line, segments: segments).isEmpty { line.text = evidence.quote }
            guard NumberGuard.verify(line, segments: segments).isEmpty else { return }
            used.append((evidence.segmentId, quote))

            var text = line.text
            if text.hasPrefix(NoteStyle.decisionPrefix) {
                text = String(text.dropFirst(NoteStyle.decisionPrefix.count)).trimmingCharacters(in: .whitespaces)
            }
            let entry = TellMeetingSummary.Line(
                text: text,
                timestamp: TellMeetingMarker(offsetSeconds: evidence.t0, label: "").formattedTimestamp
            )
            switch claim.kind {
            case .decision: summary.decisions.append(entry)
            case .todo: summary.todos.append(entry)
            case .fact: summary.points.append(entry)
            }
        }
    }

    /// Maps the iPhone meeting onto the shared `TellMeetings` model, keeping its privacy profile.
    static func meeting(from meeting: TellMeeting) -> Meeting {
        let starts = meeting.transcript.map { TellMeetingMarker.seconds(fromTimestamp: $0.timestamp) }
        let segments = meeting.transcript.enumerated().map { index, turn in
            let start = starts[index]
            let next = index + 1 < starts.count ? starts[index + 1] : start + 30
            return TranscriptSegment(
                id: String(format: "s%04d", index),
                source: .room,
                attribution: SpeakerAttribution(
                    speakerId: turn.speaker, label: turn.speaker, status: .unknown, evidence: "iPhone"
                ),
                t0: start,
                t1: max(start + 1, next),
                text: turn.text
            )
        }
        let end = segments.last?.t1 ?? 0
        var result = Meeting(
            id: meeting.id,
            title: meeting.title,
            startedAt: meeting.start,
            profile: meeting.privacyProfile,
            consent: .memoryOnly,
            owner: Attendee(name: ""),
            attendees: meeting.attendees ?? meeting.people.map { Attendee(name: $0) },
            calendarEventTitle: meeting.calendarEventTitle,
            segments: segments,
            notes: meeting.typedNotes.enumerated().map { index, text in
                MeetingNote(id: "n\(index)", text: text, typedAtOffset: end)
            }
        )
        result.calendarEventId = meeting.calendarEventId
        result.recurringSeriesId = meeting.recurringSeriesId
        return result
    }
}

/// Lines the recorder writes into `TellMeeting.notes` itself. They are status, not content.
nonisolated enum TellMeetingStatusNote {
    static var storageLimit: String {
        String(localized: "Recording saved automatically as a partial recording because of the storage limit.")
    }
    static var writeError: String {
        String(localized: "Recording saved as a partial recording after a write error.")
    }
    static var finalizeError: String {
        String(localized: "Recording not fully finished. Audio saved locally.")
    }
    static var recovered: String {
        String(localized: "Recording interrupted. Audio saved locally.")
    }
    /// The same lines as earlier builds wrote them into meetings already on disk.
    static let legacyStorageLimit = "Aufnahme wegen Speicherlimit automatisch als Teilaufnahme gesichert."
    static let legacyWriteError = "Aufnahme nach Schreibfehler als Teilaufnahme gesichert."
    static let legacyFinalizeError = "Abschließender Audio" + "-Write fehlgeschlagen \u{2013} Rohaufnahme lokal gesichert."
    static let legacyRecovered = "Aufnahme unterbrochen \u{2013} Audio lokal gerettet."
    static let legacyFinished = "Aufnahme nicht vollständig abgeschlossen. Audio lokal gesichert."
    static let legacyRecoveredPlain = "Aufnahme unterbrochen. Audio lokal gerettet."

    static func preRoll(seconds: Int) -> String {
        String(
            format: String(localized: "Includes %lld s pre-roll from the readiness buffer."),
            Int64(seconds)
        )
    }

    static func legacyPreRoll(seconds: Int) -> String {
        "Inkl. \(seconds) s Vorlauf aus dem Bereitschaftspuffer."
    }

    static func marker(_ marker: TellMeetingMarker) -> String {
        "[\(marker.formattedTimestamp)] \(marker.label)"
    }
}

extension TellMeeting {
    /// Notes the user wrote, without the recorder's status lines.
    nonisolated var typedNotes: [String] {
        let status = Set(
            [
                TellMeetingStatusNote.storageLimit, TellMeetingStatusNote.writeError,
                TellMeetingStatusNote.finalizeError, TellMeetingStatusNote.recovered,
                TellMeetingStatusNote.legacyFinalizeError, TellMeetingStatusNote.legacyRecovered,
                TellMeetingStatusNote.legacyStorageLimit, TellMeetingStatusNote.legacyWriteError,
                TellMeetingStatusNote.legacyFinished, TellMeetingStatusNote.legacyRecoveredPlain,
                TellMeetingStatusNote.preRoll(seconds: includedPreRollSeconds),
                TellMeetingStatusNote.legacyPreRoll(seconds: includedPreRollSeconds),
            ] + markers.map(TellMeetingStatusNote.marker)
        )
        return notes.filter { !status.contains($0) }
    }
}

extension TellMeeting {
    mutating func applySuggestedTitle(from summary: TellMeetingSummary) {
        guard generatedTitle == title,
              let line = (summary.points + summary.decisions + summary.todos).first(where: {
                  !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { return }
        let trailingWords = ["der", "die", "das", "den", "dem", "des", "ein", "eine", "und",
                             "oder", "mit", "auf", "in", "am", "vor", "für", "zu", "zum", "zur"]
        var words = line.text.split(whereSeparator: \.isWhitespace).prefix(6)
        while words.count > 1, let last = words.last, trailingWords.contains(last.lowercased()) {
            words = words.dropLast()
        }
        let suggestion = words.joined(separator: " ")
            .trimmingCharacters(in: .punctuationCharacters)
        guard !suggestion.isEmpty else { return }
        title = suggestion
        generatedTitle = nil
    }
}
