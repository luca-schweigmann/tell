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
        var interrupted = false
        /// The finished recording's file name and length, once it stopped.
        var recording: (fileName: String, seconds: TimeInterval)?
        /// Where the recording stopped when the keyboard closed during it.
        var stoppedAfter: TimeInterval?
        /// Cancelled on purpose: its recording goes, whatever its transcription returns.
        var discarded = false

        init(id: String, document: UUID?, preferences: DictationPipeline.Preferences) {
            self.id = id
            self.recordingID = id
            self.document = document
            self.preferences = preferences
        }
    }

    /// The open PCM writer and optional live preview stream created once WebKit's `.started` arrives.
    @MainActor
    private struct AudioSink {
        let jobID: String
        var pcmFile: KeyboardPCMFile
        var live: KeyboardLiveDictation?
        /// Audio since a possible send (`holdForSend`), at most `KeyboardLiveTyping.sendConfirmation` of it.
        var sendHeld: [Data]?

        /// False once the file can't be written (a full disk).
        @discardableResult
        mutating func append(_ data: Data) -> Bool {
            if sendHeld != nil {
                sendHeld?.append(data)
                return true
            }
            guard pcmFile.append(data) else { return false }
            live?.append(data)
            return true
        }

        mutating func stopLive() {
            live?.stop()
            live = nil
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
    /// and replaces `startPending`, `pcmFile`, `live`, `sendHeld`, and `timeline`.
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
    }

    @MainActor
    private struct CapturingState {
        let job: Job
        let requestedAt: TimeInterval
        var watch: KeyboardCaptureWatch
        var resources: CaptureResources
        var loudness: Float = -62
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
    private var phase: KeyboardLocalCapturePhase { session.phase }

    private func setSession(_ next: Session) {
        let oldPhase = session.phase
        session = next
        let newPhase = next.phase
        if case .idle = newPhase {
            liveText?.end()
        } else if case .failed = newPhase {
            liveText?.end()
        }
        if newPhase.visibleStage != oldPhase.visibleStage {
            onPhaseChange?()
        }
    }

    /// Fired when the visible dictation stage changes (e.g. starting -> recording on first audio),
    /// so the keyboard refreshes on the same frame without waiting for the next poll tick.
    var onPhaseChange: (() -> Void)?
    /// The words so far while recording (`KeyboardLiveDictation`), for the keyboard to show.
    var liveText: LiveDictationText?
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

    /// Updates the active job's style when the user cycles style on the recording panel.
    func updateActiveStyle(_ style: DictationStyle) {
        session.job?.preferences.style = style
    }

    static var isSupported: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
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
        Task { @MainActor in KeyboardLocalDictation.ownerDidDeinit(id) }
    }

    var hasMemoryToStart: Bool {
        let headroom = os_proc_available_memory()
        let warm = (capture ?? Self.sharedCapture) != nil
        return headroom == 0 || headroom >= (warm ? Self.restartHeadroomNeeded : Self.startHeadroomNeeded)
    }

    var isActive: Bool { phase.isActive }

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
        if case .finished(_, let result) = session, result.id == resultID {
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
        guard headroom == 0 || headroom >= needed else { return }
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

    private func stopAndListenWhileIdleIfOwned() {
        if let capture, capture !== Self.sharedCapture || Self.ownership.owner == ownerID {
            listenWhileIdle(capture)
            capture.stop()
        }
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
        switch session {
        case .armed(.capturing(let state)), .active(let state):
            state.resources.sendMemoryWarning()
        default:
            break
        }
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
    /// WebKit's capture session doesn't mix: other apps' video and music pause while it
    /// records, and `releaseAudioSession` asks them to resume afterwards.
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
        guard !isActive, Self.microphoneAllowed else { return }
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
        let startedAt = armed.requestedAt
        if case .capturing(var state) = armed {
            state.resources.discard()
        }
        endCaptureOwnership()
        stopAndListenWhileIdleIfOwned()
        setSession(.idle)
        releaseAudioSession()
        KeyboardProbeLog.shared.write("touch-down capture discarded after \(Int((Date().timeIntervalSince1970 - startedAt) * 1000)) ms (\(reason))")
    }

    private func keepArmed() {
        guard case .armed(let armed) = session else { return }
        switch armed {
        case .failed(_, _, let message, let detail):
            endCaptureOwnership()
            releaseAudioSession()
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
        AVAudioApplication.shared.recordPermission == .granted || KeyboardBridge().appMicrophoneAllowed
    }

    /// Opens the microphone for a new job, armed (touch-down) or recording; nil when it can't.
    @discardableResult
    private func begin(in host: UIView, microphone: MicrophoneChoice, pressedAt: TimeInterval?, armed: Bool) -> String? {
        let log = KeyboardProbeLog.shared
        if KeyboardBridge().snapshot().isAvailable {
            log.write("local capture skipped: warm session is active")
            return nil
        }
        let appAllowed = KeyboardBridge().appMicrophoneAllowed
        guard Self.microphoneAllowed else {
            log.write("start(web\(armed ? ", touch-down" : "")): mic=\(Self.describe(AVAudioApplication.shared.recordPermission)) app=no")
            fail(Self.microphoneNeeded)
            return nil
        }
        let jobID = UUID().uuidString
        let requestedAt = Date()
        let requestedTime = requestedAt.timeIntervalSince1970
        let preferences = DictationPipeline.Preferences.current(
            style: KeyboardBridge().style,
            corrections: corrections()
        )
        let job = Job(id: jobID, document: currentDocument(), preferences: preferences)
        let timeline = CaptureTimeline(
            pressedAt: min(pressedAt ?? requestedTime, requestedTime),
            requestedAt: requestedTime
        )
        let state = CapturingState(
            job: job,
            requestedAt: requestedTime,
            watch: KeyboardCaptureWatch(startedAt: requestedTime),
            resources: .awaitingAudioSession(timeline: timeline)
        )
        setSession(armed ? .armed(.capturing(state)) : .active(state))
        activeAudioCaptureID = jobID
        let capture = acquireCaptureForStart(in: host)
        capture.onEvent = { [weak self] event in
            self?.handle(event, jobID: jobID, requestedAt: requestedAt)
        }
        // The audio session's calls AND `TellAudioSessionOwner` mutations all run serialized on
        // `audioSessionQueue` (Oracle 2nd Audit P1.2): an expiring fallback timeout from Capture A
        // and a new `beginCapture` from Capture B NEVER interleave between decision and side effect!
        let label = armed ? ", touch-down" : ""
        Self.audioSessionQueue.async { [weak self, weak capture] in
            TellAudioSessionOwner.shared.beginCapture(captureID: jobID)
            log.write("start(web\(label)): mic=\(Self.describe(AVAudioApplication.shared.recordPermission)) app=\(appAllowed ? "granted" : "no") speech=\(Self.describe(SFSpeechRecognizer.authorizationStatus())) \(KeyboardProbeLog.memory())")
            let session = AVAudioSession.sharedInstance()
            // Read playing state and route BEFORE `microphone(for:)` changes the session category!
            let otherAudio = session.isOtherAudioPlaying
            log.write("\(TellAudioRoute.current(session).line("before")) otherAudio=\(otherAudio)")
            let wiredPorts: Set<AVAudioSession.Port> = [.headsetMic, .usbAudio, .carAudio, .headphones]
            let wired = (session.currentRoute.inputs + session.currentRoute.outputs).contains { wiredPorts.contains($0.portType) }
            let input = (microphone == .iPhone || (microphone == .automatic && !wired))
                ? nil : Self.microphone(for: microphone)
            // Stage 2: Tell interrupts the player itself, so its release can resume it.
            var interrupted = false
            do {
                interrupted = try TellAudio.interruptOtherAudio(session)
                if interrupted { log.write("other audio playing: Tell's playback session interrupts it before the capture") }
            } catch {
                log.write("interrupting other audio failed: \(Self.describe(error))")
            }
            let stillOwned = TellAudioSessionOwner.shared.recordAudioState(
                captureID: jobID,
                otherAudio: otherAudio,
                interrupted: interrupted
            )
            if !stillOwned, interrupted {
                _ = try? TellAudio.release(session, interrupted: true, playingAtStart: true)
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let capture, self.capture === capture,
                          self.advanceFromAudioSession(jobID: jobID) else {
                        // The job went meanwhile: hand the player back at once on the serial audio queue.
                        Self.dispatchAudioReleaseOnQueue {
                            TellAudioSessionOwner.shared.requestRelease(
                                captureID: jobID,
                                waitForWebClose: false,
                                reason: "abandoned-before-page"
                            )
                        }
                        return
                    }
                    // Without a name to ask for, every choice but Bluetooth asks for the iPhone's own.
                    capture.start(
                        microphone: input?.name,
                        builtInFallback: microphone != .bluetooth,
                        voiceIsolation: VoiceIsolationSettings().isEnabled
                    )
                }
            }
        }
        return jobID
    }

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
        let targetID = captureID ?? activeAudioCaptureID
        if !waitForWebAudioClose, targetID == activeAudioCaptureID {
            activeAudioCaptureID = nil
        }
        Self.dispatchAudioReleaseOnQueue(logRouteWhenNoOp: true) {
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
    /// Never re-enqueues `.releaseNow` asynchronously so an expiring timeout can NEVER land behind
    /// a newly started capture's `beginCapture` / `AVAudioSession` activation.
    nonisolated private static func performAudioReleaseActionOnQueue(_ action: TellAudioSessionOwner.ReleaseAction) {
        switch action {
        case .none:
            return
        case .awaitWebClose(let captureID, let token):
            // Allow WebKit's 250 ms buffer flush + GPU audio-session teardown before falling back.
            audioSessionQueue.asyncAfter(deadline: .now() + 0.95) {
                let timeoutAction = TellAudioSessionOwner.shared.fallbackTimeout(captureID: captureID, token: token)
                performAudioReleaseActionOnQueue(timeoutAction)
            }
        case .awaitResumeDelay(let captureID, let token):
            // Wait `TellAudio.resumeDelay` (0.5 s) after JS `AudioContext.close()` so WebKit's
            // separate GPU process releases CoreAudio before we deliver `.notifyOthersOnDeactivation`.
            audioSessionQueue.asyncAfter(deadline: .now() + TellAudio.resumeDelay) {
                let delayedAction = TellAudioSessionOwner.shared.resumeDelayElapsed(captureID: captureID, token: token)
                performAudioReleaseActionOnQueue(delayedAction)
            }
        case .releaseNow(_, let interrupted, let playingAtStart, let reason):
            let session = AVAudioSession.sharedInstance()
            let log = KeyboardProbeLog.shared
            do {
                switch try TellAudio.release(session, interrupted: interrupted, playingAtStart: playingAtStart) {
                case .deactivated: log.write("Tell's playback session ended (\(reason)): the interrupted audio may resume")
                case .askedToResume: log.write("asked the audio the capture interrupted to resume (\(reason))")
                case .nothing: log.write("other audio kept playing through the capture (\(reason))")
                }
            } catch {
                let ns = error as NSError
                log.write("handing interrupted audio back failed (\(reason)): \(ns.domain) \(ns.code)")
            }
            log.write("\(TellAudioRoute.current(session).line("after")) otherAudio=\(session.isOtherAudioPlaying)")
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
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: MicrophoneRoute.categoryOptions(allowingBluetooth: choice.allowsBluetooth)
            )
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
            Self.audioSessionQueue.async { log.write(TellAudioRoute.current().line("during")) }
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
                    let pcmFile = try KeyboardPCMFile(url: url, sampleRate: sampleRate)
                    // Queued before the first audio buffer: a keyboard iOS ends mid-recording
                    // leaves this entry, and the next keyboard transcribes what reached the file.
                    KeyboardInterruptedRecording(
                        jobID: recordingID,
                        fileName: url.lastPathComponent,
                        document: state.job.document,
                        seconds: 0,
                        cutShort: true,
                        at: Date().timeIntervalSince1970,
                        inProgress: true
                    ).save()
                    Self.capturingJobs.insert(recordingID)
                    let live = KeyboardLiveDictation.start(sampleRate: sampleRate, text: liveText)
                    state.resources = .awaitingFirstAudio(
                        sink: AudioSink(jobID: recordingID, pcmFile: pcmFile, live: live),
                        timeline: timeline
                    )
                } catch {
                    openError = error
                }
            }
            guard matched, accepted else {
                // Done came before the microphone did, or a stale page started: nothing to record.
                capture?.stop()
                return
            }
            if let openError {
                capture?.stop()
                fail(UserFacingError.Context.microphone.fallback, detail: "Could not create audio file: \(Self.describe(openError))")
            }
        case .samples(let data, let peak):
            guard !data.isEmpty else { return }
            let now = Date().timeIntervalSince1970
            var writeFailed = false
            _ = mutateCapturing(jobID: jobID) { state in
                state.watch.heardAudio(at: now)
                state.loudness = peak > 0 ? max(-62, 20 * log10(peak)) : -62
                switch state.resources {
                case .awaitingFirstAudio(var sink, let timeline):
                    log.write("\(timeline.firstBuffer(at: now)) \(KeyboardProbeLog.memory())")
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
                case .resumed(let after):
                    log.write("capture back after \(String(format: "%.1f", after)) s: the same dictation goes on")
                case nil:
                    break
                }
            }
        case .stopped:
            finishRecording(jobID: jobID)
        case .audioClosed:
            if activeAudioCaptureID == jobID {
                activeAudioCaptureID = nil
            }
            Self.dispatchAudioReleaseOnQueue {
                TellAudioSessionOwner.shared.webAudioClosed(captureID: jobID)
            }
        case .failed(let message):
            guard isCapturing(jobID) else { return }
            capture?.stop()
            endCaptureKeepingAudio(
                jobID: jobID,
                message: message.hasPrefix("NotAllowedError") ? Self.microphoneNeeded : UserFacingError.Context.microphone.fallback,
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
        stopAndListenWhileIdleIfOwned()
        setSession(.idle)
        releaseAudioSession(captureID: captureID, waitForWebAudioClose: false, reason: "cancelled")
        KeyboardProbeLog.shared.write("cancelled")
    }

    func stop() {
        guard case .active(let state) = session else { return }
        switch state.resources {
        case .awaitingAudioSession, .awaitingPage, .awaitingFirstAudio:
            // Stopped (e.g. push-to-talk lifted early) before any audio arrived: cancel startup quietly.
            stopUnstartedCapture(reason: "stopped before audio arrived")
        case .streaming:
            capture?.stop()
        }
    }

    private func stopUnstartedCapture(reason: String) {
        if case .active(var state) = session {
            state.resources.discard()
        }
        stopAndListenWhileIdleIfOwned()
        endQuietly(reason)
    }

    /// Type as I speak's field just read empty with its words in it: the audio from here is held
    /// until it is sure (`KeyboardLiveTyping.sendConfirmation`), then goes to a new dictation
    /// (a send) or on into this one, so the cut is where the field first read empty.
    func holdForSend() {
        guard case .active(var state) = session,
              case .streaming(var sink, let startedAt) = state.resources,
              sink.sendHeld == nil else { return }
        sink.sendHeld = []
        state.resources = .streaming(sink: sink, audioStartedAt: startedAt)
        setSession(.active(state))
    }

    func releaseSend(sent: Bool) {
        guard case .active(var state) = session,
              case .streaming(var sink, var startedAt) = state.resources,
              let held = sink.sendHeld else { return }
        sink.sendHeld = nil
        let ms = Int(Double(held.reduce(0) { $0 + $1.count } / 2) / sink.pcmFile.sampleRate * 1000)
        KeyboardProbeLog.shared.write("\(sent ? "a send" : "not a send"): \(held.count) chunks (\(ms) ms) held since the field read empty go to the \(sent ? "new" : "same") dictation")
        if sent {
            guard let refreshed = startAfresh(job: state.job, sink: &sink, startedAt: startedAt) else { return }
            startedAt = refreshed
        }
        for chunk in held {
            sink.append(chunk)
        }
        state.resources = .streaming(sink: sink, audioStartedAt: startedAt)
        setSession(.active(state))
    }

    /// Type as I speak's words were sent: the dictation so far is over and the same capture goes
    /// on as a new dictation with its own job ID, file, live words, final text and length
    /// (`KeyboardParakeetBudget.longestAudio`). The sent segment's recording stays queued as
    /// delivered until a later try stores its text in Verlauf; it is never deleted unsaved. Every
    /// chunk the page sends lands in exactly one segment's file, so none is lost or transcribed twice.
    private func startAfresh(job: Job, sink: inout AudioSink, startedAt: TimeInterval) -> TimeInterval? {
        let old = sink.pcmFile
        let oldID = sink.jobID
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
                sampleRate: old.sampleRate
            )
            sink = AudioSink(
                jobID: next.jobID,
                pcmFile: file,
                live: KeyboardLiveDictation.start(sampleRate: old.sampleRate, text: liveText)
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

    /// The keyboard is going away mid-dictation (dismissed, or another app came forward).
    /// A touch still deciding is dropped; a recording stops and keeps what was said, without
    /// waiting for the page (WebKit may not answer once the keyboard is gone); and the job's
    /// text is held for the next keyboard instead of being lost with this one.
    func keyboardWillHide() {
        switch session {
        case .armed(let armed):
            if case .capturing(let state) = armed,
               case .streaming(let sink, _) = state.resources,
               sink.pcmFile.frames > 0 {
                state.job.interrupted = true
                KeyboardProbeLog.shared.write("keyboard hidden while armed with \(sink.pcmFile.frames) frames: keeping written audio")
                stopAndListenWhileIdleIfOwned()
                setSession(.active(state))
                finishRecording(jobID: state.job.id, endedByError: true)
            } else {
                discard(reason: "keyboard hidden")
            }
        case .active(let state):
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
        case .finished(let job, let result):
            // Shown but not yet inserted: the next keyboard inserts it.
            Self.hold(resultID: result.id, text: result.transcript, heard: result.heard, document: job.document)
            setSession(.idle)
        case .idle, .failed:
            break
        }
        // Flush any pending release immediately onto `audioSessionQueue` before iOS suspends
        // the dismissing keyboard extension.
        releaseAudioSession(captureID: activeAudioCaptureID, waitForWebAudioClose: false, reason: "keyboard-hidden")
        parkCapture()
    }

    /// Self-heal, on every poll while the keyboard shows: a capture that went quiet finishes
    /// with what it heard, and a transcription that never returns is given up, so the
    /// keyboard never stays in recording or transcribing with nothing behind it.
    func healIfStalled(now: TimeInterval) {
        #if targetEnvironment(simulator)
        runSimulatorScript()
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
        guard now < lastLeftRecordingCheck || now - lastLeftRecordingCheck >= Self.leftRecordingCheckInterval else { return }
        lastLeftRecordingCheck = now
        let busy = Self.transcribingJobs.union(Self.capturingJobs)
        guard let record = KeyboardInterruptedRecording.nextDue(now: now, excluding: busy) else { return }
        Self.transcribingJobs.insert(record.jobID)
        // A keyboard that ended mid-recording never closed its file: its header says less than it holds.
        WAVRepair.repairIfNeeded(record.url)
        let seconds = record.seconds > 0 ? record.seconds : WAVRepair.duration(of: record.url)
        let preferences = DictationPipeline.Preferences.current(style: KeyboardBridge().style, corrections: corrections())
        KeyboardProbeLog.shared.write("transcribing a recording left without its text: \(String(format: "%.1f", seconds)) s, try \((record.attempts ?? 0) + 1)")
        Task {
            defer { Self.transcribingJobs.remove(record.jobID) }
            do {
                let (heard, language, _) = try await KeyboardTranscription.transcribe(
                    record.url, hints: preferences.recognitionHints, audioSeconds: seconds
                )
                let steps = await DictationPipeline(preferences: preferences, language: language.identifier)
                    .run(heard, translationSource: language.locale.language)
                guard !steps.formatted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    KeyboardInterruptedRecording.clear(jobID: record.jobID)
                    return
                }
                let recoveredID = UUID().uuidString
                let alreadyDelivered = record.delivered == true
                KeyboardInterruptedRecording.persistTranscript(
                    KeyboardInterruptedRecording.historyEntry(
                        jobID: record.jobID,
                        text: steps.formatted,
                        language: language.identifier,
                        seconds: seconds
                    ),
                    jobID: record.jobID,
                    delivered: true
                )
                guard !alreadyDelivered else { return }
                Self.hold(
                    resultID: recoveredID,
                    text: steps.formatted,
                    heard: steps.translated == nil ? steps.heard : nil,
                    document: record.document,
                    stoppedAfter: record.cutShort ? seconds : nil
                )
            } catch {
                if !Task.isCancelled && EmptyCapture.deletesRecording(after: error, cancelledByUser: false) {
                    KeyboardInterruptedRecording.clear(jobID: record.jobID)
                } else {
                    KeyboardProbeLog.shared.write("a left recording didn't transcribe, kept for the next try: \(Self.describe(error))")
                    KeyboardInterruptedRecording.noteFailedAttempt(jobID: record.jobID)
                }
            }
        }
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

    private static func hold(resultID: String, text: String, heard: String?, document: UUID?, stoppedAfter: TimeInterval? = nil) {
        KeyboardBridge().heldDictation = KeyboardHeldDictation(
            id: resultID,
            text: text,
            heard: heard,
            document: document,
            finishedAt: Date().timeIntervalSince1970,
            stoppedAfter: stoppedAfter
        )
        KeyboardProbeLog.shared.write("held a dictation for the next keyboard: \(text.count) chars")
    }

    /// The jobs this keyboard process is transcribing, which no keyboard view may start again
    /// from the recording they left (`recoverLeftRecording`).
    private static var transcribingJobs: Set<String> = []
    /// How often an idle keyboard looks for a recording left without its text (weak hardware: not every poll).
    static let leftRecordingCheckInterval: TimeInterval = 5
    private var lastLeftRecordingCheck: TimeInterval = -.greatestFiniteMagnitude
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
                at: Date().timeIntervalSince1970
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
    /// didn't name): held, so the strip offers it as Paste dictation.
    func holdFinishedResult() {
        guard case .finished(let job, let result) = session else { return }
        Self.hold(resultID: result.id, text: result.transcript, heard: result.heard, document: job.document)
        setSession(.idle)
    }

    /// `endedByError`: an error ended the capture, so its length says nothing about what was
    /// meant to be said, and any audio it wrote is kept (`EmptyCapture.discardsCapture`).
    private func finishRecording(jobID: String, endedByError: Bool = false) {
        releaseSend(sent: false)
        guard case .active(let state) = session, state.job.id == jobID else { return }
        guard case .streaming(var sink, let startedAt) = state.resources else {
            stopUnstartedCapture(reason: "stopped before audio arrived")
            return
        }
        sink.stopLive()
        endCaptureOwnership()
        let job = state.job
        let file = sink.pcmFile
        let seconds = Date().timeIntervalSince1970 - startedAt
        let frames = file.close()
        KeyboardProbeLog.shared.write("stopped after \(String(format: "%.1f", seconds)) s, frames=\(frames) \(KeyboardProbeLog.memory())")
        #if targetEnvironment(simulator)
        Self.keepForSimulator(file.url)
        #endif
        guard !EmptyCapture.discardsCapture(frames: frames, sampleRate: file.sampleRate, endedByError: endedByError) else {
            try? FileManager.default.removeItem(at: file.url)
            endQuietly("too short to hold a word")
            return
        }
        Self.capturingJobs.remove(sink.jobID)
        guard #available(iOS 26.0, *) else {
            KeyboardInterruptedRecording.clear(jobID: sink.jobID)
            setSession(.idle)
            releaseAudioSession(captureID: jobID, waitForWebAudioClose: false, reason: "pre-ios26")
            return
        }
        let transcribingStartedAt = Date().timeIntervalSince1970
        setSession(.transcribing(job: job, startedAt: transcribingStartedAt, task: nil))
        releaseAudioSession(captureID: jobID, waitForWebAudioClose: !job.interrupted, reason: "stopped")
        let url = file.url
        job.recording = (url.lastPathComponent, seconds)
        if job.interrupted {
            job.stoppedAfter = seconds
        }
        // Still queued (since its first audio): now with its length.
        Self.leaveRecording(of: job)
        let preferences = job.preferences
        let hints = preferences.recognitionHints
        let recordingID = job.recordingID
        Self.transcribingJobs.insert(recordingID)
        let task = Task { [weak self] in
            defer { Self.transcribingJobs.remove(recordingID) }
            let started = Date()
            do {
                let (heard, language, engine) = try await KeyboardTranscription.transcribe(url, hints: hints, audioSeconds: seconds)
                let locale = language.identifier
                // The app's steps (but Apple Intelligence's cleanup), snapshotted at capture start.
                let pipeline = DictationPipeline(preferences: preferences, language: locale)
                let steps = await pipeline.run(heard, translationSource: language.locale.language)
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
                // A translation's words can't be compared with what was heard, so it isn't learned from.
                let resultID = UUID().uuidString
                let learnable = translated == nil ? steps.heard : nil
                let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                // D-017 S4 + P1.1: the text goes to the App Group spool first; the recording
                // goes only once the spool took it. Refused (a full disk), it stays queued and
                // marked as delivered, so a later try stores it in Verlauf without inserting it twice.
                // Its Verlauf entry has the recording's ID, so a retry after a crash between the
                // spool and the queue's cleanup makes no second entry.
                if hasText {
                    KeyboardInterruptedRecording.persistTranscript(
                        KeyboardInterruptedRecording.historyEntry(
                            jobID: recordingID,
                            text: text,
                            language: locale,
                            seconds: seconds
                        ),
                        jobID: recordingID,
                        delivered: true
                    )
                } else {
                    KeyboardInterruptedRecording.clear(jobID: recordingID)
                }
                guard let self, !job.interrupted, !Task.isCancelled else {
                    // The keyboard hid before it finished, is gone, or gave up waiting: the next one delivers it.
                    if hasText {
                        Self.hold(resultID: resultID, text: text, heard: learnable, document: job.document, stoppedAfter: job.stoppedAfter)
                    }
                    if let self, self.session.job === job {
                        self.setSession(.idle)
                    }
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
                        tagged: CleanupTaggerSettings().isEnabled && preferences.style != .verbatim ? steps.tagged : nil,
                        translated: translated,
                        formatted: steps.formatted
                    )
                    : nil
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
            setSession(.transcribing(job: job, startedAt: startedAt, task: task))
        }
    }

    /// `message` is what the keyboard shows; `detail`, for the log only, may carry codes.
    /// `keepingAudio`: the active recording's file and queue entry stay (they hold a finished segment).
    private func fail(_ message: String, detail: String? = nil, keepingAudio: Bool = false) {
        if case .armed(let armed) = session {
            let captureID = armed.job.id
            if case .capturing(var state) = armed {
                state.resources.discard()
            }
            endCaptureOwnership()
            // Oracle P0.4: transition state BEFORE releasing the audio session!
            setSession(.armed(.failed(job: armed.job, requestedAt: armed.requestedAt, message: message, detail: detail)))
            releaseAudioSession(captureID: captureID, waitForWebAudioClose: false, reason: "failed-armed")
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
        releaseAudioSession(captureID: captureID, waitForWebAudioClose: false, reason: "failed")
        KeyboardProbeLog.shared.write("FAILED: \(detail ?? message) \(KeyboardProbeLog.memory())")
    }

    /// Nothing to insert and nothing wrong: back to idle without a message.
    private func endQuietly(_ reason: String) {
        let captureID = session.job?.id
        if case .active(var state) = session {
            state.resources.discard()
        }
        endCaptureOwnership()
        // Oracle P0.4: transition state BEFORE releasing the audio session!
        KeyboardBridge().lastEmptyDictationAt = Date().timeIntervalSince1970
        setSession(.idle)
        releaseAudioSession(captureID: captureID, waitForWebAudioClose: false, reason: "ended-quietly")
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
