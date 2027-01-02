import Foundation
import os
import TellShared
import TellMeetings

/// Crash-safe sequential WAV chunk spool for iPhone meetings (Oracle P0.1/P0.2/P0.3 hardened):
/// - Writes 0 bytes to disk until `start(preRoll:)` or `append(_:)` is explicitly invoked (`persist = true`).
/// - Writes `manifest.json` **before** any audio (`meetingID`, privacy profile, state, segments) so
///   crash recovery always knows the exact privacy profile (`Lokal · POINT` vs `Standard`) and
///   promotes the recording into exactly one `"unterbrochen, Audio gerettet"` meeting entry.
/// - Streams incoming 16 kHz mono PCM in O(1) into numbered segment partials
///   (`segment-001.pcm.partial` → `chunk-001.wav`), sharing the exact segment number so a kill
///   between chunk write and partial delete NEVER duplicates 30 seconds of audio.
/// - Never discards `pendingSamples` before a write succeeds; any write error propagates cleanly.
/// - Build 21 (P0 #1): incoming samples are journaled into the open `segment-NNN.pcm.partial` BEFORE
///   a chunk rotates, and the tail is written to the next partial BEFORE the old journal goes, so a
///   kill at any point of a rotation keeps every sample exactly once (`recover` walks the chunks).
/// - Build 21 (P1 #7): each chunk records its `offsetSeconds` on the meeting's timeline (pre-roll
///   start = 0), including interruption gaps, so transcript turns and markers line up.
/// - Build 21 (P0 #4): title, people, calendar event and markers live in `manifest.json` as they
///   change, so a crash at minute 47 recovers them with the audio.
/// - Uses `FileProtectionType.completeUntilFirstUserAuthentication` so rotating chunk creation and
///   recovery work reliably while the iPhone is locked (after first unlock) while staying encrypted at rest.
nonisolated final class TellAudioSpool: @unchecked Sendable {
    static let defaultChunkDurationSeconds: TimeInterval = 30.0
    static let defaultSampleRate: Int = 16_000
    /// No per-meeting size cap by default (Build 21): a 10-hour workshop records as long as the
    /// volume keeps `defaultMinFreeBytes` free. A cap is only set where one is wanted (tests).
    static let defaultMaxBytes: Int64? = nil
    /// Stop spooling gracefully when remaining free disk space drops below 500 MB.
    static let defaultMinFreeBytes: Int64 = 500 * 1024 * 1024
    static let requiredFileProtection: FileProtectionType = .completeUntilFirstUserAuthentication
    static let manifestFilename = "manifest.json"

    enum SpoolLimitError: Error, Equatable, Sendable {
        case maxSizeReached(Int64)
        case lowDiskSpace(available: Int64, required: Int64)
    }

    struct Manifest: Codable, Equatable, Sendable {
        enum State: String, Codable, Sendable {
            case recording
            case interrupted
            case completed
            case recovered
            case partial
        }

        struct SegmentRecord: Codable, Equatable, Sendable {
            var index: Int
            var filename: String
            var sampleCount: Int
            /// Where the chunk's first sample sits on the meeting's timeline (pre-roll start = 0),
            /// interruption gaps included. `nil` in folders written before Build 21.
            var offsetSeconds: TimeInterval?
        }

        /// Time on the meeting's timeline without audio (a call, a stalled microphone, a full buffer).
        struct GapRecord: Codable, Equatable, Sendable {
            enum Reason: String, Codable, Sendable {
                case interruption
                case overflow
                case stall
            }

            var atSeconds: TimeInterval
            var seconds: TimeInterval
            var reason: Reason
        }

        var meetingID: String
        var startedAt: Date
        var isLocalOnly: Bool
        var localLabel: String?
        var state: State
        var sampleRate: Int
        var includedPreRollSeconds: Int
        var segments: [SegmentRecord]
        var needsTranscription: Bool
        /// Only new recordings with a retention notice have a date. Restart the clock at durable completion.
        var audioRetentionStart: Date?
        /// Build 21: what a crash must not lose, written as it changes.
        var title: String?
        var attendees: [Attendee]?
        var calendarEventTitle: String?
        var recurringSeriesId: String?
        var people: [String]?
        var calendarEventID: String?
        var markers: [TellMeetingMarker]?
        var gaps: [GapRecord]?

        init(
            meetingID: String,
            startedAt: Date = Date(),
            isLocalOnly: Bool = false,
            localLabel: String? = nil,
            state: State = .recording,
            sampleRate: Int = TellAudioSpool.defaultSampleRate,
            includedPreRollSeconds: Int = 0,
            segments: [SegmentRecord] = [],
            needsTranscription: Bool = false,
            title: String? = nil,
            attendees: [Attendee]? = nil,
            calendarEventTitle: String? = nil,
            recurringSeriesId: String? = nil,
            people: [String]? = nil,
            calendarEventID: String? = nil,
            markers: [TellMeetingMarker]? = nil,
            gaps: [GapRecord]? = nil
        ) {
            self.meetingID = meetingID
            self.startedAt = startedAt
            self.isLocalOnly = isLocalOnly
            self.localLabel = localLabel
            self.state = state
            self.sampleRate = sampleRate
            self.includedPreRollSeconds = max(0, includedPreRollSeconds)
            self.segments = segments
            self.needsTranscription = needsTranscription
            self.title = title
            self.attendees = attendees
            self.calendarEventTitle = calendarEventTitle
            self.recurringSeriesId = recurringSeriesId
            self.people = people
            self.calendarEventID = calendarEventID
            self.markers = markers
            self.gaps = gaps
        }
    }

    /// What `accept` did with samples it took: the chunks it completed and, when a rotation failed
    /// after the samples were journaled, that error (the samples stay journaled and pending).
    struct AcceptResult: Sendable {
        var chunkURLs: [URL]
        var rotationError: Error?
    }

    /// One chunk on the meeting's timeline.
    struct TimelineChunk: Equatable, Sendable {
        let url: URL
        let offsetSeconds: TimeInterval
        let sampleCount: Int
    }

    struct RecoveredFolder: Equatable, Sendable {
        let directory: URL
        let folderName: String
        let manifest: Manifest
        let chunkURLs: [URL]
        let recoveredSamples: Int
        let hadReadError: Bool
        /// End of the rebuilt timeline (pre-roll, chunks and every recorded gap), in seconds.
        var timelineEndSeconds: TimeInterval = 0
        /// Recovery itself locked the meeting (fail closed, `recoveredLocalFallbackLabel`), not a lock anyone chose.
        var lockedByRecovery = false

        /// The meeting's length on its timeline, interruption gaps included (Build 21 P1 #8), never
        /// less than the audio itself.
        var durationSeconds: TimeInterval {
            max(timelineEndSeconds, TimeInterval(recoveredSamples) / TimeInterval(max(1, manifest.sampleRate)))
        }
    }

    struct RecoveryResult: Equatable, Sendable {
        let chunkURLs: [URL]
        let recoveredSamples: Int
        let hadReadError: Bool
    }

    /// Canonical fallback privacy label when a legacy/corrupted recording has no readable manifest
    /// and no trusted existing meeting record (Oracle 2nd Audit P0.2: fail closed to local-only,
    /// never fabricate "POINT" and never downgrade to Standard). The badge adds "Lokal · " itself.
    static let recoveredLocalFallbackLabel = "Wiederhergestellt"

    struct Summary: Equatable, Sendable {
        let directory: URL
        let chunkURLs: [URL]
        let hasPreRoll: Bool
        let preRollSamples: Int
        let totalSamples: Int
        let sampleRate: Int

        var preRollSeconds: TimeInterval {
            TimeInterval(preRollSamples) / TimeInterval(sampleRate)
        }

        var totalDuration: TimeInterval {
            TimeInterval(totalSamples) / TimeInterval(sampleRate)
        }

        var chunkCount: Int { chunkURLs.count }
    }

    let directory: URL
    let meetingID: String
    let sampleRate: Int
    let chunkSampleTarget: Int
    let maxBytes: Int64?
    let minFreeBytes: Int64

    private let lock = NSLock()
    private let fileManager: FileManager
    private let freeSpaceProvider: @Sendable (URL) -> Int64?
    private let wavWriter: (@Sendable ([Int16], Int, URL) throws -> Void)?
    private var manifest: Manifest
    private var directoryPrepared = false
    private var nextChunkIndex = 1
    private var pendingSamples: [Int16] = []
    private var writtenURLs: [URL] = [] {
        didSet { writtenCount.withLock { [count = writtenURLs.count] in $0 = count } }
    }
    /// Readable while `lock` is held for a disk write.
    private let writtenCount = OSAllocatedUnfairLock(initialState: 0)
    private var hasPreRoll = false
    private var preRollSamples = 0
    private var totalWrittenSamples = 0
    private var totalSpoolBytes: Int64 = 0
    private var lastFreeSpaceCheckBytes: Int64 = 0
    private var inflightHandle: FileHandle?
    private var inflightSegmentIndex: Int?
    /// The `segment-NNN.pcm.partial` that journals `pendingSamples`; its first sample is chunk NNN's first.
    private var journalIndex = 1
    /// Timeline position (in samples) one past the newest accepted sample, gaps included.
    private var timelineSamples = 0
    /// Samples at the end of `pendingSamples` that are only in RAM, not in the journal (the disk
    /// refused them when the meeting ended). The next journal write takes them along (P0 #3).
    private var unjournaledSamples = 0
    /// Audio behind a gap that could not be recorded yet (the ring wrapped while the disk was full
    /// at stop). `finalize()` writes the gap and then these samples, after `pendingSamples` (P1 #9).
    private var heldAfterGap: [(gap: Int, reason: Manifest.GapRecord.Reason, samples: [Int16])] = []
    /// Test hook: thrown by every audio write (journal, chunk, pre-roll), like a full disk.
    var writeFaultForTesting: (@Sendable () throws -> Void)?
    /// Test hook: called at each step of a chunk rotation (`chunkWritten`, `nextPartialWritten`).
    var rotationProbeForTesting: (@Sendable (String) -> Void)?
    /// Test hook: thrown by every `manifest.json` write, like a full disk.
    var manifestWriteFaultForTesting: (@Sendable () throws -> Void)?

    init(
        directory: URL,
        chunkDurationSeconds: TimeInterval = TellAudioSpool.defaultChunkDurationSeconds,
        sampleRate: Int = TellAudioSpool.defaultSampleRate,
        maxBytes: Int64? = TellAudioSpool.defaultMaxBytes,
        minFreeBytes: Int64 = TellAudioSpool.defaultMinFreeBytes,
        manifest: Manifest? = nil,
        fileManager: FileManager = .default,
        freeSpaceProvider: (@Sendable (URL) -> Int64?)? = nil,
        wavWriter: (@Sendable ([Int16], Int, URL) throws -> Void)? = nil
    ) {
        self.directory = directory
        self.meetingID = manifest?.meetingID ?? directory.lastPathComponent
        self.sampleRate = max(1, sampleRate)
        self.chunkSampleTarget = max(1, Int((max(0.1, chunkDurationSeconds) * Double(self.sampleRate)).rounded()))
        self.maxBytes = maxBytes.map { max(1, $0) }
        self.minFreeBytes = max(0, minFreeBytes)
        self.fileManager = fileManager
        self.freeSpaceProvider = freeSpaceProvider ?? Self.defaultFreeSpaceBytes
        self.wavWriter = wavWriter
        self.manifest = manifest ?? Manifest(
            meetingID: meetingID,
            startedAt: Date(),
            isLocalOnly: false,
            localLabel: nil,
            state: .recording,
            sampleRate: max(1, sampleRate),
            includedPreRollSeconds: 0
        )
    }

    deinit {
        try? inflightHandle?.close()
    }

    var writtenChunkCount: Int {
        writtenCount.withLock { $0 }
    }

    var writtenChunkURLs: [URL] {
        lock.withLock { writtenURLs }
    }

    var totalRecordedSamples: Int {
        lock.withLock { totalWrittenSamples + pendingSamples.count + heldAfterGap.reduce(0) { $0 + $1.samples.count } }
    }

    var totalRecordedDuration: TimeInterval {
        TimeInterval(totalRecordedSamples) / TimeInterval(sampleRate)
    }

    var currentManifest: Manifest {
        lock.withLock { manifest }
    }

    /// Samples held in RAM until their chunk is written (bounded by one chunk plus one tap buffer).
    var pendingSampleCount: Int {
        lock.withLock { pendingSamples.count + heldAfterGap.reduce(0) { $0 + $1.samples.count } }
    }

    /// Samples that exist only in this object's RAM, in no file on disk (P0 #3). While above zero
    /// the spool must stay alive: releasing it loses them.
    var unjournaledSampleCount: Int {
        lock.withLock { unjournaledSamples + heldAfterGap.reduce(0) { $0 + $1.samples.count } }
    }

    /// Timeline position one past the newest accepted sample, in seconds (gaps included).
    var timelineSeconds: TimeInterval {
        lock.withLock { TimeInterval(timelineSamples) / TimeInterval(sampleRate) }
    }

    /// Updates and atomically persists `manifest.json` (e.g. privacy escalation, interruption, final state).
    func updateManifest(
        state: Manifest.State? = nil,
        isLocalOnly: Bool? = nil,
        localLabel: String?? = nil,
        needsTranscription: Bool? = nil
    ) throws {
        try updateManifest { manifest in
            if let state { manifest.state = state }
            if let isLocalOnly { manifest.isLocalOnly = isLocalOnly }
            if let localLabel { manifest.localLabel = localLabel }
            if let needsTranscription { manifest.needsTranscription = needsTranscription }
        }
    }

    /// Changes the manifest in memory, then writes it atomically. When the write fails the change
    /// stays in memory and goes out with the next manifest write (a chunk rotation, a flush).
    func updateManifest(_ change: (inout Manifest) -> Void) throws {
        try lock.withLock {
            change(&manifest)
            guard directoryPrepared else { return }
            try writeManifestLocked()
        }
    }

    /// Starts persistence (`persist = true`). Creates the directory, writes `manifest.json` FIRST
    /// (before any audio!), and flushes any non-empty Move 37 pre-roll immediately as `preroll-000.wav`.
    @discardableResult
    func start(preRoll: [Int16] = []) throws -> URL? {
        try lock.withLock {
            try prepareDirectoryAndManifestLocked()
            guard !preRoll.isEmpty else { return nil }
            try checkLimitsLocked(additionalBytes: Int64(preRoll.count * 2 + 44))
            let url = directory.appendingPathComponent("preroll-000.wav")
            try writeAtomicProtectedWAV(samples: preRoll, to: url)
            hasPreRoll = true
            preRollSamples = preRoll.count
            totalWrittenSamples += preRoll.count
            totalSpoolBytes += Int64(preRoll.count * 2 + 44)
            // The pre-roll opens the timeline; live audio follows it without a gap.
            timelineSamples += preRoll.count
            writtenURLs.append(url)
            manifest.includedPreRollSeconds = Int((Double(preRoll.count) / Double(sampleRate)).rounded())
            manifest.segments.append(
                Manifest.SegmentRecord(index: 0, filename: "preroll-000.wav", sampleCount: preRoll.count, offsetSeconds: 0)
            )
            try writeManifestLocked()
            return url
        }
    }

    /// Appends 16 kHz mono `Int16` samples and rolls completed 30-second chunks to disk atomically.
    /// Returns any chunk URLs written during this call. Enforces hard per-meeting disk and free-space caps.
    /// Throws when the samples were not taken (limit, journal write) or when a chunk rotation failed
    /// after they were journaled (they stay pending; `finalize()` still writes them).
    @discardableResult
    func append(_ samples: [Int16]) throws -> [URL] {
        let result = try accept(samples)
        if let rotationError = result.rotationError { throw rotationError }
        return result.chunkURLs
    }

    /// Takes `samples` only once they are durably journaled (Build 21 P0 #1 / P0 #3):
    /// 1. Limits are checked and the samples are appended to the open `segment-NNN.pcm.partial`.
    ///    If either fails, nothing changed and the call throws: the caller still owns the samples.
    /// 2. Completed chunks are written as `chunk-NNN.wav`, the remainder goes atomically into the
    ///    next partial, and only then is the old journal removed. A rotation failure is returned in
    ///    `rotationError`; the samples are already safe and stay pending.
    func accept(_ samples: [Int16]) throws -> AcceptResult {
        guard !samples.isEmpty else { return AcceptResult(chunkURLs: [], rotationError: nil) }
        return try lock.withLock {
            try prepareDirectoryAndManifestLocked()
            try writeHeldAfterGapLocked()
            let incomingBytes = Int64(samples.count * 2)
            try checkLimitsLocked(additionalBytes: incomingBytes)
            if unjournaledSamples > 0 {
                // RAM-only samples go into the journal together with the new ones, in one atomic step.
                try writeSegmentPartialAtomicallyLocked(pendingSamples + samples, index: journalIndex)
                unjournaledSamples = 0
            } else {
                try appendSegmentPartialLocked(samples, index: journalIndex)
            }

            pendingSamples.append(contentsOf: samples)
            timelineSamples += samples.count
            totalSpoolBytes += incomingBytes

            var written: [URL] = []
            do {
                try rotateCompletedChunksLocked(into: &written)
                return AcceptResult(chunkURLs: written, rotationError: nil)
            } catch {
                return AcceptResult(chunkURLs: written, rotationError: error)
            }
        }
    }

    /// Takes over samples the journal could not take, in RAM, so the next journal write, `finalize()`
    /// or a retry still writes them. `unjournaledSampleCount` says how many are only here (P0 #3).
    /// `afterGap`: audio the ring overwrote before them and that is not on the timeline yet (P1 #9);
    /// the gap and the samples are written after everything pending.
    func retainUnaccepted(
        _ samples: [Int16],
        afterGap gap: Int = 0,
        reason: Manifest.GapRecord.Reason = .overflow
    ) {
        guard !samples.isEmpty || gap > 0 else { return }
        lock.withLock {
            totalSpoolBytes += Int64(samples.count * 2)
            if gap > 0 || !heldAfterGap.isEmpty {
                heldAfterGap.append((gap: max(0, gap), reason: reason, samples: samples))
                return
            }
            pendingSamples.append(contentsOf: samples)
            unjournaledSamples += samples.count
            timelineSamples += samples.count
        }
    }

    /// Records `samples` of lost audio at the current end of the timeline (the ring buffer wrapped
    /// before the spool could write). Pending audio is written as its own chunk first, so every
    /// chunk stays continuous and the next one starts after the gap.
    /// The gap is in `manifest.json` before it is on the in-memory timeline: when that write fails,
    /// this throws and nothing changed, so the caller keeps its cursor and the retry records the
    /// same gap exactly once (Astra P1 #9).
    @discardableResult
    func noteGap(samples: Int, reason: Manifest.GapRecord.Reason) throws -> Manifest.GapRecord? {
        guard samples > 0 else { return nil }
        return try lock.withLock {
            try prepareDirectoryAndManifestLocked()
            try writeHeldAfterGapLocked()
            try flushPendingLocked()
            let gap = gapRecordLocked(samples: samples, reason: reason)
            var updated = manifest
            updated.gaps = (updated.gaps ?? []) + [gap]
            try writeManifestLocked(updated)
            manifest = updated
            timelineSamples += samples
            return gap
        }
    }

    /// Moves the timeline to the wall clock after a gap (a call, a lost microphone): `seconds` is the
    /// wall-clock time since the meeting started, the pre-roll comes on top. Only moves forward, and
    /// only by more than `minimumGap`, so normal clock drift never splits a chunk. Returns the gap.
    @discardableResult
    func alignTimeline(
        toWallClockSeconds seconds: TimeInterval,
        minimumGap: TimeInterval = 1.0,
        reason: Manifest.GapRecord.Reason = .interruption
    ) throws -> TimeInterval {
        try lock.withLock {
            let target = preRollSamples + Int((max(0, seconds) * Double(sampleRate)).rounded())
            let gap = target - timelineSamples
            guard Double(gap) > minimumGap * Double(sampleRate) else { return 0 }
            try writeHeldAfterGapLocked()
            try flushPendingLocked()
            recordGapLocked(samples: gap, reason: reason)
            if directoryPrepared { try? writeManifestLocked() }
            return TimeInterval(gap) / TimeInterval(sampleRate)
        }
    }

    /// Immediately flushes any buffered partial chunk to disk (`chunk-NNN.wav`).
    /// Called on audio interruption (`.began`), app suspension, or stop so 0 seconds are lost.
    @discardableResult
    func flushCurrentChunk() throws -> URL? {
        try lock.withLock {
            if !directoryPrepared {
                try prepareDirectoryAndManifestLocked()
            }
            guard !pendingSamples.isEmpty else {
                removeSegmentPartialLocked(index: journalIndex)
                journalIndex = nextChunkIndex
                return nil
            }
            let url = try flushPendingLocked()
            try writeManifestLocked()
            return url
        }
    }

    /// Flushes any remaining pending audio, updates `manifest.json` cleanly, and returns the immutable summary.
    @discardableResult
    func finalize(
        finalState: Manifest.State = .completed,
        needsTranscription: Bool = false
    ) throws -> Summary {
        try lock.withLock {
            // Always retry preparing directory + manifest even when buffers are empty (P0 #3).
            try prepareDirectoryAndManifestLocked()
            if !pendingSamples.isEmpty || !heldAfterGap.isEmpty {
                do {
                    try flushPendingLocked()
                    try writeHeldAfterGapLocked()
                } catch {
                    // Keep the on-disk partial intact, mark manifest partial best-effort, and rethrow
                    // so `stopMeeting()` flags `isPartial = true` and preserves `audioDirectoryName`.
                    manifest.state = .partial
                    manifest.needsTranscription = true
                    if directoryPrepared {
                        try? writeManifestLocked()
                    }
                    throw error
                }
            } else {
                removeSegmentPartialLocked(index: journalIndex)
                journalIndex = nextChunkIndex
            }
            manifest.state = finalState
            manifest.needsTranscription = needsTranscription
            try writeManifestLocked()
            return Summary(
                directory: directory,
                chunkURLs: Self.orderedAudioURLs(writtenURLs),
                hasPreRoll: hasPreRoll,
                preRollSamples: preRollSamples,
                totalSamples: totalWrittenSamples,
                sampleRate: sampleRate
            )
        }
    }

    /// Exact PCM sample count of a 16-bit mono WAV file on disk (from file size minus 44-byte RIFF header).
    /// Returns `nil` when file metadata cannot be read (so recovery never mistakes a read error for an empty file).
    static func verifiedWavSampleCount(at url: URL, fileManager: FileManager = .default) -> Int? {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue else {
            return nil
        }
        return size > 44 ? (size - 44) / 2 : 0
    }

    /// Convenience non-optional sample count (`0` if empty or unreadable).
    static func wavSampleCount(at url: URL, fileManager: FileManager = .default) -> Int {
        verifiedWavSampleCount(at: url, fileManager: fileManager) ?? 0
    }

    /// `NNN` of `segment-NNN.pcm.partial` (any number of digits).
    static func segmentIndex(of url: URL) -> Int? {
        let name = url.lastPathComponent
        guard name.hasPrefix("segment-"), name.hasSuffix(".pcm.partial") else { return nil }
        return Int(name.dropFirst("segment-".count).dropLast(".pcm.partial".count))
    }

    static func segmentPartialFilename(index: Int) -> String {
        String(format: "segment-%03d.pcm.partial", index)
    }

    static func chunkFilename(index: Int) -> String {
        String(format: "chunk-%03d.wav", index)
    }

    static func readManifest(in directory: URL, fileManager: FileManager = .default) -> Manifest? {
        let url = directory.appendingPathComponent(manifestFilename)
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder.tell.decode(Manifest.self, from: data)
    }

    static func writeManifest(_ manifest: Manifest, in directory: URL) throws {
        let url = directory.appendingPathComponent(manifestFilename)
        let data = try JSONEncoder.tell.encode(manifest)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    /// Deterministic chronological audio ordering (Oracle 2nd Audit P1.5):
    /// `preroll-NNN.wav` FIRST (numeric index), then `chunk-NNN.wav` (numeric index),
    /// then any other WAV lexicographically. Prevents alphabetical sort putting `preroll-000.wav`
    /// AFTER `chunk-001.wav`.
    static func orderedAudioURLs(_ urls: [URL]) -> [URL] {
        func sortKey(_ url: URL) -> (Int, Int, String) {
            let name = url.deletingPathExtension().lastPathComponent
            if name.hasPrefix("preroll-"), let idx = Int(name.dropFirst("preroll-".count)) {
                return (0, idx, url.lastPathComponent)
            }
            if name.hasPrefix("chunk-"), let idx = Int(name.dropFirst("chunk-".count)) {
                return (1, idx, url.lastPathComponent)
            }
            return (2, 0, url.lastPathComponent)
        }
        return urls.sorted { sortKey($0) < sortKey($1) }
    }

    static func directoryHasUnresolvedPartials(_ directory: URL, fileManager: FileManager = .default) -> Bool {
        let entries = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.contains { url in
            let name = url.lastPathComponent
            return name == "inflight.pcm" || (name.hasPrefix("segment-") && name.hasSuffix(".pcm.partial"))
        }
    }

    static func directoryHasAudioFiles(_ directory: URL, fileManager: FileManager = .default) -> Bool {
        let entries = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.contains { url in
            let name = url.lastPathComponent
            if url.pathExtension.lowercased() == "wav" {
                return wavSampleCount(at: url, fileManager: fileManager) > 0
            }
            return name == "inflight.pcm" || (name.hasPrefix("segment-") && name.hasSuffix(".pcm.partial"))
        }
    }

    /// Crash recovery after an abrupt process kill (`SIGKILL`/Jetsam) mid-chunk:
    /// - For every numbered `segment-NNN.pcm.partial`: if `chunk-NNN.wav` ALREADY exists (>44 B),
    ///   deletes the redundant partial (**0 seconds duplicated!**); otherwise promotes it atomically
    ///   to `chunk-NNN.wav`.
    /// - Oracle 2nd Audit P0.3 + Re-Check P2 #1: directory listing throws on error (never treated as empty),
    ///   unreadable partials and WAV metadata errors set `hadReadError = true` and are NEVER deleted.
    /// - Oracle 2nd Audit P1.5: returned `chunkURLs` are always ordered preroll-first, then chunks by numeric index.
    static func recover(
        in directory: URL,
        sampleRate: Int = defaultSampleRate,
        fileManager: FileManager = .default
    ) throws -> RecoveryResult {
        let entries = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var wavs = orderedAudioURLs(entries.filter { $0.pathExtension.lowercased() == "wav" })
        var hadReadError = false

        // 1. Handle numbered `segment-NNN.pcm.partial` files with strict index deduplication (Oracle P0.1),
        //    in numeric order (`segment-1000` after `segment-999`, meetings run past 8.3 hours).
        let partials = entries
            .filter { $0.lastPathComponent.hasPrefix("segment-") && $0.lastPathComponent.hasSuffix(".pcm.partial") }
            .sorted { segmentIndex(of: $0) ?? .max < segmentIndex(of: $1) ?? .max }

        func chunkSamples(_ index: Int) -> Int? {
            let url = directory.appendingPathComponent(chunkFilename(index: index))
            guard fileManager.fileExists(atPath: url.path),
                  let count = verifiedWavSampleCount(at: url, fileManager: fileManager),
                  count > 0 else { return nil }
            return count
        }

        var unresolved = Set<String>()
        for partialURL in partials where !unresolved.contains(partialURL.lastPathComponent) {
            let name = partialURL.lastPathComponent
            let idxStr = name
                .dropFirst("segment-".count)
                .dropLast(".pcm.partial".count)
            guard let segmentIndex = Int(idxStr) else {
                continue
            }
            let raw: Data
            do {
                raw = try Data(contentsOf: partialURL)
            } catch {
                // Read failure is NOT proof the file is empty — preserve the partial intact!
                hadReadError = true
                continue
            }
            // Build 21 (P0 #1): a journal starts at its chunk's first sample and may run past it
            // (killed mid-rotation). Skip what the chunks written from it already hold; whatever
            // is left belongs at the first chunk index that does not exist yet.
            var remainingStart = 0
            let totalSamples = raw.count / 2
            var targetIndex = segmentIndex
            while remainingStart < totalSamples, let written = chunkSamples(targetIndex) {
                remainingStart += min(written, totalSamples - remainingStart)
                targetIndex += 1
            }
            if remainingStart >= totalSamples {
                // Every sample is in a chunk already: drop the redundant journal (0 s duplicated).
                try? fileManager.removeItem(at: partialURL)
                continue
            }
            let nextJournal = directory.appendingPathComponent(segmentPartialFilename(index: targetIndex))
            if targetIndex != segmentIndex, fileManager.fileExists(atPath: nextJournal.path) {
                // A truncated successor must not discard the only complete copy of the tail.
                let tail = raw[(remainingStart * 2)..<(totalSamples * 2)]
                do {
                    let next = try Data(contentsOf: nextJournal)
                    let common = min(next.count, tail.count)
                    guard next.prefix(common) == tail.prefix(common) else { throw CocoaError(.fileReadCorruptFile) }
                    if next.count < tail.count {
                        try tail.write(to: nextJournal, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    }
                    try fileManager.removeItem(at: partialURL)
                } catch {
                    // Keep both for retry. Converting the successor now would mask the conflict.
                    unresolved.insert(nextJournal.lastPathComponent)
                    hadReadError = true
                }
                continue
            }
            let targetWAV = directory.appendingPathComponent(chunkFilename(index: targetIndex))
            if fileManager.fileExists(atPath: targetWAV.path),
               verifiedWavSampleCount(at: targetWAV, fileManager: fileManager) == nil {
                // A chunk we cannot measure is never overwritten; the journal stays for a later pass.
                hadReadError = true
                continue
            }
            let count = totalSamples - remainingStart
            var samples = [Int16](repeating: 0, count: count)
            _ = samples.withUnsafeMutableBufferPointer { dst in
                raw.copyBytes(to: dst, from: (raw.startIndex + remainingStart * 2)..<(raw.startIndex + totalSamples * 2))
            }
            let wavData = WavWriter.data(samples: samples, sampleRate: sampleRate, channels: 1)
            try wavData.write(to: targetWAV, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var mutableURL = targetWAV
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutableURL.setResourceValues(values)
            try? fileManager.removeItem(at: partialURL)
            if !wavs.contains(where: { $0.lastPathComponent == targetWAV.lastPathComponent }) {
                wavs.append(targetWAV)
            }
        }

        // 2. Legacy fallback: unnumbered `inflight.pcm` from Build 15/16 folders
        let inflightURL = directory.appendingPathComponent("inflight.pcm")
        if fileManager.fileExists(atPath: inflightURL.path) {
            do {
                let raw = try Data(contentsOf: inflightURL)
                if raw.count >= 2 {
                    let sampleCount = raw.count / 2
                    var samples = [Int16](repeating: 0, count: sampleCount)
                    _ = samples.withUnsafeMutableBytes { dst in
                        raw.copyBytes(to: dst, count: sampleCount * 2)
                    }
                    let maxIndex = wavs.compactMap { url -> Int? in
                        let name = url.deletingPathExtension().lastPathComponent
                        guard name.hasPrefix("chunk-"), let idx = Int(name.dropFirst("chunk-".count)) else { return nil }
                        return idx
                    }.max() ?? 0
                    let recoveredURL = directory.appendingPathComponent(chunkFilename(index: maxIndex + 1))
                    let wavData = WavWriter.data(samples: samples, sampleRate: sampleRate, channels: 1)
                    try wavData.write(to: recoveredURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    try? fileManager.removeItem(at: inflightURL)
                    wavs.append(recoveredURL)
                } else {
                    try? fileManager.removeItem(at: inflightURL)
                }
            } catch {
                hadReadError = true
            }
        }

        wavs = orderedAudioURLs(wavs)

        var totalSamples = 0
        for url in wavs {
            if let samples = verifiedWavSampleCount(at: url, fileManager: fileManager) {
                totalSamples += samples
            } else {
                hadReadError = true
            }
        }
        return RecoveryResult(chunkURLs: wavs, recoveredSamples: totalSamples, hadReadError: hadReadError)
    }

    /// Scans `root` at app launch/foreground for any non-active meeting folder that either:
    /// - was interrupted mid-recording (`.recording`/`.interrupted` or leftover `.partial`/`inflight.pcm`), OR
    /// - Oracle 2nd Audit P0.1: has saved audio (even if manifest is `.recovered`/`.completed`/`.partial`)
    ///   whose `meetingID` is NOT yet persisted in `knownMeetingIDs` (e.g. crash between manifest write and `addMeeting`).
    /// - Oracle 2nd Audit P0.2: when `manifest.json` is missing or unreadable, inherits trusted privacy from
    ///   `existingPrivacy(meetingID)` if available, otherwise fails CLOSED to local-only (`recoveredLocalFallbackLabel`).
    /// - Build 21 P0 #1: a recording that never ended cleanly (manifest still `.recording`/`.interrupted`)
    ///   may have asked for `Lokal` while neither the lock registry nor the manifest could be written. It
    ///   fails CLOSED to local-only too; only a final manifest (`.completed`/`.partial`) carries every
    ///   privacy change, because the spool writes its in-memory manifest there.
    /// - `excluding`: folders a live spool still owns (the running meeting, a stopped one whose last
    ///   samples wait in RAM for the disk).
    @discardableResult
    static func cleanupOrphanedRecordings(
        in root: URL,
        excluding excludedDirectories: [URL] = [],
        knownMeetingIDs: Set<String> = [],
        skippingUnknownMeetings: Bool = false,
        existingPrivacy: ((String) -> (isLocalOnly: Bool, localLabel: String?)?)? = nil,
        sampleRate: Int = defaultSampleRate,
        fileManager: FileManager = .default
    ) -> [RecoveredFolder] {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let excludedPaths = Set(excludedDirectories.map(\.standardizedFileURL.path))
        var recoveredFolders: [RecoveredFolder] = []

        for folder in entries {
            guard !excludedPaths.contains(folder.standardizedFileURL.path) else { continue }
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let contents = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            let existingManifest = readManifest(in: folder, fileManager: fileManager)
            let inferredID = existingManifest?.meetingID ?? Self.inferMeetingID(fromFolderName: folder.lastPathComponent)
            guard !skippingUnknownMeetings || knownMeetingIDs.contains(inferredID) else { continue }
            let hasPartials = contents.contains { url in
                let name = url.lastPathComponent
                return name == "inflight.pcm" || (name.hasPrefix("segment-") && name.hasSuffix(".pcm.partial"))
            }
            let hasWAVs = contents.contains { url in
                url.pathExtension.lowercased() == "wav" && wavSampleCount(at: url, fileManager: fileManager) > 0
            }
            let manifestNeedsRecovery = existingManifest.map { $0.state == .recording || $0.state == .interrupted } ?? false
            let missingFromStore = !knownMeetingIDs.contains(inferredID) && (hasWAVs || hasPartials)
            guard hasPartials || manifestNeedsRecovery || missingFromStore else { continue }

            let effectiveSampleRate = existingManifest?.sampleRate ?? sampleRate
            guard let result = try? recover(in: folder, sampleRate: effectiveSampleRate, fileManager: fileManager) else {
                continue
            }

            if result.recoveredSamples <= 0 && !result.hadReadError {
                // Empty stub with 0 audio samples and no read errors — clean up completely so storage never leaks.
                try? fileManager.removeItem(at: folder)
                continue
            }

            let trustedExisting = existingPrivacy?(inferredID)
            let resolvedIsLocal: Bool
            let resolvedLabel: String?
            var lockedByRecovery = false
            if let existingManifest {
                if trustedExisting?.isLocalOnly == true {
                    resolvedIsLocal = true
                    resolvedLabel = trustedExisting?.localLabel ?? existingManifest.localLabel ?? Self.recoveredLocalFallbackLabel
                } else if manifestNeedsRecovery {
                    // Ended uncleanly: an escalation to `Lokal` may never have reached the disk (P0 #1).
                    resolvedIsLocal = true
                    lockedByRecovery = !existingManifest.isLocalOnly || existingManifest.localLabel == nil
                    resolvedLabel = existingManifest.isLocalOnly
                        ? (existingManifest.localLabel ?? Self.recoveredLocalFallbackLabel)
                        : Self.recoveredLocalFallbackLabel
                } else {
                    resolvedIsLocal = existingManifest.isLocalOnly
                    resolvedLabel = existingManifest.isLocalOnly ? existingManifest.localLabel : nil
                }
            } else if let trustedExisting {
                resolvedIsLocal = trustedExisting.isLocalOnly
                resolvedLabel = trustedExisting.isLocalOnly ? trustedExisting.localLabel : nil
            } else {
                // Oracle 2nd Audit P0.2: missing or unreadable manifest -> fail CLOSED to local-only!
                resolvedIsLocal = true
                resolvedLabel = Self.recoveredLocalFallbackLabel
                lockedByRecovery = true
            }

            let orderedURLs = orderedAudioURLs(result.chunkURLs)
            var updatedManifest = existingManifest ?? Manifest(
                meetingID: inferredID,
                startedAt: (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date(),
                isLocalOnly: resolvedIsLocal,
                localLabel: resolvedLabel,
                state: result.hadReadError ? .partial : .recovered,
                sampleRate: effectiveSampleRate,
                includedPreRollSeconds: 0
            )
            updatedManifest.isLocalOnly = resolvedIsLocal
            updatedManifest.localLabel = resolvedLabel
            if hasPartials || manifestNeedsRecovery || result.hadReadError {
                updatedManifest.state = result.hadReadError ? .partial : .recovered
            } else if updatedManifest.state != .completed && updatedManifest.state != .partial {
                updatedManifest.state = .recovered
            }
            updatedManifest.needsTranscription = true
            // Keep each chunk's recorded timeline offset; rescued chunks continue after their predecessor
            // and behind any gap recorded there.
            let chunks = timeline(
                for: orderedURLs,
                manifest: existingManifest,
                sampleRate: effectiveSampleRate,
                fileManager: fileManager
            )
            updatedManifest.segments = chunks.enumerated().map { idx, chunk in
                Manifest.SegmentRecord(
                    index: idx,
                    filename: chunk.url.lastPathComponent,
                    sampleCount: chunk.sampleCount,
                    offsetSeconds: chunk.offsetSeconds
                )
            }
            try? writeManifest(updatedManifest, in: folder)

            recoveredFolders.append(
                RecoveredFolder(
                    directory: folder,
                    folderName: folder.lastPathComponent,
                    manifest: updatedManifest,
                    chunkURLs: orderedURLs,
                    recoveredSamples: result.recoveredSamples,
                    hadReadError: result.hadReadError,
                    timelineEndSeconds: timelineEnd(of: chunks, manifest: updatedManifest),
                    lockedByRecovery: lockedByRecovery
                )
            )
        }
        return recoveredFolders
    }

    /// Each chunk's place on the meeting's timeline (Build 21 P1 #7): the offset the spool recorded
    /// for it, or, for chunks without one (older folders, chunks rescued from a journal), right after
    /// the chunk before it. Offsets never go backwards.
    static func timeline(
        for urls: [URL],
        manifest: Manifest?,
        sampleRate: Int = defaultSampleRate,
        fileManager: FileManager = .default
    ) -> [TimelineChunk] {
        let rate = TimeInterval(max(1, manifest?.sampleRate ?? sampleRate))
        let recorded = Dictionary(
            (manifest?.segments ?? []).compactMap { record in record.offsetSeconds.map { (record.filename, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        // A gap always sits between two chunks, so a chunk without a recorded offset (rescued from
        // its journal after a kill) starts behind every gap that begins where its predecessor ends
        // (Build 21 P1 #8: the call before the rescued chunk stays on the timeline).
        let gaps = (manifest?.gaps ?? []).sorted { $0.atSeconds < $1.atSeconds }
        let tolerance = 1 / rate
        var nextOffset: TimeInterval = 0
        return orderedAudioURLs(urls).map { url in
            let samples = wavSampleCount(at: url, fileManager: fileManager)
            let offset: TimeInterval
            if let stored = recorded[url.lastPathComponent] {
                offset = max(nextOffset, stored)
            } else {
                var position = nextOffset
                for gap in gaps where gap.atSeconds >= nextOffset - tolerance && gap.atSeconds <= position + tolerance {
                    position = max(position, gap.atSeconds + gap.seconds)
                }
                offset = position
            }
            nextOffset = offset + TimeInterval(samples) / rate
            return TimelineChunk(url: url, offsetSeconds: offset, sampleCount: samples)
        }
    }

    /// End of a folder's timeline: its last chunk, or a gap recorded after it (a call the meeting
    /// ended in).
    static func timelineEnd(of chunks: [TimelineChunk], manifest: Manifest?) -> TimeInterval {
        let rate = TimeInterval(max(1, manifest?.sampleRate ?? defaultSampleRate))
        let audioEnd = chunks.map { $0.offsetSeconds + TimeInterval($0.sampleCount) / rate }.max() ?? 0
        let gapEnd = (manifest?.gaps ?? []).map { $0.atSeconds + $0.seconds }.max() ?? 0
        return max(audioEnd, gapEnd)
    }

    private static func inferMeetingID(fromFolderName folderName: String) -> String {
        if let range = folderName.range(of: "-m-") {
            return String(folderName[folderName.index(after: range.lowerBound)...])
        }
        return "m-rec-\(folderName)"
    }

    // MARK: - Private (Lock Held)

    private static func defaultFreeSpaceBytes(for url: URL) -> Int64? {
        let probe = url.deletingLastPathComponent()
        return (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    private func checkLimitsLocked(additionalBytes: Int64) throws {
        let projected = totalSpoolBytes + additionalBytes
        if let maxBytes, projected > maxBytes {
            throw SpoolLimitError.maxSizeReached(maxBytes)
        }
        // Check volume free space at start and every ~2 MB written (avoids syscall per 85 ms buffer).
        if minFreeBytes > 0, (totalSpoolBytes == 0 || projected - lastFreeSpaceCheckBytes >= 2 * 1024 * 1024) {
            lastFreeSpaceCheckBytes = projected
            if let available = freeSpaceProvider(directory), available < minFreeBytes {
                throw SpoolLimitError.lowDiskSpace(available: available, required: minFreeBytes)
            }
        }
    }

    private func segmentPartialURL(index: Int) -> URL {
        directory.appendingPathComponent(Self.segmentPartialFilename(index: index))
    }

    private func ensureSegmentPartialHandleLocked(index: Int) throws -> FileHandle {
        if let existing = inflightHandle, inflightSegmentIndex == index {
            return existing
        }
        if let existing = inflightHandle {
            try? existing.close()
            inflightHandle = nil
            inflightSegmentIndex = nil
        }
        let targetURL = segmentPartialURL(index: index)
        if !fileManager.fileExists(atPath: targetURL.path) {
            let created = fileManager.createFile(
                atPath: targetURL.path,
                contents: nil,
                attributes: [.protectionKey: Self.requiredFileProtection]
            )
            if !created {
                throw CocoaError(.fileWriteUnknown)
            }
            var mutableURL = targetURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutableURL.setResourceValues(values)
        }
        let handle = try FileHandle(forWritingTo: targetURL)
        try handle.seekToEnd()
        inflightHandle = handle
        inflightSegmentIndex = index
        return handle
    }

    /// O(1) incremental append to `segment-NNN.pcm.partial` (zero atomic temp-file storms!).
    /// A failed write is cut back, so a retry of the same samples never journals them twice.
    private func appendSegmentPartialLocked(_ newSamples: [Int16], index: Int) throws {
        guard !newSamples.isEmpty else { return }
        try writeFaultForTesting?()
        let handle = try ensureSegmentPartialHandleLocked(index: index)
        let before = try handle.offset()
        let bytes = newSamples.withUnsafeBytes { Data($0) }
        do {
            try handle.write(contentsOf: bytes)
        } catch {
            try? handle.truncate(atOffset: before)
            try? handle.close()
            inflightHandle = nil
            inflightSegmentIndex = nil
            throw error
        }
    }

    /// Writes the samples after a rotation as the next journal in one atomic step.
    private func writeSegmentPartialAtomicallyLocked(_ samples: [Int16], index: Int) throws {
        try writeFaultForTesting?()
        if let handle = inflightHandle, inflightSegmentIndex == index {
            try? handle.close()
            inflightHandle = nil
            inflightSegmentIndex = nil
        }
        let url = segmentPartialURL(index: index)
        let data = samples.withUnsafeBytes { Data($0) }
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    /// Writes every completed chunk, then the remainder as the next journal, then drops the old
    /// journal. At every step the disk holds each sample at least once and `recover` removes doubles.
    private func rotateCompletedChunksLocked(into written: inout [URL]) throws {
        guard pendingSamples.count >= chunkSampleTarget else { return }
        let oldJournal = journalIndex
        while pendingSamples.count >= chunkSampleTarget {
            let offset = timelineSamples - pendingSamples.count
            let slice = Array(pendingSamples.prefix(chunkSampleTarget))
            let url = try writeNextChunkLocked(samples: slice, offsetSamples: offset)
            rotationProbeForTesting?("chunkWritten")
            pendingSamples.removeFirst(chunkSampleTarget)
            written.append(url)
        }
        if !pendingSamples.isEmpty {
            try writeSegmentPartialAtomicallyLocked(pendingSamples, index: nextChunkIndex)
            rotationProbeForTesting?("nextPartialWritten")
        }
        removeSegmentPartialLocked(index: oldJournal)
        journalIndex = nextChunkIndex
        unjournaledSamples = 0
        try writeManifestLocked()
    }

    /// Writes all pending samples as the next chunk, then drops their journal.
    @discardableResult
    private func flushPendingLocked() throws -> URL? {
        guard !pendingSamples.isEmpty else { return nil }
        let offset = timelineSamples - pendingSamples.count
        let url = try writeNextChunkLocked(samples: pendingSamples, offsetSamples: offset)
        pendingSamples.removeAll(keepingCapacity: false)
        unjournaledSamples = 0
        removeSegmentPartialLocked(index: journalIndex)
        journalIndex = nextChunkIndex
        return url
    }

    /// Writes audio retained behind an unrecorded gap: pending audio first, then each gap (persisted
    /// in `manifest.json` before mutating timeline/clearing the held gap!) and its samples as their
    /// own chunk. Any failure leaves the unpersisted gap and samples intact for the next retry.
    private func writeHeldAfterGapLocked() throws {
        guard !heldAfterGap.isEmpty else { return }
        try flushPendingLocked()
        while let held = heldAfterGap.first {
            if held.gap > 0 {
                let previousTimeline = timelineSamples
                let previousGaps = manifest.gaps
                _ = recordGapLocked(samples: held.gap, reason: held.reason)
                do {
                    try writeManifestLocked()
                } catch {
                    timelineSamples = previousTimeline
                    manifest.gaps = previousGaps
                    throw error
                }
                heldAfterGap[0].gap = 0
            }
            if !held.samples.isEmpty {
                _ = try writeNextChunkLocked(samples: held.samples, offsetSamples: timelineSamples)
                timelineSamples += held.samples.count
            }
            heldAfterGap.removeFirst()
            try writeManifestLocked()
        }
    }

    /// A gap of `samples` at the current end of the timeline.
    private func gapRecordLocked(samples: Int, reason: Manifest.GapRecord.Reason) -> Manifest.GapRecord {
        let rate = TimeInterval(sampleRate)
        return Manifest.GapRecord(
            atSeconds: TimeInterval(timelineSamples) / rate,
            seconds: TimeInterval(samples) / rate,
            reason: reason
        )
    }

    /// `pendingSamples` must be empty: a gap always sits between two chunks.
    @discardableResult
    private func recordGapLocked(samples: Int, reason: Manifest.GapRecord.Reason) -> Manifest.GapRecord {
        let gap = gapRecordLocked(samples: samples, reason: reason)
        timelineSamples += samples
        manifest.gaps = (manifest.gaps ?? []) + [gap]
        return gap
    }

    private func removeSegmentPartialLocked(index: Int) {
        if let handle = inflightHandle, inflightSegmentIndex == index {
            try? handle.close()
            inflightHandle = nil
            inflightSegmentIndex = nil
        }
        try? fileManager.removeItem(at: segmentPartialURL(index: index))
    }

    /// Creates the folder and writes the first `manifest.json`. Counts as prepared only once both
    /// are on disk, so a folder the disk refused (ENOSPC while `start()` ran) is prepared again by
    /// the next audio write, `finalize()` included, instead of writing into nothing (Astra P0 #3).
    private func prepareDirectoryAndManifestLocked() throws {
        guard !directoryPrepared else { return }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var mutableDir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableDir.setResourceValues(values)
        try? fileManager.setAttributes(
            [.protectionKey: Self.requiredFileProtection],
            ofItemAtPath: directory.path
        )
        try writeManifestLocked()
        directoryPrepared = true
    }

    private func writeManifestLocked(_ manifest: Manifest? = nil) throws {
        try manifestWriteFaultForTesting?()
        try Self.writeManifest(manifest ?? self.manifest, in: directory)
    }

    private func writeNextChunkLocked(samples: [Int16], offsetSamples: Int) throws -> URL {
        let index = nextChunkIndex
        let filename = Self.chunkFilename(index: index)
        let url = directory.appendingPathComponent(filename)
        try writeAtomicProtectedWAV(samples: samples, to: url)
        nextChunkIndex += 1
        totalWrittenSamples += samples.count
        writtenURLs.append(url)
        manifest.segments.append(
            Manifest.SegmentRecord(
                index: index,
                filename: filename,
                sampleCount: samples.count,
                offsetSeconds: TimeInterval(max(0, offsetSamples)) / TimeInterval(sampleRate)
            )
        )
        return url
    }

    private func writeAtomicProtectedWAV(samples: [Int16], to url: URL) throws {
        try writeFaultForTesting?()
        if let wavWriter {
            try wavWriter(samples, sampleRate, url)
            return
        }
        let wavData = WavWriter.data(samples: samples, sampleRate: sampleRate, channels: 1)
        try wavData.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }
}
