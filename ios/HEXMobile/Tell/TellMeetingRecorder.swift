import AVFAudio
import Foundation
import Observation
import os
import TellMeetings
import TellShared
import UIKit

/// Crash-safe iPhone Meeting Recorder implementing:
/// - **Move 37 (Primary):** While Tell's Warm Session is armed, keepalive audio feeds a 60-s
///   RAM-only `TellAudioRingBuffer` (0 bytes on disk). Tapping **Meeting** sets `persist = true`
///   for a 0 ms start, flushing `preroll-000.wav` and continuing into 30-s atomic WAV chunks
///   without cold background audio activation.
/// - **Direct Move (Fallback):** When no Warm Session is armed, `StartMeetingIntent`
///   (`AudioRecordingIntent` + `LiveActivityIntent`) activates `AVAudioSession` (`.mixWithOthers`,
///   no `.duckOthers`) and spools 30-s WAV chunks directly from cold start.
/// - **Interruption Resilience:** Call / Siri `.began` flushes the active chunk and logs an
///   automatic marker; `.ended(shouldResume: true)` reactivates and resumes spooling cleanly.
/// - **Pause:** the user closes the microphone and continues in the same meeting. The timeline stays
///   the wall clock; the recorded time leaves the pause out (`MeetingPauses`, shared with the Mac).
/// - **Privacy (`D-019 E3`):** `Lokal` (`POINT` / `Kunde`) meetings stay strictly on this iPhone
///   (0 bytes ever synced).
@MainActor
@Observable
final class TellMeetingRecorder {
    static let shared = TellMeetingRecorder.makeShared()

    private static func makeShared() -> TellMeetingRecorder {
        TellMeetingRecorder(
            audio: DictationController.shared.audio,
            companion: TellCompanionStore.shared,
            transcribeChunk: { url in
                await Self.transcribeWithSharedController(url)
            },
            isModelReady: { DictationController.shared.isModelReady },
            transcriptionWorker: .shared
        )
    }

    nonisolated private static func transcribeWithSharedController(_ url: URL) async -> String? {
        // Never run CoreML / Parakeet transcription while app is in background (locked iPhone) —
        // avoids GPU/ANE background kill & Jetsam; audio chunks remain safely persisted on disk.
        guard await MainActor.run(body: { UIApplication.shared.applicationState != .background }) else { return nil }
        return await Self.transcribeMeetingAudio(url) { url in
            let transcriber = await MainActor.run {
                UIApplication.shared.applicationState != .background && DictationController.shared.isModelReady
                    ? DictationController.shared.transcriber : nil
            }
            guard let transcriber else { throw CancellationError() }
            return try await transcriber.transcribe(url)
        }
    }

    /// The on-device engines read URLs. Only the temporary recognition copy is leveled.
    nonisolated static func transcribeMeetingAudio(
        _ url: URL,
        using transcribe: @Sendable (URL) async throws -> String
    ) async -> String? {
        guard let original = try? WavReader.read16kMono(url.path) else { return nil }
        // A low signal-to-noise ratio can rule out gain even when the engine can hear words.
        guard let speech = MeetingAudioLeveler.prepare(original), speech != original else {
            return await transcribeChunk(url, using: transcribe)
        }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: copy) }
        do {
            try WavWriter.data(samples: speech).write(to: copy, options: [.atomic, .completeFileProtection])
        } catch {
            // Keep the job pending if the protected copy cannot be written.
            return nil
        }
        return await transcribeChunk(copy, using: transcribe)
    }

    /// Maps transcriber outcomes for a meeting chunk: text or foreign-script text is kept,
    /// confirmed silence (`NoSpeechError`) completes cleanly as `""`, and real errors return `nil`
    /// so the chunk retries later without losing audio.
    nonisolated static func transcribeChunk(
        _ url: URL,
        using transcribe: @Sendable (URL) async throws -> String
    ) async -> String? {
        do {
            return try await transcribe(url)
        } catch let foreign as SpeechCheck.ForeignScript {
            // A meeting can have speakers of other languages: it keeps what was heard, and a
            // chunk without text would never let it finish.
            return foreign.text
        } catch where EmptyCapture.meansNoSpeech(error) {
            return ""
        } catch {
            return nil
        }
    }

    nonisolated enum StartPath: String, Codable, Equatable, Sendable {
        case move37WarmPreRoll
        case directMoveColdStart
    }

    nonisolated enum Phase: Equatable, Sendable {
        case idle
        case warmReady(expiresAt: Date)
        case recording(startedAt: Date, startPath: StartPath)
        case interrupted(startedAt: Date, interruptedAt: Date, startPath: StartPath)
        /// Paused by the user: only the user continues it, never the end of a call or a new microphone.
        case paused(startedAt: Date, pausedAt: Date, startPath: StartPath)
        /// This meeting is still being written to disk.
        case stopping(meetingID: String)
    }

    /// Between CoreAudio's tap thread and the meeting's files. The tap only copies samples into
    /// the RAM ring buffer, warm or recording; while recording, `spoolQueue` writes what arrived.
    /// Build 21 (P0 #3): the ring is only advanced once the spool has journaled the samples, so a
    /// full disk or the size cap leaves them in RAM, and audio the ring had to overwrite meanwhile
    /// becomes a recorded gap instead of a silent loss.
    nonisolated final class AudioTapBridge: @unchecked Sendable {
        private enum Mode {
            case idle
            case warmRingBuffer
            case persisting(TellAudioSpool)
        }

        private let ringBuffer: TellAudioRingBuffer
        private let spoolQueue = DispatchQueue(label: "app.usetell.Tell.meeting.spool", qos: .userInitiated)
        private let arrived: any DispatchSourceUserDataAdd
        private let mode = OSAllocatedUnfairLock(initialState: Mode.idle)
        private let failureHandlerLock = OSAllocatedUnfairLock<(@Sendable (String, Error) -> Void)?>(initialState: nil)
        private let gapHandlerLock = OSAllocatedUnfairLock<(@Sendable (String, TellAudioSpool.Manifest.GapRecord) -> Void)?>(
            initialState: nil
        )
        /// Meetings whose first failure was reported.
        private let failedMeetingIDs = OSAllocatedUnfairLock(initialState: Set<String>())
        /// Audio deliveries while persisting: the capture watchdog's pulse.
        private let deliveries = OSAllocatedUnfairLock(initialState: 0)
        private var meter = MeetingAudibility() // spoolQueue only
        private let signal = OSAllocatedUnfairLock(initialState: MeetingAudibility.Status.audible)
        var audibility: MeetingAudibility.Status { signal.withLock { $0 } }

        /// `spoolQueue` only: sequence number of the next sample the spool expects from the ring.
        /// Never moves past audio the ring overwrote until that gap is on the timeline (P1 #9).
        private var nextSequence: Int64?
        /// Guarded by `mode`: hand-offs queued by `setIdle()` that have not read the ring yet. While
        /// one is pending, the ring holds a meeting's tail and nothing clears or reuses it (P0 #2).
        private var pendingHandOffs = 0

        var onSpoolFailure: (@Sendable (String, Error) -> Void)? {
            get { failureHandlerLock.withLock { $0 } }
            set { failureHandlerLock.withLock { $0 = newValue } }
        }

        /// Audio the ring overwrote before the spool could write it (meeting ID, gap on the timeline).
        var onGap: (@Sendable (String, TellAudioSpool.Manifest.GapRecord) -> Void)? {
            get { gapHandlerLock.withLock { $0 } }
            set { gapHandlerLock.withLock { $0 = newValue } }
        }

        var deliveredBufferCount: Int {
            deliveries.withLock { $0 }
        }

        init(ringBuffer: TellAudioRingBuffer) {
            self.ringBuffer = ringBuffer
            arrived = DispatchSource.makeUserDataAddSource(queue: spoolQueue)
            arrived.setEventHandler { [weak self] in self?.writeArrived() }
            arrived.activate()
        }

        func reportSpoolFailure(meetingID: String, error: Error) {
            let first = failedMeetingIDs.withLock { $0.insert(meetingID).inserted }
            let ns = error as NSError
            KeyboardProbeLog.shared.write("meeting spool failure (id=\(meetingID)): \(ns.domain) \(ns.code) \(error)")
            if first {
                onSpoolFailure?(meetingID, error)
            }
        }

        /// Stops listening. A meeting's unwritten audio still reaches its spool (after any write in
        /// flight, up to this moment); everything else in RAM is zeroed. Build 21 (P0 #2): a second
        /// call (a stop right after an interruption) never clears the ring under a hand-off that has
        /// not read it yet; that hand-off clears it once the tail is with the spool.
        func setIdle() {
            mode.withLock { mode in
                if case .persisting(let spool) = mode {
                    let cutoff = ringBuffer.writeSequence
                    pendingHandOffs += 1
                    spoolQueue.async { self.handOff(to: spool, upTo: cutoff) }
                } else if pendingHandOffs == 0 {
                    ringBuffer.clear()
                }
                mode = .idle
            }
        }

        /// Blocks until every queued hand-off has read the ring. Never call on `spoolQueue`.
        func awaitPendingHandOffs() {
            if mode.withLock({ _ in pendingHandOffs > 0 }) {
                spoolQueue.sync {}
            }
        }

        private func resetMeter() {
            meter = MeetingAudibility()
            signal.withLock { $0 = .audible }
        }

        func armWarmRingBuffer() {
            ringBuffer.reserve()
            mode.withLock { $0 = .warmRingBuffer }
        }

        /// Routes live audio to `spool` with no gap after the warm session's RAM pre-roll
        /// (Move 37), or from now on. Returns the pre-roll's samples.
        func begin(_ spool: TellAudioSpool, keepingPreRoll: Bool) -> Int {
            // The last meeting's tail leaves the ring first; it never becomes this one's pre-roll.
            awaitPendingHandOffs()
            ringBuffer.reserve()
            return mode.withLock { mode in
                let buffered = ringBuffer.take()
                let preRoll = keepingPreRoll ? buffered : []
                let start = ringBuffer.writeSequence
                mode = .persisting(spool)
                spoolQueue.async {
                    self.resetMeter()
                    self.nextSequence = start
                    do {
                        _ = try spool.start(preRoll: preRoll)
                    } catch {
                        // The pre-roll stays with the meeting even when its own file failed.
                        if spool.writtenChunkCount == 0 { spool.retainUnaccepted(preRoll) }
                        self.reportSpoolFailure(meetingID: spool.meetingID, error: error)
                    }
                }
                return preRoll.count
            }
        }

        /// Resumes writing to `spool`; with `alignToWallClockSeconds` the timeline first jumps over
        /// the time without audio (a call, a pause), so later chunks keep their real place (P1 #7).
        /// Blocks until the audio before and that jump are with the spool. Only then does the ring take
        /// new audio, so no write ever holds both sides of a pause. Never call on `spoolQueue`.
        func resumePersisting(_ spool: TellAudioSpool, alignToWallClockSeconds seconds: TimeInterval? = nil) {
            spoolQueue.sync {
                resetMeter()
                if let seconds { align(spool, toWallClockSeconds: seconds, minimumGap: 0, reason: .interruption) }
                ringBuffer.reserve()
                mode.withLock { mode in
                    nextSequence = ringBuffer.writeSequence
                    mode = .persisting(spool)
                }
                updateState(.recording, of: spool)
            }
        }

        /// Moves the timeline over a stretch without audio (a restarted microphone).
        func alignTimeline(of spool: TellAudioSpool, toWallClockSeconds seconds: TimeInterval) {
            spoolQueue.async {
                self.resetMeter()
                self.align(spool, toWallClockSeconds: seconds, reason: .stall)
            }
        }

        /// CoreAudio's tap thread: no allocation, no file access.
        func receivePCMBuffer(_ buffer: AVAudioPCMBuffer) {
            let isPersisting = mode.withLockUnchecked { mode in
                if case .idle = mode { return false }
                ringBuffer.appendHardwareBuffer(buffer)
                if case .persisting = mode { return true }
                return false
            }
            if isPersisting {
                deliveries.withLockUnchecked { $0 &+= 1 }
                arrived.add(data: 1)
            }
        }

        /// Test feed: the same path as the tap (ring first, spool after), in ring-sized pieces.
        func receiveSamples(_ samples: [Int16]) {
            switch mode.withLock({ $0 }) {
            case .idle: break
            case .warmRingBuffer: ringBuffer.append(samples)
            case .persisting:
                deliveries.withLock { $0 &+= 1 }
                let step = max(1, ringBuffer.capacitySamples / 2)
                spoolQueue.async {
                    var index = 0
                    while index < samples.count {
                        let end = min(samples.count, index + step)
                        self.ringBuffer.append(Array(samples[index..<end]))
                        self.writeArrived()
                        index = end
                    }
                }
            }
        }

        private func writeArrived() {
            guard case .persisting(let spool) = mode.withLock({ $0 }) else { return }
            persist(to: spool, upTo: nil, retainingOnFailure: false)
        }

        private func handOff(to spool: TellAudioSpool, upTo cutoff: Int64) {
            persist(to: spool, upTo: cutoff, retainingOnFailure: true)
            mode.withLock { mode in
                pendingHandOffs -= 1
                if case .idle = mode, pendingHandOffs == 0 { ringBuffer.clear() }
            }
        }

        /// Peeks the ring, has the spool journal the samples, and only then consumes them.
        /// Audio the ring overwrote first goes onto the timeline as a gap; until that is recorded,
        /// nothing after it is written and `nextSequence` stays in front of it (P1 #9).
        /// `retainingOnFailure` (the meeting is ending, the ring is about to be cleared): what the
        /// disk refused, gap included, is handed to the spool, which owns it in RAM and must be kept
        /// until it is written (`unjournaledSampleCount`, P0 #3).
        private func persist(to spool: TellAudioSpool, upTo cutoff: Int64?, retainingOnFailure: Bool) {
            let (start, samples) = ringBuffer.peek(upTo: cutoff)
            var unrecordedGap = 0
            if let expected = nextSequence, start > expected {
                let lost = Int(start - expected)
                if recordGap(samples: lost, in: spool) {
                    nextSequence = start
                } else if retainingOnFailure {
                    unrecordedGap = lost
                } else {
                    return
                }
            } else if nextSequence == nil {
                nextSequence = start
            }
            guard !samples.isEmpty || unrecordedGap > 0 else { return }
            if unrecordedGap == 0 {
                do {
                    let result = try spool.accept(samples)
                    ringBuffer.commit(from: start, count: samples.count)
                    nextSequence = start + Int64(samples.count)
                    meter.append(samples)
                    signal.withLock { $0 = meter.status }
                    if !result.chunkURLs.isEmpty {
                        KeyboardProbeLog.shared.write(
                            "meeting chunk: count=\(spool.writtenChunkCount) dur=\(Int(spool.totalRecordedDuration))s \(KeyboardProbeLog.memory())"
                        )
                    }
                    if let rotationError = result.rotationError {
                        reportSpoolFailure(meetingID: spool.meetingID, error: rotationError)
                    }
                    return
                } catch {
                    reportSpoolFailure(meetingID: spool.meetingID, error: error)
                    guard retainingOnFailure else { return }
                }
            }
            spool.retainUnaccepted(samples, afterGap: unrecordedGap, reason: .overflow)
            ringBuffer.commit(from: start, count: samples.count)
            nextSequence = start + Int64(samples.count)
        }

        /// Whether the gap is on the spool's timeline now.
        private func recordGap(samples: Int, in spool: TellAudioSpool) -> Bool {
            KeyboardProbeLog.shared.write("meeting gap (id=\(spool.meetingID)): ring overwrote \(samples) samples")
            do {
                if let gap = try spool.noteGap(samples: samples, reason: .overflow) {
                    onGap?(spool.meetingID, gap)
                }
                return true
            } catch {
                reportSpoolFailure(meetingID: spool.meetingID, error: error)
                return false
            }
        }

        private func align(
            _ spool: TellAudioSpool,
            toWallClockSeconds seconds: TimeInterval,
            minimumGap: TimeInterval = 1.0,
            reason: TellAudioSpool.Manifest.GapRecord.Reason
        ) {
            do {
                let gap = try spool.alignTimeline(toWallClockSeconds: seconds, minimumGap: minimumGap, reason: reason)
                if gap > 0 {
                    KeyboardProbeLog.shared.write("meeting timeline (id=\(spool.meetingID)): +\(Int(gap))s \(reason.rawValue)")
                }
            } catch {
                KeyboardProbeLog.shared.write("meeting timeline (id=\(spool.meetingID)): \(error)")
            }
        }

        private func updateState(_ state: TellAudioSpool.Manifest.State, of spool: TellAudioSpool) {
            do {
                try spool.updateManifest(state: state)
            } catch {
                KeyboardProbeLog.shared.write("meeting manifest (id=\(spool.meetingID)): \(error)")
            }
        }

        /// Writes the interrupted or paused meeting's pending audio. Queued right away, so a resume that
        /// follows can never overtake it; the stream ends once the chunk is on disk.
        func flushInterrupted(_ spool: TellAudioSpool) -> AsyncStream<Void> {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            spoolQueue.async {
                do {
                    _ = try spool.flushCurrentChunk()
                } catch {
                    self.reportSpoolFailure(meetingID: spool.meetingID, error: error)
                }
                self.updateState(.interrupted, of: spool)
                continuation.finish()
            }
            return stream
        }

        func finalize(
            _ spool: TellAudioSpool,
            finalState: TellAudioSpool.Manifest.State
        ) async -> (summary: TellAudioSpool.Summary?, error: Error?) {
            await onSpoolQueue {
                do {
                    // Oracle 2nd Audit P1.4: ALWAYS mark `needsTranscription = true` initially when audio exists
                    // (including foreground stops!) so a kill mid-transcription resumes on next launch.
                    return (try spool.finalize(finalState: finalState, needsTranscription: true), nil)
                } catch {
                    let ns = error as NSError
                    KeyboardProbeLog.shared.write("meeting finalize failure: \(ns.domain) \(ns.code) \(error)")
                    return (nil, error)
                }
            }
        }

        private func onSpoolQueue<Result: Sendable>(_ work: @escaping @Sendable () -> Result) async -> Result {
            await withCheckedContinuation { continuation in
                spoolQueue.async { continuation.resume(returning: work()) }
            }
        }

        func drainSpoolQueueForTesting() {
            spoolQueue.sync {}
        }

        /// Holds every queued spool write until `resumeSpoolQueueForTesting()`, like a busy disk.
        func suspendSpoolQueueForTesting() {
            spoolQueue.suspend()
        }

        func resumeSpoolQueueForTesting() {
            spoolQueue.resume()
        }

        /// Runs one write pass now, as a tap delivery would.
        func pumpForTesting() {
            spoolQueue.sync { self.writeArrived() }
        }
    }

    // MARK: - Dependencies

    let ringBuffer: TellAudioRingBuffer
    private let audio: any AudioManaging
    private let companion: TellCompanionStore
    private let activity: any TellMeetingActivityManaging
    private let recordingsRoot: URL
    private let chunkDurationSeconds: TimeInterval
    private let now: () -> Date
    private let microphoneChoice: () -> MicrophoneChoice
    private let isWarmKeepaliveActive: () -> Bool
    private let isInBackground: () -> Bool
    private let isLowPowerMode: () -> Bool
    private let isModelReady: () -> Bool
    @ObservationIgnored private var waitingForModel = false
    @ObservationIgnored private var audibility = MeetingAudibility.Status.audible
    @ObservationIgnored private var nextSignalUpdate = Date.distantPast
    private let transcribeChunk: (@Sendable (URL) async -> String?)?
    private let wavWriter: (@Sendable ([Int16], Int, URL) throws -> Void)?
    private let bridge: AudioTapBridge
    /// Shared by every meeting so only one chunk is ever in the speech model (P1 #5).
    let transcriptionWorker: TellMeetingTranscriptionWorker

    // MARK: - Observable State

    private(set) var phase: Phase = .idle {
        didSet {
            let active = isMeetingActive
            if Self.isActive(oldValue) != active { onMeetingActiveChanged?(active) }
        }
    }
    /// Called when a meeting starts and when it ends (`DictationController.syncWarmLiveActivity`).
    @ObservationIgnored var onMeetingActiveChanged: (@MainActor (Bool) -> Void)?
    private(set) var activeMeetingID: String?
    private(set) var activeStartPath: StartPath?
    private(set) var markers: [TellMeetingMarker] = []
    private(set) var includedPreRollSeconds: Int = 0
    private(set) var writtenChunkCount: Int = 0
    private(set) var elapsedSeconds: TimeInterval = 0
    private(set) var bufferedPreRollSeconds: Int = 0
    private(set) var warmExpiresAt: Date?
    private(set) var lastError: String?

    /// Privacy lock (`D-019 E3`): when `true`, the meeting is `Lokal` (never leaves this iPhone).
    /// Can be toggled freely while idle/warm, and escalated one-way (`Standard` → `Lokal`) mid-meeting.
    var isLocalOnly: Bool = false
    var localLabel: String = ""
    /// The meeting option „Vorlauf“: the next start keeps the warm session's last seconds from RAM.
    /// Off by default, so a meeting records from now on (Oracle #5 P1.6); instant start alone never
    /// turns it on. It applies to one start and then resets.
    var includesPreRoll: Bool = false
    /// Calendar event the user took over for this meeting (title and participants, `D-019` E4).
    /// Written into the running meeting's manifest as soon as it changes (P0 #4).
    var prefill: TellMeetingPrefill? {
        didSet { persistActiveMetadata() }
    }

    @ObservationIgnored private var activeSpool: TellAudioSpool?
    @ObservationIgnored private var activeStartedAt: Date?
    @ObservationIgnored private var tickerTask: Task<Void, Never>?
    /// The interrupted or paused meeting's audio on its way to disk.
    @ObservationIgnored private(set) var interruptionFlush: Task<Void, Never>?
    /// Test hook handed to every new spool: thrown by each audio write, like a full disk.
    @ObservationIgnored var spoolWriteFaultForTesting: (@Sendable () throws -> Void)?
    @ObservationIgnored private var isCommandBusWired = false
    /// Seconds of pre-roll before `activeStartedAt`: the timeline starts with the first pre-roll sample.
    @ObservationIgnored private var activePreRollOffset: TimeInterval = 0
    /// `Lokal` label asked for mid-meeting but not yet durably recorded. The meeting is saved as `Lokal`
    /// either way (fail closed); the UI only shows it once the lock is on disk (P0 #2).
    @ObservationIgnored private var pendingLocalLock: String?
    /// Capture watchdog (P1 #8): last delivery count seen, when it last moved, whether a restart was tried.
    @ObservationIgnored private var watchdogDeliveries = 0
    @ObservationIgnored private var watchdogProgressAt: Date?
    @ObservationIgnored private var watchdogRestarted = false
    /// Stopped meetings whose last samples only exist in their spool's RAM because the disk refused
    /// them (P0 #3). Their folders are not recovered while they wait here.
    private var unsavedMeetings: [StoppedMeeting] = []

    /// What a stopped meeting needs to be saved, also again later.
    private struct StoppedMeeting {
        let meetingID: String
        let startedAt: Date
        let endTime: Date
        let spool: TellAudioSpool
        let isLocalOnly: Bool
        let localLabel: String?
        var markers: [TellMeetingMarker]
        let preRollSeconds: Int
        let prefill: TellMeetingPrefill?
        let failureReason: String?
    }

    /// A stopped meeting still has audio that is not on disk; `retryUnsavedMeetings()` saves it.
    var hasUnsavedMeeting: Bool { !unsavedMeetings.isEmpty }

    /// Part of this meeting's audio is only in RAM: its folder is incomplete, so it is not
    /// transcribed (no early "done", no summary of half a meeting) until the retry saved it (P1 #6).
    func hasUnsavedAudio(meetingID: String) -> Bool {
        unsavedMeetings.contains { $0.meetingID == meetingID }
    }

    /// The last automatic summary, started after its transcription job (test hook to await it).
    @ObservationIgnored private(set) var autoSummaryTask: Task<Void, Never>?

    private static let stillSaving = "Das letzte Meeting wird noch gesichert. Gleich noch einmal starten."
    static let localLockFailed = "Lokal-Schutz konnte nicht gesichert werden."
    static let commitFailed = "Meeting konnte nicht gespeichert werden. Die Aufnahme bleibt auf dem iPhone und wird beim nächsten Öffnen gerettet."
    static let audioNotFinalized = "Das Ende der Aufnahme ist noch nicht fertig gesichert. Tell rettet es beim nächsten Öffnen."
    static let audioHeldInMemory = "Kein Speicherplatz: Das Ende des Meetings ist noch nicht gesichert. Bitte Speicher freigeben und erneut sichern."
    static let startFailed = "Mikrofon konnte nicht gestartet werden."
    static let pauseFailed = "Aufnahme konnte nicht pausiert werden."
    static let resumeFailed = "Aufnahme konnte nicht fortgesetzt werden."
    static let microphoneSilent = "Das Mikrofon liefert keinen Ton. Die Aufnahme ist pausiert."
    static let savingStatus = "Wird gesichert"
    static let interruptedMarker = "Unterbrochen (Anruf/Siri)"
    static let routeMarker = "Mikrofon gewechselt"
    static let stallMarker = "Kurze Tonlücke"
    static let gapMarker = "Lücke in der Aufnahme"
    static let pausedMarker = "Aufnahme pausiert"
    /// Longer meetings are summarized only on request: the on-device model takes one call per
    /// section, and an 8-hour meeting would hold the iPhone busy for hundreds of them.
    static let autoSummaryMaxDuration: TimeInterval = 60 * 60
    /// No audio for this long while recording means the tap is dead, not that the room is quiet:
    /// a running tap delivers buffers about ten times a second, silence included.
    static let captureStallSeconds: TimeInterval = 10

    nonisolated static var defaultRecordingsRoot: URL {
        TellHistoryStore.defaultDirectory.appendingPathComponent("MeetingsAudio", isDirectory: true)
    }

    init(
        audio: any AudioManaging,
        companion: TellCompanionStore,
        activity: (any TellMeetingActivityManaging)? = nil,
        recordingsRoot: URL? = nil,
        ringBufferSeconds: TimeInterval = 60.0,
        chunkDurationSeconds: TimeInterval = 30.0,
        now: (() -> Date)? = nil,
        microphoneChoice: (() -> MicrophoneChoice)? = nil,
        isWarmKeepaliveActive: (() -> Bool)? = nil,
        isInBackground: (() -> Bool)? = nil,
        isLowPowerMode: (() -> Bool)? = nil,
        transcribeChunk: (@Sendable (URL) async -> String?)? = nil,
        wavWriter: (@Sendable ([Int16], Int, URL) throws -> Void)? = nil,
        isModelReady: @escaping () -> Bool = { true },
        transcriptionWorker: TellMeetingTranscriptionWorker? = nil
    ) {
        self.audio = audio
        self.companion = companion
        self.activity = activity ?? TellMeetingLiveActivityCoordinator()
        self.recordingsRoot = recordingsRoot ?? Self.defaultRecordingsRoot
        self.chunkDurationSeconds = chunkDurationSeconds
        self.now = now ?? { Date() }
        self.microphoneChoice = microphoneChoice ?? { DictationController.shared.microphone }
        self.isWarmKeepaliveActive = isWarmKeepaliveActive ?? {
            DictationController.shared.keyboardSessionEnabled && audio.isKeepaliveRunning
        }
        self.isInBackground = isInBackground ?? {
            UIApplication.shared.applicationState == .background
        }
        self.isLowPowerMode = isLowPowerMode ?? { ProcessInfo.processInfo.isLowPowerModeEnabled }
        self.transcribeChunk = transcribeChunk
        self.isModelReady = isModelReady
        self.wavWriter = wavWriter
        self.transcriptionWorker = transcriptionWorker ?? TellMeetingTranscriptionWorker()
        self.ringBuffer = TellAudioRingBuffer(maxDurationSeconds: ringBufferSeconds)
        self.bridge = AudioTapBridge(ringBuffer: self.ringBuffer)
        self.bridge.onGap = { [weak self] meetingID, gap in
            Task { @MainActor [weak self] in
                guard let self, self.isMeetingActive, self.activeMeetingID == meetingID else { return }
                self.appendMarker(TellMeetingMarker(offsetSeconds: gap.atSeconds, label: Self.gapMarker, kind: .interrupted))
                self.syncMeetingLiveActivity()
            }
        }
        self.bridge.onSpoolFailure = { [weak self] failedMeetingID, error in
            Task { @MainActor [weak self] in
                // Oracle 2nd Audit P1.3: ONLY stop if the originating spool's meetingID is STILL active!
                // A delayed spool failure from Meeting A must NEVER stop Meeting B.
                guard let self, self.isMeetingActive, self.activeMeetingID == failedMeetingID else { return }
                let reason: String
                if error is TellAudioSpool.SpoolLimitError {
                    reason = TellMeetingStatusNote.storageLimit
                } else {
                    reason = TellMeetingStatusNote.writeError
                }
                self.lastError = reason
                await self.stopMeeting(expectedMeetingID: failedMeetingID, failureReason: reason)
            }
        }
    }

    // MARK: - Derived Convenience

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    var isInterrupted: Bool {
        if case .interrupted = phase { return true }
        return false
    }

    /// Paused by the user.
    var isPaused: Bool {
        if case .paused = phase { return true }
        return false
    }

    var isMeetingActive: Bool {
        Self.isActive(phase)
    }

    private static func isActive(_ phase: Phase) -> Bool {
        switch phase {
        case .recording, .interrupted, .paused: true
        default: false
        }
    }

    /// The last meeting is still being written to disk.
    var isStopping: Bool {
        if case .stopping = phase { return true }
        return false
    }

    var isWarmArmed: Bool {
        if case .warmReady = phase { return true }
        return false
    }

    var normalizedLocalLabel: String {
        let trimmed = localLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Lokal" : trimmed
    }

    var activePrivacyDisplayLabel: String {
        guard isLocalOnly else { return "Standard" }
        return TellMeeting.plainLocalLabel(normalizedLocalLabel).map { "Lokal · \($0)" } ?? "Lokal"
    }

    // MARK: - System Wiring

    func wireSystemCommandBus() {
        guard !isCommandBusWired else { return }
        isCommandBusWired = true
        cleanupOrphanedStateOnLaunch()
        TellMeetingCommandBus.shared.register { [weak self] command in
            guard let self else { return nil }
            return await self.handleSystemCommand(command)
        }
    }

    /// Returns why the command failed, `nil` when it did what it was asked (P1 #8: an intent never
    /// reports a recording that did not start).
    @discardableResult
    func handleSystemCommand(_ command: TellMeetingSystemCommand) async -> TellMeetingCommandFailure? {
        switch command {
        case .startOrToggleMeeting:
            if isMeetingActive {
                await stopMeeting()
            } else if activity.hasOrphanedLiveActivity, !isWarmArmed, !isStopping {
                // After a crash in a previous process, toggling the Control Widget / Action Button
                // must clean up the stuck Live Activity instead of starting a brand-new recording!
                forceEmergencyStop(reason: "toggle-orphaned-activity")
            } else if startMeeting() == nil {
                return TellMeetingCommandFailure(message: lastError ?? Self.startFailed)
            }
        case .startMeeting:
            // The Home Screen widget: a running meeting is confirmed, never stopped (P0.2).
            if isMeetingActive {
                _ = resumeMeeting()
                return nil
            }
            if activity.hasOrphanedLiveActivity, !isWarmArmed, !isStopping {
                activity.endImmediately()
            }
            if startMeeting() == nil {
                return TellMeetingCommandFailure(message: lastError ?? Self.startFailed)
            }
        case .resumeMeeting:
            guard isInterrupted || isPaused else { return nil }
            if !resumeMeeting() {
                return TellMeetingCommandFailure(message: lastError ?? Self.startFailed)
            }
            await activity.flushPendingUpdates()
        case .pauseMeeting:
            guard pauseMeeting() || isPaused else {
                return TellMeetingCommandFailure(message: Self.pauseFailed)
            }
            // The intent keeps Tell running until the audio is on disk and the Lock Screen shows the pause.
            await interruptionFlush?.value
            await activity.flushPendingUpdates()
        case .addMarker:
            _ = addMarker()
        case .stopMeeting:
            await stopMeeting()
        }
        return nil
    }

    /// Cleans up orphaned Meeting Live Activities, recovers/deduplicates any interrupted folders
    /// surviving a prior process crash (`SIGKILL`/Jetsam) — including folders whose manifest was
    /// already written (`.recovered`/`.completed`/`.partial`) before `addMeeting` completed (P0.1) —
    /// and upserts each recovered recording into `TellCompanionStore` without overwriting edited user fields.
    @discardableResult
    func cleanupOrphanedStateOnLaunch() -> Int {
        // Astra P1 #5 + D-022: upgrade older checkpoints off the main actor so launch stays smooth.
        let root = recordingsRoot
        Task.detached(priority: .utility) {
            _ = TellTranscriptCheckpoints.upgradeProtection(inRecordingsRoot: root)
        }
        // A meeting still being saved is no orphan.
        guard !isMeetingActive, !isStopping else { return 0 }
        let hadOrphanedActivity = activity.hasOrphanedLiveActivity
        if hadOrphanedActivity {
            activity.endImmediately()
        }
        // Folders of meetings a sync round removed are never brought back; their deletion is retried first. While that
        // booking can't be read, recovery waits (it runs again on the next foreground).
        companion.retryPendingFolderDeletions()
        guard let removedBySync = companion.foldersPendingDeletion() else { return 0 }
        companion.expireTranscribedAudio(now: now(), excluding: Set(unsavedMeetings.map(\.spool.meetingID)))
        let existingByID = TellMeetingStore.byID(companion.meetings)
        let recoveredFolders = TellAudioSpool.cleanupOrphanedRecordings(
            in: recordingsRoot,
            excluding: [activeSpool?.directory].compactMap { $0 } + unsavedMeetings.map(\.spool.directory) + removedBySync,
            knownMeetingIDs: Set(existingByID.keys),
            // Audio without an entry may belong to a `Lokal` meeting that is still encrypted. Runs again after unlocking.
            skippingUnknownMeetings: companion.hasLockedLocalMeetings,
            existingPrivacy: { [companion] id in
                // A lock recorded mid-meeting (P0 #2) wins even when the manifest missed it.
                if let label = companion.localLockLabel(meetingID: id) { return (true, label) }
                return existingByID[id].map { ($0.isLocalOnly, $0.localLabel) }
            },
            sampleRate: ringBuffer.sampleRate
        )
        for folder in recoveredFolders {
            let m = folder.manifest
            if folder.lockedByRecovery, m.isLocalOnly {
                // Only this lock may later be released with „Für Abgleich freigeben“; its origin is recorded durably.
                try? companion.recordRecoveredLock(meetingID: m.meetingID, label: m.localLabel ?? TellAudioSpool.recoveredLocalFallbackLabel)
            }
            let recoveryNote = TellMeetingStatusNote.recovered
            if var existing = existingByID[m.meetingID] {
                // Detect newly rescued audio BEFORE updating `audioChunkCount` (Oracle Re-Check P1.4):
                // if recovery added previously unfinalized chunks, re-queue transcription even when an
                // earlier partial transcript already exists!
                let addedNewAudio = folder.chunkURLs.count > existing.audioChunkCount
                // Preserve user-edited title, notes, transcript, markers, and strict local privacy!
                let hasRecoveryNote = existing.notes.contains(recoveryNote)
                    || existing.notes.contains(TellMeetingStatusNote.legacyRecovered)
                if !hasRecoveryNote && (m.state == .recovered || m.state == .partial || folder.hadReadError) {
                    existing.notes.append(recoveryNote)
                }
                if m.isLocalOnly {
                    existing.isLocalOnly = true
                    existing.localLabel = existing.localLabel ?? m.localLabel
                }
                existing.audioChunkCount = max(existing.audioChunkCount, folder.chunkURLs.count)
                existing.audioDirectoryName = existing.audioDirectoryName ?? folder.folderName
                if existing.transcript.isEmpty || addedNewAudio {
                    existing.needsTranscription = true
                }
                if m.state == .partial || folder.hadReadError {
                    existing.isPartial = true
                }
                if existing.markers.isEmpty, let markers = m.markers { existing.markers = markers }
                if existing.calendarEventId == nil {
                    existing.calendarEventId = m.calendarEventID
                    existing.calendarEventTitle = m.calendarEventTitle
                    existing.recurringSeriesId = m.recurringSeriesId
                    existing.attendees = m.attendees
                }
                if existing.people.isEmpty, let people = m.people { existing.people = people }
                companion.addMeeting(existing)
            } else {
                // P0 #4: title, calendar people and markers were written while recording.
                let title = m.title ?? Self.defaultMeetingTitle(
                    at: m.startedAt,
                    isLocalOnly: m.isLocalOnly,
                    localLabel: m.localLabel
                )
                let markers = m.markers ?? []
                var notes = (m.state == .completed && !folder.hadReadError) ? [] : [recoveryNote]
                if m.includedPreRollSeconds > 0 {
                    notes.append(TellMeetingStatusNote.preRoll(seconds: m.includedPreRollSeconds))
                }
                notes += markers.map(TellMeetingStatusNote.marker)
                var recoveredMeeting = TellMeeting(
                    id: m.meetingID,
                    title: title,
                    start: m.startedAt,
                    duration: max(1, folder.durationSeconds),
                    attendees: m.attendees,
                    calendarEventTitle: m.calendarEventTitle,
                    recurringSeriesId: m.recurringSeriesId,
                    calendarEventId: m.calendarEventID,
                    people: m.people ?? [],
                    isLocalOnly: m.isLocalOnly,
                    localLabel: m.isLocalOnly ? m.localLabel : nil,
                    notes: notes,
                    markers: markers,
                    includedPreRollSeconds: m.includedPreRollSeconds,
                    audioChunkCount: folder.chunkURLs.count,
                    audioDirectoryName: folder.folderName,
                    needsTranscription: true,
                    isPartial: m.state != .completed || folder.hadReadError
                )
                recoveredMeeting.generatedTitle = m.title == nil ? title : nil
                companion.addMeeting(recoveredMeeting)
            }
        }
        if !recoveredFolders.isEmpty, lastError == Self.audioNotFinalized || lastError == Self.commitFailed {
            lastError = nil
        }
        if hadOrphanedActivity || !recoveredFolders.isEmpty {
            KeyboardProbeLog.shared.write(
                "meeting cleanupOnLaunch: orphanedActivity=\(hadOrphanedActivity) recoveredFolders=\(recoveredFolders.count)"
            )
        }
        resumePendingTranscriptionsIfPossible()
        return recoveredFolders.count
    }

    /// P1.2 + Oracle 2nd Audit P1.5: Resumes foreground local transcription for any saved meetings
    /// that still have `needsTranscription == true`, strictly ordering `preroll-NNN.wav` before `chunk-NNN.wav`.
    func resumePendingTranscriptionsIfPossible() {
        guard !isInBackground(), transcribeChunk != nil else { return }
        for meeting in companion.meetings where meeting.needsTranscription {
            // Queued by `retryUnsavedMeetings()` once its last audio is on disk (P1 #6).
            guard let dirName = meeting.audioDirectoryName, !hasUnsavedAudio(meetingID: meeting.id) else { continue }
            enqueueTranscription(
                meetingID: meeting.id,
                folder: recordingsRoot.appendingPathComponent(dirName, isDirectory: true)
            )
        }
    }

    /// Bulletproof emergency stop (<200 ms): guarantees audio engine stops, session deactivates,
    /// timers cancel, ring buffer clears, and ALL orphaned Meeting Live Activities end immediately —
    /// even when `phase == .idle` after a prior crash.
    func forceEmergencyStop(reason: String) {
        KeyboardProbeLog.shared.write("meeting emergencyStop: reason=\(reason) wasActive=\(isMeetingActive)")
        tickerTask?.cancel()
        tickerTask = nil
        bridge.setIdle()
        audio.onKeepaliveAudioBuffer = nil
        audio.stopMeetingTap()
        audio.deactivateSession()
        activity.endImmediately()
        activeMeetingID = nil
        activeStartPath = nil
        activeSpool = nil
        activeStartedAt = nil
        activePreRollOffset = 0
        pendingLocalLock = nil
        markers = []
        includedPreRollSeconds = 0
        writtenChunkCount = 0
        elapsedSeconds = 0
        phase = .idle
    }

    // MARK: - Warm Session Pre-Roll Lifecycle (Move 37 RAM-Only)

    /// Called by `DictationController` whenever the Warm Session starts, refreshes, or ends.
    /// Zero bytes are ever written to disk while warm; ring buffer RAM is zeroed immediately on expiry.
    func updateWarmSessionState(isWarm: Bool, expiresAt: Date?) {
        warmExpiresAt = isWarm ? expiresAt : nil
        // A meeting goes back to the warm session once it's saved.
        guard !isMeetingActive, !isStopping else { return }
        if let warmExpiresAt {
            let bridgeRef = bridge
            audio.onKeepaliveAudioBuffer = { buffer, _ in
                bridgeRef.receivePCMBuffer(buffer)
            }
            bridge.armWarmRingBuffer()
            phase = .warmReady(expiresAt: warmExpiresAt)
            bufferedPreRollSeconds = min(Int(ringBuffer.maxDurationSeconds), Int(ringBuffer.bufferedSeconds.rounded(.down)))
            // Build 20: the warm session never shows a Meeting Live Activity. Warm-Ready with its
            // 1-tap "Aus" lives in the dictation activity (`LiveActivityCoordinator`).
            startTicker()
        } else {
            disarmWarmBuffer()
        }
    }

    /// Immediately zeroes the RAM ring buffer and clears any orphaned pre-Build-20 warm meeting
    /// activity (0 disk writes).
    func disarmWarmBuffer() {
        guard !isMeetingActive, !isStopping else { return }
        tickerTask?.cancel()
        tickerTask = nil
        audio.onKeepaliveAudioBuffer = nil
        bridge.setIdle()
        warmExpiresAt = nil
        bufferedPreRollSeconds = 0
        phase = .idle
        activity.endWarmReady()
    }

    /// Feeds raw 16 kHz mono `Int16` samples directly into the active pipeline (used by tests and
    /// deterministic audio pipelines).
    func ingestSamplesForTesting(_ samples: [Int16]) {
        bridge.receiveSamples(samples)
        if isWarmArmed {
            bufferedPreRollSeconds = min(Int(ringBuffer.maxDurationSeconds), Int(ringBuffer.bufferedSeconds.rounded(.down)))
        } else if let spool = activeSpool {
            bridge.drainSpoolQueueForTesting()
            writtenChunkCount = spool.writtenChunkCount
        }
    }

    /// Holds the spool queue like a busy disk, so a test can stop before queued writes ran.
    func suspendSpoolQueueForTesting() {
        bridge.suspendSpoolQueueForTesting()
    }

    nonisolated func resumeSpoolQueueForTesting() {
        bridge.resumeSpoolQueueForTesting()
    }

    /// Reports a write failure with an explicit originating `meetingID` (for P1.3 regression testing).
    func simulateDelayedSpoolFailureForTesting(meetingID: String, error: Error) {
        bridge.reportSpoolFailure(meetingID: meetingID, error: error)
    }


    // MARK: - Meeting Start / Marker / Stop

    /// Starts a meeting:
    /// - If Warm Session keepalive is armed (Move 37), promotes the existing keepalive tap in 0 ms
    ///   (`persist = true`) with zero audio restart. Only with the „Vorlauf“ option
    ///   (`includingPreRoll` / `includesPreRoll`) up to 60 s from RAM go into `preroll-000.wav`;
    ///   otherwise the meeting starts now and the RAM ring is dropped.
    /// - Otherwise (Direct Move fallback), starts a cold `AVAudioEngine` tap via `AudioManaging`
    ///   using `.mixWithOthers` (no `.duckOthers`) with 0 s pre-roll.
    /// Returns `nil` while the last meeting is still being saved, or when the microphone did not start.
    @discardableResult
    func startMeeting(includingPreRoll: Bool? = nil) -> StartPath? {
        guard !isMeetingActive else { return activeStartPath }
        guard !isStopping else {
            lastError = Self.stillSaving
            return nil
        }
        lastError = nil

        if MobileSharing.read(companion.agents.file).locked { isLocalOnly = true }
        let startedAt = now()
        let meetingID = "m-\(UUID().uuidString.prefix(8).lowercased())"
        let folderName = Self.makeFolderName(meetingID: meetingID, date: startedAt)
        let spoolDir = recordingsRoot.appendingPathComponent(folderName, isDirectory: true)
        let event = prefill.flatMap { $0.end > startedAt ? $0 : nil }
        var initialManifest = TellAudioSpool.Manifest(
            meetingID: meetingID,
            startedAt: startedAt,
            isLocalOnly: isLocalOnly,
            localLabel: isLocalOnly ? normalizedLocalLabel : nil,
            state: .recording,
            sampleRate: ringBuffer.sampleRate,
            includedPreRollSeconds: 0,
            title: event?.title,
            attendees: event?.attendees,
            calendarEventTitle: event?.title,
            recurringSeriesId: event?.recurringSeriesId,
            people: event?.people,
            calendarEventID: event?.id,
            markers: []
        )
        initialManifest.audioRetentionStart = startedAt
        let spool = TellAudioSpool(
            directory: spoolDir,
            chunkDurationSeconds: chunkDurationSeconds,
            sampleRate: ringBuffer.sampleRate,
            manifest: initialManifest,
            wavWriter: wavWriter
        )
        spool.writeFaultForTesting = spoolWriteFaultForTesting

        let bridgeRef = bridge
        let warmActive = isWarmArmed || isWarmKeepaliveActive()
        let startPath: StartPath = warmActive ? .move37WarmPreRoll : .directMoveColdStart
        let appStateName: String = switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        KeyboardProbeLog.shared.write(
            "meeting start: warm=\(warmActive) appState=\(appStateName) local=\(isLocalOnly) \(TellAudioRoute.current().line("meeting-start")) \(KeyboardProbeLog.memory())"
        )

        if isLocalOnly && normalizedLocalLabel == "Lokal" {
            // If storage is unavailable the ordinary manual lock remains the fail-closed default.
            try? companion.meetingStore.recordLocalRecording(id: meetingID)
        }
        // From now on unless the meeting's „Vorlauf“ option asks for the warm session's last seconds.
        let keepsPreRoll = warmActive && (includingPreRoll ?? includesPreRoll)
        includesPreRoll = false
        let preRollSamples = bridge.begin(spool, keepingPreRoll: keepsPreRoll)
        let preRollSec = Int((Double(preRollSamples) / Double(ringBuffer.sampleRate)).rounded())
        if warmActive, audio.isKeepaliveRunning {
            // Move 37: 0 ms start, the warm session's microphone is already open.
            audio.onKeepaliveAudioBuffer = { buffer, _ in
                bridgeRef.receivePCMBuffer(buffer)
            }
            audio.keepForMeeting()
        } else {
            do {
                try audio.startMeetingTap(microphone: microphoneChoice()) { buffer, _ in
                    bridgeRef.receivePCMBuffer(buffer)
                }
            } catch {
                bridge.setIdle()
                lastError = Self.startFailed
                return nil
            }
        }

        activeMeetingID = meetingID
        activeStartPath = startPath
        activeSpool = spool
        activeStartedAt = startedAt
        activePreRollOffset = Double(preRollSamples) / Double(ringBuffer.sampleRate)
        pendingLocalLock = nil
        markers = []
        includedPreRollSeconds = preRollSec
        bufferedPreRollSeconds = 0
        elapsedSeconds = 0
        writtenChunkCount = preRollSec > 0 ? 1 : 0
        resetCaptureWatchdog(at: startedAt)
        phase = .recording(startedAt: startedAt, startPath: startPath)

        activity.startMeeting(
            meetingID: meetingID,
            startedAt: startedAt,
            includedPreRollSeconds: preRollSec,
            isLocalOnly: isLocalOnly,
            localLabel: nil
        )
        startTicker()
        return startPath
    }

    /// Escalates the active meeting one-way to `Lokal` (`POINT` / `Kunde`). Build 21 (P0 #2): the
    /// lock registry entry and the manifest are written BEFORE the UI shows `Lokal`. When that
    /// fails, the UI keeps saying `Standard` with `localLockFailed`, Tell retries every second, and
    /// the meeting is still saved as `Lokal` (fail closed). Returns whether the lock is on disk.
    @discardableResult
    func lockActiveMeeting(label: String? = nil) -> Bool {
        if let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            localLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard isMeetingActive, activeSpool != nil else {
            isLocalOnly = true
            return true
        }
        pendingLocalLock = normalizedLocalLabel
        return confirmPendingLocalLock()
    }

    /// Writes the pending `Lokal` lock; only a lock on disk is shown.
    @discardableResult
    private func confirmPendingLocalLock() -> Bool {
        guard let label = pendingLocalLock, let meetingID = activeMeetingID, let spool = activeSpool else { return false }
        var registryError: Error?
        var manifestError: Error?
        do {
            try companion.recordLocalLock(meetingID: meetingID, label: label)
        } catch {
            registryError = error
        }
        do {
            // Also on failure the in-memory manifest is `Lokal` now, so the next chunk write carries it.
            try spool.updateManifest(isLocalOnly: true, localLabel: .some(label))
        } catch {
            manifestError = error
        }
        guard registryError == nil, manifestError == nil else {
            KeyboardProbeLog.shared.write(
                "meeting lokal lock (id=\(meetingID)): registry=\(String(describing: registryError)) manifest=\(String(describing: manifestError))"
            )
            lastError = Self.localLockFailed
            return false
        }
        pendingLocalLock = nil
        isLocalOnly = true
        localLabel = label
        if lastError == Self.localLockFailed { lastError = nil }
        syncMeetingLiveActivity()
        return true
    }

    /// Drops a timestamped marker into the active meeting (from app UI, Lock Screen, or Dynamic Island).
    /// Its offset is on the transcript's timeline (pre-roll included, P1 #7); it is in the manifest
    /// right away (P0 #4). `nil` in a pause: there is nothing said to mark.
    @discardableResult
    func addMarker(label: String = "Marker") -> TellMeetingMarker? {
        guard isMeetingActive, !isPaused, let startedAt = activeStartedAt else { return nil }
        let cleaned = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = TellMeetingMarker(
            offsetSeconds: timelineOffset(at: now(), startedAt: startedAt),
            label: cleaned.isEmpty ? "Marker" : cleaned,
            kind: .highlight
        )
        appendMarker(marker)
        syncMeetingLiveActivity()
        return marker
    }

    /// Stops recording at once, then writes the final spool chunk off the main thread, commits the
    /// `TellMeeting` durably into `TellCompanionStore` and runs local chunk transcription in the
    /// foreground (or marks `needsTranscription = true` when stopped in background).
    /// Build 21 (P0 #4, Astra P0 #3): the Live Activity says "Meeting gesichert" only when every
    /// sample is in a chunk file AND the meeting is committed. Otherwise it shows `.unsaved`: audio
    /// in a journal is rescued on the next launch, audio the disk refused stays with its spool in
    /// RAM and `retryUnsavedMeetings()` writes it once there is space.
    /// Idempotent when called with `expectedMeetingID`: duplicate stops for an already-stopped ID no-op.
    @discardableResult
    func stopMeeting(expectedMeetingID: String? = nil, failureReason: String? = nil) async -> TellMeeting? {
        if let expectedMeetingID, activeMeetingID != expectedMeetingID {
            return nil
        }
        guard !isStopping else { return nil }
        guard isMeetingActive,
              let meetingID = activeMeetingID,
              let startedAt = activeStartedAt,
              let spool = activeSpool else {
            // Even if phase is `.idle` (e.g. after a crash), tapping Stopp on a stuck Lock-Screen
            // Live Activity must ALWAYS kill audio and end every orphaned Live Activity immediately!
            forceEmergencyStop(reason: "stop-when-idle")
            return nil
        }

        // A `Lokal` lock that could not be written yet still makes this meeting `Lokal` (fail closed).
        let savedIsLocal = isLocalOnly || pendingLocalLock != nil || MobileSharing.read(companion.agents.file).locked
        // Stopped in a pause, the meeting ends where the pause began.
        let endTime = if case .paused(_, let pausedAt, _) = phase { pausedAt } else { now() }
        let stopped = StoppedMeeting(
            meetingID: meetingID,
            startedAt: startedAt,
            endTime: endTime,
            spool: spool,
            isLocalOnly: savedIsLocal,
            localLabel: savedIsLocal ? (pendingLocalLock ?? normalizedLocalLabel) : nil,
            markers: markers,
            preRollSeconds: includedPreRollSeconds,
            // An event that had ended before this meeting began was meant for an earlier one.
            prefill: prefill.flatMap { $0.end > startedAt ? $0 : nil },
            failureReason: failureReason
        )
        let staysWarm = isWarmKeepaliveActive()
        // With the microphone closed, iOS could suspend Tell before the last chunk is written.
        let backgroundTime = BackgroundTime("Meeting speichern")
        defer { backgroundTime.end() }

        phase = .stopping(meetingID: meetingID)
        prefill = nil
        tickerTask?.cancel()
        tickerTask = nil
        activeMeetingID = nil
        activeStartPath = nil
        activeSpool = nil
        activeStartedAt = nil
        activePreRollOffset = 0
        pendingLocalLock = nil
        markers = []
        includedPreRollSeconds = 0
        writtenChunkCount = 0
        elapsedSeconds = 0

        bridge.setIdle()
        audio.onKeepaliveAudioBuffer = nil
        audio.stopMeetingTap()
        if !staysWarm {
            // Release audio session cleanly so other apps keep playing cleanly.
            audio.deactivateSession()
        }
        activity.updateMeeting(
            stage: .saving,
            startedAt: startedAt,
            pausedAt: nil,
            includedPreRollSeconds: stopped.preRollSeconds,
            markerCount: stopped.markers.highlightCount,
            isLocalOnly: savedIsLocal,
            localLabel: nil,
            statusText: Self.savingStatus
        )
        if savedIsLocal {
            try? spool.updateManifest(isLocalOnly: true, localLabel: .some(stopped.localLabel))
        }

        let outcome = await save(stopped)
        if outcome.isSaved {
            activity.finishMeeting(
                startedAt: startedAt,
                includedPreRollSeconds: stopped.preRollSeconds,
                markerCount: outcome.meeting.markers.highlightCount,
                isLocalOnly: savedIsLocal,
                localLabel: nil
            )
        } else {
            // Never "gesichert" while audio or the entry is missing on disk.
            activity.failMeeting(
                startedAt: startedAt,
                includedPreRollSeconds: stopped.preRollSeconds,
                markerCount: outcome.meeting.markers.highlightCount,
                isLocalOnly: savedIsLocal,
                localLabel: nil
            )
        }

        finishStopping(meetingID: meetingID)

        // Transcribe in the foreground on the shared serial worker; `needsTranscription` is cleared
        // ONLY after ALL chunks have a checkpoint.
        // Audio still in RAM: `retryUnsavedMeetings()` queues it once that is on disk (P1 #6).
        if !isInBackground(), transcribeChunk != nil, outcome.meeting.audioChunkCount > 0,
           !hasUnsavedAudio(meetingID: meetingID) {
            enqueueTranscription(meetingID: meetingID, folder: spool.directory)
        }

        return outcome.meeting
    }

    /// Writes what is left of a stopped meeting's audio and commits its entry (first try or retry).
    /// `isSaved` only when every sample is in a chunk file and the entry is on disk.
    private func save(_ stopped: StoppedMeeting) async -> (meeting: TellMeeting, isSaved: Bool) {
        let spool = stopped.spool
        let (summary, finalizeError) = await bridge.finalize(
            spool,
            finalState: stopped.failureReason != nil ? .partial : .completed
        )
        let heldInRAM = spool.unjournaledSampleCount
        let audioOnDisk = finalizeError == nil && heldInRAM == 0

        // P1 #9: a gap found while the last audio was written still gets its marker, here and in
        // the manifest, although the meeting no longer counts as active.
        var savedMarkers = stopped.markers
        for gap in spool.currentManifest.gaps ?? [] where gap.reason == .overflow {
            let marked = savedMarkers.contains {
                $0.label == Self.gapMarker && abs($0.offsetSeconds - gap.atSeconds) < 0.001
            }
            if !marked {
                savedMarkers.append(TellMeetingMarker(offsetSeconds: gap.atSeconds, label: Self.gapMarker, kind: .interrupted))
            }
        }
        if savedMarkers != stopped.markers {
            savedMarkers = savedMarkers.enumerated()
                .sorted { ($0.element.offsetSeconds, $0.offset) < ($1.element.offsetSeconds, $1.offset) }
                .map(\.element)
            try? spool.updateManifest { $0.markers = savedMarkers }
        }

        let wallDuration = max(0, stopped.endTime.timeIntervalSince(stopped.startedAt))
        let totalDuration = max(
            1,
            max(wallDuration + TimeInterval(stopped.preRollSeconds), summary?.totalDuration ?? 0, spool.timelineSeconds)
        )
        let chunkURLs = TellAudioSpool.orderedAudioURLs(summary?.chunkURLs ?? spool.writtenChunkURLs)
        let hasAnyAudio = !chunkURLs.isEmpty || heldInRAM > 0 || TellAudioSpool.directoryHasAudioFiles(spool.directory)
        if !hasAnyAudio {
            try? spool.updateManifest(needsTranscription: false)
        }
        let failureNote = stopped.failureReason ?? (audioOnDisk ? nil : TellMeetingStatusNote.finalizeError)

        var meeting: TellMeeting
        if var existing = companion.meetings.first(where: { $0.id == stopped.meetingID }) {
            // A retry: the user may have edited the entry since the stop. Only the audio facts change.
            existing.duration = totalDuration
            existing.audioChunkCount = chunkURLs.count
            existing.audioDirectoryName = existing.audioDirectoryName ?? (hasAnyAudio ? spool.directory.lastPathComponent : nil)
            existing.needsTranscription = existing.needsTranscription || hasAnyAudio
            existing.isPartial = stopped.failureReason != nil || !audioOnDisk
            if audioOnDisk {
                existing.notes.removeAll {
                    $0 == TellMeetingStatusNote.finalizeError || $0 == TellMeetingStatusNote.legacyFinalizeError
                }
            }
            existing.markers = savedMarkers
            meeting = existing
        } else {
            var noteLines: [String] = []
            if let failureNote {
                noteLines.append(failureNote)
            }
            if stopped.preRollSeconds > 0 {
                noteLines.append(TellMeetingStatusNote.preRoll(seconds: stopped.preRollSeconds))
            }
            noteLines += savedMarkers.map(TellMeetingStatusNote.marker)
            meeting = TellMeeting(
                id: stopped.meetingID,
                title: stopped.prefill?.title
                    ?? Self.defaultMeetingTitle(at: stopped.startedAt, isLocalOnly: stopped.isLocalOnly, localLabel: stopped.localLabel),
                start: stopped.startedAt,
                duration: totalDuration,
                attendees: stopped.prefill?.attendees,
                calendarEventTitle: stopped.prefill?.title,
                recurringSeriesId: stopped.prefill?.recurringSeriesId,
                calendarEventId: stopped.prefill?.id,
                people: stopped.prefill?.people ?? [],
                isLocalOnly: stopped.isLocalOnly,
                localLabel: stopped.localLabel,
                notes: noteLines,
                markers: savedMarkers,
                includedPreRollSeconds: stopped.preRollSeconds,
                audioChunkCount: chunkURLs.count,
                audioDirectoryName: hasAnyAudio ? spool.directory.lastPathComponent : nil,
                needsTranscription: hasAnyAudio,
                isPartial: stopped.failureReason != nil || !audioOnDisk
            )
            meeting.generatedTitle = stopped.prefill == nil ? meeting.title : nil
        }

        var committed = false
        do {
            try companion.commitMeeting(meeting)
            committed = true
        } catch {
            // The recording and its manifest (title, markers, privacy) stay on disk; the next launch
            // brings the meeting back from them.
            let ns = error as NSError
            KeyboardProbeLog.shared.write("meeting commit failure (id=\(stopped.meetingID)): \(ns.domain) \(ns.code) \(error)")
        }

        unsavedMeetings.removeAll { $0.meetingID == stopped.meetingID }
        if heldInRAM > 0 {
            // Only this object has these samples: keep it until the disk takes them (P0 #3).
            var kept = stopped
            kept.markers = savedMarkers
            unsavedMeetings.append(kept)
            KeyboardProbeLog.shared.write("meeting unsaved (id=\(stopped.meetingID)): \(heldInRAM) samples wait in RAM")
            lastError = Self.audioHeldInMemory
        } else if !audioOnDisk {
            lastError = Self.audioNotFinalized
        } else if !committed {
            lastError = Self.commitFailed
        } else if let error = lastError, unsavedMeetings.isEmpty,
                  [Self.audioHeldInMemory, Self.audioNotFinalized, Self.commitFailed].contains(error) {
            lastError = nil
        }
        return (meeting, audioOnDisk && committed)
    }

    /// Writes the audio of stopped meetings the disk refused (P0 #3), e.g. once space was freed.
    /// Runs when Tell comes to the foreground and from the meeting screen. Returns how many are saved now.
    @discardableResult
    func retryUnsavedMeetings() async -> Int {
        var saved = 0
        for stopped in unsavedMeetings {
            let outcome = await save(stopped)
            guard outcome.isSaved else { continue }
            saved += 1
            if !isInBackground(), transcribeChunk != nil, outcome.meeting.audioChunkCount > 0 {
                enqueueTranscription(meetingID: stopped.meetingID, folder: stopped.spool.directory)
            }
        }
        return saved
    }

    /// `meetingID` is saved. Another meeting's phase is never touched.
    func finishStopping(meetingID: String) {
        guard phase == .stopping(meetingID: meetingID) else { return }
        phase = .idle
        if lastError == Self.stillSaving { lastError = nil }
        if let warmExpiresAt, warmExpiresAt > now() {
            updateWarmSessionState(isWarm: true, expiresAt: warmExpiresAt)
        }
    }

    /// The first foreground scan can precede model loading. Revisit pending entries once
    /// readiness changes, even if the app stays in the foreground.
    private func modelReadyForTranscription() -> Bool {
        if isModelReady() { return true }
        guard !waitingForModel else { return false }
        waitingForModel = true
        withObservationTracking {
            _ = isModelReady()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.waitingForModel = false
                self?.resumePendingTranscriptionsIfPossible()
            }
        }
        return false
    }

    private func enqueueTranscription(meetingID: String, folder: URL) {
        guard let transcribeChunk, modelReadyForTranscription() else { return }
        transcriptionWorker.enqueue(meetingID: meetingID) { [weak self] in
            await self?.transcribeMeetingFolder(meetingID: meetingID, folder: folder, transcribeChunk: transcribeChunk)
        }
    }

    /// Transcribes every chunk of `folder` that has no checkpoint yet, one at a time, saving each
    /// result the moment it exists (P1 #5). Turn timestamps come from each chunk's place on the
    /// timeline (P1 #7) and are merged by chunk ID, so a retry never removes earlier text (P1 #6/#7).
    /// Preroll comes first, then chunks by number.
    /// Build 21 (Astra P1 #5/#6): checkpoints that cannot be read (iPhone locked) defer the whole
    /// meeting until the next foreground; a checkpoint that cannot be written stops the worker, so no
    /// text lives only in RAM; `needsTranscription` is cleared only once the store saved the result.
    /// Weak hardware (D-022): folder scan and checkpoint writes run off the main actor, the loop
    /// stops as soon as Tell is in the background, and the summary runs after the job, not in it.
    private func transcribeMeetingFolder(
        meetingID: String,
        folder: URL,
        transcribeChunk: @escaping @Sendable (URL) async -> String?
    ) async {
        // A meeting whose last audio waits in RAM is queued again once it is saved (P1 #6).
        guard !hasUnsavedAudio(meetingID: meetingID) else { return }
        let sampleRate = ringBuffer.sampleRate
        let (chunks, loaded) = await Task.detached(priority: .utility) {
            Self.readTranscriptionState(in: folder, sampleRate: sampleRate)
        }.value
        guard !chunks.isEmpty else { return }

        var checkpoints: TellTranscriptCheckpoints
        do {
            checkpoints = try loaded.get()
        } catch {
            // Protected until the iPhone is unlocked: resumes with the next foreground.
            KeyboardProbeLog.shared.write("meeting checkpoint unreadable (id=\(meetingID)), deferred: \(error)")
            return
        }
        var allChunksSucceeded = true
        for chunk in chunks where checkpoints.entry(for: chunk) == nil {
            // In the background the speech model never runs: stop now instead of walking every chunk.
            guard !isInBackground(), modelReadyForTranscription() else {
                allChunksSucceeded = false
                break
            }
            // `nil` means failure/background/model-not-ready; `""` means clean recognized silence.
            guard let raw = await transcribeChunk(chunk.url) else {
                allChunksSucceeded = false
                // The model may have unloaded during the last call, with no next chunk to recheck it.
                guard !isInBackground(), modelReadyForTranscription() else { break }
                continue
            }
            var updated = checkpoints
            updated.chunks[chunk.url.lastPathComponent] = TellTranscriptCheckpoints.Entry(
                text: raw.trimmingCharacters(in: .whitespacesAndNewlines),
                offsetSeconds: chunk.offsetSeconds,
                sampleCount: chunk.sampleCount
            )
            do {
                let snapshot = updated
                try await Task.detached(priority: .utility) { try snapshot.save(in: folder) }.value
                checkpoints = updated
            } catch {
                // No RAM-only checkpoints: stop here and leave the rest (and every queued meeting)
                // for a later pass that can write.
                KeyboardProbeLog.shared.write("meeting checkpoint (id=\(meetingID)): \(error), worker stopped")
                transcriptionWorker.cancelQueuedJobs()
                allChunksSucceeded = false
                break
            }
        }

        let turns = chunks.compactMap { chunk -> TellTranscriptTurn? in
            guard let entry = checkpoints.entry(for: chunk), !entry.text.isEmpty else { return nil }
            let chunkID = chunk.url.deletingPathExtension().lastPathComponent
            return TellTranscriptTurn(
                id: "\(meetingID)-\(chunkID)",
                speaker: "Aufnahme",
                timestamp: TellMeetingMarker(offsetSeconds: chunk.offsetSeconds, label: "").formattedTimestamp,
                text: entry.text,
                chunkID: chunkID
            )
        }
        // Oracle Re-Check P1.4: NEVER mark transcription complete while unresolved `.partial`
        // files still remain in the folder (e.g. after a failed finalize on the final segment).
        let fullyCompleted = allChunksSucceeded && !TellAudioSpool.directoryHasUnresolvedPartials(folder)
        guard !turns.isEmpty || fullyCompleted else { return }
        let stored = companion.mergeMeetingTranscript(id: meetingID, chunkTurns: turns, completed: fullyCompleted)
        guard fullyCompleted, stored else {
            if !stored { KeyboardProbeLog.shared.write("meeting transcript not saved (id=\(meetingID)), stays pending") }
            return
        }
        if var manifest = TellAudioSpool.readManifest(in: folder) {
            manifest.needsTranscription = false
            if manifest.audioRetentionStart != nil { manifest.audioRetentionStart = now() }
            try? TellAudioSpool.writeManifest(manifest, in: folder)
        }
        scheduleAutoSummary(meetingID: meetingID)
    }

    /// The meeting's chunks on its timeline and its checkpoints (or why they cannot be read).
    nonisolated private static func readTranscriptionState(
        in folder: URL,
        sampleRate: Int
    ) -> ([TellAudioSpool.TimelineChunk], Result<TellTranscriptCheckpoints, Error>) {
        let wavs = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "wav" }
        let chunks = TellAudioSpool.timeline(
            for: wavs,
            manifest: TellAudioSpool.readManifest(in: folder),
            sampleRate: sampleRate
        )
        return (chunks, Result { try TellTranscriptCheckpoints.load(in: folder) })
    }

    /// Whether a finished transcript is summarized without a tap: not in Low Power Mode and not
    /// past `autoSummaryMaxDuration`. „Zusammenfassen“ always works by hand.
    static func shouldAutoSummarize(duration: TimeInterval, isLowPowerMode: Bool) -> Bool {
        !isLowPowerMode && duration <= autoSummaryMaxDuration
    }

    /// Summarizes at low priority once the transcription queue is empty, so the language model
    /// never holds up the next meeting's chunks or shares memory with the speech model.
    private func scheduleAutoSummary(meetingID: String) {
        guard let meeting = companion.meetings.first(where: { $0.id == meetingID }),
              Self.shouldAutoSummarize(duration: meeting.recordedDuration ?? 0, isLowPowerMode: isLowPowerMode()) else { return }
        let companion = self.companion
        let worker = transcriptionWorker
        let checkLowPower = self.isLowPowerMode
        autoSummaryTask = Task(priority: .utility) { @MainActor in
            await worker.waitUntilIdle()
            guard !checkLowPower() else { return }
            await companion.summarizeMeeting(id: meetingID)
        }
    }

    // MARK: - Pause, Interruption, Route & Capture Watchdog

    func handleAudioSystemEvent(_ event: AudioSystemEvent) {
        switch event {
        case .interruptionBegan:
            handleInterruptionBegan()
        case .interruptionEnded(let shouldResume):
            handleInterruptionEnded(shouldResume: shouldResume)
        case .mediaServicesReset:
            if isMeetingActive {
                handleInterruptionBegan()
            } else if isWarmArmed {
                disarmWarmBuffer()
            }
        case .routeOldDeviceUnavailable(let lostInput):
            // An output-only change (AirPods out while the iPhone records) leaves capture alone.
            if lostInput { handleLostInputRoute() }
        case .routeNewDeviceAvailable:
            // The audio backend rebuilds its engine for the new route; the watchdog notices if
            // audio does not come back.
            break
        }
    }

    /// Flushes the current spool chunk cleanly, logs an automatic interruption marker,
    /// and marks the meeting `.interrupted`.
    func handleInterruptionBegan(label: String = TellMeetingRecorder.interruptedMarker) {
        guard case .recording(let startedAt, let startPath) = phase,
              let spool = activeSpool else {
            return
        }
        let interruptedAt = now()
        stopCapture(flushing: spool)
        appendMarker(
            TellMeetingMarker(
                offsetSeconds: timelineOffset(at: interruptedAt, startedAt: startedAt),
                label: label,
                kind: .interrupted
            )
        )
        phase = .interrupted(startedAt: startedAt, interruptedAt: interruptedAt, startPath: startPath)
        syncMeetingLiveActivity()
    }

    /// Closes the microphone for the meeting now and writes everything heard until now to disk.
    private func stopCapture(flushing spool: TellAudioSpool) {
        bridge.setIdle()
        audio.stopMeetingTap()
        let backgroundTime = BackgroundTime("Meeting sichern")
        let flushed = bridge.flushInterrupted(spool)
        interruptionFlush = Task {
            for await _ in flushed {}
            if activeSpool === spool { writtenChunkCount = spool.writtenChunkCount }
            backgroundTime.end()
        }
    }

    /// „Pause“: the microphone closes at once and the meeting stays open, with its privacy lock.
    /// During a call the recording already stands still; the pause then begins with the call, and its
    /// end no longer continues the meeting. Returns whether the meeting was recording or interrupted.
    @discardableResult
    func pauseMeeting() -> Bool {
        guard let startedAt = activeStartedAt, let startPath = activeStartPath, let spool = activeSpool else { return false }
        let staysWarm = isWarmKeepaliveActive()
        let pausedAt: Date
        switch phase {
        case .recording:
            pausedAt = now()
            stopCapture(flushing: spool)
        case .interrupted(_, let interruptedAt, _):
            pausedAt = interruptedAt
        case .idle, .warmReady, .paused, .stopping:
            return false
        }
        if !staysWarm { audio.deactivateSession() }
        appendMarker(.pause(at: pauseMarkOffset(at: pausedAt, startedAt: startedAt, spool: spool)))
        phase = .paused(startedAt: startedAt, pausedAt: pausedAt, startPath: startPath)
        elapsedSeconds = recordedSeconds(at: pausedAt, startedAt: startedAt)
        syncMeetingLiveActivity()
        return true
    }

    /// „Fortsetzen“ after a pause, „Weiter“ after an interruption: the same meeting records again.
    /// When the microphone does not start, it stays paused with everything saved so far.
    @discardableResult
    func resumeMeeting() -> Bool {
        guard isPaused || isInterrupted else { return false }
        return restartCapture()
    }

    /// Resumes spooling cleanly after a call/Siri interruption when `shouldResume` is true,
    /// reactivating `AVAudioSession` with `.mixWithOthers` (no `.duckOthers`) and logging `"Fortgesetzt"`.
    /// The next chunk starts at the real wall-clock time, after the interruption (P1 #7).
    @discardableResult
    func handleInterruptionEnded(shouldResume: Bool) -> Bool {
        guard shouldResume, isInterrupted else { return false }
        return restartCapture()
    }

    private func restartCapture() -> Bool {
        guard let startedAt = activeStartedAt, let startPath = activeStartPath, let spool = activeSpool else { return false }
        guard restartMeetingTap() else {
            lastError = Self.resumeFailed
            return false
        }

        let resumedAt = now()
        let offset = pauseMarkOffset(at: resumedAt, startedAt: startedAt, spool: spool)
        bridge.resumePersisting(spool, alignToWallClockSeconds: offset - activePreRollOffset)
        appendMarker(.resume(at: offset))
        if lastError == Self.microphoneSilent || lastError == Self.resumeFailed { lastError = nil }
        resetCaptureWatchdog(at: resumedAt)
        phase = .recording(startedAt: startedAt, startPath: startPath)
        syncMeetingLiveActivity()
        return true
    }

    /// The meeting's input went away (a headset unplugged, AirPods out of range): a subtle marker,
    /// then the tap restarts on the microphone that is left. If none starts, the meeting pauses
    /// like an interruption instead of recording nothing.
    private func handleLostInputRoute() {
        guard case .recording(let startedAt, _) = phase, let spool = activeSpool else { return }
        let at = now()
        appendMarker(
            TellMeetingMarker(offsetSeconds: timelineOffset(at: at, startedAt: startedAt), label: Self.routeMarker, kind: .interrupted)
        )
        if restartMeetingTap() {
            bridge.alignTimeline(of: spool, toWallClockSeconds: max(0, at.timeIntervalSince(startedAt)))
            resetCaptureWatchdog(at: at)
            syncMeetingLiveActivity()
        } else {
            lastError = Self.microphoneSilent
            handleInterruptionBegan(label: Self.pausedMarker)
        }
    }

    /// Runs every second while recording (P1 #8). A running tap delivers audio about ten times a
    /// second, silence included; none for `captureStallSeconds` means it died. First the tap is
    /// restarted (with a marker and the timeline moved over the gap); if audio still does not come,
    /// the meeting pauses with a warning instead of recording dead air. Returns whether it acted.
    @discardableResult
    func checkCaptureWatchdog() -> Bool {
        guard case .recording(let startedAt, _) = phase, let spool = activeSpool else { return false }
        let at = now()
        let current = bridge.audibility
        if current != audibility, at >= nextSignalUpdate {
            nextSignalUpdate = at.addingTimeInterval(12)
            audibility = current
            syncMeetingLiveActivity()
        }
        let delivered = bridge.deliveredBufferCount
        guard let progressAt = watchdogProgressAt, delivered == watchdogDeliveries else {
            // Audio arrived since the last look: the tap is alive.
            watchdogDeliveries = delivered
            watchdogProgressAt = at
            watchdogRestarted = false
            return false
        }
        guard at.timeIntervalSince(progressAt) >= Self.captureStallSeconds else { return false }
        KeyboardProbeLog.shared.write("meeting watchdog: no audio for \(Int(at.timeIntervalSince(progressAt)))s restarted=\(watchdogRestarted)")
        if !watchdogRestarted, restartMeetingTap() {
            resetCaptureWatchdog(at: at)
            watchdogRestarted = true
            appendMarker(
                TellMeetingMarker(offsetSeconds: timelineOffset(at: at, startedAt: startedAt), label: Self.stallMarker, kind: .interrupted)
            )
            bridge.alignTimeline(of: spool, toWallClockSeconds: max(0, at.timeIntervalSince(startedAt)))
            syncMeetingLiveActivity()
            return true
        }
        lastError = Self.microphoneSilent
        handleInterruptionBegan(label: Self.pausedMarker)
        return true
    }

    private func resetCaptureWatchdog(at date: Date) {
        audibility = .audible
        nextSignalUpdate = .distantPast
        watchdogDeliveries = bridge.deliveredBufferCount
        watchdogProgressAt = date
        watchdogRestarted = false
    }

    private func restartMeetingTap() -> Bool {
        let bridgeRef = bridge
        do {
            try audio.startMeetingTap(microphone: microphoneChoice()) { buffer, _ in
                bridgeRef.receivePCMBuffer(buffer)
            }
            return true
        } catch {
            KeyboardProbeLog.shared.write("meeting tap restart failed: \(error)")
            return false
        }
    }

    // MARK: - Private Helpers

    /// Seconds on the meeting's timeline (0 = first pre-roll sample) for a wall-clock moment.
    private func timelineOffset(at date: Date, startedAt: Date) -> TimeInterval {
        activePreRollOffset + max(0, date.timeIntervalSince(startedAt))
    }

    /// Where a pause or its end goes on the timeline: never before recorded audio or the last pause
    /// mark, so a clock set back cannot put later speech before earlier speech. Audio still on its way
    /// to the spool counts too.
    private func pauseMarkOffset(at date: Date, startedAt: Date, spool: TellAudioSpool) -> TimeInterval {
        bridge.awaitPendingHandOffs()
        let sample = 1 / TimeInterval(ringBuffer.sampleRate)
        return max(
            timelineOffset(at: date, startedAt: startedAt),
            spool.timelineSeconds,
            lastPauseMark.map { $0 + sample } ?? 0
        )
    }

    private var lastPauseMark: TimeInterval? {
        markers.last { $0.timelineMarker.isPause || $0.timelineMarker.isResume }?.offsetSeconds
    }

    /// Seconds recorded since the start, without pauses. It stands still while the meeting is paused.
    private func recordedSeconds(at date: Date, startedAt: Date) -> TimeInterval {
        let offset = max(timelineOffset(at: date, startedAt: startedAt), lastPauseMark ?? 0)
        return max(0, MeetingPauses(markers: markers.map(\.timelineMarker)).recorded(until: offset) - activePreRollOffset)
    }

    private func appendMarker(_ marker: TellMeetingMarker) {
        markers.append(marker)
        persistActiveMetadata()
    }

    /// Writes title, people, calendar event and markers of the running meeting into its manifest,
    /// so a crash keeps them with the audio (P0 #4). A failed write stays in the spool's memory and
    /// goes out with the next chunk.
    private func persistActiveMetadata() {
        guard isMeetingActive, let spool = activeSpool, let startedAt = activeStartedAt else { return }
        let event = prefill.flatMap { $0.end > startedAt ? $0 : nil }
        let markers = self.markers
        do {
            try spool.updateManifest { manifest in
                manifest.title = event?.title
                manifest.attendees = event?.attendees
                manifest.calendarEventTitle = event?.title
                manifest.recurringSeriesId = event?.recurringSeriesId
                manifest.people = event?.people
                manifest.calendarEventID = event?.id
                manifest.markers = markers
            }
        } catch {
            KeyboardProbeLog.shared.write("meeting metadata (id=\(spool.meetingID)): \(error)")
        }
    }

    private func startTicker() {
        tickerTask?.cancel()
        tickerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                switch self.phase {
                case .warmReady:
                    self.bufferedPreRollSeconds = min(
                        Int(self.ringBuffer.maxDurationSeconds),
                        Int(self.ringBuffer.bufferedSeconds.rounded(.down))
                    )
                case .recording(let startedAt, _), .interrupted(let startedAt, _, _), .paused(let startedAt, _, _):
                    self.elapsedSeconds = self.recordedSeconds(at: self.now(), startedAt: startedAt)
                    if let spool = self.activeSpool {
                        self.writtenChunkCount = spool.writtenChunkCount
                    }
                    if self.pendingLocalLock != nil { self.confirmPendingLocalLock() }
                    self.checkCaptureWatchdog() // only while recording
                case .idle, .stopping:
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func syncMeetingLiveActivity() {
        let stage: TellMeetingActivityAttributes.Stage
        let statusText: String
        var pausedAt: Date?
        switch phase {
        case .recording:
            (stage, statusText) = (.recording, audibility.rawValue)
        case .interrupted:
            (stage, statusText) = (.interrupted, Self.pausedMarker)
        case .paused(_, let at, _):
            (stage, statusText) = (.paused, TellMeetingMarker.pauseLabel)
            pausedAt = at
        case .idle, .warmReady, .stopping:
            return
        }
        guard let startedAt = activeStartedAt else { return }
        // The Lock Screen counts from this date on its own, so it moves forward by the pauses.
        let reference = pausedAt ?? now()
        activity.updateMeeting(
            stage: stage,
            startedAt: reference.addingTimeInterval(-recordedSeconds(at: reference, startedAt: startedAt)),
            pausedAt: pausedAt,
            includedPreRollSeconds: includedPreRollSeconds,
            markerCount: markers.highlightCount,
            isLocalOnly: isLocalOnly,
            localLabel: nil,
            statusText: statusText
        )
    }

    private static func makeFolderName(meetingID: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return "\(formatter.string(from: date))-\(meetingID)"
    }

    static func defaultMeetingTitle(at date: Date, isLocalOnly: Bool, localLabel: String?) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if isLocalOnly, let label = TellMeeting.plainLocalLabel(localLabel) {
            return "\(label) · Meeting \(time)"
        }
        return "Meeting \(time)"
    }
}
