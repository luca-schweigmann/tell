import AVFAudio
import Foundation
import XCTest
@testable import Tell

/// Model-based test of a keyboard dictation's lifecycle. `KeyboardLocalDictation` itself needs
/// WebKit and lives only in the keyboard extension, so the reference model below mirrors its
/// session (armed → starting → recording → transcribing → finished, failed, idle) and lets the
/// real shared pieces decide everything that matters: `KeyboardViewModel` (stage from snapshot,
/// orphan dropping, route lock), `DictationRoute`, `TellAudioSessionOwner` (music ownership,
/// fenced release timers), `KeyboardMicHold` (60 s hold rules, new-playback monitor),
/// `KeyboardCaptureWatch` (stall and interruption watchdog), `KeyboardLocalCapturePhase`
/// (snapshot) and `SystemAudioManager` (opening Tell over music).
@MainActor
final class KeyboardDictationLifecycleMBTTests: XCTestCase {
    static let sequences = 240
    static let stepsPerSequence = 45
    static let baseSeed: UInt64 = 0x4C49_4645_4359_434C // "LIFECYCL"

    enum Event: String, CaseIterable {
        case touchDown, tap, abandon, start, firstAudio, stop, cancel, keyboardDismiss, keyboardKilled
        case musicOn, musicOff, bluetoothOn, bluetoothOff, memoryWarning, timeout, holdExpiry
        case transcriptionDone, webClosed, staleFallback, warmFlip, appOpen
    }

    // MARK: - Reference session

    private enum Session: Equatable {
        case idle
        case armed(job: String, frames: Int)
        case active(job: String, frames: Int)
        case transcribing(job: String, since: TimeInterval)
        case finished(job: String)
        case failed(until: TimeInterval)

        var job: String? {
            switch self {
            case .armed(let job, _), .active(let job, _), .transcribing(let job, _), .finished(let job): job
            case .idle, .failed: nil
            }
        }
    }

    private final class Fake: AudioSessionControlling {
        var calls: [String] = []
        var isOtherAudioPlaying = false
        var playsOverBluetooth = false
        var connected: [Microphone] = []
        private(set) var category = AVAudioSession.Category.soloAmbient
        private(set) var mode = AVAudioSession.Mode.default
        private(set) var categoryOptions: AVAudioSession.CategoryOptions = []
        var microphones: [Microphone] { connected }
        var currentInputs: [Microphone] { connected }
        func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
            calls.append("category")
            self.category = category
            self.mode = mode
            categoryOptions = options
        }
        func prefer(_ microphone: Microphone?) throws { calls.append("prefer") }
        func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws { calls.append("active(\(active))") }
    }

    private struct World {
        var session = Session.idle
        var now: TimeInterval = 50_000
        var jobs = 0
        var music = false
        var bluetooth = false
        var warm = false
        var keyboardShown = true
        /// What the capture said at its start (`startAudio`): over other audio (or inherited), Bluetooth.
        var startedOverOtherAudio = false
        var bluetoothAtStart = false
        var watch: KeyboardCaptureWatch?
        var startedAt: TimeInterval = 0
        var holdUntil: TimeInterval?
        var holdMonitor = KeyboardMicHold.PlaybackMonitor()
        var musicAtHoldStart = false
        /// Audio frames each job captured, and the jobs whose audio is kept (text, held draft or
        /// queued recording) or that the person cancelled on purpose.
        var captured: [String: Int] = [:]
        var kept: Set<String> = []
        var cancelledByUser: Set<String> = []
        /// Owner bookkeeping: the capture the owner tracks and the fallback timers in flight.
        var ownerCapture: String?
        var fallbacks: [(job: String, token: UInt64)] = []
        var lastSnapshot = KeyboardSnapshot.offline
        var pressedRoute: DictationRoute?
    }

    private func route(bluetooth: Bool) -> TellAudioRoute {
        TellAudioRoute(
            category: "AVAudioSessionCategoryPlayAndRecord", mode: "", options: [],
            outputs: [.init(type: bluetooth ? AVAudioSession.Port.bluetoothA2DP.rawValue : AVAudioSession.Port.builtInSpeaker.rawValue, name: "out")],
            inputs: [.init(type: AVAudioSession.Port.builtInMic.rawValue, name: "mic")]
        )
    }

    private func phase(_ w: World) -> KeyboardLocalCapturePhase {
        switch w.session {
        case .idle: .idle
        case .armed(let job, _): .armed(jobID: job)
        case .active(let job, let frames): frames > 0 ? .recording(jobID: job, startedAt: w.startedAt) : .starting(jobID: job)
        case .transcribing(let job, _): .transcribing(jobID: job)
        case .finished(let job): .finished(jobID: job, result: KeyboardResult(id: "result-\(job)", transcript: "Text \(job)"))
        case .failed(let until): .failed(message: "Mikrofon", until: until)
        }
    }

    // MARK: - Transitions (mirroring KeyboardLocalDictation)

    private func beginJob(_ w: inout World, owner: TellAudioSessionOwner, armed: Bool) {
        w.jobs += 1
        let job = "job-\(w.jobs)"
        let holding = KeyboardMicHold.secondsLeft(until: w.holdUntil, now: w.now) != nil
        let otherAudio = KeyboardMicHold.otherAudioAtStart(playing: w.music, holdingMicrophone: holding)
        let inherited = owner.inheritsOtherAudio()
        owner.beginCapture(captureID: job, otherAudio: otherAudio)
        w.ownerCapture = job
        // A new capture takes over the held microphone.
        w.holdUntil = nil
        w.startedOverOtherAudio = otherAudio || inherited
        w.bluetoothAtStart = w.bluetooth
        w.watch = KeyboardCaptureWatch(startedAt: w.now)
        w.captured[job] = 0
        w.session = armed ? .armed(job: job, frames: 0) : .active(job: job, frames: 0)
    }

    private func release(_ w: inout World, owner: TellAudioSessionOwner, job: String, waitForWebClose: Bool, reason: String) {
        let action = waitForWebClose
            ? owner.beginWebAudioClose(captureID: job, reason: reason)
            : owner.requestRelease(captureID: job, waitForWebClose: false, reason: reason)
        switch action {
        case .awaitWebClose(let id, let token): w.fallbacks.append((id, token))
        case .releaseNow, .none: if w.ownerCapture == job { w.ownerCapture = nil }
        }
    }

    /// The capture stops with its audio: transcription follows, the microphone may be held.
    private func finishRecording(_ w: inout World, owner: TellAudioSessionOwner, job: String, held: Bool) {
        let conditions = KeyboardMicHold.conditions(
            instantStart: true, shown: w.keyboardShown && held,
            startedOverOtherAudio: w.startedOverOtherAudio, bluetoothAtStart: w.bluetoothAtStart,
            routeAtEnd: route(bluetooth: w.bluetooth), lowPower: false,
            interrupted: w.watch?.wasInterrupted ?? false
        )
        let holds = KeyboardMicHold.refusal(conditions) == nil
        if holds {
            w.holdUntil = w.now + KeyboardMicHold.seconds
            w.holdMonitor = KeyboardMicHold.PlaybackMonitor()
            w.musicAtHoldStart = w.music
        }
        release(&w, owner: owner, job: job, waitForWebClose: !holds, reason: "stopped")
        w.session = .transcribing(job: job, since: w.now)
        w.watch = nil
    }

    private func endQuietly(_ w: inout World, owner: TellAudioSessionOwner, job: String) {
        release(&w, owner: owner, job: job, waitForWebClose: false, reason: "quiet")
        w.session = .idle
        w.watch = nil
    }

    private func apply(_ event: Event, _ w: inout World, owner: TellAudioSessionOwner, model: KeyboardViewModel,
                       rng: inout XorShift64, violations: inout [String]) -> String? {
        switch event {
        case .touchDown:
            switch w.session {
            case .idle, .finished, .failed: break
            default: return nil
            }
            model.lockRouteForPress()
            w.pressedRoute = model.route
            guard model.route == .inKeyboard else { return "touchDown(\(model.route))" }
            beginJob(&w, owner: owner, armed: true)
        case .tap:
            guard case .armed(let job, let frames) = w.session else { return nil }
            w.session = .active(job: job, frames: frames)
            if frames > 0 { w.startedAt = w.now }
            model.unlockRouteAfterPress()
            w.pressedRoute = nil
        case .abandon:
            // A slide to the menu: the touch was never a dictation.
            guard case .armed(let job, let frames) = w.session else { return nil }
            if frames > 0 { w.cancelledByUser.insert(job) }
            endQuietly(&w, owner: owner, job: job)
            model.unlockRouteAfterPress()
            w.pressedRoute = nil
        case .start:
            switch w.session {
            case .idle, .finished, .failed: break
            default: return nil
            }
            guard model.route == .inKeyboard else { return "start(\(model.route))" }
            beginJob(&w, owner: owner, armed: false)
        case .firstAudio:
            switch w.session {
            case .armed(let job, let frames):
                w.session = .armed(job: job, frames: frames + 1)
                w.captured[job, default: 0] += 1
            case .active(let job, let frames):
                if frames == 0 { w.startedAt = w.now }
                w.session = .active(job: job, frames: frames + 1)
                w.captured[job, default: 0] += 1
            default: return nil
            }
            w.watch?.heardAudio(at: w.now)
        case .stop:
            guard case .active(let job, let frames) = w.session else { return nil }
            if frames == 0 {
                endQuietly(&w, owner: owner, job: job)
            } else {
                finishRecording(&w, owner: owner, job: job, held: true)
            }
        case .cancel:
            guard let job = w.session.job else { return nil }
            switch w.session {
            case .armed, .active, .transcribing:
                if (w.captured[job] ?? 0) > 0 { w.cancelledByUser.insert(job) }
                release(&w, owner: owner, job: job, waitForWebClose: false, reason: "cancelled")
                w.session = .idle
                w.watch = nil
            default: return nil
            }
        case .keyboardDismiss:
            // `keyboardWillHide`: ends the hold, keeps every frame that was written.
            w.holdUntil = nil
            switch w.session {
            case .armed(let job, let frames), .active(let job, let frames):
                if frames > 0 {
                    finishRecording(&w, owner: owner, job: job, held: false)
                    w.kept.insert(job) // queued recording, finished in the background or next keyboard
                } else {
                    endQuietly(&w, owner: owner, job: job)
                }
            case .transcribing(let job, _), .finished(let job):
                w.kept.insert(job) // `leaveRecording` / `hold(resultID:)`
                w.session = .idle
            case .idle, .failed: break
            }
            if let job = w.ownerCapture { release(&w, owner: owner, job: job, waitForWebClose: false, reason: "keyboard-hidden") }
            w.keyboardShown = rng.chance(50)
        case .keyboardKilled:
            // iOS ended the extension without `viewWillDisappear`: the audio written so far is
            // already in `KeyboardInterruptedRecording`'s queue; a new keyboard reads the last snapshot.
            if let job = w.session.job, (w.captured[job] ?? 0) > 0 { w.kept.insert(job) }
            let stale = w.lastSnapshot
            w.session = .idle
            w.watch = nil
            w.holdUntil = nil
            w.now += 7
            model.applyBridgeState(hasFullAccess: true, snapshot: stale, isModelInstalled: true, style: .polished,
                                   now: w.now, clearPending: true, animated: false)
            if model.stagePhase == .starting || model.stagePhase == .recording || model.stagePhase == .transcribing {
                violations.append("a killed keyboard's snapshot keeps the next keyboard in \(model.stagePhase)")
            }
            owner.reset()
            w.ownerCapture = nil
            w.fallbacks.removeAll()
            w.keyboardShown = true
        case .musicOn:
            guard !w.music else { return nil }
            w.music = true
            // A player starting takes iOS's session from the non-mixing capture.
            switch w.session {
            case .armed, .active:
                _ = w.watch?.page(KeyboardCapturePageState(cause: "mute", context: "interrupted", muted: true, ended: false, at: w.now), at: w.now)
            default: break
            }
        case .musicOff:
            guard w.music else { return nil }
            w.music = false
            if w.watch != nil {
                _ = w.watch?.page(KeyboardCapturePageState(cause: "unmute", context: "running", muted: false, ended: false, at: w.now), at: w.now)
            }
        case .bluetoothOn:
            guard !w.bluetooth else { return nil }
            w.bluetooth = true
        case .bluetoothOff:
            guard w.bluetooth else { return nil }
            w.bluetooth = false
        case .memoryWarning:
            // `handleMemoryWarning`: ends the hold, never the capture.
            w.holdUntil = nil
        case .timeout:
            w.now += rng.pick([2.0, KeyboardJobWatchdog.captureSilence + 0.5, KeyboardJobWatchdog.captureInterruption + 0.5,
                               KeyboardJobWatchdog.transcription + 1])
            return "timeout(now+\(w.now))"
        case .holdExpiry:
            guard let until = w.holdUntil else { return nil }
            w.now = max(w.now, until + 0.1)
        case .transcriptionDone:
            guard case .transcribing(let job, _) = w.session else { return nil }
            w.kept.insert(job)
            w.session = .finished(job: job)
        case .webClosed:
            guard let job = w.ownerCapture else { return nil }
            if case .releaseNow = owner.webAudioClosed(captureID: job) { w.ownerCapture = nil }
        case .staleFallback:
            guard !w.fallbacks.isEmpty else { return nil }
            let index = Int(rng.next() % UInt64(w.fallbacks.count))
            let timer = w.fallbacks.remove(at: index)
            let action = owner.fallbackTimeout(captureID: timer.job, token: timer.token)
            if case .releaseNow = action {
                if let current = w.ownerCapture, current != timer.job {
                    violations.append("an old fallback timer (\(timer.job)) released the newer capture \(current)")
                }
                if w.ownerCapture == timer.job { w.ownerCapture = nil }
            }
            return "staleFallback(\(timer.job))"
        case .warmFlip:
            w.warm.toggle()
        case .appOpen:
            let fake = Fake()
            fake.isOtherAudioPlaying = w.music
            fake.playsOverBluetooth = w.bluetooth
            let audio = SystemAudioManager(session: fake)
            _ = audio.mayInvolveBluetooth()
            audio.prepareColdCapture(microphone: rng.pick(MicrophoneChoice.allCases))
            if w.music, !fake.calls.isEmpty {
                violations.append("opening Tell over music touched the audio session: \(fake.calls)")
            }
            if fake.calls.contains("active(true)") {
                violations.append("opening Tell activated the audio session")
            }
        }
        return event.rawValue
    }

    /// The keyboard's 4 Hz poll: watchdogs, the hold's countdown check, the snapshot it writes.
    private func poll(_ w: inout World, owner: TellAudioSessionOwner, model: KeyboardViewModel, violations: inout [String]) {
        // `healIfStalled`.
        switch w.session {
        case .active(let job, let frames) where w.watch?.isStalled(now: w.now) == true:
            if frames > 0 {
                finishRecording(&w, owner: owner, job: job, held: false)
            } else {
                release(&w, owner: owner, job: job, waitForWebClose: false, reason: "timeout")
                w.session = .failed(until: w.now + 4)
                w.watch = nil
            }
        case .transcribing(let job, let since) where KeyboardJobWatchdog.isStalled(.transcribing, lastProgress: since, now: w.now):
            w.kept.insert(job) // recording stays queued for the next try
            w.session = .idle
        case .failed(let until) where until <= w.now:
            w.session = .idle
        default:
            break
        }
        // `checkMicHold`: the timer, Bluetooth or new playback ends the hold.
        if let until = w.holdUntil {
            if KeyboardMicHold.secondsLeft(until: until, now: w.now) == nil {
                w.holdUntil = nil
            } else if w.holdMonitor.started(during: until, playing: w.music) || KeyboardMicHold.involvesBluetooth(route(bluetooth: w.bluetooth)) {
                w.holdUntil = nil
            }
        }
        // The snapshot this keyboard writes and reads back.
        let local = phase(w)
        let snapshot = local.snapshot(now: w.now, loudnessDB: -30) ?? .offline
        w.lastSnapshot = snapshot
        model.applyBridgeState(
            hasFullAccess: true, snapshot: snapshot, isModelInstalled: true, style: .polished, now: w.now,
            clearPending: true, animated: false, isWarmSessionActive: w.warm, isLocalCaptureActive: local.isActive
        )
    }

    private func invariants(_ w: World, model: KeyboardViewModel) -> [String] {
        var broken: [String] = []
        let local = phase(w)
        // The bar shows exactly what the capture is doing.
        let expected: KeyboardViewModel.StagePhase = switch local.visibleStage {
        case .idle, .finished: .idle
        case .starting: .starting
        case .recording: .recording
        case .transcribing: .transcribing
        case .failed: .failed
        }
        if model.stagePhase != expected { broken.append("bar shows \(model.stagePhase), capture is \(local)") }
        // Nothing hangs: a stalled capture or transcription was healed on this poll.
        if case .active = w.session, w.watch?.isStalled(now: w.now) == true { broken.append("stalled capture not healed") }
        if case .transcribing(_, let since) = w.session, KeyboardJobWatchdog.isStalled(.transcribing, lastProgress: since, now: w.now) {
            broken.append("stuck transcription not given up")
        }
        // A running local capture binds the route: never switched to warm mid-dictation.
        if local.isActive, model.route != .inKeyboard, w.pressedRoute == nil {
            broken.append("local capture active but route is \(model.route)")
        }
        if let pressed = w.pressedRoute, model.route != pressed { broken.append("route changed mid-press: \(pressed) → \(model.route)") }
        // No audio is silently dropped: every job that heard something and is no longer the
        // current capture has its text, a held draft or a queued recording, or was cancelled.
        for (job, frames) in w.captured where frames > 0 && job != w.session.job {
            if !w.kept.contains(job) && !w.cancelledByUser.contains(job) {
                broken.append("\(job) captured \(frames) frames and lost them")
            }
        }
        // The 60 s hold never sits over playing music.
        if w.holdUntil != nil, w.music {
            broken.append("microphone held while music plays (music at hold start: \(w.musicAtHoldStart))")
        }
        if w.holdUntil != nil, w.bluetooth { broken.append("microphone held over Bluetooth") }
        return broken
    }

    func testPlaybackHandoffAcrossCloseTimeoutRetryAndImmediateRestart() {
        enum Close: CaseIterable { case web, timeout }
        enum Restart: CaseIterable { case beforeClose, duringRetry, afterRetry, afterSuccess }
        for close in Close.allCases {
            for restart in Restart.allCases {
                let owner = TellAudioSessionOwner()
                owner.beginCapture(captureID: "first", musicState: .interruptedByUs)
                guard case .awaitWebClose(_, let token) = owner.beginWebAudioClose(captureID: "first", reason: "done")
                else { return XCTFail("No handoff for interrupted music") }
                let inherits = restart == .beforeClose || restart == .duringRetry
                if restart != .beforeClose {
                    let action = close == .web
                        ? owner.webAudioClosed(captureID: "first")
                        : owner.fallbackTimeout(captureID: "first", token: token)
                    guard case .releaseNow = action else { return XCTFail("Missing handoff on \(close)") }
                    if restart != .afterSuccess {
                        XCTAssertTrue(owner.deferRelease(captureID: "first"))
                        XCTAssertTrue(owner.inheritsOtherAudio())
                    }
                    if restart == .afterRetry {
                        XCTAssertEqual(owner.retryRelease(captureID: "first", reason: "retry"),
                                       .releaseNow(captureID: "first", reason: "retry"))
                    }
                }
                XCTAssertEqual(owner.inheritsOtherAudio(), inherits, "\(close) \(restart)")
                XCTAssertEqual(owner.beginCapture(captureID: "second", musicState: .none), inherits)
                XCTAssertFalse(owner.deferRelease(captureID: "first"))
                XCTAssertEqual(owner.webAudioClosed(captureID: "first"), .none)
                XCTAssertEqual(owner.retryRelease(captureID: "first", reason: "late"), .none)
                XCTAssertEqual(owner.fallbackTimeout(captureID: "first", token: token), .none)
                XCTAssertEqual(owner.requestRelease(captureID: "second", waitForWebClose: false, reason: "done"),
                               inherits ? .releaseNow(captureID: "second", reason: "done") : .none)
                XCTAssertFalse(owner.inheritsOtherAudio())
            }
        }
    }

    // fängt: hängende Aufnahme/Transkription, eine Leiste, die etwas anderes zeigt als die Aufnahme,
    // still verworfenes Audio nach Stopp/Abbruch/Ausblenden/Kill, ein 60-s-Mikrofon-Hold über Musik
    // oder Bluetooth, Session-Aktivierung beim Öffnen über Musik, ein Routenwechsel mitten im
    // Diktat und ein alter Fallback-Timer, der die neuere Aufnahme freigibt.
    func testRandomDictationLifecyclesKeepEveryInvariant() {
        var counts: [Event: Int] = [:]
        var holds = 0
        var finished = 0
        var failures = 0
        for index in 0..<Self.sequences {
            let seed = XorShift64.seed(base: Self.baseSeed, index: index)
            var rng = XorShift64(seed: seed)
            var trace = MBTTrace(suite: "KeyboardDictationLifecycleMBT", seed: seed)
            let owner = TellAudioSessionOwner()
            let model = KeyboardViewModel()
            model.onLocalDictateTap = {}
            var w = World()
            w.music = rng.chance(30)
            w.bluetooth = rng.chance(15)
            var initial: [String] = []
            poll(&w, owner: owner, model: model, violations: &initial)
            sequence: for _ in 0..<Self.stepsPerSequence {
                var event = rng.pick(Event.allCases)
                // Bias towards real dictations so most sequences record, stop and transcribe,
                // and let a running 60 s hold run out now and then.
                if w.holdUntil != nil, rng.chance(10) {
                    event = .holdExpiry
                } else if rng.chance(40) {
                    switch w.session {
                    case .idle, .finished, .failed: event = rng.pick([.touchDown, .start])
                    case .armed: event = rng.pick([.tap, .firstAudio, .tap])
                    case .active: event = rng.pick([.firstAudio, .firstAudio, .stop])
                    case .transcribing: event = .transcriptionDone
                    }
                }
                var found: [String] = []
                guard let label = apply(event, &w, owner: owner, model: model, rng: &rng, violations: &found) else { continue }
                counts[event, default: 0] += 1
                trace.record(label)
                w.now += 0.25
                poll(&w, owner: owner, model: model, violations: &found)
                if w.holdUntil != nil { holds += 1 }
                if case .finished = w.session { finished += 1 }
                found += invariants(w, model: model)
                if let broken = found.first {
                    XCTFail(trace.failure(broken))
                    failures += 1
                    break sequence
                }
            }
            // The end: hide the keyboard and let every timer fire. No music stays paused by Tell.
            var found: [String] = []
            _ = apply(.keyboardDismiss, &w, owner: owner, model: model, rng: &rng, violations: &found)
            if let job = w.ownerCapture { _ = owner.webAudioClosed(captureID: job) }
            for timer in w.fallbacks { _ = owner.fallbackTimeout(captureID: timer.job, token: timer.token) }
            w.now += 0.25
            poll(&w, owner: owner, model: model, violations: &found)
            if owner.musicState == .interruptedByUs, failures == 0 {
                XCTFail(trace.failure("music left paused by Tell after the keyboard went"))
                failures += 1
            }
            if let broken = (found + invariants(w, model: model)).first, failures == 0 {
                XCTFail(trace.failure("at the end: \(broken)"))
                failures += 1
            }
        }
        for event in Event.allCases {
            XCTAssertGreaterThan(counts[event, default: 0], 20, "\(event) too rare")
        }
        XCTAssertGreaterThan(holds, 50, "the 60 s hold must really be exercised")
        XCTAssertGreaterThan(finished, 100, "dictations must really finish")
        print("KeyboardDictationLifecycleMBT: \(Self.sequences) sequences × \(Self.stepsPerSequence) steps, \(holds) hold steps, \(finished) finished steps, \(failures) failing")
    }
}
