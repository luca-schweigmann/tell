import Foundation
import XCTest
@testable import SuperWispr

@MainActor
final class InterruptedDictationTests: XCTestCase {
    func testTwoPrivateInterruptionsThenSuccessAndRecoveryInEitherOrder() async throws {
        for secure in [false, true] {
            for reverse in [false, true] {
                try await interruptedPair(secure: secure, reverse: reverse)
            }
        }
    }

    private func interruptedPair(secure: Bool, reverse: Bool) async throws {
        let buffer = RescueBuffer()
        var saved: [(id: UUID, text: String)] = []
        for token in ["Morgen", "Abends"] {
            let rig = PipelineContracts.Rig()
            var p = rig.pipeline(), req = rig.req(raw: true)
            req.incognito = true
            req.appAtKeyUp = req.app
            p.frontApp = { secure ? "x" : "test.call" }
            p.fieldSafetyNow = { secure ? .sensitive : .safe }
            p.rescue = { buffer.keep($0, isPrivate: $1, reason: $2) }
            let result = await p.run(samples: [], req, recognized: (token, 0))
            XCTAssertTrue(result.kind == .rescued(secure ? .secureField : .appSwitched))
            XCTAssertTrue(rig.store.all().isEmpty && !rig.audioKept && rig.pasted.isEmpty && rig.enters == 0)
            saved.append((try XCTUnwrap(buffer.current()?.id), result.text))
        }
        let rig = PipelineContracts.Rig()
        let success = await rig.pipeline().run(samples: [], rig.req(raw: true), recognized: ("Mittags", 0))
        guard case .pasted(.pasted) = success.kind else { return XCTFail() }
        buffer.didDeliver(isPrivate: success.privacy != nil)
        XCTAssertTrue(buffer.current() == nil && buffer.shortcut == .lastPublic)
        XCTAssertEqual(buffer.recover(buttonID: nil) { _,_ in XCTFail(); return false }, .unavailable)
        let entries = buffer.menuEntries()
        XCTAssertEqual(entries.map(\.id), saved.reversed().map(\.id))
        XCTAssertEqual(Set(entries.map(\.title)).count, 2)
        if reverse { saved.reverse() }
        for record in saved {
            XCTAssertFalse(entries.contains { $0.title.contains(record.text) })
            XCTAssertEqual(buffer.copySaved(id: record.id) { text, priv in priv && text == record.text }, .copied(isPrivate: true))
        }
        XCTAssertTrue(rig.pasted == [success.text] && rig.enters == 0)
        XCTAssertEqual(buffer.shortcut, .lastPublic)
    }

    func testExpiryDoesNotExposePreviousDraftAndNeverRefreshesOnCopy() async throws {
        let start = Date(), buffer = RescueBuffer()
        buffer.keep("A", isPrivate: false, reason: .appSwitched, now: start)
        buffer.keep("B", isPrivate: true, reason: .secureField, now: start)
        let id = try XCTUnwrap(buffer.current(now: start)?.id)
        XCTAssertEqual(buffer.copySaved(id: id, now: start + 599) { _,priv in priv }, .copied(isPrivate: true))
        XCTAssertEqual(buffer.copySaved(id: id, now: start + 600) { _,_ in XCTFail(); return true }, .unavailable)
        XCTAssertNil(buffer.current(now: start + 600))
        XCTAssertEqual(buffer.shortcut, .unavailable)
        XCTAssertEqual(buffer.menuEntries(now: start + 600).count, 1)
        buffer.didDeliver(isPrivate: true)
        XCTAssertEqual(buffer.shortcut, .unavailable)
    }

    func testAlreadyThereOnlyDismissesChosenAttemptAndBlocksDuplicate() async throws {
        let buffer = RescueBuffer()
        buffer.keep("A", isPrivate: true, reason: .secureField)
        let first = try XCTUnwrap(buffer.current()?.id)
        XCTAssertFalse(buffer.dismiss(id: first))
        buffer.keep("B", isPrivate: false, reason: .sendUnconfirmed)
        let last = try XCTUnwrap(buffer.current()?.id)
        XCTAssertFalse(buffer.dismiss(id: first))
        XCTAssertTrue(buffer.dismiss(id: last))
        XCTAssertFalse(buffer.dismiss(id: last))
        XCTAssertEqual(buffer.copySaved(id: last) { _,_ in XCTFail(); return false }, .unavailable)
        XCTAssertEqual(buffer.menuEntries().map(\.id), [first])
        XCTAssertTrue(buffer.current() == nil && buffer.shortcut == .unavailable)
    }

    func testUnconfirmedRetryChangesToCopyOnlyAndDoesNotReviveAfterSuccess() async throws {
        let buffer = RescueBuffer()
        buffer.keep("A", isPrivate: false, reason: .clipboardChanged)
        let item = try XCTUnwrap(buffer.current())
        XCTAssertEqual(buffer.recover(buttonID: item.id) { _,_ in false }, .insert(item))
        buffer.updateReason(id: item.id, to: .notDelivered)
        XCTAssertEqual(buffer.recover(buttonID: nil) { _,_ in false }, .offerCopy)
        XCTAssertEqual(buffer.recover(buttonID: item.id) { _,_ in true }, .copied(isPrivate: false))
        buffer.didDeliver()
        XCTAssertEqual(buffer.recover(buttonID: item.id) { _,_ in XCTFail(); return true }, .unavailable)
    }

    func testHistoryLimitNeverDisplacesPrivateText() async throws {
        let buffer = RescueBuffer()
        buffer.keep("A", isPrivate: true, reason: .secureField)
        let id = try XCTUnwrap(buffer.current()?.id)
        for _ in 0..<1000 { buffer.keep("B", isPrivate: false, reason: .appSwitched) }
        XCTAssertEqual(buffer.menuEntries().count, RescueBuffer.historyLimit + 1)
        XCTAssertEqual(buffer.copySaved(id: id) { text, priv in priv && text == "A" }, .copied(isPrivate: true))
    }

    func testCatchupRetainsAllFiveAndCannotTakeOverANewerShortcut() async throws {
        let start = Date(), buffer = RescueBuffer()
        buffer.didDeliver(now: start)
        for i in [3, 5, 1, 4, 2] {
            buffer.keep("A", isPrivate: false, reason: .modelWasLoading, now: start + 30,
                        queuedAt: start - Double(i))
        }
        XCTAssertEqual(buffer.menuEntries().count, 5)
        XCTAssertEqual(buffer.shortcut, .lastPublic)
        XCTAssertNil(buffer.current())
        buffer.keep("B", isPrivate: true, reason: .sendUnconfirmed, now: start + 31)
        let id = try XCTUnwrap(buffer.current()?.id)
        buffer.keep("C", isPrivate: false, reason: .modelWasLoading, now: start + 32, queuedAt: start + 1)
        XCTAssertEqual(buffer.current()?.id, id)
        XCTAssertTrue(buffer.dismiss(id: id))
        XCTAssertEqual(buffer.shortcut, .unavailable)
        XCTAssertEqual(buffer.copySaved(id: id) { text, priv in priv && text == "B" }, .copied(isPrivate: true))
    }
}
