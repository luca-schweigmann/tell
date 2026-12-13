import Foundation
import XCTest
@testable import SuperWispr

@MainActor
final class T3RecoveryTests: XCTestCase {
    // Gleicher Rückgabewert bei drei verschiedenen Zuständen des Editors. Keine echte Zwischenablage.
    func testAmbiguousPasteNeverRepeatsOrSends() async throws {
        for arrival in ["sofort", "spät", "fehlt"] {
            let buffer = RescueBuffer(), rig = PipelineContracts.Rig()
            var p = rig.pipeline()
            var field = "", clipboard = "", attempts = 0
            p.paste = { text in
                attempts += 1
                if arrival == "sofort" { field += text }
                return .pasted
            }
            p.rescue = { buffer.keep($0, isPrivate: $1, reason: $2) }
            let request = rig.req("com.t3tools.t3code", raw: true, enter: true)
            let out = await p.run(samples: [], request, recognized: ("Testwort", 0))
            XCTAssertTrue(out.kind == .rescued(.sendUnconfirmed) && !out.sent && !out.text.isEmpty)
            let id = try XCTUnwrap(buffer.current()?.id)
            let copy: (String, Bool) -> Bool = { text, _ in clipboard = text; return true }
            XCTAssertTrue(buffer.recover(buttonID: nil, copy: copy) == .offerCopy)
            XCTAssertTrue(clipboard.isEmpty)
            if arrival == "spät" { field += out.text }
            for _ in 0..<2 {
                XCTAssertTrue(buffer.recover(buttonID: id, copy: copy) == .copied(isPrivate: false))
                XCTAssertTrue(buffer.recover(buttonID: nil, copy: copy) == .offerCopy)
            }
            XCTAssertTrue(clipboard == out.text && field == (arrival == "fehlt" ? "" : out.text))
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(rig.enters, 0)
            buffer.didDeliver()
            XCTAssertNil(buffer.current()?.id)
        }
    }

    func testPrivateCopyFailureExpiryAndStaleButton() throws {
        let buffer = RescueBuffer()
        buffer.keep("A", isPrivate: true, reason: .sendUnconfirmed)
        let id = try XCTUnwrap(buffer.current()?.id)
        XCTAssertTrue(buffer.recover(buttonID: id) { _, _ in false } == .copyFailed)
        buffer.didDeliver()
        XCTAssertNil(buffer.current())
        XCTAssertTrue(buffer.copySaved(id: id) { text, priv in priv && text == "A" } == .copied(isPrivate: true))
        buffer.keep("B", isPrivate: true, reason: .sendUnconfirmed)
        XCTAssertTrue(buffer.recover(buttonID: id) { _, _ in XCTFail(); return true } == .unavailable)
        let next = try XCTUnwrap(buffer.current()?.id)
        XCTAssertNil(buffer.current(now: Date().addingTimeInterval(601))?.id)
        XCTAssertTrue(buffer.recover(buttonID: next) { _, _ in XCTFail(); return true } == .unavailable)
    }

    func testBeforePasteVersusAfterPasteAndConfirmedReturn() async {
        for scenario in ["vorher", "nachher", "bestätigt"] {
            let buffer = RescueBuffer(), rig = PipelineContracts.Rig()
            var p = rig.pipeline()
            p.rescue = { buffer.keep($0, isPrivate: $1, reason: $2) }
            p.returnTarget = ReturnTarget(focused: {
                scenario != "vorher" && (scenario != "nachher" || rig.pasted.isEmpty)
            }, state: { (rig.pasted.first ?? "", CFRange(location: 0, length: 0)) })
            let out = await p.run(samples: [], rig.req(raw: true, enter: true), recognized: ("Testwort", 0))
            XCTAssertEqual(rig.enters, scenario == "bestätigt" ? 1 : 0)
            XCTAssertEqual(rig.pasted.count, scenario == "vorher" ? 0 : 1)
            let action = buffer.recover(buttonID: nil) { _, _ in XCTFail(); return false }
            switch scenario {
            case "vorher":
                guard case .insert = action, out.kind == .rescued(.focusChanged) else { return XCTFail() }
            case "nachher": XCTAssertTrue(action == .offerCopy)
            default: XCTAssertTrue(out.sent && action == .unavailable)
            }
        }
    }
}
