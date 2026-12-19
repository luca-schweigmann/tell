import Foundation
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
        let wave = TellVoiceWaveView(style: TellVoiceWaveStyle.resolved())
        wave.phase = .idle
        XCTAssertEqual(wave.startingMix, 0)
        wave.phase = .starting
        XCTAssertEqual(wave.startingMix, 1, "no blend up from a flat line")
    }

    func testStartingIsStillThroughTwoSecondsAndCannotReuseTheLastDictation() throws {
        for style in TellVoiceWaveStyle.allCases {
            for reduced in [false, true] {
                let wave = TellVoiceWaveView(style: style)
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
}
