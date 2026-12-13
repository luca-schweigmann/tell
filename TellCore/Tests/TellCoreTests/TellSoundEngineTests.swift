// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import TellCore

final class TellSoundEngineTests: XCTestCase {
    func testLengthsPeaksAndDeterminism() {
        for t in TellTheme.allCases {
            for s in TellSound.allCases {
                let x = TellDSP.render(s, t)
                XCTAssertEqual(x.count, TellDSP.lengths[s.rawValue])
                XCTAssertLessThan(Double(x.count) / TellDSP.sampleRate, 0.35)
                XCTAssertLessThan(x.map { abs($0) }.max()!, 0.6)
                XCTAssertTrue(x.allSatisfy { $0.isFinite })
                XCTAssertEqual(x, TellDSP.render(s, t))
                XCTAssertNotEqual(x, TellDSP.render(s, t, timecode: true))
            }
        }
    }

    func testPrerenderTime() {
        var best = Double.infinity
        for _ in 0..<20 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            for s in TellSound.allCases { _ = TellDSP.render(s, .studio) }
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        }
        print("TELL-PRERENDER-MS best=\(best)")
        XCTAssertLessThan(best, 50)
    }

    #if canImport(AVFoundation)
    func testEnginePlaysAllSounds() throws {
        let engine = try TellSoundEngine(offline: true)
        for theme in TellTheme.allCases {
            engine.setTheme(theme)
            for sound in TellSound.allCases {
                engine.play(sound)
                let samples = try engine.renderOffline(UInt32(TellDSP.lengths[sound.rawValue]))
                XCTAssertTrue(samples.contains { abs($0) > 0.01 }, "\(theme) / \(sound)")
            }
        }
        engine.isMuted = true
        engine.play(.pasteTick)
        XCTAssertTrue(try engine.renderOffline(1024).allSatisfy { $0 == 0 })
    }

    private func waitForIdle(_ engine: TellSoundEngine) throws {
        let stopped = expectation(description: "Idle-Stopp abgeschlossen")
        try XCTUnwrap(engine.pendingIdleStop).notify(queue: .main) { stopped.fulfill() }
        wait(for: [stopped], timeout: 2)
        XCTAssertFalse(engine.isRunning)
    }

    func testEngineIdleAutoStopAndLazyRestart() throws {
        let engine = try TellSoundEngine(idleStopDelay: 0.2, offline: true)
        XCTAssertEqual(engine.idleStopDelay, 0.2)
        XCTAssertFalse(engine.isRunning)
        engine.play(.pasteTick)
        XCTAssertTrue(engine.isRunning)
        try waitForIdle(engine)
        engine.play(.recordStart)
        XCTAssertTrue(engine.isRunning)
        let first = try XCTUnwrap(engine.pendingIdleStop)
        engine.play(.recordStop)
        XCTAssertTrue(engine.isRunning)
        XCTAssertTrue(first.isCancelled, "Neuer Ton muss den alten Idle-Stopp abbrechen")
        try waitForIdle(engine)
    }

    func testEngineExplicitStop() throws {
        let engine = try TellSoundEngine(idleStopDelay: 5, offline: true)
        engine.play(.pasteTick)
        XCTAssertTrue(engine.isRunning)
        engine.stop()
        XCTAssertFalse(engine.isRunning, "stop() stoppt sofort")
        engine.isMuted = true
        engine.play(.pasteTick)
        XCTAssertFalse(engine.isRunning, "stumm: play() startet die Engine nicht")
        engine.isMuted = false
        engine.play(.pasteTick)
        XCTAssertTrue(engine.isRunning)
        engine.stop()
        XCTAssertFalse(engine.isRunning)
    }

    func testConfigurationChangeWhileStoppedDoesNotRestart() throws {
        let engine = try TellSoundEngine(idleStopDelay: 0.15, offline: true)
        engine.postConfigurationChangeForTesting()
        XCTAssertFalse(engine.isRunning, "Konfigurationswechsel nach init startet nichts")
        engine.play(.pasteTick)
        XCTAssertTrue(engine.isRunning)
        try waitForIdle(engine)
        engine.postConfigurationChangeForTesting()
        XCTAssertFalse(engine.isRunning, "Konfigurationswechsel im Leerlauf startet die Engine nicht neu")
        engine.play(.pasteTick)
        engine.stop()
        engine.postConfigurationChangeForTesting()
        XCTAssertFalse(engine.isRunning, "nach stop() startet ein Konfigurationswechsel nichts")
    }
    #endif
}
