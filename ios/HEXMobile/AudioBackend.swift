import AVFAudio
import Foundation
import os

nonisolated enum AudioSystemEvent: Equatable, Sendable {
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    /// An audio device disconnected. `lostInput` is true only when an active input route
    /// disappeared (not an output-only disconnect such as AirPods removed while recording
    /// on the iPhone's built-in microphone).
    case routeOldDeviceUnavailable(lostInput: Bool)
    case routeNewDeviceAvailable
    case mediaServicesReset
}

/// A finished recording. `failureReason` says why audio is missing from its file.
nonisolated struct CaptureResult: Equatable, Sendable {
    var failureReason: String?
    var isPartial: Bool { failureReason != nil }
}

@MainActor
protocol ActiveAudioCapture: AnyObject {
    var url: URL { get }
    var isRecording: Bool { get }
    var currentTime: TimeInterval { get }
    func normalizedPowerLevel() -> Float
    func averagePowerDB() -> Float
    func stop()
    /// Returns once a stopped recording's file is closed.
    func finish() async -> CaptureResult
}

extension ActiveAudioCapture {
    func finish() async -> CaptureResult { CaptureResult() }

    func averagePowerDB() -> Float {
        DotScopeSimulation.loudness(fromNormalized: normalizedPowerLevel())
    }
}

@MainActor
protocol AudioManaging: AnyObject {
    var isKeepaliveRunning: Bool { get }
    var onSystemEvent: ((AudioSystemEvent) -> Void)? { get set }
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)? { get set }
    /// Real-time audio tap invoked on CoreAudio's tap thread while the warm keepalive engine runs.
    var onKeepaliveAudioBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)? { get set }

    func requestPermission() async -> Bool
    /// Holds the iPhone's microphone between dictations (`MicrophoneRoute.keepalive`).
    func startKeepalive() throws
    func stopKeepalive()
    func deactivateSession()
    /// Records from `microphone`'s input for this route (`MicrophoneRoute.capture`).
    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture
    /// The same, for a dictation Tell starts `lag` seconds after the touch on Dictate: a warm
    /// microphone's recording then begins just before the touch (`AudioTapHub.heardSeconds`).
    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice, lag: TimeInterval) throws -> any ActiveAudioCapture
    /// Starts a continuous `AVAudioEngine` input tap for cold-start / resumed meeting capture
    /// using `MicrophoneRoute.categoryOptions` (`.mixWithOthers`, no `.duckOthers`).
    func startMeetingTap(
        microphone: MicrophoneChoice,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws
    /// A meeting takes over the warm session's running microphone, which then stays open for
    /// it until `stopMeetingTap`, even once the warm session ends.
    func keepForMeeting()
    func stopMeetingTap()
    /// Zero-Friction cold start (1.0.2): readies what a tap needs without claiming the audio
    /// session, so other apps' music never notices; the tap then only activates it.
    func prepareColdCapture(microphone: MicrophoneChoice)
    /// Whether Bluetooth is in play, or Tell can't tell. Never activates the audio session.
    func mayInvolveBluetooth() -> Bool
    /// Whether another app's music already plays from this iPhone through Bluetooth
    /// headphones. They are here then, so nothing can be pulled over from another device.
    /// Never activates the audio session.
    func musicPlaysOverBluetoothHere() -> Bool
    /// Whether another app plays audio right now (music, a podcast, a video). Read-only:
    /// never sets the category or activates the session, so the music never stutters.
    var isOtherAudioPlaying: Bool { get }
    /// Whether the microphone is already allowed, read without prompting: a tap then opens the
    /// capture in the same run-loop turn instead of awaiting `requestPermission()`.
    var hasRecordPermission: Bool { get }
}

extension AudioManaging {
    func prepareColdCapture(microphone: MicrophoneChoice) {}
    func mayInvolveBluetooth() -> Bool { false }
    func musicPlaysOverBluetoothHere() -> Bool { false }
    var isOtherAudioPlaying: Bool { false }

    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice, lag: TimeInterval) throws -> any ActiveAudioCapture {
        try beginCapture(at: url, maxDuration: maxDuration, microphone: microphone)
    }
    var hasRecordPermission: Bool { false }

    var onKeepaliveAudioBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)? {
        get { nil }
        set {}
    }

    func startMeetingTap(
        microphone: MicrophoneChoice,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {
        onKeepaliveAudioBuffer = onBuffer
        try startKeepalive()
    }

    func keepForMeeting() {}

    func stopMeetingTap() {
        stopKeepalive()
    }
}

/// Keeps AVAudioRecorders that stopped or failed to start alive until their audio queue is
/// done calling back.
///
/// A recorder's AudioQueue input callback reads the recorder (a weak reference inside it) on
/// the queue's own thread. When the queue fails or stops from inside that callback (no
/// microphone, a lost route), it is disposed asynchronously and callbacks it already fetched
/// are still delivered. Freeing the recorder in that window crashed Hex in `objc_loadWeak`
/// (`AudioRecorderAQInputCallback`) when the microphone failed during the keyboard's switch to
/// Hex. Nothing reports when the last callback has run, so a retired recorder is held for
/// `holdTime`: the queue takes about a millisecond to wind down, and a stopped recorder costs
/// next to nothing to keep.
@MainActor
final class RetiredRecorders {
    static let shared = RetiredRecorders()
    static let holdTime: Duration = .seconds(5)

    private var held: [UInt64: AnyObject] = [:]
    private var nextToken: UInt64 = 0

    /// Recorders still held.
    var count: Int { held.count }

    func hold(_ recorder: AnyObject, for duration: Duration = holdTime) {
        nextToken &+= 1
        let token = nextToken
        held[token] = recorder
        Task { [weak self] in
            try? await Task.sleep(for: duration)
            self?.held[token] = nil
        }
    }
}

@MainActor
private final class RecorderCaptureAdapter: NSObject, ActiveAudioCapture, AVAudioRecorderDelegate {
    let url: URL
    private let recorder: AVAudioRecorder
    private let onFinish: @MainActor (URL, Bool) -> Void
    private var explicitlyStopped = false
    /// Set when the recorder ended by itself unsuccessfully: what it wrote before is kept as a partial recording.
    private var failureReason: String?

    init(
        url: URL,
        recorder: AVAudioRecorder,
        onFinish: @escaping @MainActor (URL, Bool) -> Void
    ) {
        self.url = url
        self.recorder = recorder
        self.onFinish = onFinish
        super.init()
        recorder.delegate = self
    }

    var isRecording: Bool {
        recorder.isRecording
    }

    var currentTime: TimeInterval {
        recorder.currentTime
    }

    func averagePowerDB() -> Float {
        recorder.updateMeters()
        return recorder.averagePower(forChannel: 0)
    }

    func normalizedPowerLevel() -> Float {
        let decibels = averagePowerDB()
        return max(0, min(1, (decibels + 48) / 48))
    }

    func stop() {
        guard !explicitlyStopped else { return }
        explicitlyStopped = true
        recorder.delegate = nil
        recorder.stop()
        // The controller drops this capture next; its queue may still be calling back.
        RetiredRecorders.shared.hold(recorder)
    }

    func finish() async -> CaptureResult {
        CaptureResult(failureReason: failureReason)
    }

    nonisolated func audioRecorderDidFinishRecording(
        _ recorder: AVAudioRecorder,
        successfully flag: Bool
    ) {
        Task { @MainActor [weak self] in
            guard let self, !self.explicitlyStopped else { return }
            if !flag { self.failureReason = "recorder stopped" }
            self.onFinish(self.url, flag)
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, !self.explicitlyStopped else { return }
            self.failureReason = "encode error"
            self.onFinish(self.url, false)
        }
    }
}

/// A dictation recorded from the microphone that's already open.
@MainActor
private final class WarmCapture: ActiveAudioCapture {
    let url: URL
    private let file: WarmDictationFile
    private let startedAt = ContinuousClock.now
    private var stoppedAt: ContinuousClock.Instant?
    private let onStop: () -> Void

    init(url: URL, file: WarmDictationFile, onStop: @escaping () -> Void) {
        self.url = url
        self.file = file
        self.onStop = onStop
    }

    var isRecording: Bool { stoppedAt == nil }

    var currentTime: TimeInterval {
        ((stoppedAt ?? .now) - startedAt) / .seconds(1)
    }

    func averagePowerDB() -> Float { file.powerDB }

    func normalizedPowerLevel() -> Float {
        max(0, min(1, (averagePowerDB() + 48) / 48))
    }

    func stop() {
        guard stoppedAt == nil else { return }
        stoppedAt = .now
        file.stop()
        onStop()
    }

    func finish() async -> CaptureResult {
        await file.finished()
    }
}

/// One `AVAudioEngine` holds the microphone for the warm session, its dictations and meetings.
/// What each needs hangs off its one tap (`AudioTapHub`), so a warm dictation starts and stops
/// without touching the engine or the audio session, and other apps' audio never notices.
@MainActor
final class SystemAudioManager: AudioManaging {
    private enum Holder { case warm, meeting, dictation }

    private static let rebuildDelays: [Duration] = [
        .milliseconds(50), .milliseconds(200), .milliseconds(500), .seconds(1), .seconds(2), .seconds(4),
    ]
    /// Build 36: 1024 frames at 48 kHz is ~21 ms instead of 4096 frames (~85 ms), so a warm
    /// dictation starts and stops without a long hardware-buffer tail.
    nonisolated static let hardwareTapBufferFrames: AVAudioFrameCount = 1_024

    private let session: any AudioSessionControlling
    private let voiceIsolation: VoiceIsolationSettings
    private let hub = AudioTapHub()
    private var engine: AVAudioEngine?
    /// The node the engine's tap sits on: the microphone.
    private var tappedNode: AVAudioNode?
    /// What the engine records from: a meeting's choice, or the keepalive's microphone (nil).
    private var engineMicrophone: MicrophoneChoice?
    private var holders: Set<Holder> = []
    private var dictationURL: URL?
    private var rebuild: Task<Void, Never>?
    /// The explicit music state of the app's capture. The app's warm/stereo session
    /// (`WarmHexKeyboardIntent`, `TellWarmControl`) always records with `.mixWithOthers`, so it
    /// stays `.mixed` and never claims playback or interrupts another app.
    private(set) var musicState: TellAudio.MusicState = .none
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?

    var onKeepaliveAudioBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)? {
        get { hub.meeting }
        set { hub.meeting = newValue }
    }

    var isKeepaliveRunning: Bool {
        engine?.isRunning == true
    }

    init(
        session: any AudioSessionControlling = AVAudioSession.sharedInstance(),
        voiceIsolation: VoiceIsolationSettings = VoiceIsolationSettings()
    ) {
        self.session = session
        self.voiceIsolation = voiceIsolation
        installNotifications()
        #if DEBUG
        DebugAudioInput.noteReady(.app)
        #endif
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    var hasRecordPermission: Bool {
        #if DEBUG
        if DebugAudioInput.isOn { return true }
        #endif
        return AVAudioApplication.shared.recordPermission == .granted
    }

    func requestPermission() async -> Bool {
        #if DEBUG
        if DebugAudioInput.isOn { return true }
        #endif
        // Never the variant with a block: written here it would inherit the main actor, and iOS may
        // call it on another thread.
        return await AVAudioApplication.requestRecordPermission()
    }

    func startKeepalive() throws {
        if isKeepaliveRunning {
            // A headset that just connected can have taken the input.
            if engineMicrophone == nil, let microphone = MicrophoneRoute.keepalive(from: session.microphones),
               !session.currentInputs.contains(microphone) {
                try? session.prefer(microphone)
            }
        } else {
            try startEngine(recordingFrom: holders.contains(.meeting) ? engineMicrophone : nil)
            rebuild?.cancel()
        }
        holders.insert(.warm)
    }

    func stopKeepalive() {
        release(.warm)
    }

    func startMeetingTap(
        microphone: MicrophoneChoice,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {
        onKeepaliveAudioBuffer = onBuffer
        try startEngine(recordingFrom: microphone)
        rebuild?.cancel()
        holders.insert(.meeting)
    }

    func keepForMeeting() {
        holders.insert(.meeting)
    }

    func stopMeetingTap() {
        release(.meeting)
    }

    func deactivateSession() {
        release(.warm)
        guard holders.isEmpty else { return }
        musicState = .none
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            try? session.setActive(false, options: [])
            KeyboardProbeLog.shared.write("app audio deactivation failed: \((error as NSError).code)")
        }
        KeyboardProbeLog.shared.write(
            "\(TellAudioRoute.current().line("app-deactivate")) otherAudio=\(session.isOtherAudioPlaying)"
        )
    }

    private func release(_ holder: Holder) {
        holders.remove(holder)
        if holders.isEmpty {
            stopEngine()
        } else if holders == [.warm], engineMicrophone != nil {
            // What's left is the warm session, which never holds a meeting's headset or car.
            engineMicrophone = nil
            rebuildEngine()
        }
    }

    private func startEngine(recordingFrom microphone: MicrophoneChoice?) throws {
        stopEngine()
        try configureAudioSession(recordingFrom: microphone)

        // Changing the session (a dictation's own input, or a route change) can move the
        // hardware to another sample rate. An engine built before that keeps the old input
        // format, and installTap raises an Objective-C exception Swift can't catch, so build a
        // fresh engine for the current route and tap with the format the hardware reports.
        let engine = AVAudioEngine()
        #if DEBUG
        if DebugAudioInput.isOn { return try startEngine(engine, playingInto: microphone) }
        #endif
        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              input.outputFormat(forBus: 0).sampleRate == format.sampleRate
        else {
            throw CocoaError(.coderInvalidValue)
        }

        hub.prepare(sampleRate: format.sampleRate)
        let hub = hub
        Self.installHardwareTap(on: input, bufferSize: Self.hardwareTapBufferFrames, format: format) { buffer, time in
            hub.receive(buffer, time)
        }
        let outputFormat = engine.outputNode.outputFormat(forBus: 0)
        if outputFormat.sampleRate > 0 && outputFormat.channelCount > 0 {
            let mixer = engine.mainMixerNode
            mixer.outputVolume = 0
            engine.connect(input, to: mixer, format: format)
            engine.connect(mixer, to: engine.outputNode, format: nil)
        }
        self.engine = engine
        tappedNode = input
        engineMicrophone = microphone
        engine.prepare()
        do {
            try engine.start()
        } catch {
            // Leave nothing half-installed: no tap on an engine that never ran.
            stopEngine()
            throw error
        }
        KeyboardProbeLog.shared.write("engine start: sr=\(Int(format.sampleRate)) ch=\(format.channelCount)")
    }

    #if DEBUG
    /// `DebugAudioInput`'s file in the microphone's place: never touches the input node, so no
    /// microphone opens, and stays silent on the speaker.
    private func startEngine(_ engine: AVAudioEngine, playingInto microphone: MicrophoneChoice?) throws {
        guard let url = DebugAudioInput.url, let file = try? AVAudioFile(forReading: url) else {
            throw DebugAudioInput.Unreadable()
        }
        let format = file.processingFormat
        hub.prepare(sampleRate: format.sampleRate)
        let hub = hub
        let player = AVAudioPlayerNode()
        engine.attach(player)
        Self.installHardwareTap(on: player, bufferSize: Self.hardwareTapBufferFrames, format: format) { hub.receive($0, $1) }
        engine.mainMixerNode.outputVolume = 0
        engine.connect(player, to: engine.mainMixerNode, format: format)
        self.engine = engine
        tappedNode = player
        engineMicrophone = microphone
        do {
            try engine.start()
        } catch {
            stopEngine()
            throw error
        }
        // Over and over: a warm session waits longer than the file lasts before a dictation starts.
        guard let heard = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: heard)) != nil else {
            stopEngine()
            throw DebugAudioInput.Unreadable()
        }
        player.scheduleBuffer(heard, at: nil, options: .loops)
        player.play()
        KeyboardProbeLog.shared.write("engine start: test audio file, no microphone")
    }
    #endif

    private func stopEngine() {
        hub.forgetPreRoll()
        guard let engine else { return }
        self.engine = nil
        tappedNode?.removeTap(onBus: 0)
        tappedNode = nil
        engine.stop()
        engine.reset()
    }

    /// The only place a tap is installed, and never from a `@MainActor` method: CoreAudio calls
    /// the block on its own thread, where a block that inherited the main actor traps on its
    /// first buffer (`_swift_task_checkIsolatedSwift`, TestFlight builds 15 and 17).
    nonisolated static func installHardwareTap(
        on node: AVAudioNode,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) {
        node.installTap(onBus: 0, bufferSize: bufferSize, format: format, block: onBuffer)
    }

    /// iOS stops the engine when its hardware format changes (AirPods in or out, a car): starts
    /// a fresh one, so whoever is recording carries on.
    private func rebuildEngine() {
        rebuild?.cancel()
        rebuild = Task { [weak self] in
            for delay in Self.rebuildDelays {
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled, !self.holders.isEmpty else { return }
                do {
                    try self.startEngine(recordingFrom: self.engineMicrophone)
                    return
                } catch {
                    KeyboardProbeLog.shared.write("engine rebuild failed: \(error)")
                }
            }
            self?.reportLostMicrophone()
        }
    }

    /// The warm session looks after itself (`DictationController`'s loop).
    private func reportLostMicrophone() {
        if holders.contains(.meeting) {
            onSystemEvent?(.interruptionBegan)
        } else if let dictationURL {
            onUnexpectedCaptureEnd?(dictationURL, true)
        }
    }

    /// Whether the open microphone is the one a dictation would record from. During a meeting
    /// it always is: the meeting's recording comes first.
    private func recordsAlready(from choice: MicrophoneChoice) -> Bool {
        guard isKeepaliveRunning else { return false }
        if holders.contains(.meeting) { return true }
        guard !choice.allowsBluetooth, !voiceIsolation.isEnabled,
              let wanted = MicrophoneRoute.capture(choice, from: session.microphones) else { return false }
        return session.currentInputs.contains(wanted)
    }

    private func beginWarmCapture(at url: URL, sampleRate: Double, lag: TimeInterval = 0) throws -> any ActiveAudioCapture {
        let hub = hub
        let file = try WarmDictationFile(
            url: url,
            sampleRate: sampleRate,
            onClose: { hub.remove($0) },
            onWriteFailure: { [weak self] in
                Task { @MainActor in self?.onUnexpectedCaptureEnd?(url, true) }
            }
        )
        hub.start(file, lag: lag)
        holders.insert(.dictation)
        dictationURL = url
        return WarmCapture(url: url, file: file) { [weak self] in
            self?.dictationURL = nil
            self?.release(.dictation)
        }
    }

    func beginCapture(
        at url: URL,
        maxDuration: TimeInterval,
        microphone: MicrophoneChoice
    ) throws -> any ActiveAudioCapture {
        try beginCapture(at: url, maxDuration: maxDuration, microphone: microphone, lag: 0)
    }

    func beginCapture(
        at url: URL,
        maxDuration: TimeInterval,
        microphone: MicrophoneChoice,
        lag: TimeInterval
    ) throws -> any ActiveAudioCapture {
        if holders.contains(.meeting), !isKeepaliveRunning {
            // Between two engines (AirPods in or out): the meeting's microphone comes first.
            try startEngine(recordingFrom: engineMicrophone)
            rebuild?.cancel()
        }
        if recordsAlready(from: microphone), let sampleRate = hub.sampleRate {
            return try beginWarmCapture(at: url, sampleRate: sampleRate, lag: lag)
        }
        rebuild?.cancel()
        #if DEBUG
        if DebugAudioInput.isOn {
            try startEngine(recordingFrom: microphone)
            return try beginWarmCapture(at: url, sampleRate: hub.sampleRate ?? 48_000)
        }
        #endif
        stopEngine()
        try configureAudioSession(recordingFrom: microphone)

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        recorder.prepareToRecord()
        guard recorder.record(forDuration: maxDuration) else {
            // The microphone didn't start (none in the simulator, or one another app holds).
            // The recorder's queue made it this far and is still winding down: freeing the
            // recorder here crashed Hex on the queue's thread.
            recorder.stop()
            RetiredRecorders.shared.hold(recorder)
            throw CocoaError(.fileWriteUnknown)
        }

        return RecorderCaptureAdapter(url: url, recorder: recorder) { [weak self] finishedURL, ok in
            self?.onUnexpectedCaptureEnd?(finishedURL, ok)
        }
    }

    /// Captures and the warm keepalive record alongside other audio: `.mixWithOthers` never
    /// interrupts another app, so its video or music keeps playing (over A2DP in a car or
    /// headphones) with nothing to resume, and no `.duckOthers`.
    ///
    /// A dictation records from Settings › Microphone's input for this route
    /// (`MicrophoneRoute.capture`): with Automatic (the default) a wired headset's
    /// microphone, the car's in CarPlay, else the iPhone's; Bluetooth hands-free microphones
    /// only with Bluetooth, the one choice that adds `.allowBluetoothHFP`. The keepalive
    /// (`choice` nil) stays on the iPhone's microphone without HFP, so a warm session never
    /// holds a car or headset in call audio between dictations. The input is always set,
    /// never left to an earlier preference or to iOS, which routes HFP and CarPlay first.
    ///
    /// No preferred sample rate: `.playAndRecord` runs the microphone and the output at one
    /// hardware rate, so asking for 16 kHz moved everything the iPhone played and recorded (a
    /// screen recording's audio too) to 16 kHz for as long as Hex held the session, and back
    /// at its end. The hardware keeps its own rate: the recorder writes 16 kHz itself, and the
    /// keepalive taps whatever format the hardware reports.
    ///
    /// Always `.measurement`: `.voiceChat` put AirPods into call quality and ducked other audio
    /// (D-020), so Build 36 never selects it even if an old build stored voice isolation on.
    ///
    /// The category is set only when it changes: on iOS 27 setting it again, even unchanged,
    /// while Hex is in the background asks iOS to interrupt others, which it refuses there
    /// ("can't stop others because it is in the background"), so a warm session's dictation
    /// failed with "Another app is using audio" (cannotInterruptOthers, TestFlight build 129).
    func configureAudioSession(recordingFrom choice: MicrophoneChoice?) throws {
        let otherAudioBefore = session.isOtherAudioPlaying
        try applyCaptureCategory(recordingFrom: choice)
        // Prefer the built-in/chosen input BEFORE activating so AirPods/A2DP output never suffers
        // a route-bounce interruption on activation.
        let inputs = session.microphones
        let input = choice.map { MicrophoneRoute.capture($0, from: inputs) } ?? MicrophoneRoute.keepalive(from: inputs)
        try? session.prefer(input)
        try session.setActive(true, options: [])
        // Build 36: activating with AirPods connected can bounce the input to hands-free HFP.
        // Re-assert the chosen input (the iPhone's built-in mic for the warm session) after
        // activation so music stays in full A2DP stereo and never drops to call quality.
        let activeInputs = session.microphones
        let activeInput = choice.map { MicrophoneRoute.capture($0, from: activeInputs) } ?? MicrophoneRoute.keepalive(from: activeInputs)
        try? session.prefer(activeInput ?? input)
        // All app captures mix with others; record that explicitly so nothing ever claims a
        // playback interruption here, especially the warm/stereo session from the widgets.
        musicState = TellAudio.musicState(for: session.categoryOptions)
        // Keep diagnostic audio-server and disk I/O off the recorder's startup path.
        if session is AVAudioSession {
            DispatchQueue.global(qos: .utility).async {
                let session = AVAudioSession.sharedInstance()
                KeyboardProbeLog.shared.write(
                    "\(TellAudioRoute.current(session).line("app-activate")) choice=\(choice?.rawValue ?? "keepalive") pref=\(input?.name ?? "none") otherBefore=\(otherAudioBefore) otherAfter=\(session.isOtherAudioPlaying)"
                )
            }
        }
    }

    /// The category, mode and options a capture records with, set only when they change.
    /// Setting them never activates the session: other apps keep playing untouched until
    /// `setActive(true)`.
    private func applyCaptureCategory(recordingFrom choice: MicrophoneChoice?) throws {
        // Warm readiness (`choice == nil`) and automatic/iOS dictation stay on the built-in mic
        // in `.measurement` with A2DP allowed and no hands-free options, so Spotify/Music keeps
        // playing in full stereo. Only an explicit Bluetooth microphone choice asks for HFP.
        let options = MicrophoneRoute.categoryOptions(allowingBluetooth: choice?.allowsBluetooth ?? false)
        let mode: AVAudioSession.Mode = .measurement
        if session.category != .playAndRecord || session.mode != mode
            || session.categoryOptions != options {
            do {
                try session.setCategory(.playAndRecord, mode: mode, options: options)
            } catch {
                // Build 45: only the explicit Bluetooth choice can get here with a fallback.
                guard let fallback = MicrophoneRoute.fallbackOptions(options) else { throw error }
                try session.setCategory(.playAndRecord, mode: mode, options: fallback)
            }
        }
        // Hex #3292: keep key haptics & system sounds active while recording/warm.
        if let avSession = session as? AVAudioSession {
            try? avSession.setAllowHapticsAndSystemSoundsDuringRecording(true)
        }
    }

    /// Zero-Friction cold start (1.0.2): with warm mode off, a tap's `setCategory` cost the
    /// first dictation tens of milliseconds. Done here ahead, in the foreground and while
    /// nothing holds the session, so the tap is left with `setActive(true)` and the recorder.
    /// Never activates the session, so no orange dot and nothing ducked or paused.
    ///
    /// Build 42: skipped while another app plays audio. Even an unchanged-looking `setCategory`
    /// beside running music made it stutter when Tell was opened; the tap then sets the
    /// category itself (`configureAudioSession`).
    func prepareColdCapture(microphone: MicrophoneChoice) {
        guard holders.isEmpty, !isKeepaliveRunning else { return }
        if session.isOtherAudioPlaying {
            KeyboardProbeLog.shared.write("cold capture not prepared: other audio playing")
            return
        }
        let started = DispatchTime.now().uptimeNanoseconds
        do {
            try applyCaptureCategory(recordingFrom: microphone)
        } catch {
            KeyboardProbeLog.shared.write("cold capture not prepared: \(error)")
            return
        }
        let micros = (DispatchTime.now().uptimeNanoseconds - started) / 1_000
        KeyboardProbeLog.shared.write("cold capture prepared in \(micros) µs (session stays inactive)")
    }

    /// An open microphone can pull AirPods over from the Mac or iPad they play from. iOS lists
    /// Bluetooth microphones only in a category that allows them, so that one is set for the look.
    func mayInvolveBluetooth() -> Bool {
        guard holders.isEmpty, !isKeepaliveRunning else { return false }
        // An existing Bluetooth output already answers the question. Probing for an
        // HFP input would temporarily change the category while music is playing.
        // The caller still checks for local playback before starting readiness.
        if session.playsOverBluetooth { return true }
        // Build 42: never switch the category while another app plays audio, not even for a
        // moment: that made the music stutter when Tell was opened. Only read the live route.
        if session.isOtherAudioPlaying {
            let ports = session.currentInputs.map(\.port)
            return ports.contains(.bluetoothHFP) || ports.contains(.bluetoothLE)
        }
        defer { try? applyCaptureCategory(recordingFrom: nil) }
        do {
            try applyCaptureCategory(recordingFrom: .bluetooth)
        } catch {
            return true
        }
        let ports = session.microphones.map(\.port)
        return ports.isEmpty || ports.contains(.bluetoothHFP) || ports.contains(.bluetoothLE)
            || session.playsOverBluetooth
    }

    /// Music playing from this iPhone through Bluetooth means the headphones are already
    /// here. The warm session records from the iPhone's microphone without hands-free and
    /// mixes (`MicrophoneRoute.keepalive`), so the music keeps playing over A2DP through it.
    func musicPlaysOverBluetoothHere() -> Bool {
        guard holders.isEmpty, !isKeepaliveRunning else { return false }
        return session.isOtherAudioPlaying && session.playsOverBluetooth
    }

    var isOtherAudioPlaying: Bool { session.isOtherAudioPlaying }

    /// Whether an `.oldDeviceUnavailable` route change actually removed an active input device.
    /// Disconnecting A2DP headphones while recording from the iPhone's built-in microphone leaves
    /// the built-in mic in both `previousInputs` and `currentInputs`, so active dictation keeps
    /// recording instead of being cut off mid-sentence.
    nonisolated static func didLoseAudioInput(
        previousInputs: [Microphone]?,
        currentInputs: [Microphone]
    ) -> Bool {
        guard let previousInputs else { return true }
        guard !previousInputs.isEmpty else { return false }
        return previousInputs.contains { previous in
            !currentInputs.contains { current in
                current.uid == previous.uid && current.port == previous.port
            }
        }
    }

    private func installNotifications() {
        let center = NotificationCenter.default

        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] notification in
                let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
                MainActor.assumeIsolated {
                    guard let self,
                          let typeRaw,
                          let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                        return
                    }
                    switch type {
                    case .began:
                        self.onSystemEvent?(.interruptionBegan)
                    case .ended:
                        let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw ?? 0)
                        self.onSystemEvent?(.interruptionEnded(shouldResume: options.contains(.shouldResume)))
                    @unknown default:
                        break
                    }
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] notification in
                let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let previousInputs = (notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription)?
                    .inputs
                    .map(Microphone.init)
                MainActor.assumeIsolated {
                    guard let self,
                          let reasonRaw,
                          let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else {
                        return
                    }
                    switch reason {
                    case .oldDeviceUnavailable:
                        let lostInput = Self.didLoseAudioInput(
                            previousInputs: previousInputs,
                            currentInputs: self.session.currentInputs
                        )
                        self.onSystemEvent?(.routeOldDeviceUnavailable(lostInput: lostInput))
                    case .newDeviceAvailable:
                        self.onSystemEvent?(.routeNewDeviceAvailable)
                    default:
                        break
                    }
                }
            }
        )

        observers.append(
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] notification in
                // Posted on the engine's own thread, where tearing it down would deadlock.
                guard let changed = (notification.object as? AVAudioEngine).map(ObjectIdentifier.init) else { return }
                Task { @MainActor in
                    guard let self, let engine = self.engine, ObjectIdentifier(engine) == changed else { return }
                    self.rebuildEngine()
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.engine = nil
                    self.onSystemEvent?(.mediaServicesReset)
                }
            }
        )
    }
}