import CoreGraphics
import XCTest
@testable import SuperWispr

/// Diktat über die Kurztaste eines Profils (⌃⌥1 bis 9): Carbon startet es an der Engine vorbei. Nach dem Übernehmen gelten
/// Esc, Enter und die Diktier-Auslöser wie sonst, die Modifier der Kurztaste selbst bewirken nichts.
final class ProfileDictationEscapeTests: XCTestCase {
    private static let option = 61, optionMask: UInt64 = 0x40 | CGEventFlags.maskAlternate.rawValue
    private static let control = 59, controlMask: UInt64 = 0x01 | CGEventFlags.maskControl.rawValue

    /// Rechte Option halten (Standard) und Maustaste 4 als Zweitauslöser
    private func adopted(at t: Double = 1) -> TriggerEngine {
        var config = TriggerConfig()
        config.secondary = DictationBinding(trigger: .mouse(button: 4, modifiers: 0), mode: .auto)
        var engine = TriggerEngine(config: config)
        engine.adoptRecording(t: t)
        return engine
    }

    private func key(_ engine: inout TriggerEngine, _ code: Int, at t: Double) -> TriggerEngine.Result {
        let down = engine.handle(.keyDown(keyCode: code, flags: 0, isRepeat: false, t: t))
        XCTAssertEqual(engine.handle(.keyUp(keyCode: code, flags: 0, t: t)), .init(swallow: down.swallow), "Loslassen von \(code)")
        return down
    }

    func testEscapeCancelsOnceAndLeavesNothingBehind() {
        var engine = adopted()
        XCTAssertTrue(engine.isRecording)
        XCTAssertFalse(engine.isT3Recording)
        XCTAssertEqual(key(&engine, TriggerEngine.escape, at: 2), .init(swallow: true, actions: [.cancel]))
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertEqual(key(&engine, TriggerEngine.escape, at: 2.1), .init(), "Esc gehört danach wieder der App")
        XCTAssertEqual(key(&engine, 36, at: 2.2), .init(), "Enter auch")
        XCTAssertEqual(engine.handle(.mouseDown(button: 4, flags: 0, t: 3)).actions, [.start(binding: 1)], "Nächstes Diktat startet sofort")
    }

    func testLongDictationNeedsTheSecondEscape() {
        var engine = adopted(at: 1)
        XCTAssertEqual(key(&engine, TriggerEngine.escape, at: 31).actions, [.armCancel(until: 33.5)])
        XCTAssertTrue(engine.isRecording)
        XCTAssertEqual(key(&engine, TriggerEngine.escape, at: 32).actions, [.cancel])
        XCTAssertFalse(engine.isRecording)
    }

    /// ⌃⌥1 mit der rechten Option: Der Halten-Auslöser hat schon begonnen und wieder verworfen, die Taste ist noch unten.
    func testReleasingTheShortcutKeepsRecording() {
        var engine = TriggerEngine()
        let down = engine.handle(.flags(keyCode: Self.option, flags: Self.optionMask, t: 1))
        XCTAssertEqual(down.actions, [.start(binding: 0)])
        XCTAssertEqual(engine.handle(.keyDown(keyCode: 18, flags: Self.optionMask, isRepeat: false, t: 1.1)).actions, [.cancel])
        engine.adoptRecording(t: 1.12)
        XCTAssertEqual(engine.handle(.flags(keyCode: Self.option, flags: 0, t: 1.2)), .init())
        XCTAssertTrue(engine.isRecording)
        XCTAssertEqual(key(&engine, TriggerEngine.escape, at: 2).actions, [.cancel])
    }

    func testModifierOnlySendKeyIsPartOfTheShortcut() {
        var config = TriggerConfig()
        config.send = .modifierOnly(keyCode: Self.control)
        var engine = TriggerEngine(config: config)
        engine.adoptRecording(t: 1)
        XCTAssertEqual(engine.handle(.flags(keyCode: Self.control, flags: Self.controlMask, t: 2)), .init())
        XCTAssertTrue(engine.isRecording)
    }

    func testNewBindingsWaitForTheEnd() {
        var engine = adopted()
        let old = engine.config
        engine.setConfig(TriggerConfig())
        XCTAssertEqual(engine.config, old)
        engine.forceIdle()
        XCTAssertEqual(engine.config, TriggerConfig())
    }

    private enum Input: CaseIterable { case escape, enter, letter, optionTap, controlTap, mouse, reset }

    /// Das Orakel kennt nur Beginn, scharfes Esc und „läuft“, keine Engine-Phasen.
    func testRandomSessionsMatchTheModel() {
        var seed: UInt64 = 0x5EED_0326
        func pick<T>(_ values: [T]) -> T {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return values[Int(seed >> 33) % values.count]
        }
        var ended: Set<Input> = []
        var engine = adopted()
        for round in 1...600 {
            let origin = Double(round * 1_000)
            engine.adoptRecording(t: origin)
            var ms = 0, armedUntil = -1, running = true
            for _ in 0..<40 where running {
                ms += pick([125, 750, 2_500, 2_625, 9_000])   // Achtelsekunden: binär genau, die Grenze rundet nie
                let t = origin + Double(ms) / 1_000
                let input = pick(Input.allCases + [.letter, .optionTap, .controlTap, .escape])
                let trace = "Runde \(round), \(input) nach \(ms) ms"
                var expected = TriggerEngine.Result()
                let result: TriggerEngine.Result
                switch input {
                case .escape:
                    if ms < 30_000 || ms <= armedUntil {
                        expected = .init(swallow: true, actions: [.cancel]); running = false
                    } else {
                        expected = .init(swallow: true, actions: [.armCancel(until: t + 2.5)]); armedUntil = ms + 2_500
                    }
                    result = key(&engine, TriggerEngine.escape, at: t)
                case .enter:
                    expected = .init(swallow: true, actions: [.stop(send: true)]); running = false
                    result = key(&engine, 36, at: t)
                case .letter:
                    result = key(&engine, 0, at: t)
                case .optionTap, .controlTap:
                    let (code, mask) = input == .optionTap ? (Self.option, Self.optionMask) : (Self.control, Self.controlMask)
                    XCTAssertEqual(engine.handle(.flags(keyCode: code, flags: mask, t: t)), .init(), trace)
                    result = engine.handle(.flags(keyCode: code, flags: 0, t: t + 0.01))
                case .mouse:
                    expected = .init(swallow: true, actions: [.stop(send: false)]); running = false
                    result = engine.handle(.mouseDown(button: 4, flags: 0, t: t))
                    XCTAssertEqual(engine.handle(.mouseUp(button: 4, flags: 0, t: t)), .init(swallow: true), trace)
                case .reset:
                    running = false
                    engine.forceIdle()
                    result = .init()
                }
                XCTAssertEqual(result, expected, trace)
                XCTAssertEqual(engine.isRecording, running, trace)
                if !running { ended.insert(input); XCTAssertEqual(engine.phase, .idle, trace) }
            }
            engine.forceIdle()
        }
        XCTAssertEqual(ended, [.escape, .enter, .mouse, .reset], "Jedes Ende muss vorkommen")
    }
}
