import XCTest
@testable import SuperWispr

final class AudioStopTests: XCTestCase {
    func testPartialFrameProtectsQuietFinalSyllable() {
        XCTAssertTrue(AudioStop.partialIsQuiet([], thresholdDB: -51))
        XCTAssertTrue(AudioStop.partialIsQuiet([0, 3, -48, 48], thresholdDB: -51))
        XCTAssertFalse(AudioStop.partialIsQuiet([130, -130], thresholdDB: -51))
        XCTAssertFalse(AudioStop.partialIsQuiet([.min], thresholdDB: -51))
    }

    func testTailOverlapsMainThreadWork() {
        // Virtuelle monotone Uhr, ohne Scheduler-Jitter. Früher kam jeweils die volle Wartezeit hinzu.
        for (elapsed, expected) in [(0, 35), (16, 19), (34, 1), (35, 0), (70, 0)] {
            let wait = AudioStop.remainingMilliseconds(tail: 35, keyUp: 0, now: Double(elapsed) / 1000)
            XCTAssertEqual(wait, expected)
            XCTAssertEqual(elapsed + wait, max(35, elapsed))
        }
        XCTAssertEqual(AudioStop.remainingMilliseconds(tail: 35, keyUp: 0, now: 0.0349), 1)
        XCTAssertEqual(AudioStop.remainingMilliseconds(tail: 0, keyUp: 0, now: 0), 0)
    }
}
