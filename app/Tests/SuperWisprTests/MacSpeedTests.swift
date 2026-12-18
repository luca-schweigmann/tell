import ApplicationServices
import Foundation
@_spi(Testing) import TellCore
import XCTest
@testable import SuperWispr

private final class FinalizationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }
    func mark() { lock.withLock { count += 1 } }
}

final class MacSpeedTests: XCTestCase {
    func testStopSoundAndThemeDoNotWaitForPlaybackQueue() throws {
        let engine = try TellSoundEngine(offline: true)   // nie über die echte Tonausgabe
        engine.volume = 0
        let occupied = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        engine.enqueueForTesting {
            XCTAssertFalse(Thread.isMainThread)
            occupied.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        defer { release.signal() }
        XCTAssertEqual(occupied.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().async {
            engine.setTheme(.ceramic)
            engine.play(.recordStop)
            XCTAssertEqual(engine.theme, .ceramic)
            XCTAssertEqual(engine.volume, 0)
            returned.signal()
        }
        XCTAssertEqual(returned.wait(timeout: .now() + 2), .success)
    }

    func testHardwareSnapshotStaysCachedUntilEventAndRejectsLateRead() {
        let cache = AudioDevices.InputCache()
        let usb = AudioDevices.Device(id: 1, uid: "u", name: "USB", bluetooth: false, transport: .usb)
        let bt = AudioDevices.Device(id: 2, uid: "b", name: "BT", bluetooth: true, transport: .bluetooth)
        var calls = 0
        func load() -> AudioDevices.Snapshot {
            calls += 1
            if calls == 2 { cache.invalidate() }
            return .init(inputs: [usb, bt], systemDefault: calls > 2 ? bt : usb)
        }
        XCTAssertEqual(cache.read(load).systemDefault, usb)
        XCTAssertEqual(cache.read(load).systemDefault, usb)
        XCTAssertEqual(calls, 1)
        cache.invalidate()
        let updated = cache.read(load)
        XCTAssertEqual(updated.systemDefault, bt)
        XCTAssertEqual(calls, 3)
        let choice = AudioDevices.resolve(preferredUID: nil, devices: updated.inputs, systemDefault: updated.systemDefault,
                                          avoidBluetooth: true)
        XCTAssertEqual(choice.device, usb)
        XCTAssertEqual(choice.avoidedBluetooth, bt)
    }

    func testSecureBatchDistinguishesAbsentFromFailedAXValues() throws {
        let role = "AXTextField" as NSString
        let password = "AXSecureTextField" as NSString
        var unsupported = AXError.attributeUnsupported
        var failed = AXError.cannotComplete
        let absent = try XCTUnwrap(AXValueCreate(.axError, &unsupported))
        let timeout = try XCTUnwrap(AXValueCreate(.axError, &failed))
        XCTAssertEqual(ContextCapture.decodeField([role, NSNull(), absent])?.secure, false)
        XCTAssertEqual(ContextCapture.decodeField([role, password, absent])?.secure, true)
        XCTAssertEqual(ContextCapture.decodeField([role, absent, NSNumber(value: true)])?.secure, true)
        XCTAssertNil(ContextCapture.decodeField([role, timeout, absent]))
        XCTAssertNil(ContextCapture.decodeField([role, absent, timeout]))
        XCTAssertNil(ContextCapture.decodeField([NSNull(), absent, absent]))
        XCTAssertNil(ContextCapture.decodeField([role]))
    }

    @MainActor
    func testBoostChangeOnlyKeepsActualCohereOutput() async {
        let pcm = SpeedFixtures.audio([(300, false), (1200, true), (500, false)])
        for engine in [LocalSTT.parakeetName, CohereBackend.coreML.statusName, CohereBackend.metal.statusName] {
            let spec = SpeculativeASR(read: { Array(pcm.dropFirst($0)) }, ready: { true }, transcribe: { _, _ in
                LocalSTT.Output(text: "Probe", ms: 1, engine: engine)
            }, profile: .cohereMetal)
            spec.boostTerms = ["Vorher"]
            await spec.tick()
            await spec.settle()
            let hit = await spec.take(final: pcm, terms: ["Nachher"])
            XCTAssertEqual(spec.runs, 1)
            XCTAssertEqual(hit != nil, engine != LocalSTT.parakeetName)
        }
    }

    @MainActor
    func testRecognitionCanFinishBeforeWAVAndPasteDoesNotWaitForWAVFinalization() async {
        let rig = PipelineContracts.Rig()
        let calls = SpeedFixtures.FakeSTT()
        let finalized = FinalizationProbe()
        var pipeline = rig.pipeline(local: { try await calls.run($0, $1) })
        let clock = PhaseClock()
        let pcm = SpeedFixtures.audio([(800, true)])
        pipeline.preRecognize(pcm, terms: [], clock: clock)
        _ = await pipeline.prepared?.task.result
        XCTAssertEqual(calls.calls.count, 1)
        XCTAssertNotNil(clock.ms(.sttDone))
        XCTAssertNil(rig.store.last())
        pipeline.recordingFinalized = { finalized.mark() }
        pipeline.paste = { text in
            // Einfügen wartet 0 ms auf den WAV-Header-Flush; der Text liegt trotzdem schon sicher auf der Platte.
            XCTAssertEqual(finalized.calls, 0)
            XCTAssertEqual(rig.store.last()?.text, text)
            return .pasted
        }
        pipeline.recordingIntact = { url in
            XCTAssertEqual(finalized.calls, 1, "WAV-Abschluss vor `recordingIntact`")
            return FileManager.default.fileExists(atPath: url.path)
        }
        var req = rig.req(raw: true)
        req.clock = clock
        let out = await pipeline.run(samples: pcm, req)
        XCTAssertEqual(out.kind, .pasted(.pasted))
        XCTAssertEqual(out.recordingKept, true)
        XCTAssertEqual(calls.calls.count, 1)
        XCTAssertEqual(finalized.calls, 1)
    }

    @MainActor
    func testPrivateRecordingUsesResolvedURLAfterFinalization() async {
        let rig = PipelineContracts.Rig()
        let source = rig.recording
        let moved = rig.dir.appendingPathComponent("protected/rec-test.wav")
        var pipeline = rig.pipeline(local: PipelineContracts.text("Geheim"))
        pipeline.recordingFinalized = {
            try? FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.moveItem(at: source, to: moved)
        }
        pipeline.recordingResolvedURL = { _ in moved }
        var req = rig.req(raw: true)
        req.incognito = true
        let out = await pipeline.run(samples: [Int16](repeating: 0, count: 16_000), req)
        XCTAssertEqual(out.kind, .pasted(.pasted))
        XCTAssertFalse(out.recordingKept)
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.path), "private WAV wird auch am aufgelösten Pfad gelöscht")
        XCTAssertEqual(rig.pasted, ["Geheim"])
    }

    func testPhaseLogRedactsNamesAndSeparatesAppShotsAndSpeculation() throws {
        let timing = DictationTimings()
        var trace = LatencyLog.Trace(audio_s: 2, after_keyup_ms: 20, stt_ms: 74, mode: "chat", raw: false, context: true,
                                     stt: "ane", streaming: false, stream_chunks: 0, mic: "PRIVATE", context_terms: 2)
        trace.audio_stop_ms = 1
        trace.spec_hit = true
        for shot in [true, false] {
            let line = try XCTUnwrap(timing.line(trace, engine: CohereBackend.metal.statusName, appShot: shot))
            let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            XCTAssertEqual(row["app_shot"] as? Bool, shot)
            XCTAssertEqual(row["stt"] as? String, "cohere-nano-metal")
            XCTAssertEqual(row["stt_ms"] as? Int, 0)
            XCTAssertFalse(line.contains("PRIVATE"))
            for key in ["audio_stop_ms", "wav_ms", "spec_ms", "post_ms", "persist_ms", "paste_ms"] {
                XCTAssertNotNil(row[key] as? Int, key)
            }
        }
        trace.streaming = true
        trace.spec_hit = nil
        timing.noteStreamEngine("parakeet")
        timing.noteStreamEngine("cohere-nano-metal")
        XCTAssertTrue(try XCTUnwrap(timing.line(trace, engine: nil, appShot: false)).contains("mixed"))
        XCTAssertFalse(try XCTUnwrap(timing.line(trace, engine: "PRIVATE", appShot: false)).contains("PRIVATE"))
    }
}
