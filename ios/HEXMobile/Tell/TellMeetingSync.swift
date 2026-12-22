import Foundation
import TellShared

/// Lossless mapping between `TellMeeting` and the Mac's sync format (`SyncDatabaseBridge`):
/// - notes keep their sync IDs (`meetingID/noteID`); lines written on this iPhone go to `meetingID/main`,
/// - segments keep their real `start`/`end` and a missing speaker while the transcript reads the same,
/// - `SyncMeeting.meta` (end, consent, attendees, timeline markers) travels back untouched.
nonisolated enum TellMeetingSync {
    /// The note this iPhone writes into, under the Mac's `meetingID/noteID` convention.
    static func mainNoteID(_ meetingID: String) -> String { "\(meetingID)/main" }

    /// Note IDs before Build 22 (`note-<meetingID>`): the Mac never stored them.
    static func isLegacyNoteID(_ id: String, meetingID: String) -> Bool { id == "note-\(meetingID)" }

    static func lines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    static func noteLines(_ notes: [TellSyncNote]) -> [String] {
        notes.flatMap { lines($0.text) }
    }

    /// The transcript the recorder's format shows for synced segments.
    static func turns(from segments: [TellSyncSegment], meetingID: String) -> [TellTranscriptTurn] {
        segments.sorted { $0.index < $1.index }.map { seg in
            TellTranscriptTurn(
                id: "\(meetingID)-seg-\(seg.index)",
                speaker: seg.speaker ?? "Sprecher",
                timestamp: TellMeetingMarker(offsetSeconds: seg.start, label: "").formattedTimestamp,
                text: seg.text
            )
        }
    }

    static func sameContent(_ lhs: [TellTranscriptTurn], _ rhs: [TellTranscriptTurn]) -> Bool {
        lhs.elementsEqual(rhs) { ($0.timestamp, $0.speaker, $0.text) == ($1.timestamp, $1.speaker, $1.text) }
    }

    static func syncSegments(_ segments: [SyncMeeting.Segment]) -> [TellSyncSegment] {
        segments.sorted { $0.index < $1.index }.map {
            TellSyncSegment(index: $0.index, start: $0.start, end: $0.end, speaker: $0.speaker, text: $0.text)
        }
    }

    // MARK: Export

    /// The start as it goes out: the Mac's exact value while `start` still means the same second.
    static func started(for meeting: TellMeeting) -> Double {
        let stored = meeting.start.timeIntervalSince1970
        guard let exact = meeting.syncStarted, abs(exact - stored) < 1 else { return stored }
        return exact
    }

    /// The segments as they go out: the synced ones unchanged while the transcript still reads the same,
    /// otherwise built from the turns with each turn ending where the next starts (the last at the meeting's end).
    static func segments(for meeting: TellMeeting) -> [SyncMeeting.Segment] {
        if let base = meeting.syncSegments,
           sameContent(turns(from: base, meetingID: meeting.id), meeting.transcript) {
            return base.map {
                SyncMeeting.Segment(index: $0.index, start: $0.start, end: $0.end, speaker: $0.speaker, text: $0.text)
            }
        }
        let starts = meeting.transcript.map { TellMeetingMarker.seconds(fromTimestamp: $0.timestamp) }
        let meetingEnd = meeting.duration ?? 0
        return meeting.transcript.enumerated().map { idx, turn in
            let start = starts[idx]
            let next = idx + 1 < starts.count ? starts[idx + 1] : meetingEnd
            return SyncMeeting.Segment(
                index: idx,
                start: start,
                end: max(start, next),
                speaker: turn.speaker.isEmpty ? nil : turn.speaker,
                text: turn.text
            )
        }
    }

    /// The notes as they go out. Synced notes go back with their IDs and text; lines added on this iPhone
    /// go to `meetingID/main`. A meeting's Mac notes are never folded into one note.
    static func notes(for meeting: TellMeeting, profile: MeetingPrivacyProfile) -> [SyncMeetingNote] {
        func note(_ id: String, _ text: String) -> SyncMeetingNote {
            SyncMeetingNote(id: id, meetingID: meeting.id, title: meeting.title, text: text, profile: profile)
        }
        let prefix = meeting.id + "/"
        let base = (meeting.syncNotes ?? []).filter { $0.id.hasPrefix(prefix) }.sorted { $0.id < $1.id }
        if noteLines(base) == meeting.notes {
            return base.map { note($0.id, $0.text) }
        }
        let main = mainNoteID(meeting.id)
        let foreign = base.filter { $0.id != main }
        var own = meeting.notes
        for line in noteLines(foreign) {
            if let idx = own.firstIndex(of: line) { own.remove(at: idx) }
        }
        var result = foreign.map { note($0.id, $0.text) }
        if !own.isEmpty { result.append(note(main, own.joined(separator: "\n"))) }
        return result.sorted { $0.id < $1.id }
    }

    /// A meeting from before Build 22 carries no sync fields; the replica's last merged state fills them in
    /// so the first round after the update neither renames the Mac's notes nor loses real segment ends.
    static func adoptingBase(_ meeting: TellMeeting, from base: SyncSnapshot?) -> TellMeeting {
        guard let base else { return meeting }
        var adopted = meeting
        if let synced = base.meetings.first(where: { $0.id == meeting.id }) {
            if adopted.syncSegments == nil { adopted.syncSegments = syncSegments(synced.segments) }
            if adopted.syncMeta == nil { adopted.syncMeta = synced.meta }
            if adopted.syncProfile == nil { adopted.syncProfile = synced.profile }
            if adopted.syncStarted == nil { adopted.syncStarted = synced.started }
        }
        if adopted.syncNotes == nil {
            let prefix = meeting.id + "/"
            let notes = base.notes
                .filter { $0.meetingID == meeting.id && $0.id.hasPrefix(prefix) }
                .map { TellSyncNote(id: $0.id, text: $0.text) }
            if !notes.isEmpty { adopted.syncNotes = notes }
        }
        return adopted
    }

    // MARK: Parallel edits

    /// A meeting changed here while a sync round ran (`staged` → `local`): those changes go on top of what the round
    /// brought (`merged`, with the other device's new notes), field by field. Notes merge by line: lines added here
    /// are added, lines removed here are removed, every other line the round brought stays.
    static func reapplyingLocalEdits(from staged: TellMeeting, to local: TellMeeting, onto merged: TellMeeting) -> TellMeeting {
        var result = merged
        func keepLocal<T: Equatable>(_ field: WritableKeyPath<TellMeeting, T>) {
            if local[keyPath: field] != staged[keyPath: field] { result[keyPath: field] = local[keyPath: field] }
        }
        keepLocal(\.title)
        keepLocal(\.start)
        keepLocal(\.duration)
        keepLocal(\.people)
        keepLocal(\.attendees)
        keepLocal(\.calendarEventId)
        keepLocal(\.calendarEventTitle)
        keepLocal(\.recurringSeriesId)
        keepLocal(\.quotes)
        keepLocal(\.markers)
        keepLocal(\.includedPreRollSeconds)
        keepLocal(\.audioChunkCount)
        keepLocal(\.audioDirectoryName)
        keepLocal(\.needsTranscription)
        keepLocal(\.isPartial)
        keepLocal(\.isLocalOnly)
        keepLocal(\.localLabel)
        keepLocal(\.transcript)
        // A summary (made on this iPhone, never synced) belongs to exactly one transcript.
        if sameContent(result.transcript, local.transcript) {
            result.summary = local.summary
            result.openItems = local.openItems
        }
        if local.notes != staged.notes {
            result.notes = mergedLines(staged: staged.notes, local: local.notes, remote: merged.notes)
        }
        return result
    }

    /// Lines are counted, not just compared: a line added here twice is added twice. Only as many copies as the other
    /// device added (or removed) of the same line at the same time count as one edit: of `staged`'s copies of a line,
    /// `max(removed here, removed there)` go, never their sum.
    static func mergedLines(staged: [String], local: [String], remote: [String]) -> [String] {
        var added = local
        for line in staged { if let i = added.firstIndex(of: line) { added.remove(at: i) } }
        var removed = staged
        for line in local { if let i = removed.firstIndex(of: line) { removed.remove(at: i) } }
        var addedRemotely = remote
        for line in staged { if let i = addedRemotely.firstIndex(of: line) { addedRemotely.remove(at: i) } }
        var removedRemotely = staged
        for line in remote { if let i = removedRemotely.firstIndex(of: line) { removedRemotely.remove(at: i) } }
        var result = remote
        for line in removed {
            // Already gone on the other device: the same deletion, counted once.
            if let i = removedRemotely.firstIndex(of: line) {
                removedRemotely.remove(at: i)
            } else if let i = result.firstIndex(of: line) {
                result.remove(at: i)
            }
        }
        for line in added {
            if let i = addedRemotely.firstIndex(of: line) {
                addedRemotely.remove(at: i)
            } else {
                result.append(line)
            }
        }
        return result
    }

    // MARK: Import

    /// Notes for one meeting from a sync round: the bridge-format ones keep their IDs; a meeting that only has
    /// an older iPhone's `note-<id>` shows its lines (they go out as `meetingID/main`).
    static func incomingNotes(_ notes: [SyncMeetingNote], meetingID: String) -> (synced: [TellSyncNote], lines: [String]) {
        let prefix = meetingID + "/"
        let bridged = notes.filter { $0.id.hasPrefix(prefix) }.sorted { $0.id < $1.id }
            .map { TellSyncNote(id: $0.id, text: $0.text) }
        if !bridged.isEmpty { return (bridged, noteLines(bridged)) }
        let legacy = notes.filter { !$0.id.hasPrefix(prefix) }.sorted { $0.id < $1.id }
        return ([], legacy.flatMap { lines($0.text) })
    }
}
