import Foundation
import TellShared
import TellMeetings

/// A timestamped timeline marker dropped during an iPhone meeting (user highlight or
/// automatic call/Siri interruption/resume event). Maps cleanly to `TellMeetings.TimelineMarker`.
nonisolated struct TellMeetingMarker: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case highlight
        case interrupted
        case resumed
    }

    var id: String
    var offsetSeconds: TimeInterval
    var label: String
    var kind: Kind

    init(
        id: String = UUID().uuidString,
        offsetSeconds: TimeInterval,
        label: String,
        kind: Kind = .highlight
    ) {
        self.id = id
        self.offsetSeconds = max(0, offsetSeconds)
        self.label = label
        self.kind = kind
    }

    var formattedTimestamp: String {
        let total = max(0, Int(offsetSeconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    /// Reads `mm:ss` / `h:mm:ss` back into seconds.
    static func seconds(fromTimestamp timestamp: String) -> TimeInterval {
        timestamp.split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
    }

    static let pauseLabel = "Pausiert"

    /// The user's pause. Like on the Mac without a `Kind` of its own: an older Tell could not read the
    /// recording's manifest or the saved meetings any more.
    static func pause(at offsetSeconds: TimeInterval) -> Self {
        Self(offsetSeconds: offsetSeconds, label: pauseLabel, kind: .interrupted)
    }

    /// Recording again, after a pause or an interruption.
    static func resume(at offsetSeconds: TimeInterval) -> Self {
        Self(offsetSeconds: offsetSeconds, label: "Fortgesetzt", kind: .resumed)
    }

    /// Converts into `TellMeetings.TimelineMarker` so iOS shares the exact `TellMeetings` domain model.
    var timelineMarker: TimelineMarker {
        let mappedKind: TimelineMarker.Kind = switch kind {
        case .highlight: .highlight
        case .interrupted: label == Self.pauseLabel ? .trackStopped : .gap
        case .resumed: .trackStarted
        }
        return TimelineMarker(kind: mappedKind, t: offsetSeconds, detail: label)
    }
}

extension [TellMeetingMarker] {
    /// Moments the user marked. Pauses and interruptions are on the timeline too, but nobody set them as markers.
    nonisolated var highlightCount: Int { count { $0.kind == .highlight } }
}

/// A verifiable quote anchoring a meeting note back to a transcript moment.
nonisolated struct TellMeetingQuote: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var speaker: String
    var timestamp: String
    var quote: String

    init(id: String = UUID().uuidString, speaker: String, timestamp: String, quote: String) {
        self.id = id
        self.speaker = speaker
        self.timestamp = timestamp
        self.quote = quote
    }
}

/// One speaker turn in a meeting transcript.
nonisolated struct TellTranscriptTurn: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var speaker: String
    var timestamp: String
    var text: String
    /// The audio chunk this turn was transcribed from (`preroll-000`, `chunk-001`, …). Retries merge
    /// by it, never by the displayed `timestamp`, which a short pre-roll and chunk 1 share (P1 #7).
    /// `nil` in transcripts written before Build 21 and in turns from the Mac.
    var chunkID: String?

    init(id: String = UUID().uuidString, speaker: String, timestamp: String, text: String, chunkID: String? = nil) {
        self.id = id
        self.speaker = speaker
        self.timestamp = timestamp
        self.text = text
        self.chunkID = chunkID
    }

    /// Chronological order of chunks with the same displayed second: pre-roll, then chunks by number.
    var chunkOrder: (Int, Int) {
        guard let chunkID else { return (2, 0) }
        if chunkID.hasPrefix("preroll-"), let n = Int(chunkID.dropFirst("preroll-".count)) { return (0, n) }
        if chunkID.hasPrefix("chunk-"), let n = Int(chunkID.dropFirst("chunk-".count)) { return (1, n) }
        return (2, 0)
    }
}

/// One meeting note as the Mac (or a sync round) knows it: the full sync ID (`meetingID/noteID`, the
/// `SyncDatabaseBridge` convention) and its text, kept so a roundtrip through this iPhone never renames
/// or merges the Mac's notes.
nonisolated struct TellSyncNote: Codable, Equatable, Sendable {
    var id: String
    var text: String
}

/// One transcript segment exactly as it arrived from sync (real `start`/`end`, a missing speaker stays
/// missing). Sent back unchanged while the transcript on this iPhone still reads the same.
nonisolated struct TellSyncSegment: Codable, Equatable, Sendable {
    var index: Int
    var start: Double
    var end: Double
    var speaker: String?
    var text: String
}

/// A Tell meeting with the 1-lock privacy system (`D-017` U5):
/// - `Standard`: may sync E2EE via `TellSync` between Luca's own devices.
/// - `Lokal`: freely nameable label (e.g. `POINT`, `Kunde`), stored in a physically separate
///   protected file (`NSFileProtectionComplete`, excluded from backup) and NEVER touches `TellSync`.
nonisolated struct TellMeeting: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var generatedTitle: String?
    var start: Date
    /// Seconds on the timeline, pauses included; `nil` for an upcoming meeting. Shown is `recordedDuration`.
    var duration: TimeInterval?
    var attendees: [Attendee]?
    var calendarEventTitle: String?
    var recurringSeriesId: String?
    var calendarEventId: String?
    var people: [String]
    var openItems: Int
    /// `true` = `Lokal` (locked to this iPhone, never synced). `false` = `Standard`.
    var isLocalOnly: Bool
    /// Optional custom label for `Lokal` meetings (e.g. `"POINT"`, `"Kunde"`).
    var localLabel: String?
    var notes: [String]
    var quotes: [TellMeetingQuote]
    var transcript: [TellTranscriptTurn]
    /// Timestamped markers (highlights + interruption/resume events).
    var markers: [TellMeetingMarker]
    /// Seconds of Move 37 RAM pre-roll prepended at start (`0` for cold start / manual note).
    var includedPreRollSeconds: Int
    /// Number of sequential crash-safe WAV chunks stored on disk (`preroll-000.wav` + `chunk-NNN.wav`).
    var audioChunkCount: Int
    /// Local-only relative spool folder name (never synced via `TellSync`).
    var audioDirectoryName: String?
    /// `true` when the recording ended in the background or after crash recovery and still needs
    /// foreground local transcription (`P1.2`).
    var needsTranscription: Bool
    /// `true` when the meeting was saved after a crash, storage limit, or audio write error (`P0.2`/`P0.3`).
    var isPartial: Bool
    /// Structured notes made on this iPhone (`TellMeetingSummarizer`); belongs to exactly this transcript.
    var summary: TellMeetingSummary?
    /// The Mac's `SyncMeeting.meta` (end, consent, attendees, timeline markers), opaque here and sent back as it came.
    var syncMeta: String?
    /// The notes of the last sync round with their sync IDs; `nil` for a meeting no sync round brought.
    var syncNotes: [TellSyncNote]?
    /// The segments of the last sync round; `nil` for a meeting no sync round brought.
    var syncSegments: [TellSyncSegment]?
    /// The Mac's syncable profile (`privat`, `genai`), kept so a roundtrip never changes it. Never `POINT`/`Kunde`.
    var syncProfile: MeetingPrivacyProfile?
    /// The Mac's exact start (seconds since 1970). `start` is stored in whole seconds (ISO 8601), so this keeps a
    /// roundtrip from moving the Mac's start by a fraction of a second.
    var syncStarted: Double?

    enum CodingKeys: String, CodingKey {
        case attendees
        case calendarEventTitle
        case recurringSeriesId
        case calendarEventId
        case id, title, generatedTitle, start, duration, people, openItems, isLocalOnly, localLabel
        case notes, quotes, transcript, markers, includedPreRollSeconds, audioChunkCount, audioDirectoryName
        case needsTranscription, isPartial, summary
        case syncMeta, syncNotes, syncSegments, syncProfile, syncStarted
    }

    init(
        id: String = UUID().uuidString,
        title: String,
        start: Date,
        duration: TimeInterval? = nil,
        attendees: [Attendee]? = nil,
        calendarEventTitle: String? = nil,
        recurringSeriesId: String? = nil,
        calendarEventId: String? = nil,
        people: [String] = [],
        openItems: Int = 0,
        isLocalOnly: Bool = false,
        localLabel: String? = nil,
        notes: [String] = [],
        quotes: [TellMeetingQuote] = [],
        transcript: [TellTranscriptTurn] = [],
        markers: [TellMeetingMarker] = [],
        includedPreRollSeconds: Int = 0,
        audioChunkCount: Int = 0,
        audioDirectoryName: String? = nil,
        needsTranscription: Bool = false,
        isPartial: Bool = false,
        summary: TellMeetingSummary? = nil,
        syncMeta: String? = nil,
        syncNotes: [TellSyncNote]? = nil,
        syncSegments: [TellSyncSegment]? = nil,
        syncProfile: MeetingPrivacyProfile? = nil,
        syncStarted: Double? = nil
    ) {
        self.id = id
        self.title = title
        self.start = start
        self.duration = duration
        self.attendees = attendees
        self.calendarEventTitle = calendarEventTitle
        self.recurringSeriesId = recurringSeriesId
        self.calendarEventId = calendarEventId
        self.people = people
        self.openItems = openItems
        self.isLocalOnly = isLocalOnly
        self.localLabel = localLabel
        self.notes = notes
        self.quotes = quotes
        self.transcript = transcript
        self.markers = markers
        self.includedPreRollSeconds = max(0, includedPreRollSeconds)
        self.audioChunkCount = max(0, audioChunkCount)
        self.audioDirectoryName = audioDirectoryName
        self.needsTranscription = needsTranscription
        self.isPartial = isPartial
        self.summary = summary
        self.syncMeta = syncMeta
        self.syncNotes = syncNotes
        self.syncSegments = syncSegments
        self.syncProfile = syncProfile
        self.syncStarted = syncStarted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        generatedTitle = try c.decodeIfPresent(String.self, forKey: .generatedTitle)
        title = try c.decode(String.self, forKey: .title)
        start = try c.decode(Date.self, forKey: .start)
        duration = try c.decodeIfPresent(TimeInterval.self, forKey: .duration)
        attendees = try c.decodeIfPresent([Attendee].self, forKey: .attendees)
        calendarEventTitle = try c.decodeIfPresent(String.self, forKey: .calendarEventTitle)
        recurringSeriesId = try c.decodeIfPresent(String.self, forKey: .recurringSeriesId)
        calendarEventId = try c.decodeIfPresent(String.self, forKey: .calendarEventId)
        people = try c.decodeIfPresent([String].self, forKey: .people) ?? []
        openItems = try c.decodeIfPresent(Int.self, forKey: .openItems) ?? 0
        isLocalOnly = try c.decodeIfPresent(Bool.self, forKey: .isLocalOnly) ?? false
        localLabel = try c.decodeIfPresent(String.self, forKey: .localLabel)
        notes = try c.decodeIfPresent([String].self, forKey: .notes) ?? []
        quotes = try c.decodeIfPresent([TellMeetingQuote].self, forKey: .quotes) ?? []
        transcript = try c.decodeIfPresent([TellTranscriptTurn].self, forKey: .transcript) ?? []
        markers = try c.decodeIfPresent([TellMeetingMarker].self, forKey: .markers) ?? []
        includedPreRollSeconds = try c.decodeIfPresent(Int.self, forKey: .includedPreRollSeconds) ?? 0
        audioChunkCount = try c.decodeIfPresent(Int.self, forKey: .audioChunkCount) ?? 0
        audioDirectoryName = try c.decodeIfPresent(String.self, forKey: .audioDirectoryName)
        needsTranscription = try c.decodeIfPresent(Bool.self, forKey: .needsTranscription) ?? false
        isPartial = try c.decodeIfPresent(Bool.self, forKey: .isPartial) ?? false
        summary = try c.decodeIfPresent(TellMeetingSummary.self, forKey: .summary)
        syncMeta = try c.decodeIfPresent(String.self, forKey: .syncMeta)
        syncNotes = try c.decodeIfPresent([TellSyncNote].self, forKey: .syncNotes)
        syncSegments = try c.decodeIfPresent([TellSyncSegment].self, forKey: .syncSegments)
        syncProfile = try? c.decodeIfPresent(MeetingPrivacyProfile.self, forKey: .syncProfile)
        syncStarted = try c.decodeIfPresent(Double.self, forKey: .syncStarted)
    }

    /// Bridges recorded markers into `TellMeetings.TimelineMarker` for export / Mac parity.
    var timelineMarkers: [TimelineMarker] {
        markers.map(\.timelineMarker)
    }

    /// Recorded seconds without the pauses, as on the Mac.
    var recordedDuration: TimeInterval? {
        duration.map { MeetingPauses(markers: timelineMarkers).recorded(until: $0) }
    }

    /// „12:03–14:10“ for the last pause before a turn, by the ID of the first turn after it.
    var pausesBeforeTurns: [String: String] {
        var ranges: [String: String] = [:]
        for pause in MeetingPauses(markers: timelineMarkers).intervals {
            guard let end = pause.end, let turn = transcript.first(where: {
                TellMeetingMarker.seconds(fromTimestamp: $0.timestamp) >= end.rounded(.down)
            }) else { continue }
            let times = [pause.start, end].map { TellMeetingMarker(offsetSeconds: $0, label: "").formattedTimestamp }
            ranges[turn.id] = times.joined(separator: "–")
        }
        return ranges
    }

    func isUpcoming(now: Date) -> Bool {
        start > now && duration == nil
    }

    /// Plain privacy label (`D-017` U5): `"Lokal · POINT"`, `"Lokal · Kunde"`, `"Lokal"`, or `"Standard"`.
    var privacyDisplayLabel: String {
        guard isLocalOnly else { return "Standard" }
        return Self.plainLocalLabel(localLabel).map { "Lokal · \($0)" } ?? "Lokal"
    }

    /// The part of a `Lokal` label after `"Lokal · "` (`"POINT"`, `"Wiederhergestellt"`), `nil` for a
    /// plain `Lokal`. Labels older builds stored with the prefix (`"Lokal · Wiederhergestellt"`)
    /// never show it twice.
    static func plainLocalLabel(_ label: String?) -> String? {
        var plain = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        while plain.hasPrefix("Lokal ·") {
            plain = plain.dropFirst("Lokal ·".count).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return plain.isEmpty || plain == "Lokal" ? nil : plain
    }

    /// Maps into `TellCore.MeetingPrivacyProfile` so `TellSync` enforces the same hard invariant.
    var privacyProfile: MeetingPrivacyProfile {
        guard isLocalOnly else { return .privat }
        let normalized = localLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return normalized.contains("point") ? .point : .kunde
    }

    var subtitle: String {
        var parts: [String] = []
        // A Lokal meeting's badge already names its label (e.g. „Kunde“): never a second time here.
        let badge = isLocalOnly ? Self.plainLocalLabel(localLabel) : nil
        let others = people.filter { person in
            guard let badge else { return true }
            return person.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(badge) != .orderedSame
        }
        if !others.isEmpty { parts.append(others.joined(separator: ", ")) }
        // `openItems` counts the summary's to-dos (`TellCompanionStore`), so it says what is open.
        if openItems > 0 {
            parts.append(openItems == 1
                ? String(localized: "1 open task")
                : String(format: String(localized: "%lld open tasks"), Int64(openItems)))
        }
        return parts.joined(separator: " · ")
    }

    var durationText: String? {
        guard let duration = recordedDuration else { return nil }
        return "\(max(1, Int((duration / 60).rounded()))) min"
    }
}

enum TellMeetingStoreError: Error, Sendable {
    case localStorageUnavailable
}

/// Physically separates `Standard` meetings (`meetings-standard.json`) from `Lokal` meetings
/// (`meetings-local.json`, protected with `FileProtectionType.complete` and excluded from backups).
nonisolated struct TellMeetingStore: Sendable {
    let directory: URL

    var standardURL: URL { directory.appendingPathComponent("meetings-standard.json") }
    var localURL: URL { directory.appendingPathComponent("meetings-local.json") }
    /// `Lokal` meetings saved while `meetings-local.json` could not be read. Like the recordings, readable after
    /// the first unlock, so a relaunch on a locked iPhone still has them.
    var pendingLocalURL: URL { directory.appendingPathComponent("meetings-local-pending.json") }
    /// Durable, lockscreen-readable registry (`meetingID -> LockMarker`: label and origin in one entry, one atomic write)
    /// so a retroactively locked meeting without an audio folder can never leak back as `Standard` if the process dies
    /// between writing local and standard files. Entries from before Build 22 are a bare label (`LockMarker.origin` nil).
    var lockedIDsURL: URL { directory.appendingPathComponent("meetings-locked-ids.json") }
    /// Spillover lock markers written while `meetings-locked-ids.json` is unreadable/damaged; reconciled into
    /// `meetings-locked-ids.json` before sync is permitted again.
    var pendingLockedIDsURL: URL { directory.appendingPathComponent("meetings-locked-ids-pending.json") }
    /// Before Build 22 (Astra Re-Check #2): who set a lock, by meeting ID, apart from its label. Read only for a registry
    /// entry that is still a bare label; every new lock carries its origin in `lockedIDsURL`.
    var lockOriginsURL: URL { directory.appendingPathComponent("meetings-lock-origins.json") }
    /// Recording folders of meetings a sync round removed whose deletion failed (`meetingID -> folder name`). Launch
    /// recovery never brings them back; the deletion is retried.
    var pendingFolderDeletionsURL: URL { directory.appendingPathComponent("meetings-folder-deletions.json") }
    /// IDs of meetings the Mac removed (deleted, or made `POINT`/`Kunde`) that left this iPhone: never imported or
    /// exported again, also after a relaunch.
    var removedIDsURL: URL { directory.appendingPathComponent("meetings-removed-ids.json") }
    /// Atomic write-ahead record written when a sync round commits both locks and Mac-removed IDs together. If the
    /// process dies between updating `lockedIDsURL` and `removedIDsURL`, launch reconciles both before loading Standard.
    var pendingSyncTombstonesURL: URL { directory.appendingPathComponent("meetings-sync-tombstones-pending.json") }

    struct PendingSyncTombstones: Codable, Equatable, Sendable {
        var locks: [String: LockMarker]
        var removedIDs: [String]
    }

    enum LockOrigin: String, Codable, Sendable {
        case manual
        case recovered
        case localRecording
    }

    /// One lock: its label and who set it, saved together. Decodes a bare label too (before Build 22: origin `nil`,
    /// looked up in `lockOriginsURL`); such an entry is written back as it was.
    struct LockMarker: Codable, Equatable, Sendable {
        var label: String
        var origin: LockOrigin?

        init(label: String, origin: LockOrigin?) {
            self.label = label
            self.origin = origin
        }

        private enum CodingKeys: String, CodingKey { case label, origin }

        init(from decoder: Decoder) throws {
            if let label = try? decoder.singleValueContainer().decode(String.self) {
                self.init(label: label, origin: nil)
                return
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(label: try container.decode(String.self, forKey: .label),
                      origin: try container.decode(LockOrigin.self, forKey: .origin))
        }

        func encode(to encoder: Encoder) throws {
            guard let origin else {
                var single = encoder.singleValueContainer()
                try single.encode(label)
                return
            }
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(label, forKey: .label)
            try container.encode(origin, forKey: .origin)
        }
    }
    var audioRoot: URL { directory.appendingPathComponent("MeetingsAudio", isDirectory: true) }

    init(directory: URL = TellHistoryStore.defaultDirectory) {
        self.directory = directory
    }

    func loadAll() -> [TellMeeting] {
        TellBackgroundWriter.shared.flush()
        let local = (try? loadLocal()) ?? []
        let pending = (try? loadPendingLocal()) ?? []
        return Self.resolvingDuplicates(local + pending + loadStandardOnly())
    }

    /// Throws while `meetings-local.json` is encrypted or damaged. Only after this succeeded may the file be replaced.
    func loadLocal() throws -> [TellMeeting] {
        TellBackgroundWriter.shared.flush()
        return try loadFileThrowing(at: localURL).map(Self.local)
    }

    /// Throws when `meetings-local-pending.json` exists but cannot be read or decoded, so it is never treated as empty
    /// and overwritten.
    func loadPendingLocal() throws -> [TellMeeting] {
        TellBackgroundWriter.shared.flush()
        return try loadFileThrowing(at: pendingLocalURL).map(Self.local)
    }

    private func loadMarkerMap(at url: URL) throws -> [String: LockMarker] {
        TellBackgroundWriter.shared.flush()
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder.tell.decode([String: LockMarker].self, from: Data(contentsOf: url))
    }

    private static func normalizeMarker(_ label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Lokal" : trimmed
    }

    /// Loads durable lock labels (`meetingID -> localLabel`) across primary and pending lock files.
    /// Fails closed (throws) if either file exists and cannot be read/decoded. If pending markers exist while the
    /// primary registry is readable, reconciles them into `lockedIDsURL` before returning so sync always sees them.
    func loadLockedIDs() throws -> [String: String] {
        try loadLockMarkers().mapValues(\.label)
    }

    /// Like `loadLockedIDs`, with each lock's origin as saved (`nil`: a bare label from before Build 22).
    func loadLockMarkers() throws -> [String: LockMarker] {
        TellBackgroundWriter.shared.flush()
        try reconcilePendingSyncTombstones()
        return try loadRawLockMarkers()
    }

    private func loadRawLockMarkers() throws -> [String: LockMarker] {
        var primary = try loadMarkerMap(at: lockedIDsURL)
        let pendingExists = FileManager.default.fileExists(atPath: pendingLockedIDsURL.path)
        let pending = try loadMarkerMap(at: pendingLockedIDsURL)
        if pendingExists {
            for (id, marker) in pending {
                primary[id] = Self.merging(marker, over: primary[id])
            }
            if !pending.isEmpty {
                try saveRaw(primary, to: lockedIDsURL, protection: .completeUntilFirstUserAuthentication)
            }
            do {
                try FileManager.default.removeItem(at: pendingLockedIDsURL)
            } catch CocoaError.fileNoSuchFile {}
        }
        return primary
    }

    /// `marker` with a normalized label. Without an origin of its own (a label-only update) it keeps the existing
    /// lock's origin; a new lock is `.manual`.
    private static func merging(_ marker: LockMarker, over existing: LockMarker?) -> LockMarker {
        let origin: LockOrigin?
        if let own = marker.origin {
            origin = own
        } else if let existing {
            origin = existing.origin
        } else {
            origin = .manual
        }
        return LockMarker(label: normalizeMarker(marker.label), origin: origin)
    }

    /// Persists durable lock labels (readable after first unlock, excluded from backups) before any Standard write.
    /// An existing lock keeps its origin; a new one is `.manual`. If `lockedIDsURL` is currently unreadable/damaged,
    /// stores markers in `pendingLockedIDsURL` without touching the damaged primary file; they are reconciled into
    /// `lockedIDsURL` as soon as it recovers.
    func recordLockedIDs(_ entries: [String: String]) throws {
        try recordLockMarkers(entries.mapValues { LockMarker(label: $0, origin: nil) })
    }

    /// Saves label and origin of each lock in one atomic write (primary registry, or pending while it is unreadable).
    /// A marker without an origin only updates the label.
    private func recordLockMarkers(_ entries: [String: LockMarker]) throws {
        guard !entries.isEmpty else { return }
        if var merged = try? loadLockMarkers() {
            for (id, marker) in entries {
                merged[id] = Self.merging(marker, over: merged[id])
            }
            try saveRaw(merged, to: lockedIDsURL, protection: .completeUntilFirstUserAuthentication)
            return
        }
        // The primary's origins are unknown here: a label-only marker stays without one and keeps the primary's on
        // reconciliation.
        var pending = try loadMarkerMap(at: pendingLockedIDsURL)
        for (id, marker) in entries {
            let origin = marker.origin ?? pending[id]?.origin
            pending[id] = LockMarker(label: Self.normalizeMarker(marker.label), origin: origin)
        }
        try saveRaw(pending, to: pendingLockedIDsURL, protection: .completeUntilFirstUserAuthentication)
    }

    /// Keep a durable copy through the gap between rewriting the local and standard archives.
    /// The lock marker still excludes it from sync until the confirmed release proceeds.
    func stageConfirmedRelease(_ meeting: TellMeeting) throws {
        var standard = try loadRawStandardThrowing().filter { $0.id != meeting.id }
        var copy = meeting
        copy.isLocalOnly = false
        copy.localLabel = nil
        standard.append(copy)
        try saveFile(standard, to: standardURL)
    }

    /// Drops one lock marker (only for the deliberate „Für Abgleich freigeben“ of a crash-recovered meeting).
    /// Throws while the registry can't be read, so a marker is never lost from a damaged file.
    func removeLockedID(_ id: String) throws {
        var merged = try loadLockMarkers()
        guard merged.removeValue(forKey: id) != nil else { return }
        try saveRaw(merged, to: lockedIDsURL, protection: .completeUntilFirstUserAuthentication)
    }

    /// The locks crash recovery set on its own (`.recovered`); every other lock is `.manual` and absent here. Throws while
    /// the registry, or the pre-Build-22 origin file a bare-label entry still needs, can't be read (never treated as
    /// „all manual“ or „all recovered“).
    func loadLockOrigins() throws -> [String: LockOrigin] {
        let markers = try loadLockMarkers()
        let legacy: [String: LockOrigin]
        if markers.values.contains(where: { $0.origin == nil }), let data = try Self.readIfPresent(lockOriginsURL) {
            legacy = try JSONDecoder.tell.decode([String: LockOrigin].self, from: data)
        } else {
            legacy = [:]
        }
        var recovered: [String: LockOrigin] = [:]
        for (id, marker) in markers where (marker.origin ?? legacy[id]) == .recovered {
            recovered[id] = .recovered
        }
        return recovered
    }

    /// Crash recovery locked `id` on its own (fail closed): label and origin `.recovered` in one atomic write.
    func recordRecoveredLock(meetingID id: String, label: String) throws {
        try recordLockMarkers([id: LockMarker(label: label, origin: .recovered)])
    }

    /// The person locks `id` with `label`: label and origin `.manual` in one atomic write. When it fails, the lock is
    /// exactly as before (never a relabeled lock that still counts as `.recovered`).
    func recordLocalRecording(id: String) throws {
        try recordLockMarkers([id: LockMarker(label: "Lokal", origin: .localRecording)])
    }

    func recordManualLock(meetingID id: String, label: String) throws {
        try recordLockMarkers([id: LockMarker(label: label, origin: .manual)])
    }

    func loadPendingFolderDeletions() throws -> [String: String] {
        TellBackgroundWriter.shared.flush()
        guard let data = try Self.readIfPresent(pendingFolderDeletionsURL) else { return [:] }
        return try JSONDecoder.tell.decode([String: String].self, from: data)
    }

    /// Meetings the Mac removed that left this iPhone. A missing file holds none; an unreadable or damaged one throws.
    func loadRemovedIDs() throws -> Set<String> {
        TellBackgroundWriter.shared.flush()
        try reconcilePendingSyncTombstones()
        return try loadRawRemovedIDs()
    }

    private func loadRawRemovedIDs() throws -> Set<String> {
        guard let data = try Self.readIfPresent(removedIDsURL) else { return [] }
        return Set(try JSONDecoder.tell.decode([String].self, from: data))
    }

    /// Commits locks and Mac-removed IDs together in one atomic write-ahead file, then reconciles both primary
    /// registries. A crash between updating the two primary files is resolved atomically on the next read.
    func recordSyncTombstones(locks: [String: String], removedIDs: Set<String>) throws {
        guard !locks.isEmpty || !removedIDs.isEmpty else { return }
        var combinedLocks: [String: LockMarker] = [:]
        var combinedRemoved: Set<String> = []
        if let existingData = try Self.readIfPresent(pendingSyncTombstonesURL) {
            let existing = try JSONDecoder.tell.decode(PendingSyncTombstones.self, from: existingData)
            combinedLocks = existing.locks
            combinedRemoved = Set(existing.removedIDs)
        }
        for (id, label) in locks {
            combinedLocks[id] = Self.merging(LockMarker(label: label, origin: nil), over: combinedLocks[id])
        }
        combinedRemoved.formUnion(removedIDs)
        let payload = PendingSyncTombstones(locks: combinedLocks, removedIDs: combinedRemoved.sorted())
        try saveRaw(payload, to: pendingSyncTombstonesURL, protection: .completeUntilFirstUserAuthentication)
        try reconcilePendingSyncTombstones()
    }

    /// Reconciles an unfinished sync-tombstone commit into `lockedIDsURL` and `removedIDsURL` before either registry
    /// is read. Throws (fail-closed) if the pending file or either target registry is unreadable.
    func reconcilePendingSyncTombstones() throws {
        guard let data = try Self.readIfPresent(pendingSyncTombstonesURL) else { return }
        let pending = try JSONDecoder.tell.decode(PendingSyncTombstones.self, from: data)
        if !pending.locks.isEmpty {
            var primary = try loadRawLockMarkers()
            for (id, marker) in pending.locks {
                primary[id] = Self.merging(marker, over: primary[id])
            }
            try saveRaw(primary, to: lockedIDsURL, protection: .completeUntilFirstUserAuthentication)
        }
        if !pending.removedIDs.isEmpty {
            let stored = try loadRawRemovedIDs()
            let union = stored.union(pending.removedIDs)
            if union.count != stored.count {
                try saveRaw(union.sorted(), to: removedIDsURL, protection: .completeUntilFirstUserAuthentication)
            }
        }
        do {
            try FileManager.default.removeItem(at: pendingSyncTombstonesURL)
        } catch CocoaError.fileNoSuchFile {}
    }

    func savePendingFolderDeletions(_ deletions: [String: String]) throws {
        guard !deletions.isEmpty else {
            do {
                try FileManager.default.removeItem(at: pendingFolderDeletionsURL)
            } catch CocoaError.fileNoSuchFile {}
            return
        }
        try saveRaw(deletions, to: pendingFolderDeletionsURL, protection: .completeUntilFirstUserAuthentication)
    }

    /// `nil` only when the file does not exist (`ENOENT`); every other read error throws.
    static func readIfPresent(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
    }

    /// One entry per ID, newest first. `Lokal` always wins over `Standard`, otherwise the earlier entry.
    static func resolvingDuplicates(_ meetings: [TellMeeting]) -> [TellMeeting] {
        byID(meetings).values.sorted { ($0.start, $0.id) > ($1.start, $1.id) }
    }

    static func byID(_ meetings: [TellMeeting]) -> [String: TellMeeting] {
        Dictionary(meetings.map { ($0.id, $0) }, uniquingKeysWith: { first, second in
            second.isLocalOnly && !first.isLocalOnly ? second : first
        })
    }

    private static func local(_ meeting: TellMeeting) -> TellMeeting {
        var copy = meeting
        copy.isLocalOnly = true
        return copy
    }

    /// Returns ONLY syncable (`Standard`) meetings; never reads `meetings-local.json` and fails closed if `lockedIDsURL`
    /// cannot be read so a locked meeting without audio can never leak back as `Standard`.
    func loadStandardOnly() -> [TellMeeting] {
        guard let locked = try? loadLockedIDs() else { return [] }
        return ((try? loadFileThrowing(at: standardURL)) ?? []).filter { !$0.isLocalOnly && locked[$0.id] == nil }
    }

    /// Reads raw entries from `meetings-standard.json` without dropping locked IDs (used on reload so stale copies can
    /// be promoted to `Lokal` with their recorded label instead of silently disappearing).
    func loadRawStandard() -> [TellMeeting] {
        (try? loadRawStandardThrowing()) ?? []
    }

    /// Like `loadRawStandard`, but an unreadable or damaged file throws: only a missing file means „no meetings“.
    func loadRawStandardThrowing() throws -> [TellMeeting] {
        TellBackgroundWriter.shared.flush()
        return try loadFileThrowing(at: standardURL)
    }

    /// `keepingLocalFile` leaves `meetings-local.json` alone; `keepingPendingFile` leaves `meetings-local-pending.json`
    /// alone. `keepingUnloadedStandard` is for an unreadable lock registry, which stays as it is: `meetings` then lacks
    /// what `standardURL` holds. Durable lock IDs and `Lokal` files are written BEFORE `standardURL`.
    func saveAll(
        _ meetings: [TellMeeting],
        keepingLocalFile: Bool = false,
        keepingPendingFile: Bool = false,
        keepingUnloadedStandard: Bool = false
    ) throws {
        var standard = meetings.filter { !$0.isLocalOnly }
        let local = meetings.filter { $0.isLocalOnly }
        if !local.isEmpty {
            let markers = Dictionary(
                local.map { ($0.id, $0.localLabel ?? "Lokal") },
                uniquingKeysWith: { _, latest in latest }
            )
            // Always record durable lock markers — even while primary registry is unreadable (writes to pending).
            try recordLockedIDs(markers)
        }
        if keepingUnloadedStandard {
            let known = Set(meetings.map(\.id))
            standard += try loadFileThrowing(at: standardURL).filter { !known.contains($0.id) }
        }
        if keepingLocalFile {
            if keepingPendingFile {
                if !local.isEmpty {
                    throw TellMeetingStoreError.localStorageUnavailable
                }
            } else {
                try saveFile(local, to: pendingLocalURL, protection: .completeUntilFirstUserAuthentication)
            }
        } else {
            try saveFile(local, to: localURL, protection: .complete)
        }
        try saveFile(standard, to: standardURL)
        // Last, so a file that can't be removed keeps nothing else from being saved. It still throws: what is left in
        // it comes back on the next launch.
        if !keepingLocalFile, !keepingPendingFile {
            do {
                try FileManager.default.removeItem(at: pendingLocalURL)
            } catch CocoaError.fileNoSuchFile {}
        }
    }

    /// Non-blocking save for bursts of transcript/editor updates: coalesces per archive and
    /// writes on the background writer. Readers flush the writer before reading.
    func saveAllCoalesced(
        _ meetings: [TellMeeting],
        keepingLocalFile: Bool = false,
        keepingPendingFile: Bool = false,
        keepingUnloadedStandard: Bool = false
    ) {
        let store = self
        TellBackgroundWriter.shared.submit(key: "meetings:\(directory.path)") {
            try? store.saveAll(
                meetings,
                keepingLocalFile: keepingLocalFile,
                keepingPendingFile: keepingPendingFile,
                keepingUnloadedStandard: keepingUnloadedStandard
            )
        }
    }

    static func split(_ meetings: [TellMeeting], now: Date) -> (next: TellMeeting?, past: [TellMeeting]) {
        let next = meetings.filter { $0.isUpcoming(now: now) }.min { $0.start < $1.start }
        let past = meetings.filter { !$0.isUpcoming(now: now) }.sorted { $0.start > $1.start }
        return (next, past)
    }

    /// A missing file (`ENOENT`) holds no meetings; an unreadable or damaged one throws.
    private func loadFileThrowing(at url: URL) throws -> [TellMeeting] {
        TellBackgroundWriter.shared.flush()
        guard let data = try Self.readIfPresent(url) else { return [] }
        return try JSONDecoder.tell.decode([TellMeeting].self, from: data)
    }

    /// `protection` marks a `Lokal` file, which also stays out of backups.
    private func saveFile(_ meetings: [TellMeeting], to url: URL, protection: FileProtectionType? = nil) throws {
        try saveRaw(meetings, to: url, protection: protection)
    }

    private func saveRaw<T: Encodable & Sendable>(_ value: T, to url: URL, protection: FileProtectionType? = nil) throws {
        let directory = directory
        let protectionRawValue = protection?.rawValue
        try TellBackgroundWriter.shared.perform {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder.tell.encode(value)
            try data.write(to: url, options: [.atomic])
            if let protectionRawValue {
                let protection = FileProtectionType(rawValue: protectionRawValue)
                try? fm.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
                var mutableURL = url
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? mutableURL.setResourceValues(values)
            }
        }
    }
}
