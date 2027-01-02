import Foundation
import Synchronization
import TellShared
import UIKit
import XCTest
@testable import Tell

/// The keyboard acknowledges the tap synchronously. Only captured audio may move its meter.
@MainActor
final class KeyboardTapFeedbackTests: XCTestCase {
    private func makeKeyboard() -> (KeyboardViewModel, FullKeyboardView) {
        let model = KeyboardViewModel()
        let view = FullKeyboardView(model: model, target: FixtureTextTarget(text: ""))
        view.hexPlacementOverride = .stripTrailing
        view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
        view.layoutIfNeeded()
        let t = 10_000.0
        model.onLocalDictateTap = {}
        model.configureFixture(snapshot: KeyboardSnapshot(state: .offline, heartbeat: t, expiresAt: t), now: t)
        return (model, view)
    }

    func testInKeyboardTapShowsTheCapsuleBeforeTheNextMainQueueTurn() {
        let (model, view) = makeKeyboard()
        XCTAssertEqual(model.route, .inKeyboard)
        XCTAssertFalse(view.showsRecording)
        let t = 10_001.0
        // As `KeyboardLocalDictation.keepArmed` does: `.starting` lands on the model within the tap.
        model.onLocalDictateTap = {
            model.configureFixture(snapshot: KeyboardSnapshot(state: .starting, heartbeat: t, expiresAt: t + 60, jobID: "tap"), now: t)
        }
        view.hexKeyHeld()
        // No `await`, no run loop turn: the capsule is up in the same frame as the tap.
        XCTAssertEqual(model.stagePhase, .starting)
        XCTAssertTrue(view.showsRecording)
        XCTAssertNotNil(view.recordingPanel)
    }

    func testATapThatCannotStartShowsNoCapsule() {
        let (model, view) = makeKeyboard()
        model.onLocalDictateTap = {}
        view.hexKeyHeld()
        XCTAssertEqual(model.stagePhase, .idle)
        XCTAssertFalse(view.showsRecording)
    }

    func testStartingWaveIsFullyShownFromItsFirstFrame() {
        let wave = TellVoiceWaveView()
        wave.phase = .idle
        XCTAssertEqual(wave.startingMix, 0)
        wave.phase = .starting
        XCTAssertEqual(wave.startingMix, 1, "no blend up from a flat line")
    }

    func testStartingIsStillThroughTwoSecondsAndCannotReuseTheLastDictation() throws {
        for reduced in [false, true] {
            let wave = TellVoiceWaveView()
            defer { wave.tearDown() }
            wave.frame = CGRect(x: 0, y: 0, width: 156, height: 44)
            wave.reduceMotion = reduced
            let renderer = UIGraphicsImageRenderer(bounds: wave.bounds)
            func frame() throws -> Data {
                wave.layer.displayIfNeeded()
                let image = renderer.image { wave.layer.render(in: $0.cgContext) }
                return try XCTUnwrap(image.pngData())
            }
            wave.phase = .starting
            let first = try frame()
            XCTAssertEqual(wave.debugPose.opacity, 1)
            for tick in 1...120 {
                wave.debugStep(dt: 1 / 60, loudnessDB: -8)
                if tick.isMultiple(of: 20) { XCTAssertEqual(try frame(), first) }
            }
            XCTAssertEqual(wave.debugVoiceEnvelope, 0)
            XCTAssertEqual(wave.debugTallestBar, 0)
            wave.phase = .recording
            for _ in 0..<14 { wave.debugStep(dt: 1 / 60, loudnessDB: -18) }
            XCTAssertGreaterThan(wave.debugVoiceEnvelope, 0.4)
            XCTAssertNotEqual(try frame(), first)
            wave.phase = .starting
            XCTAssertEqual(wave.debugVoiceEnvelope, 0)
            XCTAssertEqual(try frame(), first, "A quick second tap cannot display the last take")
        }
    }

    func testVisibleStartingWaveDoesNotRunTheDisplayLink() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 54))
        let wave = TellVoiceWaveView()
        defer {
            wave.tearDown()
            window.isHidden = true
        }
        window.isHidden = false
        window.addSubview(wave)
        wave.frame = window.bounds
        wave.phase = .starting
        XCTAssertTrue(wave.debugIsPaused)
        wave.phase = .recording
        XCTAssertFalse(wave.debugIsPaused)
        wave.phase = .starting
        XCTAssertTrue(wave.debugIsPaused)
    }

    // MARK: Prewarm order

    func testWarmedJobInputsServeTheTouchDownAndExpire() {
        var warm = KeyboardWarmInputs<DictationStyle, Int>()
        XCTAssertNil(warm.value(for: .polished, at: 100), "nothing warmed: the touch-down reads itself")
        warm.store(7, for: .polished, at: 100)
        XCTAssertEqual(warm.value(for: .polished, at: 100.4), 7)
        XCTAssertEqual(warm.value(for: .polished, at: 100 + KeyboardWarmInputs<DictationStyle, Int>.maxAge - 0.01), 7)
        XCTAssertNil(warm.value(for: .polished, at: 100 + KeyboardWarmInputs<DictationStyle, Int>.maxAge), "stale reads afresh")
        XCTAssertNil(warm.value(for: .polished, at: 99), "a clock step back never serves a future value")
        warm.clear()
        XCTAssertNil(warm.value(for: .polished, at: 100.5), "a learned correction clears it")
    }

    func testAnotherStyleIsNeverServedFromTheWarmCache() {
        var warm = KeyboardWarmInputs<DictationStyle, Int>()
        warm.store(1, for: .polished, at: 0)
        let other = DictationStyle.allCases.first { $0 != .polished }
        if let other { XCTAssertNil(warm.value(for: other, at: 1)) }
    }

    // MARK: Key ticks on the keyboard

    /// Every key asks the driver, and a memory warning frees its engine.
    func testTheKeyboardsKeysTickThroughTheDriver() {
        let (_, view) = makeKeyboard()
        let rig = KeyTickRig()
        var allowed = true
        view.playInputClick = {}
        view.keyTicks = rig.driver
        view.allowsHaptics = { allowed }
        view.prepareForField()
        rig.settle()
        XCTAssertEqual(rig.engine.starts, 0)
        view.keyboardDidAppear()
        rig.settle()
        for _ in 1...10 {
            view.keyFeedback()
            rig.settle()
        }
        XCTAssertEqual(rig.driver.stats, KeyTickStats(requested: 10, playedCoreHaptics: 10))
        view.handleMemoryWarning()
        rig.settle()
        XCTAssertEqual(rig.engine.stops, 1)
        allowed = false
        view.keyFeedback()
        XCTAssertEqual(rig.driver.stats.blockedNoFullAccess, 1)
        XCTAssertEqual(rig.fallback.ticks, 0)
    }
}

// MARK: - Key tick driver

/// Stands in for Core Haptics. A stopped engine swallows its ticks without a word, as the one
/// behind UIKit's generators does: only its halt callback tells.
private nonisolated final class FakeKeyTickEngine: KeyTickHapticBackend {
    struct Failure: Error {}

    private struct State {
        var supports = true
        var failsToStart = false
        var failsToPlay = false
        var hang: DispatchSemaphore?
        var running = false
        var starts = 0
        var stops = 0
        var played: [KeyTick] = []
        var swallowed = 0
        var usedOnMain = false
        var onHalt: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    var supportsHaptics: Bool {
        get { state.withLock { $0.supports } }
        set { state.withLock { $0.supports = newValue } }
    }
    var failsToStart: Bool {
        get { state.withLock { $0.failsToStart } }
        set { state.withLock { $0.failsToStart = newValue } }
    }
    var failsToPlay: Bool {
        get { state.withLock { $0.failsToPlay } }
        set { state.withLock { $0.failsToPlay = newValue } }
    }
    var starts: Int { state.withLock { $0.starts } }
    var stops: Int { state.withLock { $0.stops } }
    var played: [KeyTick] { state.withLock { $0.played } }
    var swallowed: Int { state.withLock { $0.swallowed } }
    var usedOnMain: Bool { state.withLock { $0.usedOnMain } }

    /// The next start waits, until the returned semaphore is signalled or 10 s passed.
    func hangNextStart() -> DispatchSemaphore {
        let hang = DispatchSemaphore(value: 0)
        state.withLock { $0.hang = hang }
        return hang
    }

    func start(onHalt: @escaping @Sendable () -> Void) throws {
        let isMain = Thread.isMainThread
        let hang = state.withLock { state in
            state.starts += 1
            if isMain { state.usedOnMain = true }
            defer { state.hang = nil }
            return state.hang
        }
        _ = hang?.wait(timeout: .now() + 10)
        try state.withLock { state in
            if state.failsToStart { throw Failure() }
            state.running = true
            state.onHalt = onHalt
        }
    }

    func play(_ tick: KeyTick) throws {
        let isMain = Thread.isMainThread
        try state.withLock { state in
            if isMain { state.usedOnMain = true }
            if state.failsToPlay { throw Failure() }
            if state.running { state.played.append(tick) } else { state.swallowed += 1 }
        }
    }

    func stop() {
        state.withLock { state in
            state.stops += 1
            state.running = false
        }
    }

    /// What iOS does to a running engine: Core Haptics' stopped and reset handlers both end here.
    func halt() {
        let onHalt = state.withLock { state in
            state.running = false
            return state.onHalt
        }
        onHalt?()
    }
}

@MainActor
private final class FakeKeyTickFallback: KeyTickFallback {
    var ticks = 0
    var tearDowns = 0
    var prepared: KeyHapticStrength?
    func prepare(_ strength: KeyHapticStrength) { prepared = strength }
    func play(_ strength: KeyHapticStrength, tick: KeyTick) { ticks += 1 }
    func tearDown() { tearDowns += 1 }
}

@MainActor
private final class KeyTickRig {
    let engine = FakeKeyTickEngine()
    let fallback = FakeKeyTickFallback()
    let driver: CoreHapticsKeyTickDriver
    let queue = DispatchQueue(label: "test.key-ticks")
    private let clock = Clock()

    private nonisolated final class Clock: Sendable {
        let time = Mutex<TimeInterval>(100)
    }

    init() {
        driver = CoreHapticsKeyTickDriver(backend: engine, fallback: fallback, queue: queue) { [clock] in
            clock.time.withLock { $0 }
        }
    }

    /// Everything handed to the driver's queue has run.
    func settle() { queue.sync {} }

    func advance(_ seconds: TimeInterval) { clock.time.withLock { $0 += seconds } }

    /// One key at a time, as fingers do: the queue is through before the next one.
    func type(_ keys: Int) {
        for _ in 0..<keys {
            driver.play(.light, allowed: true)
            settle()
        }
    }
}

/// The report: the keys' ticks were gone after three or four words and back after a short wait.
/// These prove what Tell does when the engine stops. What the finger feels only an iPhone shows.
@MainActor
final class KeyTickDriverTests: XCTestCase {
    func testControlKeysAreFullerThanLettersAtEverySetting() {
        let rig = KeyTickRig()
        rig.driver.warmUp(.medium)
        rig.settle()
        XCTAssertEqual(rig.fallback.prepared, .medium)
        for strength: KeyHapticStrength in [.light, .medium, .strong] {
            let letter = KeyTick(strength, key: .character("a"))
            for key: KeyKind in [.space, .delete, .returnKey, .shift, .layerSwitch(.numbers), .layerSwitch(.letters)] {
                rig.driver.play(strength, allowed: true, key: key)
                rig.settle()
                let control = KeyTick(strength, key: key)
                XCTAssertEqual(rig.engine.played.last, control)
                XCTAssertGreaterThan(control.intensity, letter.intensity)
                XCTAssertLessThanOrEqual(control.intensity, 1)
                XCTAssertLessThan(control.sharpness, letter.sharpness)
            }
        }
        rig.driver.play(.strong, allowed: false, key: .space)
        rig.settle()
        XCTAssertEqual(rig.engine.played.count, 18)
        XCTAssertEqual(rig.fallback.ticks, 0)
    }

    func testSelectionTicksRespectSettingsAndCoalesceCursorSteps() {
        var gate = SelectionTickGate()
        XCTAssertFalse(gate.accepts(at: 0, allowed: false))
        XCTAssertTrue(gate.accepts(at: 0, allowed: true))
        XCTAssertFalse(gate.accepts(at: 0.012, allowed: true))
        XCTAssertTrue(gate.accepts(at: 0.040, allowed: true))
        XCTAssertFalse(gate.accepts(at: 0.080, allowed: false))
    }

    func testLateAndCancelledKeysNeverTickThroughEitherBackend() {
        let rig = KeyTickRig()
        rig.driver.warmUp()
        rig.settle()
        rig.queue.suspend()
        rig.driver.play(.light, allowed: true)
        rig.advance(0.06)
        rig.queue.resume()
        rig.settle()
        rig.queue.suspend()
        rig.driver.play(.light, allowed: true)
        rig.driver.tearDown()
        rig.queue.resume()
        rig.settle()
        XCTAssertEqual(rig.driver.stats.expired, 2)
        XCTAssertTrue(rig.engine.played.isEmpty)
        XCTAssertEqual(rig.fallback.ticks, 0)
    }

    func testAHundredKeysPlayAHundredTicksOnTheEngine() {
        let rig = KeyTickRig()
        rig.driver.warmUp()
        rig.settle()
        rig.type(100)
        XCTAssertEqual(rig.driver.stats, KeyTickStats(requested: 100, playedCoreHaptics: 100))
        XCTAssertEqual(rig.engine.played.count, 100)
        XCTAssertEqual(rig.engine.starts, 1)
        XCTAssertEqual(rig.fallback.ticks, 0, "UIKit stays out of it while the engine runs")
        XCTAssertFalse(rig.engine.usedOnMain, "starting and playing may wait on the haptic server")
    }

    /// Stopped after key 20 and reset after key 40: keys 21 and 41 still tick, and start it again.
    func testAStoppedOrResetEngineStartsAgainWithTheNextKey() {
        let rig = KeyTickRig()
        rig.driver.warmUp()
        rig.settle()
        rig.type(20)
        rig.engine.halt()
        rig.type(1)
        XCTAssertEqual(rig.engine.swallowed, 0, "key 21 is not lost")
        XCTAssertEqual(rig.fallback.ticks, 1, "key 21 ticks through UIKit")
        XCTAssertEqual(rig.driver.stats.restarted, 1)
        rig.type(19)
        XCTAssertEqual(rig.engine.played.count, 39, "from key 22 on the engine ticks again")
        rig.engine.halt()
        rig.type(60)
        XCTAssertEqual(rig.engine.swallowed, 0)
        XCTAssertEqual(
            rig.driver.stats,
            KeyTickStats(requested: 100, playedCoreHaptics: 98, playedFallback: 2, restarted: 2)
        )
    }

    func testAHangingStartNeverHoldsUpAKeyAndUIKitTicksMeanwhile() {
        let rig = KeyTickRig()
        let hang = rig.engine.hangNextStart()
        let before = ProcessInfo.processInfo.systemUptime
        rig.driver.warmUp()
        for _ in 1...30 { rig.driver.play(.light, allowed: true) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - before, 5, "the start hangs for 10 s")
        XCTAssertEqual(rig.fallback.ticks, 30)
        XCTAssertEqual(rig.driver.stats, KeyTickStats(requested: 30, playedFallback: 30))
        hang.signal()
        rig.settle()
        XCTAssertEqual(rig.engine.starts, 1, "the keys didn't queue up more starts")
        rig.type(5)
        XCTAssertEqual(rig.engine.played.count, 5)
        XCTAssertEqual(rig.fallback.ticks, 30)
    }

    /// The engine runs, but its queue is stuck: only the first few keys wait for it.
    func testAStuckQueueSendsTheNextKeysToUIKit() {
        let queue = DispatchQueue(label: "test.key-ticks.stuck")
        let engine = FakeKeyTickEngine(), fallback = FakeKeyTickFallback()
        let driver = CoreHapticsKeyTickDriver(backend: engine, fallback: fallback, queue: queue)
        driver.warmUp()
        queue.sync {}
        queue.suspend()
        for _ in 1...10 { driver.play(.light, allowed: true) }
        XCTAssertEqual(fallback.ticks, 10 - CoreHapticsKeyTickDriver.maxInFlight)
        queue.resume()
        queue.sync {}
        XCTAssertEqual(engine.played.count, CoreHapticsKeyTickDriver.maxInFlight)
        driver.play(.light, allowed: true)
        queue.sync {}
        XCTAssertEqual(engine.played.count, CoreHapticsKeyTickDriver.maxInFlight + 1)
    }

    func testAnEngineThatNeverStartsLeavesEveryTickToUIKit() {
        let rig = KeyTickRig()
        rig.engine.failsToStart = true
        rig.driver.warmUp()
        rig.settle()
        rig.type(20)
        XCTAssertEqual(rig.engine.starts, 1, "not tried again on every key")
        rig.advance(CoreHapticsKeyTickDriver.retryInterval)
        rig.type(20)
        XCTAssertEqual(rig.engine.starts, 2)
        XCTAssertEqual(rig.fallback.ticks, 40)
        XCTAssertEqual(rig.driver.stats, KeyTickStats(requested: 40, playedFallback: 40, failed: 2))
        rig.engine.failsToStart = false
        rig.advance(CoreHapticsKeyTickDriver.retryInterval)
        rig.type(2)
        XCTAssertEqual(rig.engine.played.count, 1, "one that starts after all takes over")
    }

    func testAnIPhoneWithoutCoreHapticsTicksThroughUIKit() {
        let rig = KeyTickRig()
        rig.engine.supportsHaptics = false
        rig.driver.warmUp()
        rig.settle()
        rig.type(20)
        XCTAssertEqual(rig.engine.starts, 0)
        XCTAssertEqual(rig.driver.stats, KeyTickStats(requested: 20, playedFallback: 20))
    }

    /// A tick the engine refuses is played by UIKit, and the next key starts the engine again.
    func testATickTheEngineRefusesStillTicks() async {
        let rig = KeyTickRig()
        rig.driver.warmUp()
        rig.settle()
        rig.engine.failsToPlay = true
        rig.type(1)
        for _ in 0..<1_000 where rig.fallback.ticks == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(rig.fallback.ticks, 1)
        rig.engine.failsToPlay = false
        rig.type(2)
        XCTAssertEqual(
            rig.driver.stats,
            KeyTickStats(requested: 3, playedCoreHaptics: 1, playedFallback: 2, failed: 1, restarted: 1)
        )
    }

    /// Hidden or short of memory: the engine is freed, and typing on starts a new one.
    func testTearDownFreesTheEngineAndTheNextKeyStartsItAgain() {
        let rig = KeyTickRig()
        rig.driver.tearDown()
        rig.settle()
        XCTAssertEqual(rig.engine.stops, 0, "nothing to free yet")
        rig.driver.warmUp()
        rig.settle()
        rig.type(3)
        rig.driver.tearDown()
        rig.driver.tearDown()
        rig.settle()
        XCTAssertEqual(rig.engine.stops, 1)
        XCTAssertEqual(rig.fallback.tearDowns, 3)
        rig.engine.halt()       // the late stop callback of the freed engine
        rig.type(3)
        XCTAssertEqual(rig.engine.starts, 2)
        XCTAssertEqual(
            rig.driver.stats,
            KeyTickStats(requested: 6, playedCoreHaptics: 5, playedFallback: 1),
            "a start after a teardown is no restart"
        )
    }

    /// Hidden while the start still hangs: the engine doesn't stay behind running.
    func testTearDownDuringAHangingStartStopsTheEngineAfterwards() {
        let rig = KeyTickRig()
        let hang = rig.engine.hangNextStart()
        rig.driver.warmUp()
        for _ in 0..<1_000 where rig.engine.starts == 0 { Thread.sleep(forTimeInterval: 0.005) }
        rig.driver.tearDown()
        hang.signal()
        rig.settle()
        XCTAssertEqual(rig.engine.starts, 1)
        XCTAssertEqual(rig.engine.stops, 1)
        rig.type(2)
        XCTAssertEqual(rig.engine.played.count, 1)
        XCTAssertEqual(rig.engine.swallowed, 0)
    }

    func testHapticsNotAllowedPlaysNothing() {
        let rig = KeyTickRig()
        for _ in 1...10 { rig.driver.play(.light, allowed: false) }
        rig.settle()
        XCTAssertEqual(rig.driver.stats, KeyTickStats(requested: 10, blockedNoFullAccess: 10))
        XCTAssertEqual(rig.engine.starts, 0)
        XCTAssertEqual(rig.fallback.ticks, 0)
    }

    func testEveryStrengthIsItsOwnTick() {
        let rig = KeyTickRig()
        rig.driver.warmUp()
        rig.settle()
        for strength in KeyHapticStrength.allCases {
            rig.driver.play(strength, allowed: true)
            rig.settle()
        }
        XCTAssertEqual(rig.engine.played, KeyHapticStrength.allCases.map { KeyTick($0) })
        XCTAssertEqual(Set(rig.engine.played).count, 3)
    }
}
