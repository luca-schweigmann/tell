import Foundation
@testable import TellCore
import XCTest

final class RecordingRecoveryTests: XCTestCase {
    func testCrashRecoverySurvivesRepeatedPruningUntilDelivered() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let spool = try RecordingSpool(directory: directory)
        let samples = [Int16](repeating: 123, count: 16_000)
        spool.append(samples)
        spool.simulateCrash()

        let recovered = try XCTUnwrap(RecordingStore.recoverOrphans(in: directory).first)
        let later = Date().addingTimeInterval(8 * 86_400)
        for _ in 0..<2 {
            RecordingStore.prune(in: directory, now: later)
            XCTAssertEqual(RecordingStore.retranscribeCandidate(RecordingStore.list(in: directory))?.url, recovered)
            XCTAssertEqual(try Data(contentsOf: recovered), WavWriter.data(samples: samples))
        }
        let done = RecordingStore.markDone(recovered)
        XCTAssertNotEqual(done, recovered)
        RecordingStore.prune(in: directory, now: later)
        XCTAssertTrue(RecordingStore.list(in: directory).isEmpty)
    }

    func testPendingAudioSurvivesSpaceAndAgeThresholds() {
        let now = Date()
        let pending = (0..<30).map { i in
            RecordingStore.Recording(url: URL(fileURLWithPath: "/rec-\(i).wav"), date: now - Double(i) * 86_400,
                                     seconds: 20 * 60, done: false)
        }
        XCTAssertTrue(RecordingStore.toDelete(pending, now: now).isEmpty)
    }

    func testAppendCanBeReadAfterATornLine() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("dictations.jsonl")
        let store = DictationStore(url: url)
        let first = DictationStore.Entry(ts: 1, raw: "Eins", text: "Eins", status: "pending")
        let next = DictationStore.Entry(ts: 2, raw: "Zwei", text: "Zwei", status: "pending")
        XCTAssertTrue(store.append(first))
        var bytes = try Data(contentsOf: url)
        bytes.append(Data(#"{"ts":9,"raw":"#.utf8))
        bytes.append(0xC3)  // Absturz mitten im UTF-8-Zeichen
        try bytes.write(to: url)
        XCTAssertTrue(store.append(next))
        XCTAssertEqual(DictationStore(url: url).all(), [first, next])
    }

    func testBackupOnlyConfirmsReadableEntries() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("dictations.jsonl")
        let store = DictationStore(url: url)
        var entry = DictationStore.Entry(ts: 1, raw: "Hallo", text: "Hallo!", status: "pending")
        XCTAssertTrue(store.append(entry))
        XCTAssertEqual(DictationStore(url: url).last(), entry)
        XCTAssertFalse(DictationStore(url: directory).append(entry))
        entry.ts = .nan
        XCTAssertFalse(store.append(entry))
        XCTAssertEqual(store.all().count, 1)
    }

    func testOnlyCheckReclaimableCapacityWhenNearLimitOrUnknown() {
        let limit = Int(RecordingLimits.minFreeBytes)
        XCTAssertEqual(RecordingLimits.freeBytes(available: limit) { XCTFail(); return nil }, Int64(limit))
        XCTAssertEqual(RecordingLimits.freeBytes(available: limit - 1) { 800_000_000 }, 800_000_000)
        XCTAssertEqual(RecordingLimits.freeBytes(available: 42) { 0 }, 42)
        XCTAssertEqual(RecordingLimits.freeBytes(available: nil) { 42 }, 42)
    }
}
