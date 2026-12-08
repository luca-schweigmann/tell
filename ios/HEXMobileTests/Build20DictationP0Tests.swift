import AVFAudio
import Foundation
import XCTest
@testable import Tell

/// Build 20: the seven dictation P0s from the Build 19 audit, the meeting / Warm-Ready
/// handoff, and the ten P0/P1 findings of the Build 20 review (Astra #1–#10). Tell's invariant: no dictation from 1 s to 20 min is silently lost or typed into
/// the wrong field.
@MainActor
final class Build20DictationP0Tests: XCTestCase {

    // MARK: - P0 #1: 20 minutes, on every path

    func testTwentyMinuteDictationsAreNeverCutAtSixtySecondsOnAnyPath() async throws {
        XCTAssertGreaterThanOrEqual(DictationController.maxCaptureDuration, 1_200)
        let (controller, audio, _, bridge, _) = try await makeController()

        // Tell itself.
        controller.startRecording()
        try await wait { controller.phase == .recording }
        let capture = try XCTUnwrap(audio.captures.last)
        for seconds: TimeInterval in [59.75, 61, 600, 1_200] {
            capture.currentTime = seconds
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertEqual(controller.phase, .recording, "cut at \(seconds) s")
        }
        capture.currentTime = DictationController.maxCaptureDuration
        try await wait { controller.phase == .ready }
        XCTAssertFalse(controller.transcript.isEmpty, "a 20-minute dictation ends with its text")

        // The warm keyboard.
        controller.toggleWarmSession()
        try await wait { controller.keyboardSessionEnabled }
        bridge.send(.start, jobID: "kb", style: .polished, document: UUID())
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .recording }
        controller.cancelCurrentJob()

        // The Action Button, Control Center and Siri.
        _ = await controller.performSystemCommand(.toggleDictation)
        try await wait { controller.phase == .recording }
        _ = await controller.performSystemCommand(.cancelDictation)
        controller.endWarmSession()

        XCTAssertEqual(audio.maxDurations.count, 3)
        for limit in audio.maxDurations {
            XCTAssertGreaterThanOrEqual(limit, 1_200, "the recorder's own limit")
        }
    }

    // MARK: - P0 #2: recorder and transcription errors keep the recording

    func testATranscriptionErrorKeepsTheRecordingForRecovery() async throws {
        let (controller, audio, transcriber, _, recordings) = try await makeController()
        await transcriber.setFailure(CocoaError(.fileReadCorruptFile))
        controller.startRecording()
        try await wait { controller.phase == .recording }
        let url = try XCTUnwrap(audio.captures.last?.url)
        controller.finishRecording()
        try await wait { if case .failed = controller.phase { true } else { false } }

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "a failed transcription never deletes the recording")
        XCTAssertEqual(recordings.note(for: url)?.needsRecovery, true)
        XCTAssertEqual(controller.pendingRecoveries.map(\.id), [url.lastPathComponent])
    }

    func testARecorderThatEndsUnsuccessfullyIsTranscribedAndItsAudioKept() async throws {
        let (controller, audio, transcriber, _, recordings) = try await makeController()

        // What the recorder wrote is transcribed, and kept as a partial recording.
        audio.nextResult = CaptureResult(failureReason: "recorder stopped")
        controller.startRecording()
        try await wait { controller.phase == .recording }
        let first = try XCTUnwrap(audio.captures.last?.url)
        audio.onUnexpectedCaptureEnd?(first, false)
        try await wait { controller.phase == .ready }
        XCTAssertFalse(controller.transcript.isEmpty)
        let kept = recordings.incompleteDirectory.appendingPathComponent(first.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), "the recorder's partial audio stays")

        // And when that transcription fails too, the recording waits for recovery.
        audio.nextResult = CaptureResult()
        await transcriber.setFailure(CocoaError(.fileReadCorruptFile))
        controller.startRecording()
        try await wait { controller.phase == .recording }
        let second = try XCTUnwrap(audio.captures.last?.url)
        audio.onUnexpectedCaptureEnd?(second, false)
        try await wait { if case .failed = controller.phase { true } else { false } }
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        XCTAssertTrue(controller.pendingRecoveries.contains { $0.id == second.lastPathComponent })
    }

    func testARecordingStaysUntilItsTextIsSavedInVerlauf() async throws {
        let (controller, audio, _, _, recordings) = try await makeController()
        var saves = 0
        controller.onDictationRecorded = { _, _, _, _, _ in
            saves += 1
            return saves > 1
        }
        // The first save fails (a full disk): the recording stays.
        controller.startRecording()
        try await wait { controller.phase == .recording }
        let failed = try XCTUnwrap(audio.captures.last?.url)
        controller.finishRecording()
        try await wait { controller.phase == .ready }
        XCTAssertTrue(FileManager.default.fileExists(atPath: failed.path))
        XCTAssertEqual(recordings.note(for: failed)?.needsRecovery, true)

        // The next one saves: its recording goes.
        controller.startRecording()
        try await wait { controller.phase == .recording }
        let saved = try XCTUnwrap(audio.captures.last?.url)
        controller.finishRecording()
        try await wait { controller.phase == .ready }
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertNil(recordings.note(for: saved))
    }

    // MARK: - P0 #3: durable from the first buffer, a queue, retries that keep the file

    func testAppRecordingsStartInADurableFolderWithANoteBeforeTheFirstAudio() async throws {
        let shared = DictationRecordings.shared
        XCTAssertFalse(shared.directory.path.hasPrefix(FileManager.default.temporaryDirectory.path), "never /tmp")
        XCTAssertTrue(shared.directory.path.hasSuffix("Application Support/Tell/Recordings"))
        _ = try shared.makeURL(generation: 1)
        XCTAssertEqual(try shared.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        let (controller, audio, _, _, recordings) = try await makeController()
        controller.startRecording()
        try await wait { controller.phase == .recording }
        let url = try XCTUnwrap(audio.captures.last?.url)
        XCTAssertEqual(url.deletingLastPathComponent().path, recordings.directory.path)
        XCTAssertEqual(audio.noteExistedAtBegin, [true], "the note is on disk before the microphone opens")
        controller.cancelCurrentJob()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "a cancel deletes it on purpose")
        XCTAssertNil(recordings.note(for: url))
    }

    func testARecordingTellLostMidWayIsFoundAtLaunchAndRecovered() async throws {
        let (controller, _, transcriber, _, recordings) = try await makeController()
        // Tell was ended mid-recording: the note is there and the file's header was never finished.
        let url = try recordings.makeURL(generation: 42)
        try recordings.begin(url, startedAt: 1, keyboardJobID: nil)
        try Self.unfinishedWAV(seconds: 1).write(to: url)
        XCTAssertEqual(try Self.dataChunkSize(of: url), 0, "the header still says empty")

        controller.reconcilePendingRecordings()
        XCTAssertEqual(controller.pendingRecoveries.map(\.id), [url.lastPathComponent])
        XCTAssertEqual(recordings.note(for: url)?.needsRecovery, true)
        XCTAssertEqual(try Self.dataChunkSize(of: url), 32_000)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 16_000, "every sample on disk reads back")

        // A failed try keeps it.
        await transcriber.setFailure(CocoaError(.fileReadCorruptFile), always: true)
        await controller.recoverPendingRecordings()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(recordings.note(for: url)?.attempts, 1)
        XCTAssertEqual(controller.pendingRecoveries.count, 1)

        // The next saves its text in Verlauf, then lets it go.
        await transcriber.setFailure(nil)
        var recovered: [String] = []
        controller.onDictationRecorded = { text, _, _, _, _ in
            recovered.append(text)
            return true
        }
        await controller.recoverPendingRecordings()
        XCTAssertEqual(recovered.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(controller.pendingRecoveries.isEmpty)
    }

    func testTwoInterruptedKeyboardDictationsAreBothKeptAndTheLegacyEntryIsRead() throws {
        let defaults = try makeDefaults()
        let first = try makeKeyboardRecording(jobID: "first", at: 1_000, defaults: defaults)
        let second = try makeKeyboardRecording(jobID: "second", at: 1_100, defaults: defaults)
        XCTAssertEqual(KeyboardInterruptedRecording.loadAll(defaults: defaults).map(\.jobID), ["first", "second"],
                       "the second never overwrites the first")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))

        // A build before 20 left one entry under the old key: it joins the queue.
        let legacyDefaults = try makeDefaults()
        let legacy = KeyboardInterruptedRecording(
            jobID: "legacy", fileName: "keyboard-legacy.wav", document: nil, seconds: 3, cutShort: true, at: 900
        )
        legacyDefaults.set(try JSONEncoder().encode(legacy), forKey: "keyboard.interruptedRecording")
        try makeKeyboardRecording(jobID: "new", at: 1_200, defaults: legacyDefaults)
        XCTAssertEqual(KeyboardInterruptedRecording.loadAll(defaults: legacyDefaults).map(\.jobID), ["legacy", "new"])
        XCTAssertNil(legacyDefaults.data(forKey: "keyboard.interruptedRecording"))
        XCTAssertEqual(KeyboardInterruptedRecording.load(defaults: legacyDefaults)?.jobID, "legacy")
    }

    func testAFailedRecoveryTryKeepsTheKeyboardRecordingQueuedForTheNext() throws {
        let defaults = try makeDefaults()
        let record = try makeKeyboardRecording(jobID: "retry", at: 1_000, defaults: defaults)
        XCTAssertEqual(KeyboardInterruptedRecording.nextDue(now: 1_010, excluding: [], defaults: defaults)?.jobID, "retry")
        XCTAssertNil(KeyboardInterruptedRecording.nextDue(now: 1_010, excluding: ["retry"], defaults: defaults),
                     "a job this keyboard still records or transcribes")

        KeyboardInterruptedRecording.noteFailedAttempt(jobID: "retry", at: 2_000, defaults: defaults)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.url.path), "a failed try never deletes the recording")
        XCTAssertEqual(KeyboardInterruptedRecording.load(defaults: defaults)?.attempts, 1)
        XCTAssertNil(KeyboardInterruptedRecording.nextDue(now: 2_010, excluding: [], defaults: defaults), "waits before the next try")
        XCTAssertEqual(KeyboardInterruptedRecording.nextDue(now: 2_031, excluding: [], defaults: defaults)?.jobID, "retry")

        // Past a day its automatic retries pause; the file and its entry stay.
        XCTAssertNil(KeyboardInterruptedRecording.nextDue(
            now: 1_000 + KeyboardInterruptedRecording.keptFor + 1, excluding: [], defaults: defaults
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.url.path))
        XCTAssertEqual(KeyboardInterruptedRecording.loadAll(defaults: defaults).map(\.jobID), ["retry"])
    }

    // MARK: - P0 #4: WebKit's crash, a full disk and offline Speech keep the keyboard's audio

    func testKeyboardAudioIsOnDiskWhileRecordingAndReadsBackAfterAKill() throws {
        let dir = try makeTempDir()
        let url = dir.appendingPathComponent("live.wav")
        let file = try KeyboardPCMFile(url: url, sampleRate: 16_000)
        XCTAssertTrue(file.append(Data(count: 32_000)))
        let onDisk = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertGreaterThanOrEqual(onDisk, 32_000, "audio streams to the file, not into memory")

        // iOS ends the keyboard now: the file as it is on disk, never closed.
        let killed = dir.appendingPathComponent("killed.wav")
        try FileManager.default.copyItem(at: url, to: killed)
        WAVRepair.repairIfNeeded(killed)
        XCTAssertEqual(try AVAudioFile(forReading: killed).length, 16_000)
        XCTAssertEqual(WAVRepair.duration(of: killed), 1, accuracy: 0.01)
        XCTAssertEqual(file.close(), 16_000)
    }

    func testAKeyboardWriteFailureCountsAndKeepsOnlyWhatReachedTheDisk() throws {
        let url = try makeTempDir().appendingPathComponent("full.wav")
        var writes = 0
        let file = try KeyboardPCMFile(url: url, sampleRate: 16_000) { audioFile, buffer in
            writes += 1
            if writes > 1 { throw CocoaError(.fileWriteOutOfSpace) }
            try audioFile.write(from: buffer)
        }
        XCTAssertTrue(file.append(Data(count: 3_200)))
        XCTAssertFalse(file.append(Data(count: 3_200)), "the disk is full")
        XCTAssertFalse(file.append(Data(count: 3_200)), "nothing more after a failed write")
        XCTAssertEqual(file.frames, 1_600, "only frames that reached the disk count")
        XCTAssertNotNil(file.writeError)
        XCTAssertEqual(file.close(), 1_600)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 1_600, "the written prefix stays readable")
    }

    /// The keyboard extension isn't linked into the tests: its glue is checked in its source.
    func testTheKeyboardKeepsAudioWhenWebKitDiesTheDiskFillsOrSpeechIsOffline() throws {
        let src = try source("HEXKeyboard/KeyboardLocalDictation.swift")

        let handler = try section(of: src, from: "private func handle(_ event: KeyboardWebCapture.Event, jobID: String", to: "func cancel() {")
        let terminated = try section(of: String(handler), from: "case .processTerminated:", to: "case .loaded:")
        XCTAssertTrue(terminated.contains("endCaptureKeepingAudio("), "WebKit's crash keeps written audio")
        XCTAssertFalse(terminated.contains("fail("))

        let keeping = try section(of: src, from: "private func endCaptureKeepingAudio(", to: "func holdFinishedResult()")
        XCTAssertTrue(keeping.contains("sink.pcmFile.frames > 0"))
        XCTAssertTrue(keeping.contains("finishRecording(jobID: jobID, endedByError: true)"))

        let samples = try section(of: src, from: "case .samples(let data, let peak):", to: "case .state(let pageState):")
        XCTAssertTrue(samples.contains("writeFailed = !sink.append(data)"))
        XCTAssertTrue(samples.contains("endCaptureKeepingAudio("), "a full disk keeps the written prefix")

        // Offline or a missing Speech asset: the transcription's failure leaves the recording queued.
        let finish = try section(of: src, from: "private func finishRecording(jobID: String, endedByError: Bool = false) {", to: "/// `message` is what the keyboard shows")
        let failure = try section(of: String(finish), from: "} catch {", to: "guard let self, !Task.isCancelled,")
        XCTAssertTrue(failure.contains("KeyboardInterruptedRecording.noteFailedAttempt(jobID: recordingID)"))
        XCTAssertTrue(failure.contains("job.discarded || (!Task.isCancelled && EmptyCapture.deletesRecording(after: error, cancelledByUser: false))"),
                      "only a user cancel or non-cancelled empty capture deletes")
        XCTAssertFalse(finish.contains("removeItem(at: url)"))

        // Each recording is queued before its first audio buffer.
        let started = try section(of: src, from: "case .started(let sampleRate, let device, let steps):", to: "case .samples(")
        XCTAssertTrue(started.contains("inProgress: true"))
        XCTAssertTrue(started.contains(").save()"))

        // A failed recovery never deletes in a `defer`.
        let recovery = try section(of: src, from: "private func recoverLeftRecording(now: TimeInterval) {", to: "#if targetEnvironment(simulator)")
        let deferred = try section(of: String(recovery), from: "defer {", to: "}")
        XCTAssertFalse(deferred.contains("clear("))
        XCTAssertTrue(recovery.contains("noteFailedAttempt(jobID: record.jobID)"))
    }

    // MARK: - P0 #5: the spool goes only once Verlauf saved it

    func testAFailedHistorySaveKeepsTheSpoolUntilASaveSucceeds() throws {
        let dir = try makeTempDir()
        let spool = TellDictationSpool(container: dir)
        XCTAssertTrue(spool.enqueue(TellHistoryEntry(id: "kb-1", text: "Erstes Diktat.", createdAt: Date(timeIntervalSince1970: 1), source: .keyboard)))
        XCTAssertTrue(spool.enqueue(TellHistoryEntry(id: "kb-2", text: "Zweites Diktat.", createdAt: Date(timeIntervalSince1970: 2), source: .keyboard)))

        // History's folder can't be written (a file stands where it goes).
        let historyDir = dir.appendingPathComponent("History")
        try Data().write(to: historyDir)
        let store = TellHistoryStore(directory: historyDir, spool: spool)
        XCTAssertThrowsError(try store.ingestSpoolDurably())
        XCTAssertEqual(spool.pendingCount(), 2, "nothing leaves the spool before Verlauf saved it")
        XCTAssertTrue(store.ingestSpool().isEmpty)
        XCTAssertEqual(spool.pendingCount(), 2)
        XCTAssertEqual(spool.peekPending().entries.map(\.id), ["kb-2", "kb-1"], "peeking removes nothing")
        XCTAssertEqual(spool.pendingCount(), 2)

        // The next save works: each entry lands once, then the spool is empty.
        try FileManager.default.removeItem(at: historyDir)
        XCTAssertEqual(store.ingestSpool().map(\.id), ["kb-2", "kb-1"])
        XCTAssertEqual(spool.pendingCount(), 0)
        XCTAssertTrue(spool.enqueue(TellHistoryEntry(id: "kb-1", text: "Erstes Diktat.", createdAt: Date(timeIntervalSince1970: 1), source: .keyboard)))
        XCTAssertEqual(store.ingestSpool().count, 2, "deduplicated by id")
        XCTAssertEqual(store.load().map(\.id), ["kb-2", "kb-1"])

        // `drain` still reads and removes, for any caller with nowhere to lose them.
        XCTAssertTrue(spool.enqueue(TellHistoryEntry(id: "kb-3", text: "Drittes.", source: .keyboard)))
        XCTAssertEqual(spool.drain().map(\.id), ["kb-3"])
        XCTAssertEqual(spool.pendingCount(), 0)
    }

    func testAKeyboardRecordingStaysWhenTheSpoolRefusesItsText() throws {
        let defaults = try makeDefaults()
        let record = try makeKeyboardRecording(jobID: "spool", at: 1_000, defaults: defaults)
        let dir = try makeTempDir()
        let blocked = dir.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let refusing = TellDictationSpool(container: blocked)
        let entry = TellHistoryEntry(id: "spool-text", text: "Gesagt ist gesagt.", source: .keyboard)

        XCTAssertFalse(KeyboardInterruptedRecording.persistTranscript(entry, jobID: "spool", delivered: true, spool: refusing, defaults: defaults))
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.url.path), "the recording stays until the spool took its text")
        let kept = try XCTUnwrap(KeyboardInterruptedRecording.load(defaults: defaults))
        XCTAssertEqual(kept.delivered, true, "a later try stores it without inserting it twice")
        XCTAssertEqual(kept.attempts, 1)

        let spool = TellDictationSpool(container: dir)
        XCTAssertTrue(KeyboardInterruptedRecording.persistTranscript(entry, jobID: "spool", delivered: true, spool: spool, defaults: defaults))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.url.path))
        XCTAssertTrue(KeyboardInterruptedRecording.loadAll(defaults: defaults).isEmpty)
        XCTAssertEqual(spool.pendingCount(), 1)

        let keyboard = try source("HEXKeyboard/KeyboardLocalDictation.swift")
        XCTAssertFalse(keyboard.contains("TellDictationSpool.shared.enqueue("), "every keyboard enqueue goes through persistTranscript")
    }

    // MARK: - P0 #6: only into the field it was said in

    func testAWarmKeyboardDictationGoesInByItselfOnlyIntoItsOwnField() async throws {
        let (controller, _, _, bridge, _) = try await makeController()
        controller.toggleWarmSession()
        try await wait { controller.keyboardSessionEnabled }
        let fieldA = UUID()
        let fieldB = UUID()

        bridge.send(.start, jobID: "kb-a", style: .polished, document: fieldA)
        XCTAssertEqual(bridge.latestCommand()?.document, fieldA, "the start carries the keyboard's field")
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .recording }
        bridge.send(.stop, jobID: "kb-a", style: .polished, document: fieldA)
        controller.processPendingKeyboardCommandForTesting()
        try await wait { bridge.snapshot().resultID != nil }

        let result = bridge.snapshot()
        let now = Date().timeIntervalSince1970
        XCTAssertEqual(result.targetDocument, fieldA)
        XCTAssertTrue(result.canAutoInsert(in: fieldA, at: now), "A == A")
        XCTAssertFalse(result.canAutoInsert(in: fieldB, at: now), "A → B never")
        XCTAssertFalse(result.canAutoInsert(in: nil, at: now), "an unnamed field never")
        XCTAssertTrue(result.hasOfferableResult(at: now), "elsewhere it waits as Paste dictation")

        let unnamed = KeyboardSnapshot(
            state: .ready, heartbeat: now, expiresAt: now + 60, resultID: "r", transcript: "Text.", targetDocument: nil
        )
        XCTAssertFalse(unnamed.canAutoInsert(in: fieldA, at: now))
        XCTAssertFalse(unnamed.canAutoInsert(in: nil, at: now))

        let held = KeyboardHeldDictation(id: "h", text: "Text.", heard: nil, document: fieldA, finishedAt: now)
        XCTAssertEqual(held.delivery(in: fieldA, at: now), .insert)
        XCTAssertEqual(held.delivery(in: fieldB, at: now), .offer)
        XCTAssertEqual(held.delivery(in: nil, at: now), .offer)
        let heldUnnamed = KeyboardHeldDictation(id: "u", text: "Text.", heard: nil, document: nil, finishedAt: now)
        XCTAssertEqual(heldUnnamed.delivery(in: fieldA, at: now), .offer)

        let keyboard = try source("HEXKeyboard/KeyboardViewController.swift")
        XCTAssertTrue(keyboard.contains("sentAt: now, document: currentDocument, provisional: true)"))
        XCTAssertTrue(keyboard.contains("jobID: jobID, style: viewModel.style, sentAt: now, document: currentDocument)"))
        controller.endWarmSession()
    }

    // MARK: - P0 #7: an unconfirmed touch-down never records on

    func testAnUnconfirmedTouchDownRecordingIsDroppedByTellItself() async throws {
        let (controller, audio, _, bridge, recordings) = try await makeController()
        controller.provisionalGrace = 0.3
        controller.toggleWarmSession()
        try await wait { controller.keyboardSessionEnabled }

        // Touch-down, then the keyboard dies: nothing more arrives.
        bridge.send(.start, jobID: "touch", style: .polished, document: UUID(), provisional: true)
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .recording }
        XCTAssertTrue(controller.isAwaitingKeyboardConfirmation)
        let url = try XCTUnwrap(audio.captures.last?.url)
        try await wait { controller.phase == .ready }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(recordings.note(for: url))
        XCTAssertNil(bridge.snapshot().jobID)
        XCTAssertTrue(controller.keyboardSessionEnabled, "the warm session goes on")

        // A tap confirms it: it records past the grace and finishes normally.
        bridge.send(.start, jobID: "tap", style: .polished, document: UUID(), provisional: true)
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .recording }
        bridge.send(.confirm, jobID: "tap", style: .polished)
        controller.processPendingKeyboardCommandForTesting()
        XCTAssertFalse(controller.isAwaitingKeyboardConfirmation)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(controller.phase, .recording)
        bridge.send(.stop, jobID: "tap", style: .polished)
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .ready }
        XCTAssertFalse(controller.transcript.isEmpty)

        // A confirm whose touch-down start Tell missed records as a confirmed start.
        bridge.send(.confirm, jobID: "missed", style: .polished, document: UUID())
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .recording }
        XCTAssertFalse(controller.isAwaitingKeyboardConfirmation)
        XCTAssertEqual(bridge.snapshot().jobID, "missed")
        controller.cancelCurrentJob()
        controller.endWarmSession()
    }

    // MARK: - Meeting / Warm-Ready handoff

    func testAMeetingHidesWarmReadyAndItsEndBringsItBack() async throws {
        let spy = P0LiveActivitySpy()
        let (controller, audio, _, _, _) = try await makeController(liveActivity: spy)
        let dir = try makeTempDir()
        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: TellCompanionStore(
                historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
                meetingStore: TellMeetingStore(directory: dir),
                glossaryStore: TellGlossaryStore(directory: dir),
                snippetStore: TellSnippetStore(directory: dir),
                sync: TellSyncController(directory: dir.appendingPathComponent("sync"))
            ),
            activity: P0MeetingActivity(),
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            isWarmKeepaliveActive: { controller.keyboardSessionEnabled && audio.isKeepaliveRunning },
            isInBackground: { true }
        )
        controller.isMeetingRecording = { recorder.isMeetingActive }
        var changes: [Bool] = []
        recorder.onMeetingActiveChanged = { active in
            changes.append(active)
            controller.syncWarmLiveActivity()
        }

        controller.toggleWarmSession()
        try await wait { controller.keyboardSessionEnabled }
        XCTAssertTrue(controller.showsWarmReadyLiveActivity)
        XCTAssertEqual(spy.stage, .warmReady, "the Live Activity itself shows Warm-Ready")

        spy.calls.removeAll()
        XCTAssertNotNil(recorder.startMeeting())
        XCTAssertEqual(changes, [true])
        XCTAssertEqual(spy.calls, [.endWarmReady], "the meeting's start ends Warm-Ready on the coordinator")
        XCTAssertNil(spy.stage, "never two Live Activities at once")
        XCTAssertFalse(controller.showsWarmReadyLiveActivity)
        controller.syncWarmLiveActivity()
        XCTAssertNil(spy.stage, "a warm refresh during the meeting keeps it hidden")
        XCTAssertFalse(spy.calls.contains(.showWarmReady))

        spy.calls.removeAll()
        _ = await recorder.stopMeeting()
        XCTAssertEqual(changes, [true, false])
        XCTAssertEqual(spy.calls.last, .showWarmReady, "the meeting's end asks the coordinator for Warm-Ready again")
        XCTAssertEqual(spy.stage, .warmReady, "the warm session is still on: Warm-Ready is back")
        XCTAssertTrue(controller.showsWarmReadyLiveActivity)

        controller.endWarmSession()
        XCTAssertNil(spy.stage)
        XCTAssertFalse(controller.showsWarmReadyLiveActivity)

        let app = try source("HEXMobile/HEXMobileApp.swift")
        XCTAssertTrue(app.contains("recorder.onMeetingActiveChanged = { _ in\n            DictationController.shared.syncWarmLiveActivity()"))
    }

    // MARK: - Astra #1: a watchdog's cancellation keeps the keyboard's recording

    func testOnlyTheUsersCancelOrNoSpeechDeletesARecording() throws {
        // The keyboard's watchdog cancels a stuck transcription: a technical cancellation.
        XCTAssertFalse(EmptyCapture.deletesRecording(after: CancellationError(), cancelledByUser: false),
                       "a timeout's CancellationError keeps the WAV queued")
        XCTAssertFalse(EmptyCapture.deletesRecording(after: CocoaError(.fileReadCorruptFile), cancelledByUser: false))
        XCTAssertTrue(EmptyCapture.deletesRecording(after: CancellationError(), cancelledByUser: true), "the person's cancel")
        XCTAssertTrue(EmptyCapture.deletesRecording(after: P0NoSpeech(), cancelledByUser: false), "nothing was said")
        XCTAssertTrue(EmptyCapture.endsQuietly(CancellationError()), "it still ends without a message")

        // What the keyboard's catch does with that answer: the queue entry and file stay for the next try.
        let defaults = try makeDefaults()
        let record = try makeKeyboardRecording(jobID: "stuck", at: 1_000, defaults: defaults)
        if EmptyCapture.deletesRecording(after: CancellationError(), cancelledByUser: false) {
            KeyboardInterruptedRecording.clear(jobID: "stuck", defaults: defaults)
        } else {
            KeyboardInterruptedRecording.noteFailedAttempt(jobID: "stuck", at: 1_200, defaults: defaults)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.url.path))
        XCTAssertEqual(KeyboardInterruptedRecording.nextDue(now: 1_300, excluding: [], defaults: defaults)?.jobID, "stuck")

        let keyboard = try source("HEXKeyboard/KeyboardLocalDictation.swift")
        let watchdog = try section(of: keyboard, from: "KeyboardJobWatchdog.isStalled(.transcribing", to: "case .idle:")
        XCTAssertFalse(watchdog.contains("discarded = true"), "the watchdog never marks the job as cancelled by the person")
        XCTAssertFalse(watchdog.contains("clear("))
    }

    func testAnAppTranscriptionCancelledByTheSystemKeepsItsRecording() async throws {
        let (controller, audio, transcriber, _, recordings) = try await makeController()
        await transcriber.setFailure(CancellationError())
        controller.startRecording()
        try await wait { controller.phase == .recording }
        let url = try XCTUnwrap(audio.captures.last?.url)
        controller.finishRecording()
        try await wait { if case .failed = controller.phase { true } else { false } }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "a CancellationError nobody asked for keeps the WAV")
        XCTAssertEqual(recordings.note(for: url)?.needsRecovery, true)
    }

    // MARK: - Astra #2: past a day, retries pause and the WAV stays

    func testAnExpiredKeyboardRecordingPausesRetriesAndIsAdoptedForManualRecovery() async throws {
        let (controller, _, _, bridge, recordings) = try await makeController()
        let defaults = try XCTUnwrap(bridge.sharedDefaults)
        let record = try makeKeyboardRecording(jobID: "offline-\(UUID().uuidString)", at: 1_000, defaults: defaults)
        let late = 1_000 + KeyboardInterruptedRecording.keptFor + 60

        XCTAssertNil(KeyboardInterruptedRecording.nextDue(now: late, excluding: [], defaults: defaults), "no more automatic retries")
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.url.path), "never deleted for its age")
        XCTAssertEqual(KeyboardInterruptedRecording.pausedForManualRecovery(now: late, defaults: defaults).map(\.jobID), [record.jobID])

        // Tell takes it into its own recovery list, where the person retries or discards it.
        controller.reconcilePendingRecordings()
        XCTAssertTrue(KeyboardInterruptedRecording.loadAll(defaults: defaults).isEmpty)
        let pending = try XCTUnwrap(controller.pendingRecoveries.first { $0.note.keyboardJobID == record.jobID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.url.path))
        XCTAssertEqual(pending.url.deletingLastPathComponent().path, recordings.directory.path)
        XCTAssertEqual(pending.historyEntryID, KeyboardInterruptedRecording.historyEntryID(jobID: record.jobID))

        // The model is there now: its text is saved under the keyboard job's entry ID, then it goes.
        var saved: [String] = []
        controller.onDictationRecorded = { _, source, _, _, entryID in
            XCTAssertEqual(source, .keyboard)
            saved.append(entryID)
            return true
        }
        await controller.recoverPendingRecordings()
        XCTAssertEqual(saved, [KeyboardInterruptedRecording.historyEntryID(jobID: record.jobID)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.url.path))
    }

    // MARK: - Astra #3: App-Handoff binds the field at the tap

    func testAppHandoffBindsTheOriginatingFieldAndALegacyRequestNeverAutoInserts() async throws {
        let fieldA = UUID()
        let fieldB = UUID()
        let request = KeyboardLaunchRequest.startRecording(jobID: "h", requestedAt: 5, style: .polished, document: fieldA)
        XCTAssertEqual(KeyboardLaunchRequest(url: request.url), request, "the field travels in the URL")
        let legacy = try XCTUnwrap(KeyboardLaunchRequest(url: URL(string: "tell-dictation://keyboard/record?job=old&ts=5")!))
        XCTAssertEqual(legacy, .startRecording(jobID: "old", requestedAt: 5, style: nil, document: nil))

        let (controller, _, _, bridge, _) = try await makeController()
        for (jobID, document) in [("handoff-a", Optional(fieldA)), ("handoff-legacy", nil)] {
            // Tapped in A; by the time Tell starts recording the keyboard reports B.
            controller.handleKeyboardLaunch(.startRecording(
                jobID: jobID, requestedAt: Date().timeIntervalSince1970, style: .polished, document: document
            ))
            bridge.recordKeyboardShown(at: Date().timeIntervalSince1970, document: fieldB)
            try await wait { controller.phase == .recording }
            bridge.send(.stop, jobID: jobID, style: .polished)
            controller.processPendingKeyboardCommandForTesting()
            try await wait { bridge.snapshot().resultID != nil && controller.phase == .ready }

            let result = bridge.snapshot()
            let now = Date().timeIntervalSince1970
            XCTAssertEqual(result.targetDocument, document, "\(jobID): stamped with the field of the tap")
            XCTAssertFalse(result.canAutoInsert(in: fieldB, at: now), "\(jobID): never into B")
            XCTAssertFalse(result.canAutoInsert(in: nil, at: now))
            if document == nil {
                XCTAssertFalse(result.canAutoInsert(in: fieldA, at: now), "a legacy request is only offered")
            } else {
                XCTAssertTrue(result.canAutoInsert(in: fieldA, at: now))
            }
            XCTAssertTrue(result.hasOfferableResult(at: now))
            controller.endWarmSession()
            try await wait { controller.phase == .ready }
        }

        let src = try source("HEXMobile/DictationController.swift")
        let handoff = try section(of: src, from: "func activateWarmSessionAndRunHandoff() {", to: "private func enableWarmSessionBookkeeping(")
        XCTAssertFalse(handoff.contains("activeDocumentID"), "no start path reads the field Tell sees later")
        XCTAssertEqual(handoff.components(separatedBy: "targetDocument: handoff?.document").count - 1, 3, "all three start paths")
    }

    // MARK: - Astra #4: no durable folder or note, no microphone

    func testARecordingThatCantBePreparedDurablyNeverOpensTheMicrophone() async throws {
        // The Recordings folder can't be made (a file stands where it goes).
        let dir = try makeTempDir()
        let blocked = dir.appendingPathComponent("Recordings")
        try Data().write(to: blocked)
        let noFolder = DictationRecordings(directory: blocked, incompleteDirectory: dir.appendingPathComponent("Incomplete"))
        try await assertRefusesToRecord(with: noFolder)

        // The folder is there, but its note can't be written.
        let readOnly = dir.appendingPathComponent("ReadOnly", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnly.path) }
        let noNote = DictationRecordings(directory: readOnly, incompleteDirectory: dir.appendingPathComponent("Incomplete"))
        try await assertRefusesToRecord(with: noNote)
        XCTAssertTrue((try FileManager.default.contentsOfDirectory(atPath: readOnly.path)).isEmpty)

        // Missing Application Support never falls back to /tmp.
        let unavailable = DictationRecordings(applicationSupportResolver: { nil })
        XCTAssertThrowsError(try unavailable.resolvedDirectory())
        try await assertRefusesToRecord(with: unavailable)
    }

    private func assertRefusesToRecord(with recordings: DictationRecordings, line: UInt = #line) async throws {
        let audio = P0Audio()
        let transcriber = P0Transcriber()
        let controller = DictationController(
            audio: audio,
            keyboardBridge: KeyboardBridge(defaults: try makeDefaults()),
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            autoPrepareOnInit: false,
            recordings: recordings
        )
        controller.prepareModel()
        try await wait { controller.phase == .ready }
        controller.startRecording()
        try await wait { if case .failed = controller.phase { true } else { false } }
        XCTAssertEqual(controller.phase, .failed(DictationController.storageFailureMessage), line: line)
        XCTAssertEqual(DictationController.storageFailureMessage, "Aufnahme konnte nicht vorbereitet werden. Bitte freien Speicher prüfen.")
        XCTAssertTrue(audio.captures.isEmpty, "the microphone never opened", line: line)
        let src = try source("HEXMobile/DictationController.swift")
        XCTAssertFalse(src.contains("fileManager.temporaryDirectory\n                    .appendingPathComponent(\"hex-dictation-"), "no /tmp fallback", line: line)
    }

    // MARK: - Astra #5: an unreadable spool file or history is never lost

    func testAnUnreadableSpoolFileIsKeptAndAnUnreadableHistoryIsNeverOverwritten() throws {
        let dir = try makeTempDir()
        let spool = TellDictationSpool(container: dir)
        XCTAssertTrue(spool.enqueue(TellHistoryEntry(id: "kb-good", text: "Gut.", createdAt: Date(timeIntervalSince1970: 1), source: .keyboard)))
        let torn = spool.directory.appendingPathComponent("kb-torn.json")
        try Data("{\"id\":\"kb-torn\",\"te".utf8).write(to: torn)

        let pending = spool.peekPending()
        XCTAssertEqual(pending.entries.map(\.id), ["kb-good"])
        XCTAssertFalse(pending.files.contains(torn), "never acknowledged unread")
        XCTAssertEqual(pending.unreadable, [torn])

        let historyDir = dir.appendingPathComponent("History", isDirectory: true)
        let store = TellHistoryStore(directory: historyDir, spool: spool)
        XCTAssertEqual(try store.ingestSpoolDurably().map(\.id), ["kb-good"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: torn.path), "the unreadable file stays for the next read")
        XCTAssertEqual(spool.pendingCount(), 1)

        // history.json can't be decoded (a torn write): nothing may overwrite it.
        let garbage = Data("[{\"id\":\"kb-good\",\"text\":".utf8)
        try garbage.write(to: store.url)
        XCTAssertTrue(spool.enqueue(TellHistoryEntry(id: "kb-next", text: "Weiter.", source: .keyboard)))
        XCTAssertThrowsError(try store.loadForMutation())
        XCTAssertThrowsError(try store.ingestSpoolDurably())
        XCTAssertTrue(store.ingestSpool().isEmpty)
        XCTAssertThrowsError(try store.appendDurably(TellHistoryEntry(id: "app-1", text: "App.", source: .app)))
        store.append(TellHistoryEntry(id: "app-2", text: "App.", source: .app))
        XCTAssertThrowsError(try store.remove(id: "kb-good"))
        XCTAssertEqual(try Data(contentsOf: store.url), garbage, "the stored history is untouched")
        XCTAssertTrue(spool.peekPending().entries.contains { $0.id == "kb-next" }, "and the spool keeps its entries")

        // Only a missing file reads as empty.
        try FileManager.default.removeItem(at: store.url)
        XCTAssertEqual(try store.loadForMutation(), [])
        XCTAssertEqual(try store.ingestSpoolDurably().map(\.id), ["kb-next"])
    }

    // MARK: - Astra #6: one Verlauf entry per recording, however often it's retried

    func testARetryAfterACrashBetweenSaveAndCleanupMakesNoSecondVerlaufEntry() async throws {
        // Keyboard: the spool took the text, then the keyboard died before the queue was cleaned.
        let dir = try makeTempDir()
        let spool = TellDictationSpool(container: dir)
        let store = TellHistoryStore(directory: dir.appendingPathComponent("History", isDirectory: true), spool: spool)
        let defaults = try makeDefaults()
        try makeKeyboardRecording(jobID: "crash", at: 1_000, defaults: defaults)
        XCTAssertTrue(spool.enqueue(KeyboardInterruptedRecording.historyEntry(
            jobID: "crash", text: "Erster Versuch.", language: "de-DE", seconds: 4, createdAt: Date(timeIntervalSince1970: 10)
        )))
        XCTAssertEqual(store.ingestSpool().count, 1)
        XCTAssertTrue(KeyboardInterruptedRecording.persistTranscript(
            KeyboardInterruptedRecording.historyEntry(
                jobID: "crash", text: "Zweiter Versuch.", language: "de-DE", seconds: 4, createdAt: Date(timeIntervalSince1970: 20)
            ),
            jobID: "crash", delivered: true, spool: spool, defaults: defaults
        ))
        XCTAssertEqual(store.ingestSpool().map(\.id), [KeyboardInterruptedRecording.historyEntryID(jobID: "crash")])

        // App: the first save failed, the recovery saves under the same ID.
        let (controller, audio, _, _, recordings) = try await makeController()
        var ids: [String] = []
        controller.onDictationRecorded = { _, _, _, _, entryID in
            ids.append(entryID)
            return ids.count > 1
        }
        controller.startRecording()
        try await wait { controller.phase == .recording }
        let url = try XCTUnwrap(audio.captures.last?.url)
        controller.finishRecording()
        try await wait { controller.phase == .ready }
        XCTAssertEqual(recordings.note(for: url)?.needsRecovery, true)
        await controller.recoverPendingRecordings()
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids), [DictationRecordings.historyEntryID(for: url, keyboardJobID: nil)], "one ID per recording")

        // And the companion store merges a repeated ID into one Verlauf item.
        let companionDir = try makeTempDir()
        let companion = TellCompanionStore(
            historyStore: TellHistoryStore(directory: companionDir, spool: TellDictationSpool(container: companionDir)),
            meetingStore: TellMeetingStore(directory: companionDir),
            glossaryStore: TellGlossaryStore(directory: companionDir),
            snippetStore: TellSnippetStore(directory: companionDir),
            sync: TellSyncController(directory: companionDir.appendingPathComponent("sync"))
        )
        XCTAssertTrue(companion.recordDictation(id: ids[0], text: "Saved before the crash.", source: .app))
        XCTAssertTrue(companion.recordDictation(id: ids[0], text: "Saved again on retry.", source: .app))
        XCTAssertEqual(companion.history.map(\.id), [ids[0]])
        XCTAssertEqual(TellHistoryStore(directory: companionDir).load().count, 1)
    }

    // MARK: - Astra #7 + #8: error-ended prefixes and Type as I speak's segments

    func testAnErrorEndedCaptureKeepsEveryWrittenFrameAndOnlyAUserStopDropsAShortOne() throws {
        let short: Int64 = 1_600 // 0.1 s at 16 kHz
        XCTAssertTrue(EmptyCapture.discardsCapture(frames: short, sampleRate: 16_000, endedByError: false), "a tap")
        XCTAssertFalse(EmptyCapture.discardsCapture(frames: short, sampleRate: 16_000, endedByError: true),
                       "WebKit's crash, a full disk or a lost route keep the 0.1 s written")
        XCTAssertFalse(EmptyCapture.discardsCapture(frames: 1, sampleRate: 16_000, endedByError: true))
        XCTAssertTrue(EmptyCapture.discardsCapture(frames: 0, sampleRate: 16_000, endedByError: true), "nothing written")
        XCTAssertFalse(EmptyCapture.discardsCapture(frames: 16_000, sampleRate: 16_000, endedByError: false))

        // The keyboard routes armed, active, hide, and stall-watchdog interruptions into that rule.
        let keyboard = try source("HEXKeyboard/KeyboardLocalDictation.swift")
        let keeping = try section(of: keyboard, from: "private func endCaptureKeepingAudio(", to: "func holdFinishedResult()")
        XCTAssertTrue(keeping.contains("case .armed(.capturing(let state)) where state.job.id == jobID"))
        XCTAssertTrue(keeping.contains("finishRecording(jobID: jobID, endedByError: true)"))
        let hide = try section(of: keyboard, from: "func keyboardWillHide()", to: "func healIfStalled(")
        XCTAssertTrue(hide.contains("case .capturing(let state) = armed"), "armed capture with frames is preserved on keyboard hide")
        XCTAssertTrue(hide.contains("finishRecording(jobID: state.job.id, endedByError: true)"), "dismissing mid-recording is involuntary")
        let heal = try section(of: keyboard, from: "func healIfStalled(", to: "private func recoverLeftRecording(")
        XCTAssertTrue(heal.contains("finishRecording(jobID: state.job.id, endedByError: true)"), "watchdog stall stop is involuntary")
        let finish = try section(of: keyboard, from: "private func finishRecording(jobID: String, endedByError: Bool = false) {", to: "Self.capturingJobs.remove(sink.jobID)")
        XCTAssertTrue(finish.contains("EmptyCapture.discardsCapture(frames: frames, sampleRate: file.sampleRate, endedByError: endedByError)"))

        // Watchdog cancellation checks Task.checkCancellation() before throwing Failure.empty.
        let speech = try source("HEXKeyboard/KeyboardSpeech.swift")
        XCTAssertTrue(speech.contains("try Task.checkCancellation()\n        guard !text.isEmpty"))
        XCTAssertTrue(speech.contains("try Task.checkCancellation()\n            guard !merged.text.isEmpty"))
        XCTAssertTrue(keyboard.contains("!Task.isCancelled && EmptyCapture.deletesRecording"))
    }

    func testPerJobQueueKeysPreventCrossProcessLostUpdates() throws {
        let defaults = try makeDefaults()
        let a = try makeKeyboardRecording(jobID: "job-a", at: 100, defaults: defaults)
        let b = try makeKeyboardRecording(jobID: "job-b", at: 200, defaults: defaults)

        // Removing A only touches A's own key and never overwrites B.
        KeyboardInterruptedRecording.forget(jobID: a.jobID, defaults: defaults)
        XCTAssertEqual(KeyboardInterruptedRecording.loadAll(defaults: defaults).map(\.jobID), [b.jobID])

        // Legacy array format migrates cleanly into per-job keys without losing existing items.
        let legacyItem = KeyboardInterruptedRecording(
            jobID: "legacy-arr-item", fileName: "keyboard-legacy-arr-item.wav", document: nil, seconds: 2, cutShort: true, at: 50
        )
        defaults.set(try JSONEncoder().encode([legacyItem]), forKey: "keyboard.interruptedRecordings")
        let all = KeyboardInterruptedRecording.loadAll(defaults: defaults)
        XCTAssertEqual(all.map(\.jobID), ["legacy-arr-item", b.jobID])
        XCTAssertNil(defaults.data(forKey: "keyboard.interruptedRecordings"), "legacy array key migrated once")

        // A corrupt element in the legacy array still migrates valid siblings and never deletes the legacy key.
        let validSibling = KeyboardInterruptedRecording(
            jobID: "valid-sibling", fileName: "keyboard-valid-sibling.wav", document: nil, seconds: 4, cutShort: true, at: 75
        )
        let validJSON = String(data: try JSONEncoder().encode(validSibling), encoding: .utf8)!
        let mixedArrayData = Data("[\(validJSON), {\"corrupt\": true}]".utf8)
        defaults.set(mixedArrayData, forKey: "keyboard.interruptedRecordings")
        let afterMixed = KeyboardInterruptedRecording.loadAll(defaults: defaults)
        XCTAssertTrue(afterMixed.contains(where: { $0.jobID == "valid-sibling" }), "valid sibling migrated despite corrupt peer")
        XCTAssertNotNil(defaults.data(forKey: "keyboard.interruptedRecordings"), "corrupt tail stays preserved")

        // loadAll -> forget -> loadAll must NEVER resurrect the already-migrated valid sibling.
        KeyboardInterruptedRecording.forget(jobID: "valid-sibling", defaults: defaults)
        let afterForget = KeyboardInterruptedRecording.loadAll(defaults: defaults)
        XCTAssertFalse(afterForget.contains(where: { $0.jobID == "valid-sibling" }), "migrated element removed from legacy array so forget stays forgotten")
    }

    func testASentTypeAsISpeakSegmentStaysQueuedAndTheNextGetsItsOwnJobAndFile() throws {
        let defaults = try makeDefaults()
        let first = try makeKeyboardRecording(jobID: "segment-1", at: 1_000, defaults: defaults)
        KeyboardInterruptedRecording.finishSentSegment(
            jobID: first.jobID, fileName: first.fileName, document: nil, seconds: 6, framesWritten: 96_000, at: 1_006, defaults: defaults
        )
        let next = KeyboardInterruptedRecording.beginSegment(document: nil, at: 1_006, defaults: defaults)
        addTeardownBlock { try? FileManager.default.removeItem(at: KeyboardInterruptedRecording.recordingURL(for: next.jobID)) }

        XCTAssertNotEqual(next.jobID, first.jobID, "a new job")
        XCTAssertNotEqual(KeyboardInterruptedRecording.recordingURL(for: next.jobID), first.url, "and a new file")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.url.path), "the sent segment's WAV stays")
        let kept = try XCTUnwrap(KeyboardInterruptedRecording.loadAll(defaults: defaults).first { $0.jobID == first.jobID })
        XCTAssertEqual(kept.delivered, true, "its words already went in: a later try only stores them in Verlauf")
        XCTAssertEqual(kept.inProgress, false)
        XCTAssertEqual(kept.seconds, 6)
        XCTAssertEqual(KeyboardInterruptedRecording.loadAll(defaults: defaults).map(\.jobID), [first.jobID, next.jobID])
        XCTAssertEqual(KeyboardInterruptedRecording.nextDue(now: 1_010, excluding: [next.jobID], defaults: defaults)?.jobID, first.jobID)

        // A segment that wrote nothing has nothing to keep.
        KeyboardInterruptedRecording.finishSentSegment(
            jobID: next.jobID, fileName: next.fileName, document: nil, seconds: 0, framesWritten: 0, defaults: defaults
        )
        XCTAssertEqual(KeyboardInterruptedRecording.loadAll(defaults: defaults).map(\.jobID), [first.jobID])

        let keyboard = try source("HEXKeyboard/KeyboardLocalDictation.swift")
        let afresh = try section(of: keyboard, from: "private func startAfresh(", to: "func keyboardWillHide()")
        XCTAssertFalse(afresh.contains("removeItem(at: old.url)"), "the old segment is never deleted unsaved")
        XCTAssertFalse(afresh.contains("KeyboardPCMFile(url: old.url"), "never reuses the old path")
        XCTAssertTrue(afresh.contains("KeyboardInterruptedRecording.finishSentSegment("))
        XCTAssertTrue(afresh.contains("job.recordingID = next.jobID"))
    }

    // MARK: - Astra #9: the Action Button's Live Activity

    func testARecordingLiveActivityStaysFreshForTheWholeLimitAndNeverReadsKopiertWhenStale() {
        let start = Date(timeIntervalSince1970: 1_000)
        let stale = LiveActivityCoordinator.recordingStaleDate(startedAt: start)
        XCTAssertGreaterThanOrEqual(stale.timeIntervalSince(start), 21 * 60, "fresh past the 21-minute limit")
        XCTAssertGreaterThanOrEqual(stale.timeIntervalSince(start), DictationController.maxCaptureDuration)
        XCTAssertGreaterThanOrEqual(LiveActivityCoordinator.transcribingFreshFor, 5 * 60)

        typealias State = HexDictationActivityAttributes.ContentState
        for stage: HexDictationActivityAttributes.Stage in [.recording, .transcribing, .warmReady] {
            let state = State(stage: stage, startedAt: start, subtitle: "")
            XCTAssertEqual(state.displayedStage(isStale: true), stage, "\(stage) stays \(stage) when stale")
            XCTAssertFalse(state.showsCopied(isStale: true), "stale \(stage) never shows Kopiert")
            XCTAssertFalse(state.showsCopied(isStale: false))
        }
        XCTAssertTrue(State(stage: .recording, startedAt: start, subtitle: "").showsRecordingControls(isStale: true),
                      "a stale recording keeps Abbrechen and Fertig")
        XCTAssertTrue(State(stage: .copied, startedAt: start, subtitle: "").showsCopied(isStale: false), "only .copied says Kopiert")
        XCTAssertTrue(State(stage: .copied, startedAt: start, subtitle: "").showsCopied(isStale: true))
    }

    // MARK: - Astra #10: Warm-Ready and „Aus“ during a warm-keyboard dictation

    func testAusDuringAConfirmedDictationEndsOnlyReadinessAndWarmReadyHidesWhileItRecords() async throws {
        let spy = P0LiveActivitySpy()
        let (controller, audio, _, bridge, _) = try await makeController(liveActivity: spy)
        controller.toggleWarmSession()
        try await wait { controller.keyboardSessionEnabled }
        XCTAssertEqual(spy.stage, .warmReady)

        // A dictation while warm: Warm-Ready gives way to recording, and comes back after.
        bridge.send(.start, jobID: "kb-1", style: .polished, document: UUID())
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .recording }
        XCTAssertEqual(spy.stage, .recording, "Warm-Ready's „Aus“ never stands beside a recording")
        XCTAssertFalse(spy.isWarmReadyVisible)
        bridge.send(.stop, jobID: "kb-1", style: .polished)
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .ready }
        XCTAssertEqual(spy.stage, .warmReady, "back to Warm-Ready while warm")

        // „Aus“ while a confirmed dictation records: readiness ends, the dictation goes on.
        bridge.send(.start, jobID: "kb-2", style: .polished, document: UUID())
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .recording }
        let capture = try XCTUnwrap(audio.captures.last)
        _ = await controller.performSystemCommand(.endWarmSession)
        XCTAssertFalse(controller.keyboardSessionEnabled, "readiness is off")
        XCTAssertEqual(controller.phase, .recording, "the confirmed dictation is not cut off")
        XCTAssertTrue(capture.isRecording, "its microphone is still open")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(controller.phase, .recording)

        // The keyboard still finishes it, and only then is the microphone released.
        bridge.send(.stop, jobID: "kb-2", style: .polished)
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .ready }
        XCTAssertFalse(controller.transcript.isEmpty, "its text came through")
        XCTAssertNotNil(bridge.snapshot().resultID)
        XCTAssertFalse(audio.isKeepaliveRunning, "the warm keepalive ends after the dictation")
        XCTAssertNil(spy.stage, "no Warm-Ready after „Aus“")

        // An unconfirmed touch-down is still dropped by „Aus“.
        controller.toggleWarmSession()
        try await wait { controller.keyboardSessionEnabled }
        bridge.send(.start, jobID: "touch", style: .polished, document: UUID(), provisional: true)
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .recording }
        _ = await controller.performSystemCommand(.endWarmSession)
        XCTAssertEqual(controller.phase, .ready)
    }

    // MARK: - Build 25: a cold handoff leaves Tell warm, the Live Activity is optional

    /// Luca's spec (Build 25): the first dictation the keyboard hands to a cold Tell records
    /// at once, and once it's done Tell stays warm with its keepalive running, so the next tap
    /// dictates in place (`bridge.snapshot().isAvailable` → `DictationRoute.warm`). Finished
    /// and cancelled alike.
    func testAColdKeyboardHandoffStaysWarmWithItsKeepaliveRunningAfterwards() async throws {
        for ending in ["finish", "cancel"] {
            let (controller, audio, _, bridge, _) = try await makeController()
            // 1.0.2: warm is off until chosen; this is the person who chose 15 minutes.
            controller.setWarmDuration(.fifteenMinutes)
            XCTAssertFalse(controller.warmSession.isWarm, "\(ending): cold before the handoff")
            XCTAssertFalse(audio.isKeepaliveRunning)

            let job = "cold-\(ending)"
            controller.handleKeyboardLaunch(
                .startRecording(jobID: job, requestedAt: Date().timeIntervalSince1970, style: .polished)
            )
            try await wait { controller.phase == .recording }
            XCTAssertEqual(audio.captures.count, 1, "\(ending): records straight away, no keepalive first")
            XCTAssertTrue(controller.warmSession.isWarm)

            if ending == "finish" {
                controller.finishRecording(evenIfShort: true)
            } else {
                bridge.send(.cancel, jobID: job, sentAt: Date().timeIntervalSince1970)
                controller.processPendingKeyboardCommandForTesting()
            }
            try await wait { controller.phase == .ready }

            XCTAssertTrue(controller.warmSession.isWarm, "\(ending): stays warm")
            XCTAssertTrue(audio.isKeepaliveRunning, "\(ending): keepalive engaged after the capture")
            XCTAssertTrue(bridge.snapshot().isAvailable, "\(ending): the second tap dictates in place")
            controller.endWarmSession()
        }
    }

    /// 1.0.2 Zero-Friction: with warm off (the default), a cold handoff records at once and
    /// lets the microphone go right after, so the music it paused plays on.
    func testAColdKeyboardHandoffWithWarmOffReleasesTheMicrophoneAfterwards() async throws {
        for ending in ["finish", "cancel"] {
            let (controller, audio, _, bridge, _) = try await makeController()
            XCTAssertEqual(controller.warmDuration, .off)

            let job = "cold-off-\(ending)"
            controller.handleKeyboardLaunch(
                .startRecording(jobID: job, requestedAt: Date().timeIntervalSince1970, style: .polished)
            )
            try await wait { controller.phase == .recording }
            XCTAssertEqual(audio.captures.count, 1, "\(ending): records straight away")
            XCTAssertFalse(controller.warmSession.isWarm, "\(ending): one-shot, never warm")

            if ending == "finish" {
                controller.finishRecording(evenIfShort: true)
            } else {
                bridge.send(.cancel, jobID: job, sentAt: Date().timeIntervalSince1970)
                controller.processPendingKeyboardCommandForTesting()
            }
            try await wait { controller.phase == .ready }

            XCTAssertFalse(controller.warmSession.isWarm, "\(ending): stays cold")
            XCTAssertFalse(audio.isKeepaliveRunning, "\(ending): microphone released")
            XCTAssertFalse(bridge.snapshot().isAvailable, "\(ending): the keyboard records itself next time")
        }
    }

    /// Settings › Dictation › Live-Aktivität im Sperrbildschirm: off ends Warm-Ready now and
    /// keeps the warm session and its keepalive; on brings Warm-Ready back.
    func testTurningOffTheWarmLiveActivityKeepsTheSessionWarm() async throws {
        let spy = P0LiveActivitySpy()
        let (controller, audio, _, bridge, _) = try await makeController(liveActivity: spy)
        XCTAssertTrue(controller.showWarmLiveActivity, "on by default")

        controller.toggleWarmSession()
        try await wait { controller.keyboardSessionEnabled }
        XCTAssertEqual(spy.stage, .warmReady)

        spy.calls.removeAll()
        controller.setShowWarmLiveActivity(false)
        XCTAssertEqual(spy.calls, [.endWarmReady])
        XCTAssertNil(spy.stage, "the Live Activity ends at once")
        XCTAssertFalse(bridge.showWarmLiveActivity, "kept in the App Group")
        XCTAssertTrue(controller.warmSession.isWarm, "the session stays warm")
        XCTAssertTrue(audio.isKeepaliveRunning, "the microphone stays ready")
        XCTAssertTrue(bridge.snapshot().isAvailable)

        // A dictation while it's off neither starts nor brings back a Live Activity.
        bridge.send(.start, jobID: "quiet", style: .polished, document: UUID())
        controller.processPendingKeyboardCommandForTesting()
        try await wait { controller.phase == .recording }
        controller.finishRecording(evenIfShort: true)
        try await wait { controller.phase == .ready }
        XCTAssertFalse(spy.calls.contains(.showWarmReady))
        XCTAssertFalse(spy.calls.contains(.startRecording))
        XCTAssertNil(spy.stage)
        XCTAssertTrue(controller.warmSession.isWarm)

        controller.setShowWarmLiveActivity(true)
        XCTAssertEqual(spy.stage, .warmReady, "back on: Warm-Ready shows again")
        controller.endWarmSession()
    }

    // MARK: - Helpers

    private func makeController(
        liveActivity: (any DictationLiveActivityManaging)? = nil
    ) async throws -> (DictationController, P0Audio, P0Transcriber, KeyboardBridge, DictationRecordings) {
        let dir = try makeTempDir()
        let recordings = DictationRecordings(
            directory: dir.appendingPathComponent("Recordings", isDirectory: true),
            incompleteDirectory: dir.appendingPathComponent("IncompleteDictations", isDirectory: true)
        )
        let bridge = KeyboardBridge(defaults: try makeDefaults())
        let audio = P0Audio()
        let transcriber = P0Transcriber()
        let controller = DictationController(
            audio: audio,
            keyboardBridge: bridge,
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            autoPrepareOnInit: false,
            recordings: recordings,
            liveActivity: liveActivity
        )
        controller.prepareModel()
        try await wait { controller.phase == .ready }
        addTeardownBlock { @MainActor in
            controller.cancelCurrentJob()
            controller.endWarmSession()
        }
        return (controller, audio, transcriber, bridge, recordings)
    }

    @discardableResult
    private func makeKeyboardRecording(jobID: String, at: TimeInterval, defaults: UserDefaults) throws -> KeyboardInterruptedRecording {
        let record = KeyboardInterruptedRecording(
            jobID: jobID,
            fileName: "keyboard-p0-\(jobID)-\(UUID().uuidString).wav",
            document: nil,
            seconds: 4,
            cutShort: true,
            at: at
        )
        try Self.unfinishedWAV(seconds: 0.1).write(to: record.url)
        addTeardownBlock { try? FileManager.default.removeItem(at: record.url) }
        record.save(defaults: defaults)
        return record
    }

    /// 16 kHz mono 16-bit silence whose header still says it holds nothing, as a writer leaves
    /// a file it never closed.
    private static func unfinishedWAV(seconds: Double) -> Data {
        func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
        func le16(_ v: UInt16) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
        var bytes: [UInt8] = Array("RIFF".utf8) + le32(36) + Array("WAVE".utf8)
        bytes += Array("fmt ".utf8) + le32(16) + le16(1) + le16(1) + le32(16_000) + le32(32_000) + le16(2) + le16(16)
        bytes += Array("data".utf8) + le32(0)
        bytes += [UInt8](repeating: 0, count: Int(seconds * 32_000))
        return Data(bytes)
    }

    /// The size `unfinishedWAV`'s data chunk declares.
    private static func dataChunkSize(of url: URL) throws -> UInt32 {
        let bytes = [UInt8](try Data(contentsOf: url))
        return UInt32(bytes[40]) | UInt32(bytes[41]) << 8 | UInt32(bytes[42]) << 16 | UInt32(bytes[43]) << 24
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "build20.p0.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-build20-p0-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "timed out")
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Host source files are not present on this runtime filesystem")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func section(of text: String, from start: String, to end: String) throws -> Substring {
        let lower = try XCTUnwrap(text.range(of: start), "missing \(start)")
        let upper = try XCTUnwrap(text.range(of: end, range: lower.upperBound..<text.endIndex), "missing \(end)")
        return text[lower.lowerBound..<upper.lowerBound]
    }
}

// MARK: - Fakes

@MainActor
private final class P0Capture: ActiveAudioCapture {
    let url: URL
    var isRecording = true
    var currentTime: TimeInterval = 1.0
    var result = CaptureResult()

    init(url: URL) {
        self.url = url
        FileManager.default.createFile(atPath: url.path, contents: Data(count: 3_200))
    }

    func normalizedPowerLevel() -> Float { 0.5 }
    func stop() { isRecording = false }
    func finish() async -> CaptureResult { result }
}

@MainActor
private final class P0Audio: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var captures: [P0Capture] = []
    var maxDurations: [TimeInterval] = []
    var noteExistedAtBegin: [Bool] = []
    var nextResult = CaptureResult()

    func requestPermission() async -> Bool { true }
    func startKeepalive() throws { isKeepaliveRunning = true }
    func stopKeepalive() { isKeepaliveRunning = false }
    func deactivateSession() { isKeepaliveRunning = false }

    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        maxDurations.append(maxDuration)
        noteExistedAtBegin.append(FileManager.default.fileExists(atPath: DictationRecordings.noteURL(for: url).path))
        let capture = P0Capture(url: url)
        capture.result = nextResult
        captures.append(capture)
        return capture
    }
}

private actor P0Transcriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .appleSpeech
    let languageName = "English"
    private var failure: Error?
    private var failsAlways = false

    func setFailure(_ error: Error?, always: Bool = false) {
        failure = error
        failsAlways = always
    }

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {
        progressHandler(ModelPreparationProgress(fractionCompleted: 1, detail: "Ready"))
    }

    func transcribe(_ audioURL: URL) async throws -> String {
        if let failure {
            if !failsAlways { self.failure = nil }
            throw failure
        }
        return "ship the build"
    }
}

@MainActor
private final class P0MeetingActivity: TellMeetingActivityManaging {
    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {}
    func endWarmReady() {}
    func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {}
    func updateMeeting(
        stage: TellMeetingActivityAttributes.Stage,
        startedAt: Date,
        includedPreRollSeconds: Int,
        markerCount: Int,
        isLocalOnly: Bool,
        localLabel: String?,
        statusText: String
    ) {}
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {}
    func endImmediately() {}
}

private struct P0NoSpeech: NoSpeechError {
    var meansNoSpeech: Bool { true }
}

/// Follows `LiveActivityCoordinator`'s rules for which stage shows, and records every call.
@MainActor
private final class P0LiveActivitySpy: DictationLiveActivityManaging {
    enum Call: Equatable {
        case startRecording, markTranscribing, finishCopied, showWarmReady, endWarmReady, endImmediately
    }

    var calls: [Call] = []
    private(set) var stage: HexDictationActivityAttributes.Stage?
    private var isWarm = false
    var showsWarmReady: Bool { isWarm }
    var isWarmReadyVisible: Bool { stage == .warmReady }

    func startRecording(startedAt: Date) {
        calls.append(.startRecording)
        stage = .recording
    }

    func markTranscribing(startedAt: Date) {
        calls.append(.markTranscribing)
        if stage == .recording { stage = .transcribing }
    }

    func finishCopied() {
        calls.append(.finishCopied)
        stage = isWarm ? .warmReady : nil
    }

    func showWarmReady(expiresAt: Date?) {
        calls.append(.showWarmReady)
        isWarm = true
        if stage == nil || stage == .warmReady { stage = .warmReady }
    }

    func endWarmReady() {
        calls.append(.endWarmReady)
        isWarm = false
        if stage == .warmReady { stage = nil }
    }

    func endImmediately() {
        calls.append(.endImmediately)
        stage = isWarm ? .warmReady : nil
    }
}
