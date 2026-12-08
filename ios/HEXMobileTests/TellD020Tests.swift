import AppIntents
import AVFAudio
import CoreML
import TellCore
import XCTest
@testable import Tell

// MARK: - Fakes

private final class D020Session: AudioSessionControlling {
    enum Call: Equatable {
        case category(AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)
        case active(Bool, AVAudioSession.SetActiveOptions)
    }

    var calls: [Call] = []
    var isOtherAudioPlaying = false
    private(set) var category = AVAudioSession.Category.soloAmbient
    private(set) var mode = AVAudioSession.Mode.default
    private(set) var categoryOptions: AVAudioSession.CategoryOptions = []
    var microphones: [Microphone] { [] }
    var currentInputs: [Microphone] { [] }

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
        calls.append(.category(category, mode, options))
        self.category = category
        self.mode = mode
        categoryOptions = options
    }

    func prefer(_ microphone: Microphone?) throws {}

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        calls.append(.active(active, options))
    }
}

@MainActor
private final class D020Capture: ActiveAudioCapture {
    let url: URL
    var isRecording = true
    var currentTime: TimeInterval = 2

    init(url: URL) { self.url = url }

    func normalizedPowerLevel() -> Float { 0.5 }
    func stop() { isRecording = false }
}

@MainActor
private final class D020Audio: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var keepaliveStarts = 0
    /// The permission prompt doesn't answer until `answerPermission`.
    var holdsPermission = false
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    func requestPermission() async -> Bool {
        guard holdsPermission else { return true }
        return await withCheckedContinuation { waiting.append($0) }
    }

    func answerPermission() {
        let pending = waiting
        waiting.removeAll()
        pending.forEach { $0.resume(returning: true) }
    }

    func startKeepalive() throws {
        keepaliveStarts += 1
        isKeepaliveRunning = true
    }

    func stopKeepalive() { isKeepaliveRunning = false }
    func deactivateSession() { isKeepaliveRunning = false }

    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        isKeepaliveRunning = false
        return D020Capture(url: url)
    }
}

private actor D020Transcriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .appleSpeech
    let languageName = "Deutsch"

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {}
    func transcribe(_ audioURL: URL) async throws -> String { "hallo welt" }
}

@MainActor
private final class D020Device {
    var reading = TellWarmTelemetry.Reading(battery: 0.80, charging: false, footprintMB: 100)
    var monitoring = false

    var device: TellWarmTelemetry.Device {
        TellWarmTelemetry.Device(
            setBatteryMonitoring: { [unowned self] on in
                let was = monitoring
                monitoring = on
                return was
            },
            read: { [unowned self] in reading }
        )
    }
}

/// Counts the "words" (tone bursts) in each piece, numbering them across pieces in order: a
/// word cut in two would come back twice, a lost one never.
private actor BurstTranscriber {
    private var next = 1
    private(set) var calls = 0
    var failOnCall: Int?

    func failOn(_ call: Int) { failOnCall = call }

    func transcribe(_ url: URL) throws -> String {
        calls += 1
        if calls == failOnCall { throw CocoaError(.fileReadCorruptFile) }
        let samples = try WavReader.read(url.path).samples
        let count = Self.bursts(in: samples)
        let words = (0..<count).map { "w\(next + $0)" }
        next += count
        return words.joined(separator: " ")
    }

    static func bursts(in samples: [Int16]) -> Int {
        var count = 0
        var inWord = false
        for f in 0..<(samples.count / 160) {
            var sum: Float = 0
            for i in (f * 160)..<((f + 1) * 160) {
                let v = Float(samples[i]) / 32_768
                sum += v * v
            }
            let loud = (sum / 160).squareRoot() > 0.02
            if loud, !inWord { count += 1 }
            inWord = loud
        }
        return count
    }
}

/// Synthetic speech at 16 kHz: words are 0.35 s tones with 0.12 s gaps, phrases end in a
/// 1 s pause; a faint noise floor throughout.
private func syntheticSpeech(phrases: [Int]) -> (samples: [Int16], words: Int) {
    var samples: [Int16] = []
    var seed: UInt32 = 7
    func noise() -> Int16 {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return Int16(Int(seed >> 24) - 128) / 4
    }
    func silence(_ seconds: Double) {
        for _ in 0..<Int(seconds * 16_000) { samples.append(noise()) }
    }
    func word() {
        for i in 0..<Int(0.35 * 16_000) {
            samples.append(Int16(sin(Double(i) * 2 * .pi * 220 / 16_000) * 0.3 * 32_767))
        }
    }
    for (p, count) in phrases.enumerated() {
        for w in 0..<count {
            word()
            if w < count - 1 { silence(0.12) }
        }
        if p < phrases.count - 1 { silence(1.0) }
    }
    return (samples, phrases.reduce(0, +))
}

// MARK: - Tests

@MainActor
final class TellD020Tests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "tell.d020.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func settle() async throws {
        for _ in 0..<8 { try await Task.sleep(for: .milliseconds(25)) }
    }

    private var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        let url = iosRoot.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("sources not reachable from the simulator here: \(path)")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: P0 TellAudio Stage 2

    func testStageTwoInterruptsPlayingAudioWithANonMixablePlaybackSessionAndHandsItBack() throws {
        let session = D020Session()
        session.isOtherAudioPlaying = true
        XCTAssertTrue(try TellAudio.interruptOtherAudio(session))
        XCTAssertEqual(session.calls, [
            .category(.playback, .default, []),
            .active(true, []),
        ])
        guard case .category(_, _, let options) = session.calls[0] else { return XCTFail() }
        XCTAssertFalse(options.contains(.mixWithOthers), "non-mixable: iOS takes Tell for the interrupter")

        session.calls.removeAll()
        session.isOtherAudioPlaying = false
        XCTAssertEqual(try TellAudio.release(session, interrupted: true, playingAtStart: true), .deactivated)
        XCTAssertEqual(session.calls, [
            .category(.playback, .default, []),
            .active(true, []),
            .active(false, .notifyOthersOnDeactivation),
        ])
        XCTAssertEqual(TellAudio.resumeDelay, 0.5)

        // If other audio already resumed on its own, release leaves it untouched.
        session.calls.removeAll()
        session.isOtherAudioPlaying = true
        XCTAssertEqual(try TellAudio.release(session, interrupted: true, playingAtStart: true), .nothing)
        XCTAssertTrue(session.calls.isEmpty)
    }

    func testStageTwoLeavesTheSessionAloneWhenNothingPlays() throws {
        let session = D020Session()
        XCTAssertFalse(try TellAudio.interruptOtherAudio(session))
        XCTAssertEqual(try TellAudio.release(session, interrupted: false, playingAtStart: false), .nothing)
        XCTAssertTrue(session.calls.isEmpty, "nothing playing: not a single session call")

        // Without Stage 2 (it failed), a player that stopped is still asked to resume.
        let stopped = D020Session()
        XCTAssertEqual(try TellAudio.release(stopped, interrupted: false, playingAtStart: true), .askedToResume)
        XCTAssertEqual(stopped.calls.last, .active(false, .notifyOthersOnDeactivation))
        // One that kept playing is left as it is.
        let playing = D020Session()
        playing.isOtherAudioPlaying = true
        XCTAssertEqual(try TellAudio.release(playing, interrupted: false, playingAtStart: true), .nothing)
        XCTAssertTrue(playing.calls.isEmpty)
    }

    func testRouteLineNamesCategoryModeOptionsOutputsAndInputs() {
        let route = TellAudioRoute(
            category: AVAudioSession.Category.playAndRecord.rawValue,
            mode: AVAudioSession.Mode.measurement.rawValue,
            options: [.mixWithOthers, .allowBluetoothA2DP],
            outputs: [.init(type: AVAudioSession.Port.bluetoothA2DP.rawValue, name: "AirPods Pro")],
            inputs: [.init(type: AVAudioSession.Port.builtInMic.rawValue, name: "iPhone Mikrofon")]
        )
        XCTAssertEqual(
            route.line("during"),
            "audio route during: PlayAndRecord/Measurement [mix,bluetoothA2DP] out: BluetoothA2DPOutput \"AirPods Pro\" in: MicrophoneBuiltIn \"iPhone Mikrofon\""
        )
        let empty = TellAudioRoute(category: "AVAudioSessionCategorySoloAmbient", mode: "AVAudioSessionModeDefault", options: [], outputs: [], inputs: [])
        XCTAssertEqual(empty.line("after"), "audio route after: SoloAmbient/Default [] out: none in: none")
    }

    func testWarmAudioGraphAndTouchDownGuard() throws {
        let audio = try source("HEXMobile/AudioBackend.swift")
        XCTAssertTrue(audio.contains("mixer.outputVolume = 0"))
        XCTAssertTrue(audio.contains("engine.connect(mixer, to: engine.outputNode, format: nil)"))
        let keyboard = try source("HEXKeyboard/KeyboardLocalDictation.swift")
        let guardStart = try XCTUnwrap(keyboard.range(of: "local capture skipped: warm session is active"))
        let interruption = try XCTUnwrap(keyboard.range(of: "TellAudio.interruptOtherAudio(session)"))
        XCTAssertLessThan(guardStart.lowerBound, interruption.lowerBound)
        let controller = try source("HEXKeyboard/KeyboardViewController.swift")
        XCTAssertTrue(controller.contains("armWarmDictation(pressedAt: time)"))
        XCTAssertTrue(controller.contains("if armed == nil { bridge.send(.start"))
        XCTAssertTrue(controller.contains("bridge.send(.cancel, jobID: jobID)"))
    }

    func testTheKeyboardWiresStageTwoAndLogsTheRouteBeforeDuringAndAfter() throws {
        let keyboard = try source("HEXKeyboard/KeyboardLocalDictation.swift")
        XCTAssertTrue(keyboard.contains("TellAudio.interruptOtherAudio(session)"))
        XCTAssertTrue(keyboard.contains("TellAudio.release(session, interrupted: interrupted"))
        for stage in ["\"before\"", "\"during\"", "\"after\""] {
            XCTAssertTrue(keyboard.contains(".line(\(stage))"), stage)
        }
        XCTAssertFalse(keyboard.contains("notified deactivation"), "the dead else branch is gone")
        // Stage 2 runs before WebKit starts the capture.
        let stage2 = try XCTUnwrap(keyboard.range(of: "TellAudio.interruptOtherAudio(session)"))
        let start = try XCTUnwrap(keyboard.range(of: "capture.start(\n"))
        XCTAssertLessThan(stage2.lowerBound, start.lowerBound)
    }

    // MARK: P0 #2526

    func testGermanWithTheKeyboardsOwnModelStaysInTheKeyboard() {
        LanguageSettings(defaults: defaults).markKeyboardNeedsHex()
        let keyboard = KeyboardSelfDictation(defaults: defaults)
        XCTAssertNil(
            keyboard.handoffReason(osMajorVersion: 26, includeRecentHandoff: false, ownSpeechModel: { true }),
            "Apple's model missing doesn't send German to Tell while the keyboard has Parakeet Ultra"
        )
        XCTAssertEqual(
            keyboard.handoffReason(osMajorVersion: 26, includeRecentHandoff: false, ownSpeechModel: { false }),
            .speechModel
        )
        // Without an injected answer it reads the App Group: nothing loaded there, so Tell.
        XCTAssertEqual(keyboard.handoffReason(osMajorVersion: 26, includeRecentHandoff: false), .speechModel)
        // Nothing marked: the model isn't even asked.
        LanguageSettings(defaults: defaults).clearKeyboardNeedsHex()
        XCTAssertNil(keyboard.handoffReason(osMajorVersion: 26, includeRecentHandoff: false, ownSpeechModel: {
            XCTFail("read only when Apple's model is missing")
            return false
        }))
    }

    func testOwnSpeechModelMeansThePlannedModelIsLoadedInTheKeyboard() {
        let german = KeyboardParakeetPlan.multilingual(language: "de-DE", downloaded: true, fitsKeyboardLimit: true)
        XCTAssertTrue(KeyboardSelfDictation.hasOwnSpeechModel(plan: german, state: .ready, stateIsMultilingual: true))
        XCTAssertFalse(KeyboardSelfDictation.hasOwnSpeechModel(plan: german, state: .preparing, stateIsMultilingual: true),
                       "still loading: the keyboard falls back to Apple's recognition")
        XCTAssertFalse(KeyboardSelfDictation.hasOwnSpeechModel(plan: german, state: .ready, stateIsMultilingual: false),
                       "V2 loaded, Ultra planned")
        XCTAssertFalse(KeyboardSelfDictation.hasOwnSpeechModel(
            plan: .multilingual(language: "de-DE", downloaded: false, fitsKeyboardLimit: true), state: .ready, stateIsMultilingual: true
        ))
        XCTAssertFalse(KeyboardSelfDictation.hasOwnSpeechModel(plan: .notEnglish, state: .ready, stateIsMultilingual: false))
        XCTAssertTrue(KeyboardSelfDictation.hasOwnSpeechModel(plan: .readyV2(language: "en-US"), state: .ready, stateIsMultilingual: false))
    }

    // MARK: P1 Warm session

    func testWarmSessionDurations() {
        XCTAssertEqual(WarmSessionDuration.allCases, [.off, .fifteenMinutes, .sixtyMinutes, .focus])
        for duration in WarmSessionDuration.allCases {
            if let seconds = duration.seconds {
                XCTAssertEqual(duration.expiry(from: 1_000), 1_000 + seconds)
            } else {
                XCTAssertEqual(duration.expiry(from: 1_000), duration.isFocus ? 87_400 : nil)
            }
        }
        XCTAssertEqual(WarmSessionDuration.fifteenMinutes.seconds, 900)
    }

    private func makeController(
        audio: D020Audio,
        now: @escaping () -> TimeInterval,
        device: D020Device
    ) -> DictationController {
        let transcriber = D020Transcriber()
        return DictationController(
            audio: audio,
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            now: now,
            autoPrepareOnInit: false,
            warmTelemetry: TellWarmTelemetry(
                device: device.device,
                now: { Date(timeIntervalSince1970: now()) },
                store: defaults,
                log: { _ in }
            )
        )
    }

    func testEveryFinishedDictationGivesTheWarmSessionItsFullTimeAgain() async throws {
        var now = 10_000.0
        let audio = D020Audio()
        let device = D020Device()
        let controller = makeController(audio: audio, now: { now }, device: device)
        controller.prepareModel()
        try await settle()
        XCTAssertEqual(controller.phase, .ready)

        controller.setWarmDuration(.fifteenMinutes)
        controller.toggleWarmSession()
        try await settle()
        XCTAssertTrue(controller.keyboardSessionEnabled)
        XCTAssertEqual(controller.warmSession.expiresAt, now + 15 * 60)
        XCTAssertTrue(device.monitoring, "battery monitoring on while warm")

        now += 600
        controller.startRecording()
        try await settle()
        XCTAssertEqual(controller.phase, .recording)
        now += 30
        controller.finishRecording()
        try await settle()
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(controller.transcript.isEmpty, false)
        XCTAssertEqual(controller.warmSession.expiresAt, now + 15 * 60, "a finished dictation starts the time again")

        controller.setWarmDuration(.sixtyMinutes)
        XCTAssertEqual(controller.warmSession.expiresAt, now + 3600, "selected longer warm window")

        device.reading = .init(battery: 0.79, charging: false, footprintMB: 120)
        now += 1_200
        controller.endWarmSession()
        XCTAssertFalse(device.monitoring, "battery monitoring back as it was")
        let last = try XCTUnwrap(TellWarmTelemetry.lastSummary(in: defaults))
        XCTAssertEqual(last.dictations, 1)
        XCTAssertEqual(last.ramEndMB, 120)
    }

    /// Hex #3259: ending a warm session while its start still waits on the microphone
    /// permission left a stray keepalive running (or the session stuck opening).
    func testEndingAWarmSessionWhileItOpensLeavesNoKeepaliveBehind() async throws {
        let audio = D020Audio()
        let controller = makeController(audio: audio, now: { 20_000 }, device: D020Device())
        controller.prepareModel()
        try await settle()
        XCTAssertEqual(controller.phase, .ready)

        audio.holdsPermission = true
        controller.setWarmDuration(.fifteenMinutes)
        controller.toggleWarmSession()
        try await settle()
        XCTAssertEqual(controller.phase, .requestingPermission, "opening")

        controller.endWarmSession()
        XCTAssertEqual(controller.phase, .ready, "not stuck opening")
        audio.answerPermission()
        try await settle()

        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertEqual(audio.keepaliveStarts, 0)
        XCTAssertFalse(audio.isKeepaliveRunning)
        XCTAssertEqual(controller.phase, .ready)
    }

    func testAutoWarmStartsOnForegroundWhenPermittedAndRespectsManualTurnOff() async throws {
        var now = 30_000.0
        var micGranted = false
        let audio = D020Audio()
        let device = D020Device()
        let controller = makeController(audio: audio, now: { now }, device: device)
        controller.microphonePermissionGranted = { micGranted }
        controller.setWarmDuration(.fifteenMinutes)
        controller.prepareModel()
        try await settle()
        XCTAssertEqual(controller.phase, .ready)

        // Without granted mic permission, opening Tell never starts keepalive or prompts.
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertEqual(audio.keepaliveStarts, 0)

        // Once mic permission is granted, opening Tell warms automatically.
        micGranted = true
        controller.appBecameActive()
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertEqual(audio.keepaliveStarts, 1)
        XCTAssertEqual(controller.warmSession.expiresAt, now + 900)

        // Explicitly turning warm off in foreground is respected until next background -> foreground.
        controller.endWarmSession()
        XCTAssertEqual(controller.warmSession, .cold)
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertEqual(audio.keepaliveStarts, 1)

        // After leaving to background and returning, auto-warm activates cleanly again.
        controller.appMovedToBackground()
        now += 60
        controller.appBecameActive()
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertEqual(audio.keepaliveStarts, 2)

        // When warmDuration is .off, opening Tell stays cold.
        controller.selectWarmDuration(.off)
        controller.appMovedToBackground()
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession, .cold)
        _ = device
    }

    func testLockScreenCapsWarmExpiryToFiveMinutesAndProtectsActiveMeetings() async throws {
        let now = 40_000.0
        let audio = D020Audio()
        let device = D020Device()
        let controller = makeController(audio: audio, now: { now }, device: device)
        controller.microphonePermissionGranted = { true }
        controller.setWarmDuration(.sixtyMinutes)
        controller.prepareModel()
        try await settle()
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession.expiresAt, now + 3600)

        // Locking with an active meeting leaves expiry untouched.
        var meetingActive = true
        controller.isMeetingRecording = { meetingActive }
        controller.deviceDidLock()
        XCTAssertEqual(controller.warmSession.expiresAt, now + 3600)

        // Locking without a meeting caps remaining warm time to 5 minutes.
        controller.deviceDidUnlock()
        meetingActive = false
        controller.deviceDidLock()
        XCTAssertEqual(controller.warmSession.expiresAt, now + DictationController.lockedWarmCapSeconds)

        // Focus mode restores full expiry on unlock if still warm.
        controller.setWarmDuration(.focus)
        controller.deviceDidLock()
        XCTAssertEqual(controller.warmSession.expiresAt, now + DictationController.lockedWarmCapSeconds)
        controller.deviceDidUnlock()
        XCTAssertGreaterThan(controller.warmSession.expiresAt, now + 23 * 3600)
        controller.endWarmSession()
        _ = device
    }

    func testTheWarmIntentStartsInTheBackgroundAndHasAControl() throws {
        XCTAssertTrue((WarmHexKeyboardIntent() as Any) is any AudioRecordingIntent)
        XCTAssertTrue((WarmHexKeyboardIntent() as Any) is any LiveActivityIntent)
        if #available(iOS 26.0, *) {
            XCTAssertEqual(WarmHexKeyboardIntent.supportedModes, .background)
        }
        XCTAssertEqual(WarmHexKeyboardIntent.title.key, "Tell bereit halten")
        let bundle = try source("HEXWidgets/HEXWidgetsBundle.swift")
        XCTAssertTrue(bundle.contains("TellWarmControl()"))
    }

    // MARK: P1 #2574

    func testParakeetUltraSurvivesAnAppUpdate() throws {
        // Where it lives: the App Group's Application Support, never the app bundle, Caches or tmp.
        let path = SpeechModelStore.parakeetUltra.path
        XCTAssertTrue(path.contains("Application Support/SpeechModels"), path)
        XCTAssertFalse(path.hasPrefix(Bundle.main.bundlePath))
        XCTAssertFalse(path.contains("/Caches/") || path.contains("/tmp/"))
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        XCTAssertFalse(SpeechModelStore.parakeetUltraFolder.contains(build), "the folder is named for the model, not the build")

        // A complete download stays complete: only sizes and the marker count, no version.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("d020-ultra-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = [ParakeetUltraModel.File(path: "Encoder.mlmodelc/weight.bin", size: 4, sha256: "")]
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("Encoder.mlmodelc"), withIntermediateDirectories: true)
        try Data([1, 2, 3, 4]).write(to: directory.appendingPathComponent(files[0].path))
        SpeechModelStore.markComplete(directory)
        XCTAssertTrue(ParakeetUltraModel.isDownloaded(in: directory, files: files))
        XCTAssertFalse(ParakeetUltraModel.removeUnlessComplete(from: directory, files: files), "kept")
        XCTAssertTrue(SpeechModelStore.isComplete(directory))

        // Core ML's compile record follows iOS, not Tell's build.
        let record = ParakeetCompileRecord(key: "d020.ultra", defaults: defaults, system: "Version 26.2")
        record.markCurrent()
        XCTAssertTrue(ParakeetCompileRecord(key: "d020.ultra", defaults: defaults, system: "Version 26.2").isCurrent)
        // A load set aside in build 15 gets another try in build 16, no new download.
        ParakeetLoadGuard(model: "d020", defaults: defaults, build: "15").setAside()
        XCTAssertTrue(ParakeetLoadGuard(model: "d020", defaults: defaults, build: "15").lastLoadWasInterrupted)
        XCTAssertFalse(ParakeetLoadGuard(model: "d020", defaults: defaults, build: "16").lastLoadWasInterrupted)
        XCTAssertTrue(ParakeetUltraModel.isDownloaded(in: directory, files: files))
    }

    // MARK: P2 #3132

    func testTheCapturePageStartsAndStopsFaster() throws {
        let page = try source("HEXKeyboard/KeyboardWebCapture.swift")
        XCTAssertTrue(page.contains("static let processorFrames = 1_024"))
        XCTAssertTrue(page.contains("createScriptProcessor(\\(KeyboardWebCapture.processorFrames), 1, 1)"))
        XCTAssertFalse(page.contains("createScriptProcessor(4096"))
        // Device list cached, dropped when a device comes or goes, listed again once labelled.
        XCTAssertTrue(page.contains("addEventListener(\"devicechange\", () => { inputsCache = null; })"))
        XCTAssertTrue(page.contains("if (inputsCache && !fresh) return inputsCache;"))
        XCTAssertTrue(page.contains("chosenMicrophone(label, builtIn, true)"))
        // Stop never waits on the context's teardown.
        XCTAssertFalse(page.contains("await ctx.close()"))
        XCTAssertTrue(page.contains("closing.close()"))
    }

    // MARK: P2 #2924

    func testCoreMLCompilesOnlyInTheApp() async throws {
        XCTAssertFalse(CoreMLCompileGuard.isAppExtension, "tests run in the app")
        XCTAssertTrue(CoreMLCompileGuard.mayCompile(inExtension: false))
        XCTAssertFalse(CoreMLCompileGuard.mayCompile(inExtension: true))
        do {
            _ = try await CoreMLCompileGuard.compile(URL(fileURLWithPath: "/nonexistent.mlpackage"), inExtension: true)
            XCTFail("compiled in an extension")
        } catch let failure as CoreMLCompileGuard.Failure {
            XCTAssertEqual(failure, .compileInExtension)
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("d020-coreml-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let compiled = root.appendingPathComponent("Encoder.mlmodelc")
        let package = root.appendingPathComponent("Encoder.mlpackage")
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        XCTAssertFalse(CoreMLCompileGuard.isCompiled(compiled), "no coremldata.bin yet")
        try Data().write(to: compiled.appendingPathComponent("coremldata.bin"))
        XCTAssertTrue(CoreMLCompileGuard.isCompiled(compiled))
        XCTAssertFalse(CoreMLCompileGuard.isCompiled(package))
        XCTAssertThrowsError(try CoreMLCompileGuard.loadCompiled(package, configuration: MLModelConfiguration())) { error in
            XCTAssertEqual(error as? CoreMLCompileGuard.Failure, .notCompiled("Encoder.mlpackage"))
        }

        // The keyboard loads models only through the guard and never compiles one.
        let parakeet = try source("HEXKeyboard/KeyboardParakeet.swift")
        XCTAssertTrue(parakeet.contains("CoreMLCompileGuard.loadCompiled("))
        let keyboardFolder = iosRoot.appendingPathComponent("HEXKeyboard")
        let keyboardFiles = (FileManager.default.enumerator(at: keyboardFolder, includingPropertiesForKeys: nil)?.allObjects ?? [])
            .compactMap { $0 as? URL }
        for url in keyboardFiles where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains("compileModel("), url.lastPathComponent)
            XCTAssertFalse(text.contains("MLModel(contentsOf"), url.lastPathComponent)
        }
    }

    // MARK: P2 Turbo

    func testPauseCutsLandInPausesAndNeverSplitAWord() {
        let speech = syntheticSpeech(phrases: [12, 12, 12, 12, 12, 12, 100])
        let chunker = TellPauseChunker()
        let cuts = chunker.cuts(over: speech.samples)
        XCTAssertGreaterThanOrEqual(cuts.count, 3, "pauses and the long run without one are cut")
        var start = 0
        for cut in cuts {
            XCTAssertGreaterThanOrEqual(Double(cut - start) / 16_000, chunker.minSegment, "no piece under 8 s")
            // The cut sample sits in silence.
            let around = speech.samples[max(0, cut - 80)..<min(speech.samples.count, cut + 80)]
            XCTAssertLessThan(around.map { abs(Int($0)) }.max() ?? 0, 600, "cut at \(cut) in silence")
            start = cut
        }
        var bursts = 0
        var previous = 0
        for cut in cuts + [speech.samples.count] {
            bursts += BurstTranscriber.bursts(in: Array(speech.samples[previous..<cut]))
            previous = cut
        }
        XCTAssertEqual(bursts, speech.words, "every word in exactly one piece")
        XCTAssertTrue(chunker.cuts(over: syntheticSpeech(phrases: [10]).samples).isEmpty, "short dictations stay one pass")
    }

    func testTurboStitchesPiecesWithoutDuplicateOrDroppedWords() async throws {
        let speech = syntheticSpeech(phrases: [12, 12, 12, 12, 12])
        let transcriber = BurstTranscriber()
        let turbo = TellPauseTurbo(source: nil) { url in try await transcriber.transcribe(url) }
        var offset = 0
        while offset < speech.samples.count {
            let end = min(speech.samples.count, offset + 16_000)
            turbo.ingest(Array(speech.samples[offset..<end]))
            offset = end
        }
        XCTAssertGreaterThan(turbo.piecesStarted, 0, "pieces went out while recording")
        let text = await turbo.finish()
        XCTAssertEqual(text, (1...speech.words).map { "w\($0)" }.joined(separator: " "))
    }

    func testTurboFallsBackToOnePassWhenAPieceFailsOrNothingWasCut() async throws {
        let speech = syntheticSpeech(phrases: [12, 12, 12])
        let failing = BurstTranscriber()
        await failing.failOn(1)
        let turbo = TellPauseTurbo(source: nil) { url in try await failing.transcribe(url) }
        turbo.ingest(speech.samples)
        let failed = await turbo.finish()
        XCTAssertNil(failed, "a failed piece means the whole recording in one pass")

        let short = TellPauseTurbo(source: nil) { _ in "x" }
        short.ingest(syntheticSpeech(phrases: [8]).samples)
        let none = await short.finish()
        XCTAssertNil(none, "nothing cut: one pass as before")
    }

    func testTurboRunsOnlyInTheAppWithParakeetAndWhenTurnedOn() {
        XCTAssertTrue(TellPauseTurbo.isAllowed(engine: .parakeetUltra, enabled: true, inExtension: false))
        XCTAssertTrue(TellPauseTurbo.isAllowed(engine: .parakeetV2, enabled: true, inExtension: false))
        XCTAssertFalse(TellPauseTurbo.isAllowed(engine: .parakeetUltra, enabled: true, inExtension: true), "never in the keyboard")
        XCTAssertFalse(TellPauseTurbo.isAllowed(engine: .parakeetUltra, enabled: false, inExtension: false))
        XCTAssertFalse(TellPauseTurbo.isAllowed(engine: .appleSpeech, enabled: true, inExtension: false))
        XCTAssertFalse(TellPauseTurboSettings(defaults: defaults).isEnabled, "off until bench/real says otherwise")
    }

    func testTheGrowingRecordingIsReadOnlyOnceAndPastAnyPaddingChunk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("d020-growing-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        // RIFF/WAVE, fmt, a FLLR padding chunk as AVAudioRecorder writes, then data with size 0.
        var head = WavWriter.data(samples: [], sampleRate: 16_000)
        let dataChunk = head.subdata(in: 36..<44)
        head = head.subdata(in: 0..<36)
        head.append(contentsOf: Array("FLLR".utf8))
        head.append(contentsOf: [8, 0, 0, 0])
        head.append(Data(count: 8))
        head.append(dataChunk)
        let first: [Int16] = [1, -2, 3, 300]
        try (head + first.withUnsafeBufferPointer { Data(buffer: $0) }).write(to: url)

        var reader = TellGrowingWAV()
        XCTAssertEqual(reader.readNew(from: url), first)
        XCTAssertEqual(reader.readNew(from: url), [], "nothing new")
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([5, 0, 6]))
        XCTAssertEqual(reader.readNew(from: url), [5], "an odd byte waits for its pair")
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        XCTAssertEqual(reader.readNew(from: url), [6])
    }

    // MARK: P1 telemetry

    func testTelemetryMeasuresBatteryPerHourAndRam() throws {
        var now = Date(timeIntervalSince1970: 1_000)
        let device = D020Device()
        device.monitoring = false
        var lines: [String] = []
        let telemetry = TellWarmTelemetry(device: device.device, now: { now }, store: defaults, log: { lines.append($0) })
        telemetry.begin()
        XCTAssertTrue(device.monitoring)

        now += 60
        device.reading = .init(battery: 0.79, charging: false, footprintMB: 150)
        telemetry.sample()
        telemetry.noteDictation()
        now += 3_540
        device.reading = .init(battery: 0.77, charging: false, footprintMB: 110)
        let summary = try XCTUnwrap(telemetry.end())
        XCTAssertFalse(device.monitoring, "restored")
        XCTAssertEqual(summary.minutes, 60, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(summary.percentPerHour), 3.0, accuracy: 0.01)
        XCTAssertEqual(summary.ramStartMB, 100)
        XCTAssertEqual(summary.ramPeakMB, 150)
        XCTAssertEqual(summary.ramEndMB, 110)
        XCTAssertEqual(summary.dictations, 1)
        XCTAssertEqual(lines.last, "warm session: 60.0 min, battery 80 % → 77 % (3.0 %/h), RAM 100.0/150.0/110.0 MB start/peak/end, 1 dictations")
        XCTAssertEqual(TellWarmTelemetry.lastSummary(in: defaults), summary)

        XCTAssertNil(TellWarmTelemetry.percentPerHour(from: 0.8, to: 0.79, seconds: 300), "too short for 1 % steps")
        XCTAssertNil(TellWarmTelemetry.percentPerHour(from: -1, to: -1, seconds: 3_600), "the simulator has no battery")
        XCTAssertEqual(try XCTUnwrap(TellWarmTelemetry.percentPerHour(from: 0.5, to: 0.45, seconds: 1_800)), 10, accuracy: 0.01)
    }

    func testTelemetryGivesNoRateWhilePluggedIn() throws {
        var now = Date(timeIntervalSince1970: 0)
        let device = D020Device()
        let telemetry = TellWarmTelemetry(device: device.device, now: { now }, store: defaults, log: { _ in })
        telemetry.begin()
        now += 120
        device.reading = .init(battery: 0.81, charging: true, footprintMB: 100)
        telemetry.sample()
        now += 3_600
        device.reading = .init(battery: 0.9, charging: false, footprintMB: 100)
        let summary = try XCTUnwrap(telemetry.end())
        XCTAssertFalse(summary.unplugged)
        XCTAssertNil(summary.percentPerHour)
        XCTAssertTrue(summary.line.contains("charging, no %/h"))
    }

    func testTheWarmRingBufferTakesHardwareBuffersWithoutChangingWhatItHolds() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        for i in 0..<4_800 {
            buffer.floatChannelData![0][i] = Float(sin(Double(i) * 0.05)) * 1.2
        }
        let fast = TellAudioRingBuffer(maxDurationSeconds: 0.25)
        let reference = TellAudioRingBuffer(maxDurationSeconds: 0.25)
        for _ in 0..<3 {
            fast.appendHardwareBuffer(buffer)
            reference.appendPCMBuffer(buffer)
        }
        XCTAssertEqual(fast.bufferedSampleCount, 4_000, "capped at 0.25 s")
        XCTAssertEqual(fast.snapshot(), reference.snapshot())
    }

    // MARK: P3

    func testWordsAreOnByDefaultAndAnExplicitOffStays() throws {
        XCTAssertTrue(CustomVocabularySettings(defaults: defaults).isEnabled)
        var glossary = TellGlossary()
        XCTAssertTrue(glossary.addTerm("Supabase"))
        TellGlossaryStore.mirrorToCustomVocabulary(glossary, defaults: defaults)
        XCTAssertEqual(CustomVocabularySettings(defaults: defaults).activeTerms, ["Supabase"])

        CustomVocabularySettings(defaults: defaults).isEnabled = false
        XCTAssertTrue(glossary.addTerm("FluidAudio"))
        TellGlossaryStore.mirrorToCustomVocabulary(glossary, defaults: defaults)
        XCTAssertFalse(CustomVocabularySettings(defaults: defaults).isEnabled, "turned off stays off")
        XCTAssertEqual(CustomVocabularySettings(defaults: defaults).terms, ["Supabase", "FluidAudio"])
    }

    func testVoiceIsolationIsAlwaysOffAndItsSwitchIsGone() throws {
        defaults.set(true, forKey: VoiceIsolationSettings.enabledKey)
        XCTAssertFalse(VoiceIsolationSettings(defaults: defaults).isEnabled)
        // Build 16 deleted the Labs page with all its switches; nothing links to it any more.
        let sheet = try source("HEXMobile/Tell/TellSettingsSheet.swift")
        XCTAssertFalse(FileManager.default.fileExists(atPath: iosRoot.appendingPathComponent("HEXMobile/Settings/ExperimentsSettingsPage.swift").path))
        XCTAssertFalse(sheet.contains("Voice isolation"))
        XCTAssertFalse(sheet.contains(".experiments"))
        XCTAssertFalse(SettingsPage.allCases.map(\.rawValue).contains("experiments"))
    }
}
