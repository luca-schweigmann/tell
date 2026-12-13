import AppKit
import XCTest
@testable import SuperWispr

@MainActor
final class NativeEchoTests: XCTestCase {
    // Echtes AppKit-Textsystem ohne Fenster, Eingabeereignis, Netzwerk oder Pasteboard.
    func testNativeField() async throws {
        for scenario in ["sofort", "spät", "fremd", "fehlt"] {
            let field = NSTextView(frame: .zero)
            field.allowsUndo = false
            field.isRichText = false
            field.string = "👋 alt!"
            field.setSelectedRange(NSRange(location: 3, length: 3))
            XCTAssertNil(field.window)
            let rig = PipelineContracts.Rig()
            var pipeline = rig.pipeline(), writes = 0
            pipeline.paste = { text in
                let range = field.selectedRange()
                var reads = 0
                let probe = DeliveryProbe(before: field.string, range: CFRange(location: range.location, length: range.length),
                                          text: text) {
                    reads += 1
                    if scenario == "spät", reads == 2 { field.insertText(text, replacementRange: field.selectedRange()) }
                    return field.string
                }
                let result = await Paster.attemptDirect(probe: probe) {
                    writes += 1
                    if scenario == "sofort" { field.insertText(text, replacementRange: field.selectedRange()) }
                    if scenario == "fremd" { field.insertText("X", replacementRange: field.selectedRange()) }
                    return true
                }
                if scenario == "sofort" || scenario == "fremd" { XCTAssertEqual(reads, 1) }
                if scenario == "spät" { XCTAssertEqual(reads, 2) }
                return result
            }
            let out = await pipeline.run(samples: [], rig.req(raw: true), recognized: ("Testwort", 0))
            XCTAssertTrue(writes == 1 && rig.enters == 0 && field.window == nil)
            let exact = field.string == "👋 " + out.text + "!"
            XCTAssertTrue((out.kind == .pasted(.pasted)) == exact, scenario)
        }
    }

    func testImmediateNextDictationDoesNotAuthorizeEarlierReturn() async {
        for nextRecording in [true, false] {
            let field = NSTextView(frame: .zero)
            field.allowsUndo = false
            let rig = PipelineContracts.Rig(), saved = RescueBuffer()
            var pipeline = rig.pipeline(), generation = 1, writes = 0
            let initial = generation
            pipeline.stillCurrent = { generation == initial }
            pipeline.returnTarget = ReturnTarget(focused: { true }, state: {
                (field.string, CFRange(location: field.selectedRange().location, length: 0))
            })
            pipeline.rescue = { saved.keep($0, isPrivate: $1, reason: $2) }
            pipeline.paste = { text in
                let probe = DeliveryProbe(before: field.string, range: CFRange(location: 0, length: 0), text: text) {
                    field.string
                }
                return await Paster.attemptDirect(probe: probe) {
                    writes += 1
                    field.insertText(text, replacementRange: field.selectedRange())
                    if nextRecording { generation += 1 }
                    return true
                }
            }
            var req = rig.req(raw: true, enter: true)
            req.incognito = true
            let result = await pipeline.run(samples: [], req, recognized: ("Testwort", 0))
            XCTAssertTrue(writes == 1 && field.string == result.text && !field.string.isEmpty)
            XCTAssertTrue(rig.store.all().isEmpty && !rig.audioKept && rig.history.count() == 0)
            XCTAssertEqual(rig.enters, initial == generation ? 1 : 0)
            XCTAssertTrue(result.sent == !nextRecording)
            if nextRecording {
                XCTAssertTrue(saved.current()?.isPrivate == true && saved.current()?.reason == .sendUnconfirmed)
            }
        }
    }

    func testSameAppDifferentFieldBeforeOrdinaryPaste() async {
        let rig = PipelineContracts.Rig(), saved = RescueBuffer()
        var pipeline = rig.pipeline()
        pipeline.returnTarget = ReturnTarget(focused: { false }, state: { XCTFail(); return (nil, nil) })
        pipeline.rescue = { saved.keep($0, isPrivate: $1, reason: $2) }
        var req = rig.req(raw: true)
        req.incognito = true
        let result = await pipeline.run(samples: [], req, recognized: ("Testwort", 0))
        XCTAssertTrue(rig.pasted.isEmpty && rig.enters == 0)
        XCTAssertTrue(result.kind == .rescued(.focusChanged) && saved.current()?.isPrivate == true)
    }
}
