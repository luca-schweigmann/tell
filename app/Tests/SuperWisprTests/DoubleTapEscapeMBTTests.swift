import XCTest
@testable import SuperWispr

final class DoubleTapEscapeMBTTests: XCTestCase {
    private enum Mode: CaseIterable {
        case hold, locked, toggled, autoPressed, autoLatched, t3

        var config: TriggerConfig {
            let activation: ActivationMode = switch self {
            case .hold, .locked: .hold
            case .autoPressed, .autoLatched: .auto
            case .toggled, .t3: .toggle
            }
            let binding = DictationBinding(trigger: .mouse(button: 4, modifiers: 0), mode: activation)
            var config = TriggerConfig()
            if self == .t3 { config.t3Quick = binding } else { config.primary = binding }
            return config
        }

        var held: Bool { self == .hold || self == .autoPressed }
    }

    private enum Input: CaseIterable {
        case down, repeated, up, stop, send, reset
    }

    // Das Orakel zählt ganze Millisekunden ab dem Start und kennt keine Trigger-Phasen.
    private struct Model {
        var running = true
        var pressed = false
        var deadline: Int?

        mutating func step(_ input: Input, at ms: Int, t3: Bool, origin: Double) -> [TriggerEngine.Action] {
            switch input {
            case .down, .repeated:
                defer { pressed = true }
                guard input == .down, !pressed else { return [] }
                if ms < 30_000 || ms <= (deadline ?? -1) {
                    running = false
                    return [.cancel]
                }
                deadline = ms + 2500
                return [.armCancel(until: origin + Double(ms) / 1000 + 2.5)]
            case .up:
                pressed = false
                return []
            case .stop, .send:
                running = false
                return [.stop(send: t3 || input == .send)]
            case .reset:
                running = false
                return []
            }
        }
    }

    private var engine = TriggerEngine()

    private func start(_ mode: Mode, at t: Double) {
        engine.setConfig(mode.config)
        if mode == .locked {
            XCTAssertEqual(engine.handle(.mouseDown(button: 4, flags: 0, t: t - 0.25)).actions, [.start(binding: 0)])
            XCTAssertEqual(engine.handle(.mouseUp(button: 4, flags: 0, t: t - 0.15)).actions, [.discard])
        }
        let start = engine.handle(.mouseDown(button: 4, flags: 0, t: t))
        XCTAssertEqual(start.actions, mode == .t3 ? [.startT3] : [.start(binding: 0)])
        if !mode.held {
            let up = engine.handle(.mouseUp(button: 4, flags: 0, t: t + 0.1))
            XCTAssertEqual(up.actions, mode == .locked ? [.lock] : [])
        }
        XCTAssertTrue(engine.isRecording)
        XCTAssertEqual(engine.isT3Recording, mode == .t3)
    }

    private func step(_ input: Input, at ms: Int, origin: Double, mode: Mode, model: inout Model) {
        let t = origin + Double(ms) / 1000
        let expected = model.step(input, at: ms, t3: mode == .t3, origin: origin)
        let result: TriggerEngine.Result
        switch input {
        case .down, .repeated, .send:
            result = engine.handle(.keyDown(keyCode: input == .send ? 36 : 53, flags: 0,
                                            isRepeat: input == .repeated, t: t))
        case .up:
            result = engine.handle(.keyUp(keyCode: 53, flags: 0, t: t))
        case .stop:
            result = engine.handle(mode.held ? .mouseUp(button: 4, flags: 0, t: t) : .mouseDown(button: 4, flags: 0, t: t))
        case .reset:
            engine.forceIdle()
            result = .init()
        }
        let trace = "\(mode) start=\(origin) \(input) +\(ms)ms"
        XCTAssertEqual(result.swallow, input != .reset, trace)
        XCTAssertEqual(result.actions, expected, trace)
        XCTAssertEqual(engine.isRecording, model.running, trace)
        XCTAssertEqual(engine.isT3Recording, model.running && mode == .t3, trace)
        if !model.running {
            if model.pressed { XCTAssertTrue(engine.handle(.keyUp(keyCode: 53, flags: 0, t: t)).swallow) }
            if input == .send { XCTAssertTrue(engine.handle(.keyUp(keyCode: 36, flags: 0, t: t)).swallow) }
            _ = engine.handle(.mouseUp(button: 4, flags: 0, t: t))
        }
    }

    func testBoundariesAndHeldEscape() {
        for mode in Mode.allCases {
            for gap in [2499, 2500, 2501] {
                start(mode, at: 1)
                var model = Model()
                for input in [Input.down, .down, .repeated, .up, .repeated, .up] {
                    step(input, at: 30_000, origin: 1, mode: mode, model: &model)
                }
                step(.down, at: 30_000 + gap, origin: 1, mode: mode, model: &model)
                if model.running { step(.stop, at: 33_000, origin: 1, mode: mode, model: &model) }
            }
        }
    }

    func testSeededSessions() {
        var seed: UInt64 = 0xD1C7A7
        func pick<T>(_ values: [T]) -> T {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return values[Int(seed >> 32) % values.count]
        }
        for index in 1...720 {
            let origin = Double(index * 500)
            let mode = pick(Mode.allCases)
            start(mode, at: origin)
            var model = Model()
            var ms = pick([29_999, 30_000, 30_001, 240_000])
            step(.down, at: ms, origin: origin, mode: mode, model: &model)
            for _ in 0..<24 {
                guard model.running else { break }
                ms += pick([0, 1, 25, 2499, 2500, 2501, 5000])
                step(pick(Input.allCases + [.down, .up, .repeated, .down, .up]), at: ms,
                     origin: origin, mode: mode, model: &model)
            }
            if model.running { step(.send, at: ms, origin: origin, mode: mode, model: &model) }
        }
    }

    func testMissingKeyUpAndNewSession() {
        start(.toggled, at: 1)
        func escape(_ t: Double) -> [TriggerEngine.Action] {
            engine.handle(.keyDown(keyCode: 53, flags: 0, isRepeat: false, t: t)).actions
        }
        XCTAssertEqual(escape(31), [.armCancel(until: 33.5)])
        XCTAssertEqual(engine.reconcile(isPressed: { _ in false }, flags: 0, t: 31.1), [])
        XCTAssertEqual(escape(32), [.armCancel(until: 34.5)])
        engine.forceIdle()
        XCTAssertTrue(engine.handle(.keyUp(keyCode: 53, flags: 0, t: 32.1)).swallow)
        XCTAssertEqual(engine.handle(.mouseDown(button: 4, flags: 0, t: 32.2)).actions, [.start(binding: 0)])
        XCTAssertEqual(escape(35), [.cancel])
    }
}
