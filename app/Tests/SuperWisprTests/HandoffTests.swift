import Foundation
import XCTest
@testable import SuperWispr

@MainActor
final class HandoffTests: XCTestCase {
    func testPrivateFallbackWaitsForExplicitCopy() async throws {
        for send in [false, true] {
            let rig = PipelineContracts.Rig(), saved = RescueBuffer()
            var pipeline = rig.pipeline(), req = rig.req(raw: true, enter: send)
            req.incognito = true
            var writes = 0, count = 1
            pipeline.pastePrivately = { _ in
                Paster.handoff(insert: false, incognito: true, initial: count, count: { count }, writeText: {
                    writes += 1
                    count += 1
                    return count
                }, paste: { XCTFail() }, restore: { _ in XCTFail() })
            }
            pipeline.rescue = { saved.keep($0, isPrivate: $1, reason: $2) }
            let out = await pipeline.run(samples: [], req, recognized: ("Probe", 0))
            XCTAssertEqual(writes, 0)
            XCTAssertTrue(!out.sent && rig.enters == 0 && rig.store.all().isEmpty && !rig.audioKept)
            let item = try XCTUnwrap(saved.current())
            XCTAssertTrue(item.isPrivate && item.reason == .privateCopyRequired && item.reason.copyOnly)
            XCTAssertFalse(item.reason.mayAlreadyBeInserted || saved.dismiss(id: item.id))
            XCTAssertEqual(saved.recover(buttonID: nil) { _, _ in XCTFail(); return false }, .offerCopy)
            let action = saved.recover(buttonID: item.id) { text, privateCopy in
                XCTAssertTrue(privateCopy && text == out.text)
                writes += 1
                return true
            }
            XCTAssertEqual(action, .copied(isPrivate: true))
            XCTAssertEqual(writes, 1)
        }
    }

    func testFailedOrDisplacedCopyCannotTriggerPasteOrRestore() async {
        for failure in ["write", "before", "after", "none"] {
            for insert in [true, false] {
                for keep in [true, false] {
                    var count = failure == "before" ? 2 : 1
                    var writes = 0, pastes = 0, restores = 0
                    let result = Paster.handoff(insert: insert, incognito: false, initial: 1, count: { count }, writeText: {
                        writes += 1
                        count = failure == "after" ? 3 : 2
                        return failure == "write" ? -1 : 2
                    }, paste: { pastes += 1 }, restore: { ours in
                        XCTAssertEqual(ours, 2)
                        if !keep { restores += 1 }
                    })
                    XCTAssertEqual(writes, failure == "before" ? 0 : 1)
                    let valid = failure == "none"
                    XCTAssertEqual(pastes, valid && insert ? 1 : 0)
                    XCTAssertEqual(restores, valid && insert && !keep ? 1 : 0)
                    XCTAssertTrue(result == (valid ? (insert ? .pasted : .clipboardOnly) : .clipboardChanged))
                }
            }
        }
    }

    func testAttemptedDirectWriteCannotFallThroughToAnotherPaste() async {
        for echo in [nil, "", "A"] as [String?] {
            for accepted in [false, true] {
                var attempts = 0
                let probe = DeliveryProbe(before: "", range: CFRange(location: 0, length: 0), text: "A") { echo }
                let result = await Paster.attemptDirect(probe: probe) { attempts += 1; return accepted }
                XCTAssertEqual(attempts, 1)
                XCTAssertEqual(result, accepted && echo == "A" ? .pasted : .notDelivered)
            }
        }
    }

    func testKeepBeforeAttemptAndCopyOnlyAfterAttempt() async throws {
        for result in [PasteResult.clipboardChanged, .notDelivered] {
            for priv in [true, false] {
                let rig = PipelineContracts.Rig(), buffer = RescueBuffer()
                var pipeline = rig.pipeline(), req = rig.req(raw: true, enter: true)
                req.incognito = priv
                rig.pasteResult = result
                pipeline.rescue = { buffer.keep($0, isPrivate: $1, reason: $2) }
                let out = await pipeline.run(samples: [], req, recognized: ("A", 0))
                let item = try XCTUnwrap(buffer.current())
                XCTAssertTrue(item.text == out.text && item.isPrivate == priv)
                XCTAssertTrue(out.kind == .rescued(item.reason) && !out.sent && rig.enters == 0)
                XCTAssertTrue(rig.store.all().isEmpty == priv && rig.audioKept != priv)
                let action = buffer.recover(buttonID: nil) { _,_ in XCTFail(); return false }
                XCTAssertEqual(action, result == .notDelivered ? .offerCopy : .insert(item))
            }
        }
    }

    func testOverlappingCopiesRestoreOriginalWithoutRevivingPrivateText() async {
        for original in ["", "A"] {
            for reverse in [false, true] {
                var pending = PendingClipboard<String>()
                pending.remember(original, board: "test", ours: 1)
                let snapshot = pending.original(board: "test", count: 1) { XCTFail(); return "B" }
                XCTAssertEqual(snapshot, original)
                pending.remember(snapshot, board: "test", ours: 2)
                for id in reverse ? [2, 1] : [1, 2] {
                    let result = pending.finish(board: "test", ours: id, current: 2)
                    XCTAssertEqual(result, id == 2 ? original : nil)
                }
                XCTAssertNil(pending.finish(board: "test", ours: 2, current: 2))
            }
        }
    }

    func testForeignCopyBetweenDictationsWinsAndBoardsAreIndependent() async {
        var pending = PendingClipboard<String>()
        pending.remember("A", board: "first", ours: 1)
        XCTAssertEqual(pending.original(board: "second", count: 1) { "B" }, "B")
        XCTAssertEqual(pending.original(board: "first", count: 2) { "C" }, "C")
        XCTAssertNil(pending.finish(board: "first", ours: 1, current: 2))
        XCTAssertEqual(pending.original(board: "first", count: 1) { "D" }, "D")
    }
}
