import AppKit
import TellCore
import XCTest
@testable import SuperWispr

@MainActor
final class SelectionDictationTests: XCTestCase {
    private final class Editor: NSTextView {
        private let undo = UndoManager()
        override var undoManager: UndoManager? { undo }
    }

    private func selection(_ rig: PipelineContracts.Rig) -> DictationRequest {
        var ctx = DictationContext(bundleID: "com.apple.Notes")
        ctx.selectedText = "Alter Entwurf"
        ctx.singleLineField = false
        return rig.req("com.apple.Notes", ctx: ctx, mode: .notes)
    }

    func testSelectionReceivesNormalDictationWithAvailableModel() async throws {
        let rig = PipelineContracts.Rig()
        let model = FakePolishModel()
        model.answer = { _ in "Kurzfassung" }
        let spoken = "Mach das kürzer."
        var pipeline = rig.pipeline(local: PipelineContracts.text(spoken))
        pipeline.polisher = LocalPolisher(engine: .appleIntelligence, model: model)
        let request = selection(rig)
        let editor = Editor(frame: .zero)
        editor.string = try XCTUnwrap(request.ctx.selectedText)
        editor.setSelectedRange(NSRange(location: 0, length: editor.string.utf16.count))
        editor.allowsUndo = true
        pipeline.paste = { text in
            editor.insertText(text, replacementRange: editor.selectedRange())
            return .pasted
        }
        let out = await pipeline.run(samples: [Int16](repeating: 0, count: 16_000), request)
        XCTAssertEqual(model.calls, 0)
        XCTAssertEqual(out.kind, .pasted(.pasted))
        XCTAssertEqual(editor.string, spoken)
        XCTAssertEqual(editor.selectedRange().length, 0)
        try XCTUnwrap(editor.undoManager).undo()
        XCTAssertEqual(editor.string, request.ctx.selectedText)
        XCTAssertEqual(rig.store.last()?.mode, Mode.notes.rawValue)
        let id = try XCTUnwrap(out.id)
        XCTAssertEqual(rig.history.row(id: id)?.mode, Mode.notes.rawValue)
        XCTAssertEqual(rig.history.row(id: id)?.text, spoken)
    }

    func testStreamingWithActiveSelection() async throws {
        let rig = PipelineContracts.Rig()
        let request = selection(rig)
        let enabled = LocalSTT.allowsStreaming(boostTerms: request.boostTerms, engine: .cohereNano)
        let pauses = stride(from: 3.0, to: 60, by: 3.3).map { ($0, 0.4) }
        let audio = StreamingContracts.speech(seconds: 60, pauses: pauses)
        let (stream, result) = await StreamingContracts.replay(audio, fake: StreamingContracts.Fake(), enabled: enabled)
        XCTAssertGreaterThanOrEqual(stream.chunks, 2)
        let text = try XCTUnwrap(result?.text)
        let pipeline = rig.pipeline(local: { _, _ in throw FakeError() })
        let out = await pipeline.run(samples: audio, request, recognized: (text, 40))
        XCTAssertEqual(out.kind, .pasted(.pasted))
        XCTAssertEqual(rig.store.last()?.raw, text)
    }

    func testHistoricalRewriteFailureCanStillBeCorrected() throws {
        let rig = PipelineContracts.Rig()
        let legacy = #"{"ts":1,"mode":"rewrite","status":"rewrite_failed","raw":"bitte kürzen","text":"bitte kürzen"}"#
        try Data(legacy.utf8).write(to: rig.store.url)
        let entry = try XCTUnwrap(rig.store.last())
        XCTAssertEqual(entry.status, "rewrite_failed")
        let id = try XCTUnwrap(rig.history.record(app: nil, mode: entry.mode, raw: entry.raw, text: entry.text,
                                                  sttMs: nil, polishMs: nil))
        let history = DictationHistory(url: rig.dir.appendingPathComponent("history.db"))
        XCTAssertEqual(history.row(id: id)?.mode, "rewrite")
        XCTAssertTrue(history.setCorrected(id: id, corrected: "Bitte kürzen."))
        XCTAssertEqual(rig.history.row(id: id)?.corrected, "Bitte kürzen.")
    }
}
