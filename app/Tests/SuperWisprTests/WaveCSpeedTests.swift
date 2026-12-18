import AVFoundation
import Foundation
@testable import CohereMetal
@testable import SuperWispr
import XCTest

@MainActor
private final class ProbeField {
    var value = ""
}

@MainActor
final class WaveCSpeedTests: XCTestCase {
    // MARK: DeliveryProbe: schneller Erstcheck, volles 350-ms-Budget, harter Fehlschlag

    func testDeliveryProbePollCurveIsFastAndFitsBudget() {
        let delays = DeliveryProbe.pollDelaysMs
        XCTAssertEqual(DeliveryProbe.confirmTimeoutMs, 350)
        XCTAssertEqual(delays, [2, 4, 8, 15, 25, 45, 80, 120])
        XCTAssertTrue(delays.allSatisfy { $0 > 0 && $0 <= 120 })
        XCTAssertEqual(delays, delays.sorted())
        XCTAssertLessThanOrEqual(delays.prefix(3).reduce(0, +), 15, "schnelle App bestätigt in wenigen ms")
        XCTAssertLessThanOrEqual(delays.reduce(0, +), 350)
        XCTAssertEqual(DeliveryProbe.pollDelayMs(attempt: -1), delays[0])
        XCTAssertEqual(DeliveryProbe.pollDelayMs(attempt: delays.count + 5), delays.last)
    }

    func testDeliveryProbeConfirmsFastAppWithoutLongSleep() async {
        let field = ProbeField()
        let probe = DeliveryProbe(before: "", range: CFRange(location: 0, length: 0), text: "Hallo") { field.value }
        let update = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(3))
            field.value = "Hallo"
        }
        let t0 = ProcessInfo.processInfo.systemUptime
        let ok = await probe.confirmed(immediate: false)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        await update.value
        XCTAssertTrue(ok)
        XCTAssertLessThan(elapsedMs, 80, "native App muss ohne langen Fix-Sleep bestätigt sein (\(elapsedMs) ms)")
    }

    func testDeliveryProbeConfirmRejectsForeignValueImmediately() async {
        let field = ProbeField()
        let probe = DeliveryProbe(before: "", range: CFRange(location: 0, length: 0), text: "Hallo") { field.value }
        let update = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(3))
            field.value = "Fremd"
        }
        let t0 = ProcessInfo.processInfo.systemUptime
        let ok = await probe.confirmed(immediate: false)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        await update.value
        XCTAssertFalse(ok)
        XCTAssertLessThan(elapsedMs, 120, "fremder Inhalt darf nicht das ganze Zeitfenster verbrauchen")
    }

    func testDeliveryProbeUnchangedUsesWholeRemainingBudget() async {
        let field = ProbeField()
        let probe = DeliveryProbe(before: "", range: CFRange(location: 0, length: 0), text: "Hallo") { field.value }
        let t0 = ProcessInfo.processInfo.systemUptime
        let ok = await probe.confirmed(immediate: false, timeoutMs: 60)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        XCTAssertFalse(ok)
        // Mit den Stufen 2,4,8,15,25 sind 54 ms verbraucht; die letzte Stufe wird auf die Restzeit gekappt (6 ms).
        XCTAssertGreaterThanOrEqual(elapsedMs, 54)
        XCTAssertLessThan(elapsedMs, 130)
    }

    func testDeliveryProbeDirectWriteStillReadsOnceWithoutWaiting() async {
        let field = ProbeField()
        field.value = "Hallo"
        let probe = DeliveryProbe(before: "", range: CFRange(location: 0, length: 0), text: "Hallo") { field.value }
        let t0 = ProcessInfo.processInfo.systemUptime
        let ok = await probe.confirmed(immediate: true)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        XCTAssertTrue(ok)
        XCTAssertLessThan(elapsedMs, 30)
    }

    // MARK: CohereSTT: optionale ANE-Erkennung und sauberer GPU-Fallback

    func testCohereMetalANEEncoderDetectionAndFallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-wavec-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CohereModelPaths(models: root)
        try FileManager.default.createDirectory(at: paths.metalDir, withIntermediateDirectories: true)
        XCTAssertFalse(paths.metalHasANEEncoder)
        XCTAssertEqual(CohereSTT.metalEncoder(hasANEEncoder: false), .gpu)
        XCTAssertEqual(CohereSTT.metalEncoder(hasANEEncoder: true), .neuralEngine)
        XCTAssertFalse(CohereModelPaths.metalRequired.contains("encoder.mlmodelc"), "ANE-Modell bleibt optional")

        let ane = paths.metalDir.appendingPathComponent("encoder.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: ane, withIntermediateDirectories: true)
        XCTAssertTrue(paths.metalHasANEEncoder)

        enum Boom: Error { case failed }
        var tried: [Engine.EncoderBackend] = []
        let fallback = try CohereSTT.makeMetalTranscriber(encoder: .neuralEngine) { encoder in
            tried.append(encoder)
            if encoder == .neuralEngine { throw Boom.failed }
            return "gpu"
        }
        XCTAssertEqual(fallback, "gpu")
        XCTAssertEqual(tried, [.neuralEngine, .gpu])

        tried.removeAll()
        let direct = try CohereSTT.makeMetalTranscriber(encoder: .neuralEngine) { encoder in
            tried.append(encoder)
            return "ane"
        }
        XCTAssertEqual(direct, "ane")
        XCTAssertEqual(tried, [.neuralEngine])

        tried.removeAll()
        XCTAssertThrowsError(try CohereSTT.makeMetalTranscriber(encoder: .gpu) { encoder -> String in
            tried.append(encoder)
            throw Boom.failed
        })
        XCTAssertEqual(tried, [.gpu])
    }

    func testCohereKeepWarmUsesShortSilenceAboveMinimumFrames() {
        let hop = 160 // 10-ms Mel-Schritte
        XCTAssertGreaterThanOrEqual(Engine.keepWarmSamples, 2_400)
        XCTAssertLessThanOrEqual(Engine.keepWarmSamples, 3_200)
        XCTAssertEqual(Engine.keepWarmSamples % hop, 0)
        let frames = Engine.keepWarmSamples / hop
        XCTAssertGreaterThanOrEqual(frames, 2, "Encoder braucht mindestens T >= 2")
        XCTAssertLessThan(Engine.keepWarmSamples, 16_000, "deutlich kürzer als der alte 1-s-Puffer")
    }

    // MARK: Streaming-Puffer: exakte Bereiche, keine unnötigen Kopien/Allokationen

    func testAudioCaptureSnapshotRangeCopiesExactSliceAndHonoursGeneration() throws {
        let cap = AudioCapture(observeDevices: false)
        _ = try cap.begin(spool: nil, usePreRoll: false, startEngine: false)
        let gen = try XCTUnwrap(cap.recordingGeneration)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        for block in 0..<3 {
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600))
            buf.frameLength = 1_600
            let samples = try XCTUnwrap(buf.floatChannelData?[0])
            for i in 0..<1_600 {
                let t = Double(block * 1_600 + i) / 16_000
                samples[i] = Float(0.3 * sin(2 * .pi * 220 * t))
            }
            cap.ingest(buf)
        }
        let all = cap.snapshotSamples(generation: gen)
        XCTAssertGreaterThan(all.count, 4_000)
        let lo = 240, hi = 1_760
        XCTAssertEqual(cap.snapshotSamples(in: lo..<hi, generation: gen), Array(all[lo..<hi]))
        XCTAssertEqual(cap.snapshotSamples(from: lo, generation: gen), Array(all[lo...]))
        XCTAssertEqual(cap.snapshotSamples(in: lo..<100_000, generation: gen), Array(all[lo...]))
        XCTAssertTrue(cap.snapshotSamples(in: 100..<100, generation: gen).isEmpty)
        XCTAssertTrue(cap.snapshotSamples(in: (all.count + 10)..<(all.count + 20), generation: gen).isEmpty)
        XCTAssertTrue(cap.snapshotSamples(in: 0..<100, generation: gen + 1).isEmpty)
        _ = cap.cancel()
        XCTAssertTrue(cap.snapshotSamples(in: 0..<100, generation: gen).isEmpty)
    }

    func testSpeechActivityChunkingMatchesSingleBufferAndGrowsGeometrically() {
        let pcm = SpeedFixtures.audio([(300, false), (900, true), (400, false)])
        let single = SpeechActivity(pcm)
        var chunked = SpeechActivity()
        var at = 0, index = 0
        let sizes = [1_600, 1_234, 77, 1_600, 159, 4_096, 3, 1_601, 800]
        while at < pcm.count {
            let end = min(pcm.count, at + sizes[index % sizes.count])
            if index % 2 == 0 { chunked.append(Array(pcm[at..<end])) } else { chunked.append(pcm[at..<end]) }
            at = end
            index += 1
        }
        XCTAssertEqual(chunked.db, single.db)
        XCTAssertEqual(chunked.samples, single.samples)
        XCTAssertEqual(chunked.trailingSilenceFrames(), single.trailingSilenceFrames())

        var long = SpeechActivity()
        let block = [Int16](repeating: 1_000, count: 1_600)
        for _ in 0..<500 { long.append(block) }
        XCTAssertEqual(long.db.count, 5_000)
        XCTAssertGreaterThan(long.db.capacity, long.db.count, "geometrisches Wachstum statt Reallokation je Tick")
    }
}
