import Foundation
import TellShared
import UIKit
import XCTest
@testable import Tell

/// Build 44: a Hex key tap shows its recording capsule in the tap's own frame, the wave
/// breathes from its first `.starting` frame, and the start's disk reads are warmed before
/// the touch-down.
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

    func testStartingBreathNeverDipsBelowTheRestingSilhouetteAndMoves() {
        for isStrip in [true, false] {
            let rest: Float = isStrip ? 0.20 : 0.30 // centre (bell 1) at rest
            var levels: [Float] = []
            // One breath takes about two seconds (3.1 rad/s): sample a whole one.
            for frame in 0..<120 {
                levels.append(TellVoiceWaveView.startingBreath(time: Float(frame) / 60, bell: 1, u: 0, isStrip: isStrip, reduceMotion: false))
            }
            XCTAssertGreaterThanOrEqual(levels.min() ?? 0, rest, "starting is never flatter than idle")
            XCTAssertGreaterThan((levels.max() ?? 0) - (levels.min() ?? 0), 0.12, "it visibly breathes")
            let still = (0..<120).map {
                TellVoiceWaveView.startingBreath(time: Float($0) / 60, bell: 1, u: 0, isStrip: isStrip, reduceMotion: true)
            }
            XCTAssertEqual(Set(still).count, 1, "Reduce Motion holds still")
            XCTAssertGreaterThan(still[0], rest)
        }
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
