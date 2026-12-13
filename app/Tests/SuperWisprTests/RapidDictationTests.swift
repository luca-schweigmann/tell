import AppKit
import AVFoundation
import TellCore
import XCTest
@testable import SuperWispr

@MainActor
final class RapidDictationTests: XCTestCase {
    func testReleaseOrderWinsOverPreparationOrder() async {
        let q = SerialQueue()
        let field = NSTextView(frame: .zero)
        field.allowsUndo = false
        let (ready, signal) = AsyncStream<Void>.makeStream()
        var prepared: [Int] = []
        let a = q.enqueue {
            for await _ in ready { break }
            prepared.append(1)
            return { field.insertText("A", replacementRange: field.selectedRange()) }
        }
        XCTAssertTrue(q.hasPending)
        let skipped = q.enqueue { nil }
        let b = q.enqueue {
            prepared.append(2)
            signal.yield()
            return { field.insertText("B", replacementRange: field.selectedRange()) }
        }
        await a.value
        await skipped.value
        await b.value
        XCTAssertFalse(q.hasPending)
        XCTAssertEqual(prepared, [2, 1])
        XCTAssertNil(field.window)
        XCTAssertTrue(field.string == "AB", "Kurzes Diktat hat langes überholt")
    }

    func testSecondPhraseUsesCursorAfterFirstInsertion() async {
        for (start, spoken, expected) in [("Morgen.", "Dann weiter.", "Morgen. Dann weiter."),
                                          ("Wir", "Gehen los.", "Wir gehen los."),
                                          ("Wir ", "Gehen los.", "Wir gehen los."),
                                          ("📍 Hier", "Geht es los.", "📍 Hier geht es los.")] {
            let rig = PipelineContracts.Rig()
            var pipeline = rig.pipeline()
            let field = NSTextView(frame: .zero)
            field.allowsUndo = false
            let request = rig.req(raw: true)  // beim Sprechbeginn noch leer
            field.insertText(start, replacementRange: field.selectedRange())
            pipeline.followsPending = true
            pipeline.returnTarget = ReturnTarget(focused: { true }, state: {
                (field.string, CFRange(location: field.selectedRange().location, length: 0))
            })
            var writes = 0
            pipeline.paste = {
                writes += 1
                field.insertText($0, replacementRange: field.selectedRange())
                return .pasted
            }
            let out = await pipeline.run(samples: [], request, recognized: (spoken, 0))
            XCTAssertTrue(out.kind == .pasted(.pasted) && writes == 1 && field.window == nil)
            XCTAssertTrue(field.string == expected, "Satzanschluss")
        }
    }

    func testNewSelectionAndChangedFieldAreNeverOverwrittenByQueuedSpeech() async {
        for selected in [true, false] {
            let rig = PipelineContracts.Rig(), saved = RescueBuffer()
            var pipeline = rig.pipeline()
            pipeline.followsPending = selected
            pipeline.stillCurrent = { selected }
            pipeline.originalFieldFocused = { false }
            if selected {
                pipeline.returnTarget = ReturnTarget(focused: { true }, state: {
                    ("Test", CFRange(location: 0, length: 4))
                })
            }
            pipeline.rescue = { saved.keep($0, isPrivate: $1, reason: $2) }
            let out = await pipeline.run(samples: [], rig.req(raw: true, enter: true), recognized: ("Weiter.", 0))
            XCTAssertTrue(out.kind == .rescued(.focusChanged) && saved.current()?.text == out.text)
            XCTAssertTrue(rig.pasted.isEmpty && rig.enters == 0)
        }
    }

    func testNoExtraTextReadOnSoloPrivateOrCodeInput() async {
        for mode in ["solo", "privat", "code"] {
            let rig = PipelineContracts.Rig()
            var pipeline = rig.pipeline(), req = rig.req(raw: true, mode: mode == "code" ? .code : .default)
            req.incognito = mode == "privat"
            pipeline.followsPending = mode != "solo"
            pipeline.returnTarget = ReturnTarget(focused: { true }, state: { XCTFail(); return (nil, nil) })
            pipeline.originalFieldFocused = { XCTFail(); return false }
            _ = await pipeline.run(samples: [], req, recognized: ("Test.", 0))
            XCTAssertEqual(rig.pasted.count, 1)
        }
    }

    func testExistingCaptureContract() async {
        var count = 0
        await CaptureContracts.run { _, ok, _ in
            count += 1
            XCTAssertTrue(ok, "Aufnahmeprüfung \(count)")
        }
        XCTAssertGreaterThanOrEqual(count, 8)
    }

    // A hat keinen Spool (privat). B schreibt wie ein normales Diktat in eine isolierte WAV.
    func testWarmStartNeverImportsPreviousDictation() async throws {
        for gap in [-1, 0, 80, 300, 450] {
            let input = AudioCapture(observeDevices: false)
            input.simulateRunning = true
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let spool = try RecordingSpool(directory: dir)
            var phase = 0.0
            try input.begin(spool: nil, usePreRoll: true, startEngine: false)
            let first = try XCTUnwrap(input.recordingGeneration)
            for _ in 0..<5 {
                input.ingest(CaptureContracts.buffer(rate: 48_000, channels: 1, frames: 4800, phase: &phase))
            }
            var a: [Int16] = []
            if gap >= 0 { a = await input.end(tailMs: 0, generation: first) }
            if gap > 0 { input.ingest(CaptureContracts.silence(rate: 48_000, frames: gap * 48)) }
            let pre = try input.begin(spool: spool, usePreRoll: true, startEngine: false)
            if gap < 0 { a = await input.end(tailMs: 0, generation: first) }
            input.ingest(CaptureContracts.silence(rate: 48_000, frames: 4800))
            let b = await input.end(tailMs: 0)
            let file = try WavReader.read16kMono(XCTUnwrap(spool.finalize()).path)
            XCTAssertTrue(abs(a.count - 8000) <= 2 && a.contains { abs(Int($0)) > 1000 })
            XCTAssertEqual(pre, max(0, min(300, gap)) * 16, "Abstand ms \(gap)")
            XCTAssertTrue(b == file && file.allSatisfy { abs(Int($0)) <= 8 }, "fremdes Signal bei \(gap) ms")
        }
    }

    func testWarmStartKeepsNewLeadingSpeech() async throws {
        let input = AudioCapture(observeDevices: false)
        input.simulateRunning = true
        var phase = 0.0
        try input.begin(spool: nil, usePreRoll: false, startEngine: false)
        input.ingest(CaptureContracts.silence(rate: 48_000, frames: 4800))
        _ = input.cancel()
        input.ingest(CaptureContracts.buffer(rate: 48_000, channels: 1, frames: 4800, phase: &phase))
        let pre = try input.begin(spool: nil, usePreRoll: true, startEngine: false)
        XCTAssertEqual(pre, 1600)
        XCTAssertTrue(input.cancel().prefix(400).contains { abs(Int($0)) > 1000 })
    }
}

extension RapidDictationTests {
    func testStopKeepsConverterTailAndSpoolAtBothSpeechBoundaries() async throws {
        for quiet in [true, false] {
            let input = AudioCapture(observeDevices: false)
            input.simulateRunning = true
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let spool = try RecordingSpool(directory: dir)
            var phase = 0.0
            try input.begin(spool: spool, usePreRoll: false, startEngine: false)
            let generation = try XCTUnwrap(input.recordingGeneration)
            for _ in 0..<8 {
                input.ingest(CaptureContracts.buffer(rate: 48_000, channels: 1, frames: 4800, phase: &phase))
            }
            let observed = input.snapshotSamples(generation: generation).dropLast(17)
            if quiet { input.ingest(CaptureContracts.silence(rate: 48_000, frames: 19200)) }
            let result = await input.endAdaptive(generation: generation, observed: (SpeechActivity(observed), observed.count))
            XCTAssertEqual(result.tailMs == 0, quiet)
            let file = spool.finish()
            XCTAssertTrue(file.complete)
            let pcm = try WavReader.read16kMono(XCTUnwrap(file.url).path)
            XCTAssertTrue(result.samples == pcm)
            XCTAssertLessThanOrEqual(abs(pcm.count - (quiet ? 19200 : 12800)), 2)
            XCTAssertEqual(pcm.suffix(160).contains { abs(Int($0)) > 1000 }, !quiet)
        }
    }
}
