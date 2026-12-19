import AVFAudio
import Speech
import UIKit
import XCTest
@testable import Tell

private final class FakeAudioSession: AudioSessionControlling {
    enum Call: Equatable {
        case category(AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)
        case preferredInput(AVAudioSession.Port?)
        case active(Bool, AVAudioSession.SetActiveOptions)
    }

    var calls: [Call] = []
    var isOtherAudioPlaying = false
    private(set) var category = AVAudioSession.Category.soloAmbient
    private(set) var mode = AVAudioSession.Mode.default
    private(set) var categoryOptions: AVAudioSession.CategoryOptions = []
    /// What iOS offers: Bluetooth hands-free inputs only in a category that allows them.
    var connected: [Microphone] = []
    var playsOverBluetooth = false
    var failsCategory = false
    private var allowsBluetooth = false

    var microphones: [Microphone] {
        connected.filter { allowsBluetooth || ($0.port != .bluetoothHFP && $0.port != .bluetoothLE) }
    }

    var currentInputs: [Microphone] {
        microphones
    }

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {
        if failsCategory { throw CocoaError(.userCancelled) }
        calls.append(.category(category, mode, options))
        self.category = category
        self.mode = mode
        // iOS adds the active mode's implicit options: `.voiceChat` records
        // Bluetooth hands-free itself, whether or not it was asked for.
        let implicit: AVAudioSession.CategoryOptions = mode == .voiceChat ? [.allowBluetoothHFP] : []
        categoryOptions = options.union(implicit)
        allowsBluetooth = categoryOptions.contains(.allowBluetoothHFP)
    }

    func prefer(_ microphone: Microphone?) throws {
        calls.append(.preferredInput(microphone?.port))
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        calls.append(.active(active, options))
    }
}

let iPhoneMic = Microphone(uid: "Built-In Microphone", name: "iPhone Microphone", port: .builtInMic)
let airPods = Microphone(uid: "A0:B1:C2:D3:E4:F5-tsco", name: "AirPods Pro", port: .bluetoothHFP)
let bluetoothCar = Microphone(uid: "10:20:30:40:50:60-tsco", name: "My Car", port: .bluetoothHFP)
let carPlay = Microphone(uid: "CarPlay-mic", name: "CarPlay", port: .carAudio)
let wiredHeadset = Microphone(uid: "Wired Headset Microphone", name: "Headset Microphone", port: .headsetMic)

@MainActor
final class AudioSessionSetupTests: XCTestCase {
    /// A recorder that stopped, or failed to start, outlives the capture that dropped it,
    /// so callbacks its audio queue already fetched still find it; then it goes.
    func testARetiredRecorderOutlivesItsTeardownWhileItsQueueCanCallBack() async throws {
        let retired = RetiredRecorders()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("retired-\(UUID().uuidString)")
            .appendingPathExtension("wav")
        weak var released: AVAudioRecorder?
        try autoreleasepool {
            let recorder = try AVAudioRecorder(
                url: url,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 16_000,
                    AVNumberOfChannelsKey: 1,
                ]
            )
            released = recorder
            recorder.stop()
            retired.hold(recorder, for: .milliseconds(200))
        }
        XCTAssertNotNil(released, "held past its owner")
        XCTAssertEqual(retired.count, 1)

        try await waitUntil(seconds: 0.7) { retired.count == 0 && released == nil }
        XCTAssertNil(released, "and let go after the hold")
        XCTAssertEqual(retired.count, 0)
        try? FileManager.default.removeItem(at: url)
    }

    /// Voice isolation stays off in Tell (D-020): even with an older build's stored switch on,
    /// the session records in `.measurement` with today's options, never `.voiceChat`, which
    /// put Bluetooth headphones into call quality.
    func testVoiceIsolationStaysOffAndRecordsInMeasurementMode() throws {
        let suite = "hex.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(VoiceIsolationSettings(defaults: defaults).isEnabled)
        defaults.set(true, forKey: VoiceIsolationSettings.enabledKey)
        let settings = VoiceIsolationSettings(defaults: defaults)
        XCTAssertFalse(settings.isEnabled)

        let session = FakeAudioSession()
        try SystemAudioManager(session: session, voiceIsolation: settings)
            .configureAudioSession(recordingFrom: .automatic)
        XCTAssertEqual(session.mode, .measurement)
        XCTAssertEqual(
            session.calls.first,
            .category(.playAndRecord, .measurement, [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker])
        )
    }

    /// Build 36: the warm session must keep AirPods in full A2DP stereo (`.measurement`,
    /// `.mixWithOthers`, `.allowBluetoothA2DP`, no hands-free option, no `.voiceChat`) and
    /// re-assert the iPhone's built-in microphone after activation. Its hardware tap is short
    /// enough to start and stop a dictation without a long buffer tail.
    func testWarmSessionKeepsStereoA2DPAndUsesAShortHardwareTap() throws {
        let session = FakeAudioSession()
        session.connected = [iPhoneMic, airPods]
        session.playsOverBluetooth = true
        session.isOtherAudioPlaying = true
        try SystemAudioManager(session: session).configureAudioSession(recordingFrom: nil)

        guard case .category(let category, let mode, let options)? = session.calls.first else {
            return XCTFail("the category is set first")
        }
        XCTAssertEqual(category, .playAndRecord)
        XCTAssertEqual(mode, .measurement)
        XCTAssertNotEqual(mode, .voiceChat)
        XCTAssertEqual(options, [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker])
        XCTAssertTrue(options.contains(.mixWithOthers))
        XCTAssertTrue(options.contains(.allowBluetoothA2DP))
        XCTAssertFalse(options.contains(.allowBluetoothHFP), "warm session never requests hands-free call audio")
        XCTAssertEqual(session.calls, [
            .category(.playAndRecord, .measurement, [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker]),
            .preferredInput(.builtInMic),
            .active(true, []),
            .preferredInput(.builtInMic)
        ])
        XCTAssertLessThanOrEqual(SystemAudioManager.hardwareTapBufferFrames, 1_024)
        XCTAssertGreaterThanOrEqual(SystemAudioManager.hardwareTapBufferFrames, 512)
    }

    func testRecordingMixesWithOtherAppsAudioWhateverTheMicrophone() throws {
        let choices: [MicrophoneChoice?] = [nil] + MicrophoneChoice.allCases.map { $0 }
        for choice in choices {
            let session = FakeAudioSession()
            let audio = SystemAudioManager(session: session)
            try audio.configureAudioSession(recordingFrom: choice)

            guard case .category(let category, let mode, let options)? = session.calls.first else {
                return XCTFail("the category is set first")
            }
            XCTAssertEqual(category, .playAndRecord)
            XCTAssertEqual(mode, .measurement)
            XCTAssertTrue(options.contains(.mixWithOthers), "never interrupts another app's video or music")
            XCTAssertFalse(options.contains(.duckOthers), "D-004: never ducks music")
            XCTAssertTrue(options.contains(.allowBluetoothA2DP))
            XCTAssertEqual(
                options.contains(.allowBluetoothHFP), choice == .bluetooth,
                "Bluetooth hands-free microphones only for a dictation with Bluetooth chosen, never the keepalive"
            )
            XCTAssertEqual(session.calls[1], .preferredInput(nil))
            XCTAssertEqual(session.calls[2], .active(true, []))
            XCTAssertEqual(session.calls[3], .preferredInput(nil), "chosen input re-asserted after activation")
        }
    }

    func testBluetoothOutputNeedsNoHandsFreeProbeBeforeReadiness() throws {
        for playing in [true, false] {
            let session = FakeAudioSession()
            session.connected = [iPhoneMic, airPods]
            session.playsOverBluetooth = true
            session.isOtherAudioPlaying = playing
            let audio = SystemAudioManager(session: session)
            XCTAssertTrue(audio.mayInvolveBluetooth())
            XCTAssertEqual(audio.musicPlaysOverBluetoothHere(), playing)
            XCTAssertEqual(session.calls, [], "Discovering the current output must not change its category")
            if playing {
                try audio.configureAudioSession(recordingFrom: nil)
                XCTAssertEqual(session.calls, [
                    .category(.playAndRecord, .measurement, [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker]),
                    .preferredInput(.builtInMic), .active(true, []), .preferredInput(.builtInMic)
                ])
            }
        }
    }

    func testBluetoothIsFoundWithoutActivatingAndUnknownCountsAsBluetooth() {
        func look(_ inputs: [Microphone], playing: Bool = false, fails: Bool = false) -> Bool {
            let session = FakeAudioSession()
            session.connected = inputs
            session.playsOverBluetooth = playing
            session.failsCategory = fails
            let found = SystemAudioManager(session: session).mayInvolveBluetooth()
            XCTAssertFalse(session.calls.contains { if case .active = $0 { true } else { false } })
            XCTAssertFalse(session.categoryOptions.contains(.allowBluetoothHFP), "set back after the look")
            return found
        }
        XCTAssertFalse(look([iPhoneMic]))
        XCTAssertFalse(look([iPhoneMic, wiredHeadset]))
        XCTAssertTrue(look([iPhoneMic, airPods]))
        XCTAssertTrue(look([iPhoneMic], playing: true), "headphones without a microphone")
        XCTAssertTrue(look([]), "iOS names no microphone")
        XCTAssertTrue(look([iPhoneMic], fails: true))
    }

    /// Build 42: while another app plays audio, neither the Bluetooth look nor the cold-start
    /// preparation touches the category or activates the session: 0 setCategory/setActive.
    func testOtherAudioPlayingNeverChangesTheSessionWhenTellOpens() {
        for inputs in [[iPhoneMic], [iPhoneMic, airPods], []] {
            let session = FakeAudioSession()
            session.connected = inputs
            session.isOtherAudioPlaying = true
            let audio = SystemAudioManager(session: session)
            XCTAssertTrue(audio.isOtherAudioPlaying)
            _ = audio.mayInvolveBluetooth()
            audio.prepareColdCapture(microphone: .automatic)
            audio.prepareColdCapture(microphone: .bluetooth)
            XCTAssertEqual(session.calls, [], "inputs \(inputs.map(\.name))")
            XCTAssertFalse(session.categoryOptions.contains(.allowBluetoothHFP))
        }
    }

    func testMusicOverBluetoothHereNeedsBothMusicAndABluetoothOutput() {
        func here(music: Bool, bluetooth: Bool) -> Bool {
            let session = FakeAudioSession()
            session.connected = [iPhoneMic, airPods]
            session.isOtherAudioPlaying = music
            session.playsOverBluetooth = bluetooth
            let found = SystemAudioManager(session: session).musicPlaysOverBluetoothHere()
            XCTAssertTrue(session.calls.isEmpty, "only reads, never changes or activates the session")
            return found
        }
        XCTAssertTrue(here(music: true, bluetooth: true))
        XCTAssertFalse(here(music: true, bluetooth: false), "music on the speaker: AirPods may be elsewhere")
        XCTAssertFalse(here(music: false, bluetooth: true), "connected but silent: may belong to the Mac")
        XCTAssertFalse(here(music: false, bluetooth: false))
    }

    func testTheSessionPrefersTheChosenInputAndTheKeepaliveTheIPhones() throws {
        let cases: [(MicrophoneChoice?, [Microphone], AVAudioSession.Port)] = [
            (.automatic, [iPhoneMic, carPlay], .carAudio),
            (.iPhone, [iPhoneMic, carPlay], .builtInMic),
            (.bluetooth, [iPhoneMic, airPods], .bluetoothHFP),
            (.automatic, [iPhoneMic, airPods], .builtInMic),
            // A warm session between dictations never holds the car or headset in call audio.
            (nil, [iPhoneMic, carPlay], .builtInMic),
            (nil, [iPhoneMic, airPods], .builtInMic),
        ]
        for (choice, connected, port) in cases {
            let session = FakeAudioSession()
            session.connected = connected
            try SystemAudioManager(session: session).configureAudioSession(recordingFrom: choice)
            XCTAssertEqual(session.calls[1], .preferredInput(port), "\(String(describing: choice)) with \(connected.map(\.name)) before activation")
            XCTAssertEqual(session.calls[2], .active(true, []))
            XCTAssertEqual(session.calls[3], .preferredInput(port), "\(String(describing: choice)) with \(connected.map(\.name)) after activation")
        }
    }

    func testMusicFadeCanOverlapOnlyAfterTheCategoryWasAccepted() throws {
        let session = FakeAudioSession()
        var moments: [[FakeAudioSession.Call]] = []
        for (playing, mixed) in [(false, false), (true, true)] {
            _ = try TellAudio.musicStateIfNeeded(session, otherAudio: playing, mixed: mixed) {
                moments.append(session.calls)
            }
        }
        session.failsCategory = true
        XCTAssertThrowsError(try TellAudio.musicStateIfNeeded(session, otherAudio: true) {
            moments.append(session.calls)
        })
        XCTAssertTrue(moments.isEmpty)
        session.failsCategory = false
        XCTAssertEqual(try TellAudio.musicStateIfNeeded(session, otherAudio: true) {
            moments.append(session.calls)
        }, .interruptedByUs)
        XCTAssertEqual(moments, [[.category(.playback, .default, [])]])
        XCTAssertEqual(session.calls.last, .active(true, []))
    }

    func testReclaimFailureStillNotifiesTheInterruptedPlayer() {
        let session = FakeAudioSession()
        session.failsCategory = true
        XCTAssertThrowsError(try TellAudio.release(session, musicState: .interruptedByUs))
        XCTAssertEqual(session.calls, [.active(false, .notifyOthersOnDeactivation)])
    }

    func testTheKeyboardAsksAudioItsCaptureStoppedToResume() throws {
        let session = FakeAudioSession()
        XCTAssertTrue(try InterruptedAudio.askToResume(session))
        XCTAssertEqual(session.calls, [
            .category(.playback, .default, []),
            .active(true, []),
            .active(false, .notifyOthersOnDeactivation),
        ])
    }
}

extension AudioSessionSetupTests {
    func testAudioSessionOwnerReleasesOnEarlyFailAndSeparatesWebCloseFromTimeout() throws {
        let owner = TellAudioSessionOwner()

        // 1. Early failure on capture c1 releases immediately without getting blocked by stale flags
        owner.beginCapture(captureID: "c1", otherAudio: true)
        let earlyAction = owner.requestRelease(captureID: "c1", waitForWebClose: false, reason: "failed")
        XCTAssertEqual(earlyAction, .releaseNow(captureID: "c1", reason: "failed"))

        // A web close releases immediately and exactly once, even if a timeout is queued.
        owner.beginCapture(captureID: "c2", otherAudio: true)
        let waitAction = owner.requestRelease(captureID: "c2", waitForWebClose: true, reason: "stopped")
        guard case .awaitWebClose(let waitedID, let token) = waitAction else {
            return XCTFail("Expected awaitWebClose, got \(waitAction)")
        }
        XCTAssertEqual(waitedID, "c2")
        XCTAssertEqual(owner.requestRelease(captureID: "c2", waitForWebClose: true, reason: "cancelled"), .none)
        XCTAssertEqual(owner.webAudioClosed(captureID: "c2"), .releaseNow(captureID: "c2", reason: "web-closed"))
        XCTAssertEqual(owner.webAudioClosed(captureID: "c2"), .none)
        XCTAssertEqual(owner.fallbackTimeout(captureID: "c2", token: token), .none)
        XCTAssertEqual(owner.requestRelease(captureID: "c2", waitForWebClose: false, reason: "hide"), .none)

        // A rapid restart inherits the pending interruption. The old close and timeout are stale.
        owner.beginCapture(captureID: "c3", otherAudio: true)
        let wait3 = owner.requestRelease(captureID: "c3", waitForWebClose: true, reason: "stopped")
        guard case .awaitWebClose(_, let token3) = wait3 else { return XCTFail() }

        owner.beginCapture(captureID: "c4", otherAudio: false)
        XCTAssertEqual(owner.fallbackTimeout(captureID: "c3", token: token3), .none, "Old capture timeout must NEVER touch newer capture")
        XCTAssertEqual(owner.webAudioClosed(captureID: "c3"), .none, "Old capture close must NEVER touch newer capture")
        XCTAssertEqual(
            owner.requestRelease(captureID: "c4", waitForWebClose: false, reason: "c4-done"),
            .releaseNow(captureID: "c4", reason: "c4-done"),
            "Carried interrupted-audio state must still resume music when c4 finishes"
        )
    }

    func testNoPlayerAndSupersededKeyboardCannotNotifyAndMissingCloseTimesOutOnce() {
        let owner = TellAudioSessionOwner()
        owner.beginCapture(captureID: "silent", otherAudio: false)
        XCTAssertEqual(owner.requestRelease(captureID: "silent", waitForWebClose: true, reason: "stop"), .none)
        owner.beginCapture(captureID: "playing", otherAudio: true)
        XCTAssertEqual(owner.requestRelease(captureID: "silent", waitForWebClose: false, reason: "hide"), .none)
        guard case .awaitWebClose(_, let token) = owner.requestRelease(
            captureID: "playing", waitForWebClose: true, reason: "cancelled"
        ) else { return XCTFail("wait for WebKit after cancel") }
        XCTAssertEqual(owner.fallbackTimeout(captureID: "playing", token: token),
                       .releaseNow(captureID: "playing", reason: "web-close-timeout"))
        XCTAssertEqual(owner.webAudioClosed(captureID: "playing"), .none)
        XCTAssertEqual(owner.fallbackTimeout(captureID: "playing", token: token), .none)
    }
}

/// The keyboard keeps the microphone open after a dictation only when the person chose
/// Sofortstart, the strip can say so, and nothing it would disturb is in play.
final class KeyboardMicHoldTests: XCTestCase {
    private let open = KeyboardMicHold.Conditions(
        instantStart: true, shown: true, startedOverOtherAudio: false, bluetooth: false, lowPower: false
    )

    func testWebKitAudioAtHandoffIsNotANewPlayer() {
        var monitor = KeyboardMicHold.PlaybackMonitor()
        XCTAssertFalse(monitor.started(during: 100, playing: true))
        XCTAssertFalse(monitor.started(during: 100, playing: true))
        XCTAssertFalse(monitor.started(during: 100, playing: false))
        XCTAssertTrue(monitor.started(during: 100, playing: true))
        XCTAssertFalse(monitor.started(during: 100, playing: false))
        XCTAssertFalse(monitor.started(during: 200, playing: true))
    }

    /// Second dictation within the 60 s: iOS reads WebKit's held capture as other audio. Taken
    /// for music, the keyboard claimed playback ahead of WebKit and refused the next hold.
    func testSecondDictationFromAHeldMicrophoneIsNotStartedOverMusic() throws {
        XCTAssertFalse(KeyboardMicHold.otherAudioAtStart(playing: true, holdingMicrophone: true))
        XCTAssertTrue(KeyboardMicHold.otherAudioAtStart(playing: true, holdingMicrophone: false))
        XCTAssertFalse(KeyboardMicHold.otherAudioAtStart(playing: false, holdingMicrophone: true))

        let session = WarmStartSession()
        session.isOtherAudioPlaying = true
        let other = KeyboardMicHold.otherAudioAtStart(playing: session.isOtherAudioPlaying, holdingMicrophone: true)
        XCTAssertFalse(try TellAudio.takePlaybackIfNeeded(session, otherAudio: other))
        XCTAssertEqual(session.calls, [], "no playback claim, no fade wait ahead of WebKit")
        var second = open
        second.startedOverOtherAudio = other
        XCTAssertNil(KeyboardMicHold.refusal(second), "the third dictation gets the hold again")
    }

    func testHoldsByDefaultWithAShownStripAndNothingToDisturb() {
        XCTAssertNil(KeyboardMicHold.refusal(open))
        var off = open
        off.instantStart = false
        XCTAssertNil(KeyboardMicHold.refusal(off), "the 60 s hold is on by default even without Sofortstart")
        var hidden = open
        hidden.shown = false
        XCTAssertNotNil(KeyboardMicHold.refusal(hidden))
        var music = open
        music.startedOverOtherAudio = true
        XCTAssertEqual(KeyboardMicHold.refusal(music), "other audio was playing")
        var headphones = open
        headphones.bluetooth = true
        XCTAssertEqual(KeyboardMicHold.refusal(headphones), "Bluetooth route")
        var saving = open
        saving.lowPower = true
        XCTAssertEqual(KeyboardMicHold.refusal(saving), "Low Power Mode")
        XCTAssertEqual(KeyboardMicHold.seconds, 60)
    }

    func testBluetoothOnEitherSideOfTheRouteCounts() {
        func route(out: String, in input: String?) -> TellAudioRoute {
            TellAudioRoute(
                category: "", mode: "", options: [],
                outputs: [.init(type: out, name: "o")],
                inputs: input.map { [.init(type: $0, name: "i")] } ?? []
            )
        }
        XCTAssertTrue(KeyboardMicHold.involvesBluetooth(route(out: AVAudioSession.Port.bluetoothA2DP.rawValue, in: nil)))
        XCTAssertTrue(KeyboardMicHold.involvesBluetooth(route(out: AVAudioSession.Port.builtInSpeaker.rawValue, in: AVAudioSession.Port.bluetoothHFP.rawValue)))
        XCTAssertTrue(KeyboardMicHold.involvesBluetooth(route(out: AVAudioSession.Port.bluetoothLE.rawValue, in: nil)))
        XCTAssertFalse(KeyboardMicHold.involvesBluetooth(route(out: AVAudioSession.Port.builtInSpeaker.rawValue, in: AVAudioSession.Port.builtInMic.rawValue)))
        XCTAssertFalse(KeyboardMicHold.involvesBluetooth(route(out: AVAudioSession.Port.headphones.rawValue, in: AVAudioSession.Port.headsetMic.rawValue)))
    }

    /// Race 1: Capture B starts before Capture A released its music ownership. The owner
    /// inherits the pause; B must carry that flag into startedOverOtherAudio so it never keeps
    /// the microphone open for 60 s while the interrupted music stays paused.
    func testInheritedMusicInterruptionRefusesTheSixtySecondMicHold() {
        let owner = TellAudioSessionOwner()
        XCTAssertFalse(owner.beginCapture(captureID: "A", otherAudio: true))
        XCTAssertTrue(owner.inheritsOtherAudio())
        XCTAssertTrue(owner.beginCapture(captureID: "B", otherAudio: false), "B inherits A's held playback")
        let quiet = TellAudioRoute(
            category: "AVAudioSessionCategoryPlayAndRecord", mode: "", options: [],
            outputs: [.init(type: AVAudioSession.Port.builtInSpeaker.rawValue, name: "speaker")],
            inputs: [.init(type: AVAudioSession.Port.builtInMic.rawValue, name: "mic")]
        )
        let conditions = KeyboardMicHold.conditions(
            instantStart: true,
            shown: true,
            startedOverOtherAudio: true,
            bluetoothAtStart: false,
            routeAtEnd: quiet,
            lowPower: false
        )
        XCTAssertEqual(KeyboardMicHold.refusal(conditions), "other audio was playing")
        XCTAssertEqual(
            owner.requestRelease(captureID: "B", waitForWebClose: false, reason: "done"),
            .releaseNow(captureID: "B", reason: "done"),
            "B still releases the inherited music interruption"
        )
    }

    /// Race 2: Bluetooth connects or the route becomes unknown DURING the dictation. The
    /// end-of-capture route check must refuse the 60 s microphone hold, not only the start check.
    func testBluetoothOrUnknownRouteAtDictationEndRefusesTheMicHold() {
        func route(out: String, in input: String) -> TellAudioRoute {
            TellAudioRoute(
                category: "AVAudioSessionCategoryPlayAndRecord", mode: "", options: [],
                outputs: [.init(type: out, name: "o")],
                inputs: [.init(type: input, name: "i")]
            )
        }
        let quiet = route(out: AVAudioSession.Port.builtInSpeaker.rawValue, in: AVAudioSession.Port.builtInMic.rawValue)
        let bluetooth = route(out: AVAudioSession.Port.bluetoothA2DP.rawValue, in: AVAudioSession.Port.builtInMic.rawValue)
        let atStart = KeyboardMicHold.conditions(
            instantStart: true, shown: true, startedOverOtherAudio: false,
            bluetoothAtStart: false, routeAtEnd: quiet, lowPower: false
        )
        XCTAssertNil(KeyboardMicHold.refusal(atStart))
        let connectedDuring = KeyboardMicHold.conditions(
            instantStart: true, shown: true, startedOverOtherAudio: false,
            bluetoothAtStart: false, routeAtEnd: bluetooth, lowPower: false
        )
        XCTAssertEqual(KeyboardMicHold.refusal(connectedDuring), "Bluetooth route")
        let unknownDuring = KeyboardMicHold.conditions(
            instantStart: true, shown: true, startedOverOtherAudio: false,
            bluetoothAtStart: false, routeAtEnd: nil, lowPower: false
        )
        XCTAssertEqual(KeyboardMicHold.refusal(unknownDuring), "audio route unknown")
        let emptyRoute = TellAudioRoute(category: "AVAudioSessionCategoryPlayAndRecord", mode: "", options: [], outputs: [], inputs: [])
        let emptyDuring = KeyboardMicHold.conditions(
            instantStart: true, shown: true, startedOverOtherAudio: false,
            bluetoothAtStart: false, routeAtEnd: emptyRoute, lowPower: false
        )
        XCTAssertEqual(KeyboardMicHold.refusal(emptyDuring), "audio route unknown")
    }

    func testSecondsLeftRoundUpAndEndAtZero() {
        XCTAssertEqual(KeyboardMicHold.secondsLeft(until: 100, now: 40.2), 60)
        XCTAssertEqual(KeyboardMicHold.secondsLeft(until: 100, now: 99.9), 1)
        XCTAssertNil(KeyboardMicHold.secondsLeft(until: 100, now: 100))
        XCTAssertNil(KeyboardMicHold.secondsLeft(until: nil, now: 0))
    }
}

/// Media capture permission must never be granted to an arbitrary origin/frame or without a
/// requested dictation capture.
final class KeyboardCaptureSecurityTests: XCTestCase {
    func testGrantsOnlyOwnCaptureOriginMainFrameAndRequestedCapture() {
        XCTAssertTrue(KeyboardCaptureSecurity.allowsMediaCapture(
            isMicrophone: true, scheme: "https", host: "keyboard.hex.local", port: 0,
            frameIsMainFrame: true, captureRequested: true
        ))
        XCTAssertTrue(KeyboardCaptureSecurity.allowsMediaCapture(
            isMicrophone: true, scheme: "https", host: "KEYBOARD.HEX.LOCAL", port: 443,
            frameIsMainFrame: true, captureRequested: true
        ))
        XCTAssertFalse(KeyboardCaptureSecurity.allowsMediaCapture(
            isMicrophone: false, scheme: "https", host: "keyboard.hex.local", port: 443,
            frameIsMainFrame: true, captureRequested: true
        ))
        XCTAssertFalse(KeyboardCaptureSecurity.allowsMediaCapture(
            isMicrophone: true, scheme: "https", host: "evil.example", port: 443,
            frameIsMainFrame: true, captureRequested: true
        ))
        XCTAssertFalse(KeyboardCaptureSecurity.allowsMediaCapture(
            isMicrophone: true, scheme: "http", host: "keyboard.hex.local", port: 80,
            frameIsMainFrame: true, captureRequested: true
        ))
        XCTAssertFalse(KeyboardCaptureSecurity.allowsMediaCapture(
            isMicrophone: true, scheme: "https", host: "keyboard.hex.local", port: 8443,
            frameIsMainFrame: true, captureRequested: true
        ))
        XCTAssertFalse(KeyboardCaptureSecurity.allowsMediaCapture(
            isMicrophone: true, scheme: "https", host: "keyboard.hex.local", port: 443,
            frameIsMainFrame: false, captureRequested: true
        ))
        XCTAssertFalse(KeyboardCaptureSecurity.allowsMediaCapture(
            isMicrophone: true, scheme: "https", host: "keyboard.hex.local", port: 443,
            frameIsMainFrame: true, captureRequested: false
        ))
        XCTAssertFalse(KeyboardCaptureSecurity.isOwnOrigin(
            scheme: "https", host: "keyboard.hex.local.evil", port: 443
        ))
    }
}


extension AudioSessionSetupTests {
    /// Build 37: the three music states are explicit. A mixed (warm/stereo) capture never claims
    /// playback or sends a resume notification; a cold WebKit capture owns the interruption and
    /// hands it back with `.notifyOthersOnDeactivation`.
    func testMusicStatesSeparateMixedWarmCaptureFromInterruptedColdCapture() throws {
        let session = FakeAudioSession()
        session.isOtherAudioPlaying = true

        XCTAssertEqual(try TellAudio.musicStateIfNeeded(session, otherAudio: true, mixed: true), .mixed)
        XCTAssertTrue(session.calls.isEmpty, "warm/stereo mixing must not touch or interrupt the player")
        XCTAssertEqual(try TellAudio.musicStateIfNeeded(session, otherAudio: false), .none)
        XCTAssertTrue(session.calls.isEmpty)

        XCTAssertEqual(try TellAudio.musicStateIfNeeded(session, otherAudio: true), .interruptedByUs)
        XCTAssertEqual(session.calls, [
            .category(.playback, .default, []),
            .active(true, []),
        ])
        XCTAssertEqual(try TellAudio.release(session, musicState: .mixed), .nothing)
        XCTAssertEqual(session.calls.count, 2, "mixed release sends no notification")

        session.calls.removeAll()
        session.isOtherAudioPlaying = false
        XCTAssertEqual(try TellAudio.release(session, musicState: .interruptedByUs), .askedToResume)
        XCTAssertEqual(session.calls, [
            .category(.playback, .default, []),
            .active(true, []),
            .active(false, .notifyOthersOnDeactivation),
        ])
    }

    func testOwnerKeepsMixedCapturesOutOfInterruptionAndReleasesInterruptedOnesImmediately() {
        let owner = TellAudioSessionOwner()
        owner.beginCapture(captureID: "warm", musicState: .mixed)
        XCTAssertEqual(owner.musicState, .mixed)
        XCTAssertFalse(owner.inheritsOtherAudio())
        XCTAssertEqual(owner.requestRelease(captureID: "warm", waitForWebClose: false, reason: "stop"), .none)

        owner.beginCapture(captureID: "cold", musicState: .interruptedByUs)
        XCTAssertEqual(owner.musicState, .interruptedByUs)
        XCTAssertEqual(
            owner.requestRelease(captureID: "cold", waitForWebClose: false, reason: "stopped"),
            .releaseNow(captureID: "cold", reason: "stopped"),
            "cold stop releases without waiting for the page or a timeout"
        )
        XCTAssertEqual(owner.musicState, .none)
    }

    func testWarmStereoSessionIsMixedAndNeverInterrupted() throws {
        let session = FakeAudioSession()
        session.isOtherAudioPlaying = true
        let audio = SystemAudioManager(session: session)
        XCTAssertEqual(audio.musicState, .none)
        try audio.configureAudioSession(recordingFrom: nil)
        XCTAssertEqual(audio.musicState, .mixed)
        XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
        audio.deactivateSession()
        XCTAssertEqual(audio.musicState, .none)
    }
}

extension AudioSessionSetupTests {
    /// Build 37 / test46: the cold stop path waits for `.audioClosed`. If mediaserverd still
    /// reports WebKit's teardown as other audio on the first release attempt, one delayed retry
    /// activates playback and sends `.notifyOthersOnDeactivation` once the flag clears.
    func testColdStopWaitsForAudioClosedAndRetriesAfterWebKitTeardown() throws {
        XCTAssertEqual(TellAudio.webCloseFallbackDelay, 0.45)
        XCTAssertEqual(TellAudio.releaseRetryDelay, 0.12)

        let owner = TellAudioSessionOwner()
        owner.beginCapture(captureID: "cold", musicState: .interruptedByUs)
        let waiting = owner.requestRelease(captureID: "cold", waitForWebClose: true, reason: "stopped")
        guard case .awaitWebClose(let waitedID, let token) = waiting else {
            return XCTFail("Expected awaitWebClose, got \(waiting)")
        }
        XCTAssertEqual(waitedID, "cold")

        // `.audioClosed` releases at once and fences the fallback timer.
        XCTAssertEqual(
            owner.webAudioClosed(captureID: "cold"),
            .releaseNow(captureID: "cold", reason: "web-closed")
        )
        XCTAssertEqual(owner.fallbackTimeout(captureID: "cold", token: token), .none)

        let session = FakeAudioSession()
        session.isOtherAudioPlaying = true
        XCTAssertEqual(try TellAudio.release(session, musicState: .interruptedByUs), .nothing)
        XCTAssertEqual(
            session.calls,
            [.active(false, .notifyOthersOnDeactivation)],
            "WebKit's lingering session makes the first attempt skip playback activation"
        )

        // WebKit's session finishes tearing down; the delayed retry takes playback and notifies.
        session.calls.removeAll()
        session.isOtherAudioPlaying = false
        XCTAssertEqual(
            owner.retryRelease(captureID: "cold", reason: "stopped-retry"),
            .releaseNow(captureID: "cold", reason: "stopped-retry")
        )
        XCTAssertEqual(try TellAudio.release(session, musicState: .interruptedByUs), .askedToResume)
        XCTAssertEqual(session.calls, [
            .category(.playback, .default, []),
            .active(true, []),
            .active(false, .notifyOthersOnDeactivation),
        ])
        XCTAssertEqual(owner.retryRelease(captureID: "cold", reason: "again"), .none)
    }

    /// A new capture started before the retry timer fires cancels the old retry cleanly, even
    /// if the new capture has already released by then.
    func testNewCaptureCancelsOldReleaseRetry() {
        let owner = TellAudioSessionOwner()
        owner.beginCapture(captureID: "old", musicState: .interruptedByUs)
        let waiting = owner.requestRelease(captureID: "old", waitForWebClose: true, reason: "stopped")
        guard case .awaitWebClose(_, let oldToken) = waiting else {
            return XCTFail("Expected awaitWebClose, got \(waiting)")
        }
        XCTAssertEqual(owner.webAudioClosed(captureID: "old"),
                       .releaseNow(captureID: "old", reason: "web-closed"))

        owner.beginCapture(captureID: "new", musicState: .interruptedByUs)
        XCTAssertEqual(owner.retryRelease(captureID: "old", reason: "old-retry"), .none)
        XCTAssertEqual(owner.fallbackTimeout(captureID: "old", token: oldToken), .none)
        XCTAssertEqual(owner.musicState, .interruptedByUs)

        XCTAssertEqual(
            owner.requestRelease(captureID: "new", waitForWebClose: false, reason: "new-done"),
            .releaseNow(captureID: "new", reason: "new-done")
        )
        XCTAssertEqual(
            owner.retryRelease(captureID: "old", reason: "old-retry"),
            .none,
            "the old retry stays fenced after the newer capture also released"
        )
        XCTAssertEqual(
            owner.retryRelease(captureID: "new", reason: "new-retry"),
            .releaseNow(captureID: "new", reason: "new-retry")
        )
        XCTAssertEqual(owner.retryRelease(captureID: "new", reason: "new-retry-again"), .none)
    }

    /// Warm/stereo `.mixed` never claims playback, never asks for `.playback` and never retries.
    func testMixedWarmReleaseNeverRequestsPlayback() throws {
        let session = FakeAudioSession()
        session.isOtherAudioPlaying = true
        XCTAssertEqual(try TellAudio.release(session, musicState: .mixed), .nothing)
        XCTAssertTrue(session.calls.isEmpty, "mixed release sends no category change or notification")
        XCTAssertFalse(session.calls.contains { call in
            if case .category(let category, _, _) = call { return category == .playback }
            return false
        })

        let owner = TellAudioSessionOwner()
        owner.beginCapture(captureID: "warm", musicState: .mixed)
        XCTAssertEqual(owner.musicState, .mixed)
        XCTAssertEqual(owner.requestRelease(captureID: "warm", waitForWebClose: true, reason: "stopped"), .none)
        XCTAssertEqual(owner.retryRelease(captureID: "warm", reason: "warm-retry"), .none)
        XCTAssertTrue(session.calls.isEmpty)
    }
}
