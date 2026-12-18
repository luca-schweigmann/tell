import AppKit
import Foundation
import TellCore
import XCTest
@testable import SuperWispr

private final class O1Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// Welle O1: P0-Datenverlust-Fixes (Trailing-Capture/Spool, Voice-Edit-Bindung, Paster 3-State, leeres
/// Streaming-Stück) und P1-Hebel (Queue-Entkopplung, adaptive Spekulation, PillPhaseGate/HUD, Session-Bindungen).
@MainActor
final class WaveO1OracleTests: XCTestCase {
    private func tempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-o1-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: P0 #1 — Trailing-Capture & Spool-Fehler

    func testTerminationPlanNeverCancelsTrailingCapture() {
        XCTAssertEqual(AppController.terminationPlan(recordingActive: true, captureRecording: true, pendingDictation: false),
                       .finishRecording)
        XCTAssertEqual(AppController.terminationPlan(recordingActive: false, captureRecording: true, pendingDictation: true),
                       .waitForTrailingCapture)
        XCTAssertEqual(AppController.terminationPlan(recordingActive: false, captureRecording: true, pendingDictation: false),
                       .finishCaptureForRecovery)
        XCTAssertEqual(AppController.terminationPlan(recordingActive: false, captureRecording: false, pendingDictation: true),
                       .none)
        XCTAssertTrue(AppController.delayedSpoolRequired(fieldCheckPending: false, spoolFailed: true),
                      "Spool-Fehler versucht beim Abschluss einen Rettungs-Spool")
        XCTAssertTrue(AppController.delayedSpoolRequired(fieldCheckPending: true, spoolFailed: false))
        XCTAssertFalse(AppController.delayedSpoolRequired(fieldCheckPending: false, spoolFailed: false))
    }

    func testFinishForRecoveryKeepsSamplesAndSpool() async throws {
        let dir = try tempDir("recovery")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cap = AudioCapture(observeDevices: false)
        cap.simulateRunning = true
        let spool = try RecordingSpool(directory: dir)
        try cap.begin(spool: spool, usePreRoll: false, startEngine: false)
        var phase = 0.0
        cap.ingest(CaptureContracts.buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &phase))
        let (samples, spooled) = cap.finishForRecovery()
        XCTAssertTrue(spooled)
        XCTAssertFalse(cap.isRecording)
        XCTAssertGreaterThan(samples.count, 1_000)
        let url = try XCTUnwrap(spool.finalize())
        let pcm = try WavReader.read16kMono(url.path)
        XCTAssertEqual(pcm, samples, "Nachlauf-Samples und WAV bleiben vollständig erhalten")

        // Ohne Spool (z. B. während der Feldprüfung) kommen die RAM-Samples zurück statt zu verschwinden.
        let cap2 = AudioCapture(observeDevices: false)
        cap2.simulateRunning = true
        try cap2.begin(spool: nil, usePreRoll: false, startEngine: false)
        var phase2 = 0.0
        cap2.ingest(CaptureContracts.buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &phase2))
        let (ram, hadSpool) = cap2.finishForRecovery()
        XCTAssertFalse(hadSpool)
        XCTAssertGreaterThan(ram.count, 1_000)
    }

    // MARK: P0 #2 — Voice-Edit-Zielbindung & 80-ms-Nachselektion

    func testVoiceEditTargetVerifiesAllBoundParts() {
        func verifies(app: String? = "com.apple.Notes", pid: pid_t = 42, currentApp: String? = "com.apple.Notes",
                      currentPID: pid_t? = 42, sameField: Bool = true, currentValue: String? = "Notiz: Alttext",
                      loc: Int? = 7, len: Int? = 7, secure: Bool = false, selection: String = "Alttext") -> Bool {
            VoiceEditTarget.verifies(app: app, pid: pid, selectedText: selection, rangeLocation: 7, rangeLength: 7,
                                     valueBefore: "Notiz: Alttext", currentApp: currentApp, currentPID: currentPID,
                                     sameField: sameField, currentValue: currentValue, currentRangeLocation: loc,
                                     currentRangeLength: len, secure: secure)
        }
        XCTAssertTrue(verifies())
        XCTAssertFalse(verifies(currentApp: "com.apple.Mail"))
        XCTAssertFalse(verifies(currentPID: 43))
        XCTAssertFalse(verifies(sameField: false))
        XCTAssertFalse(verifies(currentValue: "Notiz: Neu"))
        XCTAssertFalse(verifies(loc: 8))
        XCTAssertFalse(verifies(len: 0))
        XCTAssertFalse(verifies(secure: true))
        XCTAssertFalse(verifies(selection: "Anderer"))
    }

    func testVoiceEditWithoutBoundTargetIsRescuedInsteadOfOverwritten() async throws {
        let rig = PipelineContracts.Rig(), buffer = RescueBuffer()
        var pipeline = rig.pipeline(local: PipelineContracts.text("mach daraus stichpunkte"))
        let model = FakePolishModel()
        model.answer = { _ in "- Punkt A" }
        pipeline.polisher = LocalPolisher(engine: .auto, model: model)
        pipeline.rescue = { buffer.keep($0, isPrivate: $1, reason: $2) }
        var ctx = DictationContext(bundleID: "com.apple.Notes")
        ctx.selectedText = "Alter Absatz"
        ctx.selectionEditable = true
        var req = rig.req("com.apple.Notes", ctx: ctx, rewrite: true)
        req.requiresVoiceEditTarget = true
        let out = await pipeline.run(samples: [Int16](repeating: 0, count: 16_000), req)
        XCTAssertEqual(out.kind, .rescued(.focusChanged))
        XCTAssertTrue(rig.pasted.isEmpty, "ohne erneut verifiziertes Ziel wird nichts ersetzt")
        XCTAssertEqual(buffer.current()?.text, out.text)
    }

    func testSelectionAfterVoiceEditRequiresCursorAtInsertedEnd() {
        let range = NSRange(location: 10, length: 5)
        XCTAssertTrue(TextReplacer.cursorAtSelectionEnd(range: range, cursorLocation: 15, cursorLength: 0))
        XCTAssertFalse(TextReplacer.cursorAtSelectionEnd(range: range, cursorLocation: 14, cursorLength: 0))
        XCTAssertFalse(TextReplacer.cursorAtSelectionEnd(range: range, cursorLocation: 15, cursorLength: 2))
        XCTAssertFalse(TextReplacer.cursorAtSelectionEnd(range: range, cursorLocation: nil, cursorLength: nil))
    }

    // MARK: P0 #3 — Paster 3-State & Rescue-Buffer

    func testPasterOutcomeTriStateAndUnverifiedKeepsTextInRescueBuffer() async {
        XCTAssertEqual(PasteResult.pasted.outcome, .confirmed)
        XCTAssertEqual(PasteResult.sentUnconfirmed.outcome, .sentUnconfirmed)
        XCTAssertEqual(PasteResult.notDelivered.outcome, .failed)
        XCTAssertEqual(PasteResult.clipboardChanged.outcome, .failed)
        XCTAssertEqual(PasteResult.sentUnconfirmed.rescueReason, .notDelivered)

        let board = MemoryClipboard()
        var commandV = 0
        Paster.testSystem = Paster.System(
            board: board, trusted: { true }, direct: { _, _ in nil },
            probe: { _, _ in nil }, commandV: { commandV += 1 })
        defer { Paster.testSystem = nil }
        let unconfirmed = await Paster.paste("Geheim.", restoreDelayMs: 0, pasteEnabled: true,
                                             keepInClipboard: false, incognito: true, verify: true, app: nil)
        XCTAssertEqual(unconfirmed, .sentUnconfirmed)
        XCTAssertEqual(unconfirmed.outcome, .sentUnconfirmed)
        XCTAssertEqual(commandV, 1)

        // Mit positivem AX-Beleg ist es bestätigt; ein gegenteiliger Beleg ist ein Fehlschlag.
        Paster.testSystem = Paster.System(
            board: MemoryClipboard(), trusted: { true }, direct: { _, _ in nil },
            probe: { text, _ in
                DeliveryProbe(before: "", range: CFRange(location: 0, length: 0), text: text) { "Hallo" }
            },
            commandV: {})
        let confirmed = await Paster.paste("Hallo", restoreDelayMs: 0, pasteEnabled: true,
                                           keepInClipboard: false, verify: true, app: nil)
        XCTAssertEqual(confirmed, .pasted)
        XCTAssertEqual(confirmed.outcome, .confirmed)

        Paster.testSystem = Paster.System(
            board: MemoryClipboard(), trusted: { true }, direct: { _, _ in nil },
            probe: { text, _ in
                DeliveryProbe(before: "", range: CFRange(location: 0, length: 0), text: text) { "anders" }
            },
            commandV: {})
        let failed = await Paster.paste("Hallo", restoreDelayMs: 0, pasteEnabled: true,
                                        keepInClipboard: false, verify: true, app: nil)
        XCTAssertEqual(failed, .notDelivered)
        XCTAssertEqual(failed.outcome, .failed)

        for priv in [false, true] {
            let rig = PipelineContracts.Rig(), buffer = RescueBuffer()
            var pipeline = rig.pipeline(local: PipelineContracts.text("Hallo"))
            pipeline.rescue = { buffer.keep($0, isPrivate: $1, reason: $2) }
            rig.pasteResult = .sentUnconfirmed
            var req = rig.req(raw: true)
            req.incognito = priv
            let out = await pipeline.run(samples: [Int16](repeating: 0, count: 16_000), req)
            // Ruhige Erfolgs-Pille statt „⚠️ Feld prüfen.“ (Chrome/Electron/T3 Code/Terminal) ...
            XCTAssertEqual(out.kind, .pasted(.sentUnconfirmed))
            XCTAssertNil(out.hudMessage, "keine Warnung, normale Erfolgsanzeige")
            // ... und trotzdem still im 10-Min-Rettungs-Puffer gesichert (auch privat)
            XCTAssertEqual(buffer.current()?.text, out.text)
            XCTAssertEqual(buffer.current()?.isPrivate, priv)
            XCTAssertEqual(buffer.current()?.reason, .notDelivered)
            XCTAssertEqual(rig.audioKept, !priv, "private WAV bleibt gelöscht, öffentliche bleibt gesichert")
            XCTAssertEqual(rig.store.all().isEmpty, priv)
        }
    }

    // MARK: P0 #4 — Leeres Streaming-Stück

    func testAsyncEngineStartDoesNotBlockCallerAndBluetoothIsReleasedAfterTake() async {
        XCTAssertTrue(AudioCapture.shouldReleaseBluetoothAfterTake(bluetooth: true))
        XCTAssertFalse(AudioCapture.shouldReleaseBluetoothAfterTake(bluetooth: false))
        let cap = AudioCapture(observeDevices: false)
        cap.buildOverride = { Thread.sleep(forTimeInterval: 0.15) }
        let start = Date()
        _ = try? cap.begin(spool: nil, usePreRoll: false, startEngine: false)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.05, "Kaltstart baut die Engine nicht mehr synchron auf")
        let error: Error? = await withCheckedContinuation { (continuation: CheckedContinuation<Error?, Never>) in
            cap.startEngineAsync { continuation.resume(returning: $0) }
        }
        XCTAssertNil(error)
        _ = cap.finishForRecovery()
    }

    func testStreamingEmptySegmentFailsOverToFullRecognition() async {
        let audio = SpeedFixtures.audio([(22_500, true), (500, false), (4_000, true), (500, false)])
        var have = 0
        let read: (Int) -> [Int16] = { off in off < have ? Array(audio[off..<have]) : [] }
        let readRange: (Range<Int>) -> [Int16] = { range in
            let lo = max(0, range.lowerBound), hi = min(have, range.upperBound)
            return lo < hi ? Array(audio[lo..<hi]) : []
        }
        let stream = StreamingASR(read: read, ready: { true }, transcribe: { _ in [] }, readRange: readRange)
        stream.enabled = true
        while have < audio.count, !stream.failed {
            have = min(audio.count, have + 16_000 * 6 / 10)
            await stream.tick()
        }
        XCTAssertTrue(stream.failed, "leeres sprachhaltiges Segment darf nicht still weiterlaufen")
        let result = await stream.finish(samples: audio)
        XCTAssertNil(result, "leeres Segment eskaliert auf vollständige Fallback-Erkennung")
    }

    // MARK: P1 #5 — DeliveryGate & Queue-Entkopplung

    func testDeliveryGateOrdersPasteTurnsAndReleasesIdempotently() async {
        let gate = DeliveryGate()
        let first = gate.reserve()
        let second = gate.reserve()
        let log = LogBox()
        let waiter = Task { @MainActor in
            await gate.wait(second)
            log.items.append("B")
            gate.release(second)
        }
        try? await Task.sleep(for: .milliseconds(10))
        XCTAssertTrue(log.items.isEmpty, "B wartet auf A")
        gate.release(first)
        await waiter.value
        XCTAssertEqual(log.items, ["B"])
        gate.release(first)
        gate.release(second)
        XCTAssertTrue(gate.isIdle)
    }

    func testPipelineWaitsForPasteTurnOnlyAroundPaste() async {
        let rig = PipelineContracts.Rig()
        let log = LogBox()
        var pipeline = rig.pipeline(local: PipelineContracts.text("Hallo"))
        pipeline.waitForPasteTurn = { log.items.append("wait") }
        pipeline.finishPasteTurn = { log.items.append("release") }
        pipeline.paste = { text in
            log.items.append("paste")
            rig.pasted.append(text)
            return .pasted
        }
        let out = await pipeline.run(samples: [Int16](repeating: 0, count: 16_000), rig.req(raw: true))
        XCTAssertEqual(out.kind, .pasted(.pasted))
        XCTAssertEqual(log.items, ["wait", "paste", "release"])
        XCTAssertEqual(rig.pasted, ["Hallo"])
    }

    // MARK: P1 #6/#7 — Adaptive Spekulation, Mindestlänge, maxDuration, SpeechGate-Parität

    func testAdaptiveSpeculationPausesAfterTwoDiscardedRuns() async {
        let audio = SpeedFixtures.audio([(300, false), (900, true), (400, false),
                                         (1800, true), (400, false), (1800, true), (500, false)])
        let fake = SpeedFixtures.FakeSTT()
        let (spec, _) = await SpeculationContracts.drive(audio, fake: fake)
        XCTAssertEqual(spec.runs, 2, "nach 2 verworfenen Läufen keine weiteren Spekulationsläufe")
        XCTAssertEqual(spec.discarded, 2)
        XCTAssertTrue(spec.isAdaptivelyPaused)
        XCTAssertEqual(spec.stats.discarded, 2)
        XCTAssertEqual(fake.calls.count, 2)
    }

    func testStreamingChecksMinimumLengthBeforeSnapshot() async {
        let reads = O1Counter()
        let stream = StreamingASR(read: { _ in reads.increment(); return [] }, ready: { true },
                                  transcribe: { _ in [] }, readRange: { _ in reads.increment(); return [] },
                                  sampleCount: { 16_000 })
        stream.enabled = true
        await stream.tick()
        XCTAssertEqual(reads.value, 0, "unter 25 s wird kein Audio-Snapshot kopiert")
    }

    func testSpeculationStopsCleanlyBeyondMaxDuration() async {
        let reads = O1Counter()
        let huge = [Int16](repeating: 0, count: SpeculationPolicy.maxSamples + 1_600)
        let spec = SpeculativeASR(read: { _ in reads.increment(); return huge }, ready: { true },
                                  transcribe: { _, _ in LocalSTT.Output(text: "x", ms: 1) })
        await spec.tick()
        XCTAssertTrue(spec.isStopped)
        XCTAssertNil(spec.stopActivity)
        XCTAssertEqual(reads.value, 1)
        await spec.tick()
        XCTAssertEqual(reads.value, 1, "keine leeren Polls jenseits von 25 s")
    }

    func testMetalSpeculationMinLoudFramesMatchesSpeechGate() {
        XCTAssertEqual(SpeculationProfile.gateLoudFrames, 25)
        XCTAssertEqual(SpeculationProfile.cohereMetal.minLoudFrames, 25)
        let click = SpeechActivity(SpeedFixtures.audio([(400, false), (150, true), (200, false)]))
        XCTAssertNotNil(click.cut(margin: SpeculationProfile.cohereMetal.pauseFrames))
        XCTAssertNil(SpeculationPolicy.start(click, now: 2, lastStart: nil, profile: .cohereMetal))
        let voiced = SpeechActivity(SpeedFixtures.audio([(400, false), (300, true), (200, false)]))
        XCTAssertNotNil(SpeculationPolicy.start(voiced, now: 2, lastStart: nil, profile: .cohereMetal))
    }

    // MARK: P1 #10/#11 — PillPhaseGate, HUD/Session-Bindungen, Mic-Label, Quick-Wins

    func testPillPhaseGateDoesNotResetTimerOnRepeatedSamePhase() {
        var gate = PillPhaseGate()
        XCTAssertNil(gate.request(.processing(mode: .default), at: 1.0))
        XCTAssertNil(gate.request(.processing(mode: .default), at: 1.1))
        XCTAssertNil(gate.fire(at: 1.2))
        XCTAssertEqual(gate.fire(at: 1.26), .processing(mode: .default))
        XCTAssertNil(gate.pending)
        XCTAssertEqual(gate.request(.working("X"), at: 2.0), .working("X"))
        XCTAssertEqual(HUDController.successHold, 0.15)
        XCTAssertTrue(HUDController.shouldResetRecordingStart(sessionID: 1, previousSessionID: nil, wasRecording: false))
        XCTAssertFalse(HUDController.shouldResetRecordingStart(sessionID: 1, previousSessionID: 1, wasRecording: true))
        XCTAssertTrue(HUDController.shouldResetRecordingStart(sessionID: 2, previousSessionID: 1, wasRecording: true))
        XCTAssertFalse(HUDController.shouldResetRecordingStart(sessionID: nil, previousSessionID: 1, wasRecording: true))
    }

    func testWaitingRescueBannerAndSessionBindings() {
        XCTAssertEqual(AppController.waitingRescueNotice(count: 1), "1 Diktat wartet · Einfügen")
        XCTAssertEqual(AppController.waitingRescueNotice(count: 2), "2 Diktat wartet · Einfügen")
        XCTAssertEqual(AppController.waitingRescueParts(count: 1).label, "1 Diktat wartet")
        XCTAssertEqual(AppController.waitingRescueParts(count: 1).action, "Einfügen")
        XCTAssertTrue(AppController.autoLearnSessionIsCurrent(scheduled: 4, current: 4))
        XCTAssertFalse(AppController.autoLearnSessionIsCurrent(scheduled: 4, current: 5))
        XCTAssertEqual(AppState.micChoiceLabel(automatic: true, active: "MacBook Pro-Mikrofon"),
                       "Automatisch · MacBook Pro-Mikrofon")
        XCTAssertEqual(AppState.micChoiceLabel(automatic: false, active: "USB"), "USB")
        XCTAssertFalse(DictationPipeline.needsInsertionProof(rewrite: false, form: .standard, formOriginal: nil,
                                                              snippetHits: 0, hasLiteral: false))
        XCTAssertTrue(DictationPipeline.needsInsertionProof(rewrite: true, form: .standard, formOriginal: nil,
                                                             snippetHits: 0, hasLiteral: false))
        XCTAssertTrue(DictationPipeline.needsInsertionProof(rewrite: false, form: .chat, formOriginal: "Alt",
                                                             snippetHits: 0, hasLiteral: false))
        XCTAssertTrue(DictationPipeline.needsInsertionProof(rewrite: false, form: .standard, formOriginal: nil,
                                                             snippetHits: 1, hasLiteral: true))
    }
}
