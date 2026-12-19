import AVFAudio
import Foundation
import os
import Speech
import UIKit
import WebKit

/// Experiment: record and transcribe inside the keyboard extension, so dictation
/// needs no Hex app process. Each step is logged to the App Group container
/// (`keyboard-capture-probe.log`) to measure permission and memory limits.
@MainActor
final class KeyboardLocalDictation {
    /// The job being captured or transcribed, shared with its transcription task: whether the
    /// keyboard hid before it finished (its text is then held in the App Group for the next
    /// keyboard, `KeyboardHeldDictation`) and the field it was started in.
    private final class Job {
        /// The capture's ID: its web view's events, its audio session and the keyboard's phase.
        let id: String
        /// The recording's ID in the queue (`KeyboardInterruptedRecording`), its file and its
        /// Verlauf entry. The capture's ID at first; each Type as I speak send starts a new one.
        var recordingID: String
        let document: UUID?
        var preferences: DictationPipeline.Preferences
        /// The speech recognition hints captured at start: user terms plus the field before the cursor.
        let speechHints: [String]
        var interrupted = false
        /// The finished recording's file name and length, once it stopped.
        var recording: (fileName: String, seconds: TimeInterval)?
        /// Where the recording stopped when the keyboard closed during it.
        var stoppedAfter: TimeInterval?
        /// Original timestamp of this dictation (set when its audio capture starts); recovered
        /// and aborted drafts keep it instead of replacing it with a later recovery time.
        var recordedAt: TimeInterval
        /// The language chosen for the final transcript, stored with its durable draft.
        var language: String?
        /// Cancelled on purpose: its recording goes, whatever its transcription returns.
        var discarded = false

        init(
            id: String,
            document: UUID?,
            preferences: DictationPipeline.Preferences,
            speechHints: [String],
            recordedAt: TimeInterval = Date().timeIntervalSince1970
        ) {
            self.id = id
            self.recordingID = id
            self.document = document
            self.preferences = preferences
            self.speechHints = speechHints
            self.recordedAt = recordedAt
        }
    }

    /// The open PCM writer and optional live preview stream created once WebKit's `.started` arrives.
    @MainActor
    private struct AudioSink {
        let jobID: String
        var pcmFile: KeyboardPCMFile
        var live: KeyboardLiveDictation?
        /// Streaming WebKit source-rate PCM to the 16 kHz mono WAV and live preview.
        var resampler: KeyboardStreamingResampler
        /// False once the file can't be written (a full disk).
        @discardableResult
        mutating func append(_ data: Data) -> Bool {
            write(resampler.append(data))
        }

        /// Writes the resampler's final output when the capture stops.
        @discardableResult
        mutating func flush() -> Bool {
            write(resampler.finish())
        }

        @discardableResult
        private mutating func write(_ pcm: Data) -> Bool {
            guard !pcm.isEmpty else { return true }
            guard pcmFile.append(pcm) else { return false }
            live?.append(pcm)
            return true
        }

        mutating func stopLive() {
            live?.stop()
            live = nil
        }

        /// Hands the live transcription to the finish path without stopping it yet.
        mutating func takeLive() -> KeyboardLiveDictation? {
            defer { live = nil }
            return live
        }

        /// Cancelled, or nothing worth keeping: the recording and its queue entry go.
        mutating func discard() {
            stopLive()
            _ = pcmFile.close()
            try? FileManager.default.removeItem(at: pcmFile.url)
            KeyboardInterruptedRecording.clear(jobID: jobID)
            KeyboardLocalDictation.capturingJobs.remove(jobID)
        }
    }

    /// Startup and streaming resources for one active capture. Holding `AudioSink` inside
    /// `.awaitingFirstAudio` and `.streaming` makes `.recording` without a PCM file unrepresentable
    /// and replaces `startPending`, `pcmFile`, `live`, and `timeline`.
    @MainActor
    private enum CaptureResources {
        case awaitingAudioSession(timeline: CaptureTimeline)
        case awaitingPage(timeline: CaptureTimeline)
        case awaitingFirstAudio(sink: AudioSink, timeline: CaptureTimeline)
        case streaming(sink: AudioSink, audioStartedAt: TimeInterval)

        var isStreaming: Bool {
            if case .streaming = self { return true }
            return false
        }

        mutating func discard() {
            switch self {
            case .awaitingFirstAudio(var sink, _), .streaming(var sink, _):
                sink.discard()
            case .awaitingAudioSession, .awaitingPage:
                break
            }
        }

        func sendMemoryWarning() {
            switch self {
            case .awaitingFirstAudio(let sink, _), .streaming(let sink, _):
                sink.live?.memoryWarning()
            case .awaitingAudioSession, .awaitingPage:
                break
            }
        }

        func invalidateSinglePass(_ failure: LiveSinglePass.Failure) {
            switch self {
            case .awaitingFirstAudio(let sink, _), .streaming(let sink, _):
                sink.live?.invalidateSinglePass(failure)
            case .awaitingAudioSession, .awaitingPage:
                break
            }
        }
    }

    @MainActor
    private struct CapturingState {
        let job: Job
        let requestedAt: TimeInterval
        var watch: KeyboardCaptureWatch
        var resources: CaptureResources
        var loudness: Float = -62
        var heardSignal = false
    }

    @MainActor
    private enum ArmedState {
        case capturing(CapturingState)
        /// A failure while armed, shown only if the touch is kept: a slide to the menu drops it.
        case failed(job: Job, requestedAt: TimeInterval, message: String, detail: String?)

        var job: Job {
            switch self {
            case .capturing(let state): state.job
            case .failed(let job, _, _, _): job
            }
        }

        var requestedAt: TimeInterval {
            switch self {
            case .capturing(let state): state.requestedAt
            case .failed(_, let requestedAt, _, _): requestedAt
            }
        }
    }

    @MainActor
    private enum Session {
        case idle
        case armed(ArmedState)
        case active(CapturingState)
        case transcribing(job: Job, startedAt: TimeInterval, task: Task<Void, Never>?)
        case finished(job: Job, result: KeyboardResult)
        case failed(message: String, until: TimeInterval)

        var phase: KeyboardLocalCapturePhase {
            switch self {
            case .idle:
                return .idle
            case .armed(.capturing(let state)):
                return .armed(jobID: state.job.id, failed: false)
            case .armed(.failed(let job, _, _, _)):
                return .armed(jobID: job.id, failed: true)
            case .active(let state):
                switch state.resources {
                case .awaitingAudioSession, .awaitingPage, .awaitingFirstAudio:
                    return .starting(jobID: state.job.id)
                case .streaming(_, let audioStartedAt):
                    return .recording(jobID: state.job.id, startedAt: audioStartedAt)
                }
            case .transcribing(let job, _, _):
                return .transcribing(jobID: job.id)
            case .finished(let job, let result):
                return .finished(jobID: job.id, result: result)
            case .failed(let message, let until):
                return .failed(message: message, until: until)
            }
        }

        var job: Job? {
            switch self {
            case .armed(let armed): armed.job
            case .active(let state): state.job
            case .transcribing(let job, _, _), .finished(let job, _): job
            case .idle, .failed: nil
            }
        }

        var loudness: Float {
            switch self {
            case .armed(.capturing(let state)), .active(let state): state.loudness
            default: -62
            }
        }

        var isHoldingAudioSession: Bool {
            switch self {
            case .armed(.capturing), .active: true
            default: false
            }
        }
    }

    private var session: Session = .idle
    /// Apple's live recognizer started at touch-down, parallel to WebKit's microphone and
    /// audio graph, handed to the sink on `.started` or stopped when the capture is abandoned.
    private let livePrewarm = LiveDictationPrewarm()
    private var phase: KeyboardLocalCapturePhase { session.phase }

    /// `refresh` false: the caller tells the keyboard itself (`finishRecording`).
    private func setSession(_ next: Session, refresh: Bool = true) {
        let oldPhase = session.phase
        session = next
        let newPhase = next.phase
        if case .idle = newPhase {
            liveText?.end()
        } else if case .failed = newPhase {
            // The mic countdown and the error occupy the same strip. Close the
            // held track before showing the error, never hide an open mic.
            endMicHold("dictation failed")
            liveText?.end()
        }
        if refresh, newPhase.visibleStage != oldPhase.visibleStage {
            onPhaseChange?()
        }
    }

    /// Fired when the visible dictation stage changes (e.g. starting -> recording on first audio),
    /// so the keyboard refreshes on the same frame without waiting for the next poll tick.
    var onPhaseChange: (() -> Void)?
    /// The words so far while recording (`KeyboardLiveDictation`), for the keyboard to show.
    var liveText: LiveDictationText?
    /// Called when the prepared capture page finishes loading in the background (idle).
    var onCaptureReady: (() -> Void)?
    /// Whether the prepared capture page has loaded and can start a dictation now.
    var isCaptureReady: Bool { capture?.loadedAt != nil }
    /// Whether a capture page exists (loading or loaded) for this keyboard.
    var hasPreparedCapture: Bool { capture != nil }
    /// One capture web view shared across presentations in this extension process: making a new
    /// `WKWebView` on every presentation and leaving it attached to the old `KeyboardInputView`
    /// kept every dismissed keyboard's view hierarchy alive through WebKit's layout and observer
    /// references. Detached from its host view whenever a keyboard hides or deallocates.
    private static var sharedCapture: KeyboardWebCapture?
    private static var ownership = KeyboardCaptureOwnership()
    private static var dedicatedCaptures: [Int: KeyboardWebCapture] = [:]
    private static var lastOwnerID = 0
    private let ownerID: Int = {
        KeyboardLocalDictation.lastOwnerID += 1
        return KeyboardLocalDictation.lastOwnerID
    }()
    private var capture: KeyboardWebCapture?
    /// Capture ID currently tracked by the process-wide `TellAudioSessionOwner`.
    private var activeAudioCaptureID: String?
    /// What the audio queue saw as this job's microphone opened, for `KeyboardMicHold`.
    /// `otherAudio` includes playback ownership inherited from an earlier capture that started
    /// over music before releasing its session.
    private var startAudio: (jobID: String, otherAudio: Bool, bluetooth: Bool)?
    /// When Done or the lifted finger ended the last recording, for "inserted … after release".
    private var releasedAt: KeyboardReleaseTiming?
    /// The microphone hold began or ended (`micHeldUntil`).
    var onMicHoldChange: (() -> Void)?
    /// The keyboard has a strip to show an open microphone in (`KeyboardMicHold`).
    var showsMicHold = false
    private static let bridge = KeyboardBridge()
    nonisolated private static let audioSessionQueue = DispatchQueue(label: "app.usetell.keyboard.audio-session", qos: .userInitiated)

    /// Keyboard dictation sets this process's audio session to record (WebKit captures for
    /// it), and iOS mutes a recording session's haptics by default: key haptics stay on. Set
    /// once per process on the audio session's queue: it waits on the audio server, which the
    /// keyboard's main thread must not do while iOS waits for its first frame.
    static func allowHapticsWhileRecording() {
        audioSessionQueue.async { _ = hapticsAllowed }
    }

    nonisolated private static let hapticsAllowed: Void = {
        try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true)
    }()
    /// A touch-down capture neither kept nor dropped by then is dropped, so a lost touch never
    /// leaves the microphone open. A hold keeps it at 0.35 s.
    static let armedTimeout: TimeInterval = 3
    private static let microphoneNeeded = String(localized: "Open Tell on your Home Screen and allow the microphone")
    /// Learn how I type's dictation fixes, read when a dictation starts; empty while off.
    var corrections: () -> [DictationCorrection] = { [] }
    /// The field the keyboard is in, read when a dictation starts.
    var currentDocument: () -> UUID? = { nil }
    /// The field's text before the cursor, read once when a dictation starts for AnalysisContext.
    var contextBeforeInput: () -> String? = { nil }

    /// Updates the active job's style when the user cycles style on the recording panel.
    func updateActiveStyle(_ style: DictationStyle) {
        session.job?.preferences.style = style
    }

    static var isSupported: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// Drops a prepared Apple Speech analyzer when this dictation will not use it.
    private static func cancelSpeechWarmup() {
        if #available(iOS 26.0, *) { KeyboardSpeech.cancelWarmup() }
    }

    /// Memory left below iOS's limit for this keyboard that the first dictation needs to start:
    /// the capture web view, its page and WebKit's first use (7–11 MB in the simulator with
    /// the recording screen), the Metal scope's device and pipeline (about 3.5 MB of GPU
    /// memory the simulator doesn't count) and drawables, with margin. iOS ends a keyboard
    /// that passes its limit, which varies by model (testers' 4 GB iPhones hit it), and
    /// switches to the system keyboard; short of this, Dictate says so instead.
    static let startHeadroomNeeded = 32 * 1_048_576
    /// Later dictations reuse the loaded web view, so only the capture and recording screen
    /// start (1–5 MB in the simulator on the dictation bar; up to 8 MB on the full keyboard,
    /// which rebuilds its recording strip and briefly peaks leaving it).
    static let restartHeadroomNeeded = 24 * 1_048_576

    /// Whether in-keyboard dictation can start without passing the memory limit. Where iOS
    /// doesn't say (0, the simulator), it can.
    deinit {
        let id = ownerID
        let audioID = activeAudioCaptureID
        Task { @MainActor in
            KeyboardLocalDictation.ownerDidDeinit(id)
            if let audioID {
                KeyboardLocalDictation.dispatchAudioReleaseOnQueue {
                    TellAudioSessionOwner.shared.requestRelease(
                        captureID: audioID, waitForWebClose: false, reason: "owner-deinit"
                    )
                }
            }
        }
    }

    var hasMemoryToStart: Bool {
        let headroom = os_proc_available_memory()
        let reusable = (capture != nil && capture !== Self.sharedCapture)
            || (Self.sharedCapture != nil && Self.ownership.canAcquire(by: ownerID))
        let needed = reusable ? Self.restartHeadroomNeeded : Self.startHeadroomNeeded
        return KeyboardLaunchWork.hasRoom(headroom: headroom, needed: needed)
    }

    var isActive: Bool { phase.isActive }
    /// Touch-down capture not yet kept or dropped: the only state `discard()` may drop.
    var isArmed: Bool {
        if case .armed = session { return true }
        return false
    }

    /// Its level meter moves: the keyboard polls at 30 Hz only then.
    var showsLevels: Bool { phase.showsLevels }

    /// The capture for `jobID` is the one running: armed, starting, or recording.
    private func isCapturing(_ jobID: String) -> Bool { phase.isCapturing(jobID) }

    func snapshot(now: TimeInterval) -> KeyboardSnapshot? {
        if case .failed(_, let until) = session, until <= now {
            setSession(.idle)
            return nil
        }
        return phase.snapshot(now: now, loudnessDB: session.loudness)
    }

    func markDelivered(resultID: String) {
        if case .finished(let job, let result) = session, result.id == resultID {
            if let released = releasedAt, released.jobID == job.id {
                KeyboardProbeLog.shared.write(released.line(
                    insertedAt: Date().timeIntervalSince1970, characters: result.transcript.count
                ))
            }
            // `insertText()` already ran in `KeyboardViewController`: now it is safe to store
            // history and clear the protected WAV/queue entry and open draft.
            let draft = Self.bridge.heldDictation?.id == resultID ? Self.bridge.heldDictation : nil
            if let draft {
                KeyboardInterruptedRecording.completeDelivery(of: draft)
                Self.bridge.heldDictation = nil
            } else {
                KeyboardInterruptedRecording.markDelivered(jobID: job.recordingID)
            }
            releasedAt = nil
            setSession(.idle)
        }
    }

    /// Makes the capture web view and loads its page before the first dictation, so the Hex
    /// key only has the microphone left to open. Nothing here asks for the microphone or the
    /// audio session, so no orange dot shows until a dictation starts. Skipped while short of
    /// the memory a first dictation needs (it would say so instead) and without the
    /// microphone allowed (it would fail).
    func prepare(in host: UIView) {
        guard Self.isSupported, capture == nil, !isActive, Self.ownership.canAcquire(by: ownerID) else { return }
        let headroom = os_proc_available_memory()
        let needed = Self.sharedCapture == nil ? Self.startHeadroomNeeded : Self.restartHeadroomNeeded
        guard KeyboardLaunchWork.hasRoom(headroom: headroom, needed: needed) else { return }
        guard Self.microphoneAllowed else { return }
        if let reused = Self.sharedCapture {
            Self.ownership.acquireIdle(by: ownerID)
            reused.attach(to: host)
            listenWhileIdle(reused)
            capture = reused
            return
        }
        let started = Date()
        let created = KeyboardWebCapture(host: host)
        Self.sharedCapture = created
        Self.ownership.acquireIdle(by: ownerID)
        capture = created
        listenWhileIdle(created)
        KeyboardProbeLog.shared.write("capture prepared in \(Int(Date().timeIntervalSince(started) * 1000)) ms \(KeyboardProbeLog.memory())")
    }

    private func acquireCaptureForStart(in host: UIView) -> KeyboardWebCapture {
        let chosen = chooseCaptureForStart(in: host)
        chosen.onHoldChange = { [weak self] in self?.onMicHoldChange?() }
        return chosen
    }

    private func chooseCaptureForStart(in host: UIView) -> KeyboardWebCapture {
        if let own = capture, own !== Self.sharedCapture {
            own.attach(to: host)
            return own
        }
        if Self.ownership.canAcquire(by: ownerID) {
            let shared = Self.sharedCapture ?? KeyboardWebCapture(host: host)
            shared.attach(to: host)
            Self.sharedCapture = shared
            Self.ownership.beginCapture(by: ownerID)
            capture = shared
            return shared
        }
        // Another live keyboard is actively recording with the shared web view: use a dedicated
        // one here rather than stealing its stream.
        let dedicated = KeyboardWebCapture(host: host)
        capture = dedicated
        Self.dedicatedCaptures[ownerID] = dedicated
        return dedicated
    }

    private func endCaptureOwnership() {
        if capture === Self.sharedCapture {
            Self.ownership.endCapture(by: ownerID)
        }
    }

    @discardableResult
    private func stopAndListenWhileIdleIfOwned() -> Bool {
        guard let capture, capture !== Self.sharedCapture || Self.ownership.owner == ownerID else { return false }
        let closing = session.job.flatMap { job in
            job.id == startAudio?.jobID && !job.interrupted ? job.id : nil
        }
        if let closing {
            expectWebAudioCloseBeforeStop(jobID: closing, holding: false, interrupted: false)
        }
        listenWhileIdle(capture)
        capture.stop()
        return closing != nil
    }

    /// Detaches the capture web view when this keyboard hides, only if this keyboard still owns
    /// the shared capture (or nobody does). When a newer keyboard already took ownership, this
    /// keyboard drops only its own pointer.
    private func parkCapture() {
        guard let current = capture else { return }
        capture = nil
        guard current === Self.sharedCapture else {
            Self.dedicatedCaptures.removeValue(forKey: ownerID)
            current.tearDown()
            return
        }
        guard Self.ownership.park(by: ownerID) else { return }
        current.detach()
        Self.listenWhileParked(current)
    }

    private static func ownerDidDeinit(_ id: Int) {
        if let dedicated = dedicatedCaptures.removeValue(forKey: id) {
            dedicated.stop()
            dedicated.tearDown()
        }
        guard ownership.ownerDidDeinit(id), let capture = sharedCapture else { return }
        capture.stop()
        capture.detach()
        listenWhileParked(capture)
    }

    func handleMemoryWarning() {
        Self.cancelSpeechWarmup()
        livePrewarm.cancel()
        Self.stopRecovery("memory warning", countsAsTry: true)
        endMicHold("memory warning")
        switch session {
        case .armed(.capturing(let state)), .active(let state):
            state.resources.sendMemoryWarning()
        default:
            break
        }
        KeyboardCohereNano.shared.handleMemoryWarning()
        KeyboardParakeet.shared.handleMemoryWarning()
        guard !isActive else { return }
        let current = capture
        capture = nil
        if let current, current !== Self.sharedCapture {
            Self.dedicatedCaptures.removeValue(forKey: ownerID)
            current.tearDown()
        }
        guard Self.ownership.evictForMemoryWarning(by: ownerID) else { return }
        let evicted = Self.sharedCapture
        Self.sharedCapture = nil
        evicted?.tearDown()
    }

    /// The page between dictations: a prepared page loading, or one whose content process
    /// ends, which the next start replaces.
    private func listenWhileIdle(_ capture: KeyboardWebCapture) {
        capture.onEvent = { [weak self, weak capture] event in
            guard let self, let capture else { return }
            if case .audioClosed = event, let id = self.activeAudioCaptureID {
                Self.dispatchAudioReleaseOnQueue {
                    TellAudioSessionOwner.shared.webAudioClosed(captureID: id)
                }
            }
            self.handleIdle(event, capture: capture)
        }
    }

    private static func listenWhileParked(_ capture: KeyboardWebCapture) {
        capture.onEvent = { [weak capture] event in
            guard let capture else { return }
            switch event {
            case .loaded:
                let ms = Int((Date().timeIntervalSince1970 - capture.createdAt) * 1000)
                KeyboardProbeLog.shared.write("capture page loaded in \(ms) ms \(KeyboardProbeLog.memory())")
            case .processTerminated:
                if sharedCapture === capture, ownership.dropTerminated(by: nil) {
                    sharedCapture = nil
                    Task { @MainActor in capture.tearDown() }
                }
            case .started:
                capture.stop()
            default:
                break
            }
        }
    }

    private func handleIdle(_ event: KeyboardWebCapture.Event, capture: KeyboardWebCapture) {
        switch event {
        case .loaded:
            let ms = Int((Date().timeIntervalSince1970 - capture.createdAt) * 1000)
            KeyboardProbeLog.shared.write("capture page loaded in \(ms) ms \(KeyboardProbeLog.memory())")
            onCaptureReady?()
        case .processTerminated:
            if capture === self.capture || capture === Self.sharedCapture { dropEndedCapture() }
        case .started:
            // A dropped start that got its microphone anyway: close it.
            capture.stop()
        default:
            break
        }
    }

    /// The web view's content process ended: the next start makes a new one, and this one
    /// leaves the keyboard's view once WebKit's callback has returned.
    private func dropEndedCapture() {
        let current = capture
        capture = nil
        if let current, current !== Self.sharedCapture {
            Self.dedicatedCaptures.removeValue(forKey: ownerID)
            Task { @MainActor in current.tearDown() }
            return
        }
        guard Self.ownership.dropTerminated(by: ownerID) else { return }
        let ended = Self.sharedCapture
        Self.sharedCapture = nil
        Task { @MainActor in ended?.tearDown() }
    }

    /// The keyboard extension itself may not record (audiomxd: "it is an extension and
    /// doesn't have entitlements to record audio"), so capture runs in WebKit's media
    /// process through getUserMedia, attributed to Hex's microphone permission.
    /// The page asks for Settings › Microphone's input by name (`microphone(for:)`): left to
    /// itself, WebKit takes the input of the route already playing, the iPhone's microphone
    /// while a car or headphones play over A2DP, whatever the setting.
    /// WebKit may still pause another player. Only then do we request a resume.
    /// `pressedAt` is the Hex key's touch-down (wall clock), where the start's timeline begins.
    /// A capture armed at touch-down becomes this dictation.
    func start(in host: UIView, microphone: MicrophoneChoice, pressedAt: TimeInterval? = nil) {
        if case .armed = session {
            keepArmed()
            return
        }
        guard !isActive else { return }
        begin(in: host, microphone: microphone, pressedAt: pressedAt, armed: false)
    }

    /// Touch-down on the Hex key: capture starts now, unseen, so the first words aren't lost
    /// while the touch becomes a tap or a hold (`start` keeps it) or a slide or a cancelled
    /// touch (`discard` drops it, with nothing transcribed). The microphone opens here.
    func arm(in host: UIView, microphone: MicrophoneChoice, pressedAt: TimeInterval) {
        // Without the microphone, the tap's own start says so.
        guard !isActive else { return }
        guard let jobID = begin(in: host, microphone: microphone, pressedAt: pressedAt, armed: true) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.armedTimeout) { [weak self] in
            guard let self, case .armed(let armed) = self.session, armed.job.id == jobID else { return }
            self.discard(reason: "never kept")
        }
    }

    /// The touch became a slide (the style menu) or was cancelled: the touch-down capture
    /// stops, its audio is deleted, and nothing is transcribed.
    func discard(reason: String = "slide or cancelled touch") {
        guard case .armed(let armed) = session else { return }
        Self.cancelSpeechWarmup()
        livePrewarm.cancel(for: armed.job.id)
        let startedAt = armed.requestedAt
        if case .capturing(var state) = armed {
            state.resources.discard()
        }
        endCaptureOwnership()
        let closing = stopAndListenWhileIdleIfOwned()
        setSession(.idle)
        releaseAudioSession(captureID: armed.job.id, waitForWebAudioClose: closing, reason: "discarded")
        KeyboardProbeLog.shared.write("touch-down capture discarded after \(Int((Date().timeIntervalSince1970 - startedAt) * 1000)) ms (\(reason))")
    }

    private func keepArmed() {
        guard case .armed(let armed) = session else { return }
        // The touch became a tap or a hold: this dictation is committed and replaces the offer.
        // Build 44: the visible stage changes first (`onPhaseChange` shows the capsule in the
        // tap's frame); the App Group write follows on the next main-queue turn.
        DispatchQueue.main.async { Self.bridge.dismissHeldDictation() }
        switch armed {
        case .failed(_, _, let message, let detail):
            endCaptureOwnership()
            KeyboardProbeLog.shared.write("FAILED: \(detail ?? message) \(KeyboardProbeLog.memory())")
            setSession(.failed(message: message, until: Date().timeIntervalSince1970 + 6))
        case .capturing(let state):
            setSession(.active(state))
            let liveLabel = state.resources.isStreaming ? "already live" : "waiting for first audio"
            KeyboardProbeLog.shared.write("touch-down capture kept after \(Int((Date().timeIntervalSince1970 - state.requestedAt) * 1000)) ms (\(liveLabel))")
        }
    }

    /// This process keeps the permission it read when it started, so a keyboard opened before
    /// Hex was allowed the microphone (onboarding's practice field) still reads it as not
    /// allowed: Hex's own reading counts too. WebKit still checks (NotAllowedError).
    private static var microphoneAllowed: Bool {
        #if DEBUG
        if DebugAudioInput.isOn { return true }
        #endif
        return AVAudioApplication.shared.recordPermission == .granted || Self.bridge.appMicrophoneAllowed
    }

    /// Opens the microphone for a new job, armed (touch-down) or recording; nil when it can't.
    @discardableResult
    private func begin(in host: UIView, microphone: MicrophoneChoice, pressedAt: TimeInterval?, armed: Bool) -> String? {
        let log = KeyboardProbeLog.shared
        // The route was fixed at key press (`DictationRoute.resolve`); once local capture begins
        // it stays binding and a warm app session must never skip or discard it.
        let appAllowed = Self.bridge.appMicrophoneAllowed
        guard Self.microphoneAllowed else {
            if armed { return nil }
            log.write("start(web\(armed ? ", touch-down" : "")): mic=\(Self.describe(AVAudioApplication.shared.recordPermission)) app=no")
            fail(Self.microphoneNeeded)
            return nil
        }
        Self.stopRecovery("new dictation")
        // The last UI poll may predate a memory warning or another keyboard's capture.
        guard hasMemoryToStart else {
            if !armed { fail(KeyboardDictationBlock.memory.line) }
            return nil
        }
        // A committed new dictation replaces any held text the keyboard was still offering.
        // A touch-down capture stays provisional until the tap/hold commits (`keepArmed`):
        // sliding to the menu or cancelling must never discard an open recovery draft.
        if !armed { Self.bridge.dismissHeldDictation() }
        let jobID = UUID().uuidString
        let requestedAt = Date()
        let requestedTime = requestedAt.timeIntervalSince1970
        let timeline = CaptureTimeline(
            pressedAt: min(pressedAt ?? requestedTime, requestedTime),
            requestedAt: requestedTime
        )
        let holdingMicrophone = KeyboardMicHold.secondsLeft(until: micHeldUntil, now: requestedTime) != nil
        activeAudioCaptureID = jobID
        let capture = acquireCaptureForStart(in: host)
        capture.bindCapture { [weak self] event in
            self?.handle(event, jobID: jobID, requestedAt: requestedAt)
        }
        // The page hops back to this actor and checks the job ID. Start the route
        // lookup while this turn builds the job and its document-specific speech hints.
        startAudioSession(
            for: jobID, capture: capture, microphone: microphone, pressed: timeline.pressedAt,
            holdingMicrophone: holdingMicrophone, armed: armed, appAllowed: appAllowed
        )
        let preferences = jobPreferences(style: Self.bridge.style, now: requestedTime)
        let speechHints = AppleSpeechContext.contextualStrings(
            contextBeforeInput: contextBeforeInput(),
            hints: preferences.recognitionHints
        )
        let job = Job(
            id: jobID,
            document: currentDocument(),
            preferences: preferences,
            speechHints: speechHints,
            recordedAt: requestedTime
        )
        let state = CapturingState(
            job: job,
            requestedAt: requestedTime,
            watch: KeyboardCaptureWatch(startedAt: requestedTime),
            resources: .awaitingAudioSession(timeline: timeline)
        )
        setSession(armed ? .armed(.capturing(state)) : .active(state))
        // Prepare Apple's live analyzer as soon as the key is down, in parallel to the audio
        // session and WebKit's getUserMedia: `.started` later only hands the 16 kHz chunks to
        // an analyzer that is already warming or running. Build 44: after the audio queue's
        // work is queued, so the microphone's start never waits for the analyzer's setup.
        // `.started` arrives on a later main-queue turn, so the prewarm is always installed first.
        if let prewarmed = KeyboardLiveDictation.start(
            sampleRate: KeyboardStreamingResampler.targetSampleRate,
            text: liveText,
            hints: speechHints
        ) {
            livePrewarm.install(prewarmed, for: jobID)
            log.write("live: prewarm started at touch-down \(KeyboardProbeLog.memory())")
        }
        return jobID
    }

    private func startAudioSession(
        for jobID: String,
        capture: KeyboardWebCapture,
        microphone: MicrophoneChoice,
        pressed: TimeInterval,
        holdingMicrophone: Bool,
        armed: Bool,
        appAllowed: Bool
    ) {
        let log = KeyboardProbeLog.shared
        let label = armed ? ", touch-down" : ""
        Self.audioSessionQueue.async { [weak self, weak capture] in
            @Sendable func since() -> Int { Int(((Date().timeIntervalSince1970 - pressed) * 1000).rounded()) }
            let queued = since()
            let session = AVAudioSession.sharedInstance()
            // Read playing state and route BEFORE `microphone(for:)` changes the session category!
            let playing = session.isOtherAudioPlaying
            let otherAudio = KeyboardMicHold.otherAudioAtStart(playing: playing, holdingMicrophone: holdingMicrophone)
            let route = TellAudioRoute.current(session)
            let read = since()
            let wiredPorts: Set<AVAudioSession.Port> = [.headsetMic, .usbAudio, .carAudio, .headphones]
            let wired = (route.inputs + route.outputs).contains { port in
                wiredPorts.contains { $0.rawValue == port.type }
            }
            let input = (microphone == .iPhone || (microphone == .automatic && !wired))
                ? nil : Self.microphone(for: microphone)
            let bluetooth = KeyboardMicHold.involvesBluetooth(route)
            // Capture B may begin before Capture A released: the session owner inherits A's
            // music pause. Treat that as started-over-other-audio so B never holds the mic 60 s.
            let inheritedOtherAudio = TellAudioSessionOwner.shared.inheritsOtherAudio()
            let startedOverOtherAudio = otherAudio || inheritedOtherAudio
            let startPage: @Sendable () -> Void = {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let capture, self.capture === capture,
                              self.advanceFromAudioSession(jobID: jobID) else {
                            // The job went meanwhile: hand the player back on the serial audio queue,
                            // which runs this only after the activation below.
                            Self.dispatchAudioReleaseOnQueue {
                                TellAudioSessionOwner.shared.requestRelease(
                                    captureID: jobID,
                                    waitForWebClose: false,
                                    reason: "abandoned-before-page"
                                )
                            }
                            return
                        }
                        self.startAudio = (jobID, startedOverOtherAudio, bluetooth)
                        KeyboardProbeLog.shared.write("cold start page +\(since())")
                        // Without a name to ask for, every choice but Bluetooth asks for the iPhone's own.
                        capture.start(
                            microphone: input?.name,
                            builtInFallback: microphone != .bluetooth,
                            voiceIsolation: VoiceIsolationSettings().isEnabled
                        )
                    }
                }
            }
            // A slow category change must not let WebKit interrupt the player first.
            // Start the overlap timer only once the playback category is in place.
            var pageScheduled = false
            var musicState: TellAudio.MusicState = .none
            do {
                musicState = try TellAudio.musicStateIfNeeded(session, otherAudio: otherAudio) {
                    pageScheduled = true
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(
                        deadline: .now() + TellAudio.pageDelay, execute: startPage
                    )
                }
            } catch {
                log.write("playback activation failed: \(Self.describe(error))")
            }
            let active = since()
            TellAudioSessionOwner.shared.beginCapture(captureID: jobID, musicState: musicState)
            if !pageScheduled { startPage() }
            // Timings only, from touch-down, so the probe log shows where a cold start spends its time.
            let musicLabel = otherAudio ? "over music" : (inheritedOtherAudio ? "inherited music" : "quiet")
            log.write("cold start \(musicLabel): queue +\(queued) read +\(read) active +\(active)")
            // Neither authorization diagnostics nor log files should delay getUserMedia.
            log.write("start(web\(label)): mic=\(Self.describe(AVAudioApplication.shared.recordPermission)) app=\(appAllowed ? "granted" : "no") speech=\(Self.describe(SFSpeechRecognizer.authorizationStatus())) \(KeyboardProbeLog.memory())")
            log.write("\(route.line("before")) otherAudio=\(otherAudio)\(playing != otherAudio ? " (held microphone's own audio)" : "")")
        }
    }

    /// The job's preferences: warmed after the keyboard's first frame (`warmJobInputs`), or
    /// read here when they weren't (or are older than `KeyboardWarmInputs.maxAge`).
    private func jobPreferences(style: DictationStyle, now: TimeInterval) -> DictationPipeline.Preferences {
        if let warmed = warmInputs.value(for: style, at: now) { return warmed }
        let read = DictationPipeline.Preferences.current(style: style, corrections: corrections())
        warmInputs.store(read, for: style, at: now)
        return read
    }

    /// Reads a dictation's preferences (glossary, snippets, learned corrections) ahead of the
    /// Hex key's touch-down, from the keyboard's launch work after its first frame.
    func warmJobInputs() {
        guard Self.isSupported, !isActive else { return }
        let started = Date()
        let style = Self.bridge.style
        warmInputs.store(
            DictationPipeline.Preferences.current(style: style, corrections: corrections()),
            for: style,
            at: started.timeIntervalSince1970
        )
        KeyboardProbeLog.shared.write("job inputs warmed in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
    }

    /// A correction was just learned: the next dictation reads its preferences afresh.
    func invalidateJobInputs() {
        warmInputs.clear()
    }

    private var warmInputs = KeyboardWarmInputs<DictationStyle, DictationPipeline.Preferences>()

    private func advanceFromAudioSession(jobID: String) -> Bool {
        switch session {
        case .armed(.capturing(var state)) where state.job.id == jobID:
            guard case .awaitingAudioSession(let timeline) = state.resources else { return false }
            state.resources = .awaitingPage(timeline: timeline)
            setSession(.armed(.capturing(state)))
            return true
        case .active(var state) where state.job.id == jobID:
            guard case .awaitingAudioSession(let timeline) = state.resources else { return false }
            state.resources = .awaitingPage(timeline: timeline)
            setSession(.active(state))
            return true
        default:
            return false
        }
    }

    /// Queue after activation and before the page can enqueue its close, even on a quick cancel.
    private func expectWebAudioCloseBeforeStop(jobID: String, holding: Bool, interrupted: Bool) {
        guard !holding, !interrupted else { return }
        Self.dispatchAudioReleaseOnQueue {
            TellAudioSessionOwner.shared.beginWebAudioClose(captureID: jobID, reason: "stopped")
        }
    }

    /// Hands the video or music the capture interrupted back (`TellAudio.release`) via the
    /// process-wide `TellAudioSessionOwner` keyed by `captureID` (Oracle P0.4 + 2nd Audit P1.2):
    /// - Always called AFTER transitioning `session` to its terminal state.
    /// - Dispatches ONCE onto serial `audioSessionQueue`, where owner decision AND `AVAudioSession`
    ///   release run atomically in the same block with zero interleaving gap.
    private func releaseAudioSession(
        captureID: String? = nil,
        waitForWebAudioClose: Bool = false,
        reason: String = "release"
    ) {
        guard let targetID = captureID ?? activeAudioCaptureID else { return }
        if !waitForWebAudioClose, targetID == activeAudioCaptureID {
            activeAudioCaptureID = nil
        }
        // A duplicate stop can race the page's close. Reading the route here blocks
        // that close on the same queue for the duration of WebKit's deactivation.
        Self.dispatchAudioReleaseOnQueue(logRouteWhenNoOp: !waitForWebAudioClose) {
            TellAudioSessionOwner.shared.requestRelease(
                captureID: targetID,
                waitForWebClose: waitForWebAudioClose,
                reason: reason
            )
        }
    }

    nonisolated private static func dispatchAudioReleaseOnQueue(
        logRouteWhenNoOp: Bool = false,
        _ decide: @escaping @Sendable () -> TellAudioSessionOwner.ReleaseAction
    ) {
        audioSessionQueue.async {
            let action = decide()
            if case .none = action {
                if logRouteWhenNoOp {
                    let session = AVAudioSession.sharedInstance()
                    KeyboardProbeLog.shared.write("\(TellAudioRoute.current(session).line("after")) otherAudio=\(session.isOtherAudioPlaying)")
                }
                return
            }
            performAudioReleaseActionOnQueue(action)
        }
    }

    /// MUST only be invoked while already executing on `audioSessionQueue`!
    /// Release decisions run synchronously with `AVAudioSession`; the fallback and retry timers
    /// stay on this serial queue and are fenced by the owner token, so neither can land on a
    /// newly started capture's `beginCapture` / activation.
    nonisolated private static func performAudioReleaseActionOnQueue(
        _ action: TellAudioSessionOwner.ReleaseAction,
        allowRetry: Bool = true
    ) {
        switch action {
        case .none:
            return
        case .awaitWebClose(let captureID, let token):
            // Wait briefly for WebKit's own capture session to tear down after hexStop(0).
            // The page normally reports "closed" within 10–60 ms; the 450 ms fallback only
            // covers a stalled suspend, and a late "closed" is fenced by the token.
            audioSessionQueue.asyncAfter(deadline: .now() + TellAudio.webCloseFallbackDelay) {
                let timeoutAction = TellAudioSessionOwner.shared.fallbackTimeout(
                    captureID: captureID, token: token
                )
                performAudioReleaseActionOnQueue(timeoutAction)
            }
        case .releaseNow(let captureID, let reason):
            let session = AVAudioSession.sharedInstance()
            let log = KeyboardProbeLog.shared
            var needsRetry = true
            do {
                switch try TellAudio.release(session, musicState: .interruptedByUs) {
                case .askedToResume:
                    needsRetry = false
                    log.write("asked the audio the capture interrupted to resume (\(reason))")
                case .nothing:
                    log.write("other audio already playing at release (\(reason))")
                }
            } catch {
                let ns = error as NSError
                log.write("handing interrupted audio back failed (\(reason)): \(ns.domain) \(ns.code)")
            }
            if needsRetry, allowRetry, TellAudioSessionOwner.shared.deferRelease(captureID: captureID) {
                let delay = session.isOtherAudioPlaying ? TellAudio.releaseRetryDelay : 0
                audioSessionQueue.asyncAfter(deadline: .now() + delay) {
                    let retry = TellAudioSessionOwner.shared.retryRelease(
                        captureID: captureID, reason: "\(reason)-retry"
                    )
                    performAudioReleaseActionOnQueue(retry, allowRetry: false)
                }
            }
            if !needsRetry || !allowRetry {
                log.write("\(TellAudioRoute.current(session).line("after")) otherAudio=\(session.isOtherAudioPlaying)")
            }
        }
    }

    /// The input Settings › Microphone takes on this route (`MicrophoneRoute.capture`), read
    /// from the keyboard's own session with the category Hex records in: CarPlay's and
    /// Bluetooth hands-free inputs are listed only there. WebKit records in its own session,
    /// which only getUserMedia's `deviceId` steers (WebKit then prefers that input), so the
    /// page asks for this input by its name, the label WebKit gives it.
    nonisolated private static func microphone(for choice: MicrophoneChoice) -> Microphone? {
        let session = AVAudioSession.sharedInstance()
        do {
            let options = MicrophoneRoute.categoryOptions(allowingBluetooth: choice.allowsBluetooth)
            if session.category != .playAndRecord || session.mode != .measurement || session.categoryOptions != options {
                do {
                    try session.setCategory(.playAndRecord, mode: .measurement, options: options)
                } catch {
                    guard let fallback = MicrophoneRoute.fallbackOptions(options) else { throw error }
                    try session.setCategory(.playAndRecord, mode: .measurement, options: fallback)
                }
            }
            // Hex #3292: re-apply after `.playAndRecord` so key haptics stay enabled while recording.
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            let inputs = session.microphones
            let input = MicrophoneRoute.capture(choice, from: inputs)
            try? session.prefer(input)
            let listed = inputs.map { "\($0.name) (\($0.port.rawValue))" }.joined(separator: ", ")
            KeyboardProbeLog.shared.write("microphone \(choice.rawValue): \(input?.name ?? "none") of [\(listed)]")
            return input
        } catch {
            KeyboardProbeLog.shared.write("microphone \(choice.rawValue) unknown: \(describe(error))")
            return nil
        }
    }

    private func mutateCapturing(jobID: String, _ body: (inout CapturingState) -> Void) -> Bool {
        switch session {
        case .armed(.capturing(var state)) where state.job.id == jobID:
            body(&state)
            setSession(.armed(.capturing(state)))
            return true
        case .active(var state) where state.job.id == jobID:
            body(&state)
            setSession(.active(state))
            return true
        default:
            return false
        }
    }

    private func handle(_ event: KeyboardWebCapture.Event, jobID: String, requestedAt: Date) {
        let log = KeyboardProbeLog.shared
        switch event {
        case .started(let sampleRate, let device, let steps):
            log.write("web capture started in \(Int(Date().timeIntervalSince(requestedAt) * 1000)) ms at \(Int(sampleRate)) Hz from \(device) \(KeyboardProbeLog.memory())")
            Self.audioSessionQueue.async {
                let session = AVAudioSession.sharedInstance()
                log.write("\(TellAudioRoute.current(session).line("during")) otherAudio=\(session.isOtherAudioPlaying)")
            }
            var openError: Error?
            var accepted = false
            let matched = mutateCapturing(jobID: jobID) { state in
                guard case .awaitingPage(var timeline) = state.resources else { return }
                accepted = true
                if let capture {
                    timeline.noteStarted(capture: capture, steps: steps, sampleRate: sampleRate)
                }
                do {
                    // P1.1: write raw keyboard WAV directly into the App Group from recording start
                    // so iOS temp cleanup never loses a dictation before its text is persisted.
                    let recordingID = state.job.recordingID
                    let url = KeyboardInterruptedRecording.recordingURL(for: recordingID)
                    let resampler = KeyboardStreamingResampler(sourceRate: sampleRate)
                    let pcmFile = try KeyboardPCMFile(url: url, sampleRate: resampler.targetRate)
                    // Queued before the first audio buffer: a keyboard iOS ends mid-recording
                    // leaves this entry, and the next keyboard transcribes what reached the file.
                    let recordedAt = Date().timeIntervalSince1970
                    state.job.recordedAt = recordedAt
                    KeyboardInterruptedRecording(
                        jobID: recordingID,
                        fileName: url.lastPathComponent,
                        document: state.job.document,
                        seconds: 0,
                        cutShort: true,
                        at: recordedAt,
                        inProgress: true
                    ).save()
                    Self.capturingJobs.insert(recordingID)
                    // The file is already 16 kHz mono: live words and both speech engines get
                    // exactly the resampled stream, with no whole-file resampling pass later.
                    // A prewarmed source for this job is taken over untouched; one that gave
                    // up before audio falls back to the file pass, never a second live try.
                    let live: KeyboardLiveDictation?
                    switch livePrewarm.take(for: jobID) {
                    case .prepared(let source):
                        live = source as? KeyboardLiveDictation
                        log.write("live: prewarmed source taken at web started \(KeyboardProbeLog.memory())")
                    case .unavailable:
                        live = nil
                        log.write("live: prewarm unavailable before audio, file pass will transcribe")
                    case .none:
                        live = KeyboardLiveDictation.start(
                            sampleRate: resampler.targetRate,
                            text: liveText,
                            hints: state.job.speechHints
                        )
                    }
                    state.resources = .awaitingFirstAudio(
                        sink: AudioSink(jobID: recordingID, pcmFile: pcmFile, live: live, resampler: resampler),
                        timeline: timeline
                    )
                } catch {
                    openError = error
                }
            }
            guard matched, accepted else {
                // Done came before the microphone did, or a stale page started: nothing to record.
                livePrewarm.cancel(for: jobID)
                capture?.stop()
                return
            }
            if let openError {
                capture?.stop()
                fail(UserFacingError.Context.microphone.fallback, detail: "Could not create audio file: \(Self.describe(openError))")
                return
            }
            // Resolve the speech language and model while the person is still speaking, and
            // prepare the analyzer off the main thread; the release starts it directly.
            if #available(iOS 26.0, *) { KeyboardSpeech.prewarm() }
        case .samples(let data, let peak):
            guard !data.isEmpty else { return }
            let now = Date().timeIntervalSince1970
            var writeFailed = false
            _ = mutateCapturing(jobID: jobID) { state in
                state.watch.heardAudio(at: now)
                if peak > 0, !state.heardSignal {
                    state.heardSignal = true
                    log.write("first signal +\(Int((now - requestedAt.timeIntervalSince1970) * 1000)) ms")
                }
                // The meter reads RMS, not the block's peak: speech peaks sit 10 to 15 dB above it and
                // pinned the bars to the top at normal volume (Build 39). `peak` only marks first signal.
                let rms = TellVoiceLevel.rms(int16: data)
                state.loudness = rms > 0 ? max(-62, Float(TellVoiceLevel.dBFS(rms: rms))) : -62
                switch state.resources {
                case .awaitingFirstAudio(var sink, let timeline):
                    log.write("\(timeline.firstBuffer(at: now, frames: data.count / MemoryLayout<Int16>.size)) \(KeyboardProbeLog.memory())")
                    writeFailed = !sink.append(data)
                    state.resources = .streaming(sink: sink, audioStartedAt: now)
                case .streaming(var sink, let audioStartedAt):
                    writeFailed = !sink.append(data)
                    state.resources = .streaming(sink: sink, audioStartedAt: audioStartedAt)
                case .awaitingAudioSession, .awaitingPage:
                    break
                }
            }
            if writeFailed {
                // A full disk: what reached the file is finished and kept, nothing after it.
                stopAndListenWhileIdleIfOwned()
                endCaptureKeepingAudio(
                    jobID: jobID,
                    message: UserFacingError.Context.microphone.fallback,
                    detail: "audio file write failed"
                )
            }
        case .state(let pageState):
            let now = Date().timeIntervalSince1970
            _ = mutateCapturing(jobID: jobID) { state in
                let into = String(format: "%.1f", pageState.at - requestedAt.timeIntervalSince1970)
                log.write("page \(pageState.cause) at +\(into) s: \(pageState.summary)")
                switch state.watch.page(pageState, at: now) {
                case .interrupted:
                    log.write("capture interrupted: waiting up to \(Int(KeyboardJobWatchdog.captureInterruption)) s for it to come back")
                    state.resources.invalidateSinglePass(.streamGap)
                case .resumed(let after):
                    log.write("capture back after \(String(format: "%.1f", after)) s: the same dictation goes on")
                    state.resources.invalidateSinglePass(.streamGap)
                case nil:
                    break
                }
            }
        case .stopped:
            finishRecording(jobID: jobID)
        case .audioClosed:
            Self.dispatchAudioReleaseOnQueue {
                TellAudioSessionOwner.shared.webAudioClosed(captureID: jobID)
            }
        case .failed(let message):
            guard isCapturing(jobID) else { return }
            expectWebAudioCloseBeforeStop(
                jobID: jobID,
                holding: capture?.isHoldingMicrophone ?? false,
                interrupted: session.job?.interrupted ?? false
            )
            capture?.stop()
            endCaptureKeepingAudio(
                jobID: jobID,
                message: KeyboardLockdownMode.userMessage(for: message)
                    ?? (message.hasPrefix("NotAllowedError") ? Self.microphoneNeeded : UserFacingError.Context.microphone.fallback),
                detail: "Web capture: \(message)"
            )
        case .processTerminated:
            // The next start needs a new web view; this one leaves the keyboard's view too,
            // instead of staying behind with its page.
            dropEndedCapture()
            // Only a capture loses anything: a later dictation's page may end while idle.
            guard isCapturing(jobID) else {
                KeyboardProbeLog.shared.write("capture process ended while idle")
                return
            }
            endCaptureKeepingAudio(
                jobID: jobID,
                message: UserFacingError.Context.microphone.fallback,
                detail: "WebKit capture process ended"
            )
        case .loaded:
            break
        }
    }

    func cancel() {
        Self.cancelSpeechWarmup()
        livePrewarm.cancel()
        let captureID = session.job?.id
        switch session {
        case .armed(.capturing(var state)), .active(var state):
            state.resources.discard()
        case .transcribing(let job, _, let task):
            // Cancelled on purpose: its recording goes. The only path that deletes one unsaved.
            job.discarded = true
            task?.cancel()
            KeyboardInterruptedRecording.clear(jobID: job.recordingID)
        default:
            break
        }
        endCaptureOwnership()
        let closing = stopAndListenWhileIdleIfOwned()
        setSession(.idle)
        releaseAudioSession(captureID: captureID, waitForWebAudioClose: closing, reason: "cancelled")
        KeyboardProbeLog.shared.write("cancelled")
    }

    func stop() {
        guard case .active(let state) = session else { return }
        switch state.resources {
        case .awaitingAudioSession, .awaitingPage, .awaitingFirstAudio:
            // Stopped (e.g. push-to-talk lifted early) before any audio arrived: cancel startup quietly.
            stopUnstartedCapture(reason: "stopped before audio arrived")
        case .streaming:
            let jobID = state.job.id
            let interrupted = state.job.interrupted
            guard releasedAt?.jobID != jobID else { return }
            releasedAt = KeyboardReleaseTiming(jobID: jobID, releasedAt: Date().timeIntervalSince1970)
            // A hold is known to be refused when the capture started over music or Bluetooth
            // (or the strip cannot show it / Low Power Mode): stop immediately without waiting
            // for another audio-route round trip.
            if let started = startAudio, started.jobID == jobID {
                let refusal: String? = started.otherAudio ? "other audio was playing"
                    : state.watch.wasInterrupted ? "another sound took the session"
                    : started.bluetooth ? "Bluetooth route"
                    : !showsMicHold ? "no strip to show it in"
                    : ProcessInfo.processInfo.isLowPowerModeEnabled ? "Low Power Mode"
                    : nil
                if let refusal {
                    KeyboardProbeLog.shared.write("microphone not held: \(refusal)")
                    expectWebAudioCloseBeforeStop(jobID: jobID, holding: false, interrupted: interrupted)
                    capture?.stop(holdingFor: 0)
                    return
                }
            }
            // Read the end-of-dictation audio route off the main thread: Bluetooth may have
            // connected during the dictation, and an unreadable route must refuse the hold.
            Self.audioSessionQueue.async { [weak self] in
                let routeAtEnd = TellAudioRoute.current(AVAudioSession.sharedInstance())
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard case .active(let current) = self.session, current.job.id == jobID,
                          case .streaming = current.resources else { return }
                    let hold = self.micHoldSeconds(jobID: jobID, routeAtEnd: routeAtEnd,
                                                   interrupted: current.watch.wasInterrupted)
                    self.expectWebAudioCloseBeforeStop(jobID: jobID, holding: hold > 0, interrupted: interrupted)
                    self.capture?.stop(holdingFor: hold)
                }
            }
        }
    }

    /// `KeyboardMicHold`'s seconds for the dictation Done or the lifted finger just ended, 0
    /// for none. Checks the route both at start and at the end: Bluetooth connected mid-dictation
    /// or an unknown route refuses the 60 s hold.
    private func micHoldSeconds(jobID: String, routeAtEnd: TellAudioRoute?, interrupted: Bool) -> TimeInterval {
        let started = startAudio?.jobID == jobID ? startAudio : nil
        let conditions = KeyboardMicHold.conditions(
            instantStart: Self.bridge.warmDuration.keepsWarm,
            shown: showsMicHold,
            startedOverOtherAudio: started?.otherAudio ?? true,
            bluetoothAtStart: started?.bluetooth ?? true,
            routeAtEnd: routeAtEnd,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            interrupted: interrupted
        )
        if let refusal = KeyboardMicHold.refusal(conditions) {
            KeyboardProbeLog.shared.write("microphone not held: \(refusal)")
            return 0
        }
        return KeyboardMicHold.seconds
    }

    /// Until when the microphone stays open after the last dictation, nil when it doesn't.
    var micHeldUntil: TimeInterval? {
        (capture ?? Self.sharedCapture)?.holdsMicrophoneUntil
    }

    private var playbackMonitor = KeyboardMicHold.PlaybackMonitor()
    private var lastHoldCheck: (deadline: TimeInterval, seconds: Int)?

    /// Recheck the live route once per countdown tick, never on the keyboard's UI thread.
    /// A delayed reply belongs only to that hold, never to the next recording.
    func checkMicHold(until deadline: TimeInterval, seconds: Int) {
        if lastHoldCheck?.deadline == deadline, lastHoldCheck?.seconds == seconds { return }
        lastHoldCheck = (deadline, seconds)
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            endMicHold("Low Power Mode")
            return
        }
        Self.audioSessionQueue.async { [weak self] in
            let session = AVAudioSession.sharedInstance()
            let playing = session.isOtherAudioPlaying
            let bluetooth = KeyboardMicHold.involvesBluetooth(TellAudioRoute.current(session))
            DispatchQueue.main.async { [weak self] in
                guard let self, self.micHeldUntil == deadline else { return }
                let newPlayback = self.playbackMonitor.started(during: deadline, playing: playing)
                if bluetooth || newPlayback {
                    self.endMicHold(bluetooth ? "Bluetooth route" : "other audio started")
                }
            }
        }
    }

    /// ✕, the timer, keyboard hide, Low Power Mode, Bluetooth or new music ends the hold.
    func endMicHold(_ reason: String) {
        capture?.releaseHold(reason)
        Self.sharedCapture?.releaseHold(reason)
    }

    private func stopUnstartedCapture(reason: String) {
        livePrewarm.cancel()
        if case .active(var state) = session {
            state.resources.discard()
        }
        let closing = stopAndListenWhileIdleIfOwned()
        endQuietly(reason, waitForWebAudioClose: closing)
    }

    /// Type as I speak's words were sent: the dictation so far is over and the same capture goes
    /// on as a new dictation with its own job ID, file, live words, final text and length
    /// (`KeyboardParakeetBudget.longestAudio`). The sent segment's recording stays queued as
    /// delivered until a later try stores its text in Verlauf; it is never deleted unsaved. Every
    /// chunk the page sends lands in exactly one segment's file, so none is lost or transcribed twice.
    private func startAfresh(job: Job, sink: inout AudioSink, startedAt: TimeInterval) -> TimeInterval? {
        let old = sink.pcmFile
        let oldID = sink.jobID
        // The segment split is a delivery boundary, not an audio discontinuity: the new sink
        // continues the resampler's filter state and phase from the held raw chunks on.
        let carriedResampler = sink.resampler
        let frames = old.close()
        sink.stopLive()
        let restartedAt = Date().timeIntervalSince1970
        KeyboardInterruptedRecording.finishSentSegment(
            jobID: oldID,
            fileName: old.url.lastPathComponent,
            document: job.document,
            seconds: restartedAt - startedAt,
            framesWritten: frames
        )
        Self.capturingJobs.remove(oldID)
        if let text = liveText, text.transcript != nil {
            text.begin(showsPreview: text.showsPreview, typesIntoField: text.typesIntoField)
        }
        let next = KeyboardInterruptedRecording.beginSegment(document: job.document)
        do {
            let file = try KeyboardPCMFile(
                url: KeyboardInterruptedRecording.recordingURL(for: next.jobID),
                sampleRate: carriedResampler.targetRate
            )
            sink = AudioSink(
                jobID: next.jobID,
                pcmFile: file,
                live: KeyboardLiveDictation.start(
                    sampleRate: carriedResampler.targetRate, text: liveText, hints: job.speechHints
                ),
                resampler: carriedResampler
            )
        } catch {
            KeyboardInterruptedRecording.clear(jobID: next.jobID)
            capture?.stop()
            // The sent segment stays queued: only the new one couldn't start.
            fail(UserFacingError.Context.microphone.fallback, detail: "Could not create audio file: \(Self.describe(error))", keepingAudio: true)
            return nil
        }
        job.recordingID = next.jobID
        Self.capturingJobs.insert(next.jobID)
        KeyboardProbeLog.shared.write("sent after \(String(format: "%.1f", restartedAt - startedAt)) s, frames=\(frames): segment kept for Verlauf, a new dictation from the next chunk \(KeyboardProbeLog.memory())")
        return restartedAt
    }

    /// Build 37 D1: how long an already-running transcription may keep finishing after the
    /// keyboard hid (shared with the app so tests can pin it). `leaveRecording` already queued
    /// the recording as the fallback.
    nonisolated static let transcriptionFinishBuffer = KeyboardSelfDictation.transcriptionFinishBuffer

    /// Asks iOS for a short expiring activity; `performExpiringActivity` runs the block on a
    /// background queue. `expired == true` means no time was granted: return at once and let
    /// the next keyboard recover the recording.
    nonisolated static func requestTranscriptionFinishBuffer(
        seconds: TimeInterval = transcriptionFinishBuffer
    ) {
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Tell transcription finish") { expired in
            guard !expired else { return }
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    /// The keyboard is going away mid-dictation (dismissed, or another app came forward).
    /// A touch still deciding is dropped; a recording stops and keeps what was said, without
    /// waiting for the page (WebKit may not answer once the keyboard is gone); and the job's
    /// text is held for the next keyboard instead of being lost with this one.
    /// Returns whether it stopped a recording the user was speaking into (Build 42: the
    /// keyboard then plays a warning haptic, so nobody keeps talking into nothing when a host
    /// app pushes the mini bar away). What was said is kept and delivered as before.
    @discardableResult
    func keyboardWillHide() -> Bool {
        var stoppedRecording = false
        defer { if stoppedRecording { KeyboardProbeLog.shared.write("keyboard hidden: recording stopped, warning haptic") } }
        Self.cancelSpeechWarmup()
        livePrewarm.cancel()
        Self.stopRecovery("keyboard hidden")
        endMicHold("keyboard hidden")
        switch session {
        case .armed(let armed):
            if case .capturing(let state) = armed,
               case .streaming(let sink, _) = state.resources,
               sink.pcmFile.frames > 0 {
                state.job.interrupted = true
                stoppedRecording = true
                KeyboardProbeLog.shared.write("keyboard hidden while armed with \(sink.pcmFile.frames) frames: keeping written audio")
                stopAndListenWhileIdleIfOwned()
                setSession(.active(state))
                finishRecording(jobID: state.job.id, endedByError: true)
            } else {
                discard(reason: "keyboard hidden")
            }
        case .active(let state):
            stoppedRecording = true
            if state.resources.isStreaming {
                state.job.interrupted = true
                KeyboardProbeLog.shared.write("keyboard hidden while recording: finishing with what was said")
                stopAndListenWhileIdleIfOwned()
                finishRecording(jobID: state.job.id, endedByError: true)
            } else {
                stopUnstartedCapture(reason: "keyboard hidden before audio arrived")
            }
        case .transcribing(let job, _, _):
            if !job.interrupted {
                job.interrupted = true
                KeyboardProbeLog.shared.write("keyboard hidden while transcribing: holding its text for the next keyboard")
                Self.leaveRecording(of: job)
            }
            // Build 37 D1: keep an already-running transcription alive briefly on a background
            // expiring activity so short/medium dictations finish into `heldDictation` before
            // iOS freezes the extension. `leaveRecording` above stays the safety net.
            Self.requestTranscriptionFinishBuffer()
        case .finished(let job, let result):
            // Shown but not yet inserted: the durable open draft stays for the next keyboard
            // (manual one-tap chip), keeping its original timestamp and protected WAV/entry.
            Self.hold(
                resultID: result.id,
                text: result.transcript,
                heard: result.heard,
                document: job.document,
                finishedAt: job.recordedAt,
                recordingID: job.recordingID,
                language: job.language,
                seconds: job.recording?.seconds,
                stages: result.stages,
                translationFailure: result.translationFailure
            )
            setSession(.idle)
        case .idle, .failed:
            break
        }
        // Flush any pending release immediately onto `audioSessionQueue` before iOS suspends
        // the dismissing keyboard extension.
        releaseAudioSession(captureID: activeAudioCaptureID, waitForWebAudioClose: false, reason: "keyboard-hidden")
        parkCapture()
        return stoppedRecording
    }

    /// Self-heal, on every poll while the keyboard shows: a capture that went quiet finishes
    /// with what it heard, and a transcription that never returns is given up, so the
    /// keyboard never stays in recording or transcribing with nothing behind it.
    func healIfStalled(now: TimeInterval) {
        #if targetEnvironment(simulator)
        runSimulatorScript()
        #endif
        #if DEBUG
        DebugAudioInput.noteReady(.keyboard)
        #endif
        switch session {
        case .active(let state) where state.watch.isStalled(now: now):
            if state.resources.isStreaming {
                if let since = state.watch.interruptedSince {
                    KeyboardProbeLog.shared.write("capture interrupted for \(Int(now - since)) s: finishing with what it heard")
                } else {
                    KeyboardProbeLog.shared.write("capture silent for \(Int(now - state.watch.lastAudio)) s: finishing with what it heard")
                }
                if let capture {
                    listenWhileIdle(capture)
                    expectWebAudioCloseBeforeStop(
                        jobID: state.job.id,
                        holding: capture.isHoldingMicrophone,
                        interrupted: state.job.interrupted
                    )
                    capture.stop()
                }
                finishRecording(jobID: state.job.id, endedByError: true)
            } else {
                KeyboardProbeLog.shared.write("capture timed out after \(Int(now - state.watch.lastAudio)) s before first audio")
                stopAndListenWhileIdleIfOwned()
                fail(UserFacingError.Context.microphone.fallback, detail: "capture timed out before first audio")
            }
        case .transcribing(_, let startedAt, let task) where KeyboardJobWatchdog.isStalled(.transcribing, lastProgress: startedAt, now: now):
            // A technical cancellation: the recording stays queued for the next try
            // (`EmptyCapture.deletesRecording`); only the person's cancel deletes it.
            KeyboardProbeLog.shared.write("transcription stuck for \(Int(now - startedAt)) s: giving up, recording kept for the next try")
            task?.cancel()
            setSession(.idle)
        case .idle:
            recoverLeftRecording(now: now)
        default:
            break
        }
    }

    /// A recording an earlier keyboard (or an earlier try) left without its text: iOS ended
    /// that keyboard mid-recording or mid-transcription, or its transcription failed (offline, a
    /// missing Speech asset). Transcribe it now, store its text, and hold it for the field it was
    /// said in unless it already went in. A failed try keeps the recording queued for the next.
    private func recoverLeftRecording(now: TimeInterval) {
        guard #available(iOS 26.0, *) else { return }
        // The watchdog polls 4× a second; the queue in UserDefaults and the file checks run at most every 5 s.
        guard leftRecordingCheck.shouldCheck(now: now) else { return }
        if let running = Self.recovery, KeyboardJobWatchdog.isStalled(.transcribing, lastProgress: running.startedAt, now: now) {
            Self.stopRecovery("stuck", countsAsTry: true)
        }
        // One at a time, and never beside a dictation: each speech model counts toward iOS's limit.
        // A recording already carrying an open keyboard draft waits for manual delivery instead
        // of being transcribed (and overwritten) again.
        var busy = Self.transcribingJobs
        if let held = Self.bridge.heldDictation, let recordingID = held.recordingID {
            busy.insert(recordingID)
        }
        guard Self.transcribingJobs.isEmpty, Self.capturingJobs.isEmpty,
              let record = KeyboardInterruptedRecording.nextDue(now: now, excluding: busy)
        else { return }
        Self.transcribingJobs.insert(record.jobID)
        KeyboardInterruptedRecording.beginTry(jobID: record.jobID, at: now)
        // A keyboard that ended mid-recording never closed its file: its header says less than it holds.
        WAVRepair.repairIfNeeded(record.url)
        let seconds = record.seconds > 0 ? record.seconds : WAVRepair.duration(of: record.url)
        let preferences = DictationPipeline.Preferences.current(style: Self.bridge.style, corrections: corrections())
        KeyboardProbeLog.shared.write("transcribing a recording left without its text: \(String(format: "%.1f", seconds)) s, try \((record.attempts ?? 0) + 1) \(KeyboardProbeLog.memory())")
        let task = Task { [weak self] in
            defer {
                Self.transcribingJobs.remove(record.jobID)
                if Self.recovery?.jobID == record.jobID { Self.recovery = nil }
                KeyboardProbeLog.shared.write("left recording's try over \(KeyboardProbeLog.memory())")
                self?.onPhaseChange?()
            }
            do {
                let transcript = try await KeyboardTranscription.transcribe(
                    record.url, hints: preferences.recognitionHints, audioSeconds: seconds
                )
                let heard = transcript.text
                let language = transcript.language
                let steps = await DictationPipeline(preferences: preferences, language: language.identifier)
                    .run(heard, translationSource: language.locale.language)
                // Stopped for a new dictation: what came back may be cut off, the recording stays.
                try Task.checkCancellation()
                guard !steps.formatted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    if EmptyCapture.cleanupEmptiedSpeech(heard: heard, formatted: steps.formatted, language: language.identifier) {
                        KeyboardInterruptedRecording.keepForTell(jobID: record.jobID)
                    } else {
                        KeyboardInterruptedRecording.clear(jobID: record.jobID)
                    }
                    return
                }
                let recoveredID = UUID().uuidString
                let alreadyDelivered = record.delivered == true
                let entry = KeyboardInterruptedRecording.historyEntry(
                    jobID: record.jobID,
                    text: steps.formatted,
                    language: language.identifier,
                    seconds: seconds,
                    createdAt: Date(timeIntervalSince1970: record.at)
                )
                if alreadyDelivered {
                    // Its text already reached the field in an earlier try: only store history.
                    KeyboardInterruptedRecording.persistTranscript(entry, jobID: record.jobID, delivered: true)
                    return
                }
                // Durable open keyboard draft BEFORE any cleanup: keep the WAV/queue entry
                // protected and offer the recovered text as a manual 1-tap chip with its
                // original recording timestamp.
                Self.hold(
                    resultID: recoveredID,
                    text: steps.formatted,
                    heard: steps.translated == nil ? steps.heard : nil,
                    document: record.document,
                    stoppedAfter: record.cutShort ? seconds : nil,
                    finishedAt: record.at,
                    recordingID: record.jobID,
                    language: language.identifier,
                    seconds: seconds,
                    translationFailure: steps.translationFailure
                )
                KeyboardInterruptedRecording.persistTranscript(entry, jobID: record.jobID, delivered: false)
            } catch {
                // Whoever stopped it has noted it.
                if Task.isCancelled { return }
                if EmptyCapture.deletesRecording(after: error, cancelledByUser: false) {
                    KeyboardInterruptedRecording.clear(jobID: record.jobID)
                } else {
                    KeyboardProbeLog.shared.write("a left recording didn't transcribe, kept for the next try: \(Self.describe(error))")
                    KeyboardInterruptedRecording.noteFailedAttempt(jobID: record.jobID)
                }
            }
        }
        Self.recovery = (record.jobID, now, task)
    }

    /// A new dictation, or the keyboard going away, comes before a left recording: its try stops,
    /// doesn't count, and the recording stays queued. One that brought a memory warning counts,
    /// or it would bring the next one.
    private static func stopRecovery(_ reason: String, countsAsTry: Bool = false) {
        guard let running = recovery else { return }
        recovery = nil
        running.task.cancel()
        if countsAsTry {
            KeyboardInterruptedRecording.noteFailedAttempt(jobID: running.jobID)
        } else {
            KeyboardInterruptedRecording.dropTry(jobID: running.jobID)
        }
        KeyboardProbeLog.shared.write("a left recording's try stopped, kept for later: \(reason)")
    }

    #if targetEnvironment(simulator)
    /// Simulator only, which has no microphone and no interruptions (`ios/docs/dictation.md`):
    /// `capture-debug.js` left in the App Group runs once in the capture page, to stand in a
    /// recording for the microphone or interrupt the capture by hand, and each recording is
    /// kept there as `capture-debug.wav` to hear what the keyboard got.
    private func runSimulatorScript() {
        guard let capture, let group = Self.simulatorFolder else { return }
        let url = group.appendingPathComponent("capture-debug.js")
        guard let script = try? String(contentsOf: url, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: url)
        capture.evaluate(script)
        KeyboardProbeLog.shared.write("simulator: ran capture-debug.js (\(script.count) characters)")
    }

    private static func keepForSimulator(_ recording: URL) {
        guard let kept = simulatorFolder?.appendingPathComponent("capture-debug.wav") else { return }
        try? FileManager.default.removeItem(at: kept)
        try? FileManager.default.copyItem(at: recording, to: kept)
    }

    private static var simulatorFolder: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: KeyboardBridge.appGroup)
    }
    #endif

    private static func hold(
        resultID: String,
        text: String,
        heard: String?,
        document: UUID?,
        stoppedAfter: TimeInterval? = nil,
        finishedAt: TimeInterval? = nil,
        recordingID: String? = nil,
        language: String? = nil,
        seconds: TimeInterval? = nil,
        stages: DictationStages? = nil,
        translationFailure: TranslationFailure? = nil
    ) {
        // Never refresh the original timestamp/metadata of an existing open draft, and keep
        // recovered/aborted dictations manual: they are offered as a one-tap chip, never
        // silently inserted at a cursor that may have moved.
        let existing = Self.bridge.heldDictation?.id == resultID ? Self.bridge.heldDictation : nil
        Self.bridge.heldDictation = KeyboardHeldDictation(
            id: resultID,
            text: text,
            heard: heard,
            document: document,
            finishedAt: existing?.finishedAt ?? finishedAt ?? Date().timeIntervalSince1970,
            stoppedAfter: stoppedAfter ?? existing?.stoppedAfter,
            recordingID: existing?.recordingID ?? recordingID,
            language: existing?.language ?? language,
            seconds: existing?.seconds ?? seconds,
            stages: existing?.stages ?? stages,
            translationFailure: existing?.translationFailure ?? translationFailure
        )
        KeyboardProbeLog.shared.write("held a dictation as manual draft: \(text.count) chars")
    }

    /// The jobs this keyboard process is transcribing, which no keyboard view may start again
    /// from the recording they left (`recoverLeftRecording`).
    private static var transcribingJobs: Set<String> = []
    /// How often an idle keyboard looks for a recording left without its text (weak hardware: not every poll).
    static let leftRecordingCheckInterval: TimeInterval = KeyboardLeftRecordingCheck.interval
    private var leftRecordingCheck = KeyboardLeftRecordingCheck()
    /// The left recording being tried.
    private static var recovery: (jobID: String, startedAt: TimeInterval, task: Task<Void, Never>)?
    /// A leftover recording is being transcribed right now, for the keyboards' "Transcribing…".
    var isRecoveringLeftRecording: Bool { Self.recovery != nil }

    /// Reopening the keyboard: check for a left recording now, ignoring the 5 s idle cadence.
    /// The running idle poll keeps `KeyboardLeftRecordingCheck.interval` afterwards.
    func checkLeftRecordingsNow(now: TimeInterval = Date().timeIntervalSince1970) {
        leftRecordingCheck.reopen()
        guard case .idle = session else { return }
        recoverLeftRecording(now: now)
    }
    /// The jobs this keyboard process is recording.
    private static var capturingJobs: Set<String> = []

    /// Updates `job`'s queue entry once its recording stopped: its length, and whether the
    /// keyboard closed during it. It stays queued until its text is stored.
    private static func leaveRecording(of job: Job) {
        guard let recording = job.recording else { return }
        var record = KeyboardInterruptedRecording.loadAll().first { $0.jobID == job.recordingID }
            ?? KeyboardInterruptedRecording(
                jobID: job.recordingID,
                fileName: recording.fileName,
                document: job.document,
                seconds: recording.seconds,
                cutShort: job.stoppedAfter != nil,
                at: job.recordedAt
            )
        record.seconds = recording.seconds
        record.cutShort = job.stoppedAfter != nil
        record.inProgress = false
        record.save()
    }

    /// The capture ended on its own (WebKit's process died, the page failed, the disk filled):
    /// with audio written, that much is finished like a stop and transcribed, however short,
    /// and stays queued until its text is stored. That holds for a touch-down capture still
    /// deciding (`.armed`) too. Without any audio, it fails as before.
    private func endCaptureKeepingAudio(jobID: String, message: String, detail: String) {
        let capturing: CapturingState?
        switch session {
        case .active(let state) where state.job.id == jobID: capturing = state
        case .armed(.capturing(let state)) where state.job.id == jobID: capturing = state
        default: capturing = nil
        }
        if let state = capturing, case .streaming(let sink, _) = state.resources, sink.pcmFile.frames > 0 {
            KeyboardProbeLog.shared.write("\(detail): keeping the \(sink.pcmFile.frames) frames written")
            if case .armed = session { setSession(.active(state)) }
            finishRecording(jobID: jobID, endedByError: true)
            return
        }
        fail(message, detail: detail)
    }

    /// A finished dictation that can't go in by itself here (another field, or one UIKit
    /// didn't name): held as a manual chip, preserving its original timestamp and protected
    /// WAV/queue entry until the person inserts or dismisses it.
    func holdFinishedResult() {
        guard case .finished(let job, let result) = session else { return }
        Self.hold(
            resultID: result.id,
            text: result.transcript,
            heard: result.heard,
            document: job.document,
            finishedAt: job.recordedAt,
            recordingID: job.recordingID,
            language: job.language,
            seconds: job.recording?.seconds,
            stages: result.stages,
            translationFailure: result.translationFailure
        )
        setSession(.idle)
    }

    /// `endedByError`: an error ended the capture, so its length says nothing about what was
    /// meant to be said, and any audio it wrote is kept (`EmptyCapture.discardsCapture`).
    private func finishRecording(jobID: String, endedByError: Bool = false) {
        guard case .active(let state) = session, state.job.id == jobID else { return }
        guard case .streaming(var sink, let startedAt) = state.resources else {
            stopUnstartedCapture(reason: "stopped before audio arrived")
            return
        }
        if releasedAt?.jobID == jobID { releasedAt?.stoppedAt = Date().timeIntervalSince1970 }
        if !sink.flush() {
            KeyboardProbeLog.shared.write("audio file write failed on the final resampler tail")
        }
        let live = sink.takeLive()
        endCaptureOwnership()
        let job = state.job
        let file = sink.pcmFile
        let seconds = Date().timeIntervalSince1970 - startedAt
        let frames = file.close()
        KeyboardProbeLog.shared.write("stopped after \(String(format: "%.1f", seconds)) s, frames=\(frames) \(KeyboardProbeLog.memory())")
        #if targetEnvironment(simulator)
        Self.keepForSimulator(file.url)
        #endif
        // When Tell interrupted music itself, wait for the page's `.audioClosed` before handing
        // the player back; a held microphone or a keyboard that is hiding skips that wait.
        let holdingMicrophone = capture?.isHoldingMicrophone ?? false
        let waitForWebClose = !job.interrupted && !holdingMicrophone
        guard !EmptyCapture.discardsCapture(frames: frames, sampleRate: file.sampleRate, endedByError: endedByError) else {
            live?.stop()
            try? FileManager.default.removeItem(at: file.url)
            endQuietly("no audio written", waitForWebAudioClose: waitForWebClose)
            return
        }
        Self.capturingJobs.remove(sink.jobID)
        guard #available(iOS 26.0, *) else {
            live?.stop()
            KeyboardInterruptedRecording.clear(jobID: sink.jobID)
            setSession(.idle)
            releaseAudioSession(captureID: jobID, waitForWebAudioClose: false, reason: "pre-ios26")
            return
        }
        let transcribingStartedAt = Date().timeIntervalSince1970
        // The keyboard redraws for Transcribing only once the transcription below is on its
        // way (`refresh` after the task): that redraw ran on the main thread first and held it.
        setSession(.transcribing(job: job, startedAt: transcribingStartedAt, task: nil), refresh: false)
        releaseAudioSession(captureID: jobID, waitForWebAudioClose: waitForWebClose, reason: "stopped")
        let url = file.url
        job.recording = (url.lastPathComponent, seconds)
        if job.interrupted {
            job.stoppedAfter = seconds
        }
        // Still queued (since its first audio): now with its length.
        Self.leaveRecording(of: job)
        let preferences = job.preferences
        let hints = job.speechHints
        let recordingID = job.recordingID
        Self.transcribingJobs.insert(recordingID)
        // Single-pass live finalization only when Apple's live analyzer ran the recording and
        // nothing else (capture error, interruption, memory warning, keyboard model,
        // two-language mode) took precedence. Every doubt falls back to the file pass.
        let liveFailure: LiveSinglePass.Failure?
        if endedByError {
            liveFailure = .captureError
        } else if job.interrupted || state.watch.interruptedSince != nil {
            liveFailure = .streamGap
        } else if let live {
            if let failure = live.singlePassPreflightFailure {
                liveFailure = failure
            } else {
                liveFailure = KeyboardTranscription.liveSinglePassFailure(audioSeconds: seconds)
            }
        } else {
            liveFailure = .unavailable
        }
        // Wenn nach dem Loslassen Cohere Nano oder Parakeet übernimmt, ist Apples saubere
        // Live-Vorschau („15.824“) kurz unser Abgleich für kaputte Hybrid-Zahlen („15.8undzwanzig“).
        let livePreviewText = liveFailure == .keyboardModel ? live?.previewText : nil
        if liveFailure != nil { live?.stop() }
        let singlePassLive = liveFailure == nil ? live : nil
        let task = Task { [weak self] in
            defer {
                Self.transcribingJobs.remove(recordingID)
                Self.cancelSpeechWarmup()
            }
            let started = Date()
            do {
                let outcome: LiveSinglePass.Outcome<KeyboardTranscriptResult>
                if let live = singlePassLive {
                    outcome = try await LiveSinglePass.run(
                        live: { await live.finishSinglePass(audioURL: url) },
                        onTimeout: { await live.abortSinglePass() },
                        file: { try await KeyboardTranscription.transcribe(url, hints: hints, audioSeconds: seconds) }
                    )
                } else {
                    let result = try await KeyboardTranscription.transcribe(url, hints: hints, audioSeconds: seconds)
                    outcome = LiveSinglePass.Outcome(
                        value: result, source: .fileFallback(liveFailure ?? .unavailable)
                    )
                }
                let heard = outcome.value.text
                let language = outcome.value.language
                let engine = outcome.value.engine
                let locale = language.identifier
                KeyboardProbeLog.shared.write("dictation source=\(outcome.source.logValue) engine=\(engine) transcribe=\(String(format: "%.2f", Date().timeIntervalSince(started))) s \(KeyboardProbeLog.memory())")
                // The app's steps (but Apple Intelligence's cleanup), snapshotted at capture start.
                let pipeline = DictationPipeline(preferences: preferences, language: locale)
                let steps = await pipeline.run(
                    heard,
                    translationSource: language.locale.language,
                    livePreview: livePreviewText
                )
                let translated = steps.translated
                let text = steps.formatted
                KeyboardProbeLog.shared.write("transcribed in \(String(format: "%.2f", Date().timeIntervalSince(started))) s: \(text.count) chars \(KeyboardProbeLog.memory())")
                if let failure = steps.translationFailure {
                    KeyboardProbeLog.shared.write("pasted as spoken: \(failure.source)->\(failure.target) \(failure.reason.rawValue) \(failure.detail ?? "")")
                }
                guard !job.discarded else {
                    KeyboardInterruptedRecording.clear(jobID: recordingID)
                    return
                }
                // Record typing logs keeps every step; nothing is kept while it is off.
                let stages: DictationStages? = TypingLogSettings().isEnabled
                    ? DictationStages(
                        engine: engine,
                        locale: locale,
                        style: preferences.style.rawValue,
                        recordedMS: Int((seconds * 1000).rounded()),
                        transcribeMS: Int((Date().timeIntervalSince(started) * 1000).rounded()),
                        raw: heard,
                        fixed: steps.fixed,
                        spelled: preferences.vocabulary.isEmpty ? nil : steps.spelled,
                        tagged: CleanupTaggerSettings().cleans(preferences.style) ? steps.tagged : nil,
                        translated: translated,
                        formatted: steps.formatted
                    )
                    : nil
                // A translation's words can't be compared with what was heard, so it isn't learned from.
                let resultID = UUID().uuidString
                let learnable = translated == nil ? steps.heard : nil
                let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                job.language = locale
                // Build 35: write the finished text durably as an OPEN keyboard draft BEFORE any
                // cleanup. The WAV and recovery queue entry stay protected (`delivered: false`)
                // until `KeyboardViewController` has actually executed `insertText()` and calls
                // `markDelivered`. History spooling is idempotent by the recording's job ID.
                if hasText {
                    // Only the winning pass can publish alternatives, bound to its final result.
                    if translated == nil, !outcome.value.alternatives.isEmpty {
                        Self.bridge.pendingDictationAlternatives = KeyboardPendingAlternatives(
                            alternatives: outcome.value.alternatives, resultID: resultID
                        )
                    }
                    Self.hold(
                        resultID: resultID,
                        text: text,
                        heard: learnable,
                        document: job.document,
                        stoppedAfter: job.stoppedAfter,
                        finishedAt: job.recordedAt,
                        recordingID: recordingID,
                        language: locale,
                        seconds: seconds,
                        stages: stages,
                        translationFailure: steps.translationFailure
                    )
                    KeyboardInterruptedRecording.persistTranscript(
                        KeyboardInterruptedRecording.historyEntry(
                            jobID: recordingID,
                            text: text,
                            language: locale,
                            seconds: seconds,
                            createdAt: Date(timeIntervalSince1970: job.recordedAt)
                        ),
                        jobID: recordingID,
                        delivered: false
                    )
                } else if EmptyCapture.cleanupEmptiedSpeech(heard: heard, formatted: text, language: locale) {
                    KeyboardInterruptedRecording.keepForTell(jobID: recordingID)
                    KeyboardProbeLog.shared.write("words heard but none left to insert: recording kept for Tell")
                } else {
                    KeyboardInterruptedRecording.clear(jobID: recordingID)
                }
                guard let self, !job.interrupted, !Task.isCancelled else {
                    // The keyboard hid before it finished, is gone, or gave up waiting: the
                    // durable draft (written above) is offered by the next keyboard as a manual
                    // one-tap chip, keeping its original timestamp and protected WAV/entry.
                    if let self, self.session.job === job {
                        self.setSession(.idle)
                    }
                    return
                }
                if self.releasedAt?.jobID == jobID { self.releasedAt?.textAt = Date().timeIntervalSince1970 }
                self.setSession(.finished(
                    job: job,
                    result: KeyboardResult(
                        id: resultID,
                        transcript: text,
                        heard: learnable,
                        stages: stages,
                        translationFailure: steps.translationFailure,
                        targetDocument: job.document
                    )
                ))
            } catch {
                // Kept unless cancelled on purpose or nothing was said: offline, a missing
                // Speech asset, or the watchdog cancelling a stuck transcription leave the
                // recording queued, and the keyboard tries it again (`recoverLeftRecording`).
                if job.discarded || (!Task.isCancelled && EmptyCapture.deletesRecording(after: error, cancelledByUser: false)) {
                    KeyboardInterruptedRecording.clear(jobID: recordingID)
                } else {
                    KeyboardInterruptedRecording.noteFailedAttempt(jobID: recordingID)
                    KeyboardProbeLog.shared.write("transcription failed, recording kept for the next try: \(Self.describe(error))")
                }
                guard let self, !Task.isCancelled,
                      case .transcribing(let currentJob, _, _) = self.session, currentJob.id == jobID else { return }
                if EmptyCapture.meansNoSpeech(error) {
                    self.endQuietly("no speech")
                } else {
                    self.fail(
                        UserFacingError.message(for: error, context: .transcription),
                        detail: "Transcription failed: \(Self.describe(error))"
                    )
                }
            }
        }
        if case .transcribing(let currentJob, let startedAt, _) = session, currentJob === job {
            setSession(.transcribing(job: job, startedAt: startedAt, task: task), refresh: false)
        }
        // Queued on the main thread after the task, which runs until it awaits the recogniser.
        DispatchQueue.main.async { [weak self] in self?.onPhaseChange?() }
    }

    /// `message` is what the keyboard shows; `detail`, for the log only, may carry codes.
    /// `keepingAudio`: the active recording's file and queue entry stay (they hold a finished segment).
    private func fail(_ message: String, detail: String? = nil, keepingAudio: Bool = false) {
        Self.cancelSpeechWarmup()
        livePrewarm.cancel()
        if case .armed(let armed) = session {
            let captureID = armed.job.id
            if case .capturing(var state) = armed {
                state.resources.discard()
            }
            endCaptureOwnership()
            // Oracle P0.4: transition state BEFORE releasing the audio session!
            setSession(.armed(.failed(job: armed.job, requestedAt: armed.requestedAt, message: message, detail: detail)))
            releaseAudioSession(captureID: captureID, reason: "failed-armed")
            KeyboardProbeLog.shared.write("FAILED at touch-down (held): \(detail ?? message) \(KeyboardProbeLog.memory())")
            return
        }
        let captureID = session.job?.id
        if !keepingAudio, case .active(var state) = session {
            state.resources.discard()
        }
        endCaptureOwnership()
        // Oracle P0.4: transition state BEFORE releasing the audio session!
        setSession(.failed(message: message, until: Date().timeIntervalSince1970 + 6))
        releaseAudioSession(captureID: captureID, reason: "failed")
        KeyboardProbeLog.shared.write("FAILED: \(detail ?? message) \(KeyboardProbeLog.memory())")
    }

    /// Nothing to insert and nothing wrong: back to idle without a message.
    private func endQuietly(_ reason: String, waitForWebAudioClose: Bool = false) {
        Self.cancelSpeechWarmup()
        livePrewarm.cancel()
        let captureID = session.job?.id
        if case .active(var state) = session {
            state.resources.discard()
        }
        endCaptureOwnership()
        // Oracle P0.4: transition state BEFORE releasing the audio session!
        Self.bridge.lastEmptyDictationAt = Date().timeIntervalSince1970
        setSession(.idle)
        releaseAudioSession(
            captureID: captureID,
            waitForWebAudioClose: waitForWebAudioClose,
            reason: "ended-quietly"
        )
        KeyboardProbeLog.shared.write("ended quietly: \(reason)")
    }

    nonisolated private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code) \(ns.localizedDescription)"
    }

    nonisolated private static func describe(_ permission: AVAudioApplication.recordPermission) -> String {
        switch permission {
        case .granted: "granted"
        case .denied: "denied"
        case .undetermined: "undetermined"
        @unknown default: "unknown"
        }
    }

    nonisolated private static func describe(_ status: SFSpeechRecognizerAuthorizationStatus) -> String {
        switch status {
        case .authorized: "authorized"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "notDetermined"
        @unknown default: "unknown"
        }
    }
}
