import Foundation
import XCTest
@testable import Tell

/// What remains of the former moments suite after Paket D was halved: the store-side guarantees, not the gimmicks.
@MainActor
final class DictationRecordTextTests: DeviceStoreTestCase {
    func testSuccessfulSaveKeepsTheTextVerbatim() throws {
        let store = try makeCompanion(in: makeTempDir())
        let original = "DURCH diese hohle Gasse muss er kommen!"
        XCTAssertTrue(store.recordDictation(text: "   ", source: .app), "blank text is ignored, not an error")
        XCTAssertTrue(store.recordDictation(id: "first", text: original, source: .app))
        XCTAssertTrue(store.recordDictation(id: "first", text: original, source: .app), "a recovery re-submit is harmless")
        XCTAssertEqual(store.historyStore.load().filter { $0.id == "first" }.count, 1)
        XCTAssertEqual(store.historyStore.load().first(where: { $0.id == "first" })?.text, original)
    }

    func testCorruptedHistoryIsReportedNotOverwritten() throws {
        let store = try makeCompanion(in: makeTempDir())
        XCTAssertTrue(store.recordDictation(id: "first", text: "Bin in fünf Minuten da.", source: .app))
        try Data([0xff]).write(to: store.historyStore.url)
        XCTAssertFalse(store.recordDictation(text: "Neu", source: .app))
        XCTAssertEqual(try Data(contentsOf: store.historyStore.url), Data([0xff]), "the unreadable file stays for recovery")
    }
}
