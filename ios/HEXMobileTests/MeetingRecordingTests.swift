import AVFAudio
import Foundation
import Observation
import os
import TellShared
import TellMeetings
import XCTest
@testable import Tell

@MainActor
final class MeetingRecordingTests: XCTestCase {
    // MARK: - Helpers

    private func makeCompanion(in dir: URL) -> TellCompanionStore {
        TellCompanionStore(
            historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
            meetingStore: TellMeetingStore(directory: dir),
            glossaryStore: TellGlossaryStore(directory: dir),
            snippetStore: TellSnippetStore(directory: dir),
            sync: TellSyncController(directory: dir.appendingPathComponent("sync", isDirectory: true))
        )
    }

    private func makeRecorder(
        dir: URL,
        companion: TellCompanionStore,
        audio: MeetingAudio = MeetingAudio(),
        activity: MeetingActivity = MeetingActivity(),
        chunkSeconds: TimeInterval = 30,
        now: (() -> Date)? = nil,
        isInBackground: @escaping () -> Bool = { false },
        transcribe: (@Sendable (URL) async -> String?)? = nil,
        worker: TellMeetingTranscriptionWorker? = nil
    ) -> TellMeetingRecorder {
        TellMeetingRecorder(
            audio: audio,
            companion: companion,
            activity: activity,
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            chunkDurationSeconds: chunkSeconds,
            now: now,
            isWarmKeepaliveActive: { false },
            isInBackground: isInBackground,
            transcribeChunk: transcribe,
            transcriptionWorker: worker
        )
    }

    /// Numbered samples: any lost or doubled sample breaks the sequence.
    private func numbered(_ range: Range<Int>) -> [Int16] {
        range.map { Int16(truncatingIfNeeded: $0) }
    }

    private func pcm(of url: URL) throws -> [Int16] {
        let data = try Data(contentsOf: url)
        let body = data.dropFirst(44)
        var samples = [Int16](repeating: 0, count: body.count / 2)
        _ = samples.withUnsafeMutableBufferPointer { body.copyBytes(to: $0) }
        return samples
    }

    private func audio(of urls: [URL]) throws -> [Int16] {
        try urls.flatMap { try pcm(of: $0) }
    }

    private func partials(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".pcm.partial") }
    }

    private func meetingFolder(_ meeting: TellMeeting, in dir: URL) throws -> URL {
        dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
            .appendingPathComponent(try XCTUnwrap(meeting.audioDirectoryName), isDirectory: true)
    }

    func testLokalLabelShowsOnceInTheMeetingRow() {
        let start = Date(timeIntervalSince1970: 1_764_720_000)
        let lokal = TellMeeting(title: "Beratung", start: start, people: ["Kunde", "Anna"],
                                isLocalOnly: true, localLabel: "Kunde")
        XCTAssertEqual(lokal.subtitle, "Anna", "The badge already says „Kunde“")
        let only = TellMeeting(title: "Beratung", start: start, people: [" kunde "],
                               isLocalOnly: true, localLabel: "Kunde")
        XCTAssertEqual(only.subtitle, "")
        let standard = TellMeeting(title: "Review", start: start, people: ["Kunde", "Anna"])
        XCTAssertEqual(standard.subtitle, "Kunde, Anna", "Without a badge every name stays")
    }

    func test120MinuteMeetingWrites240ChunksWithZeroLossAndBoundedMemory() throws {
        let dir = try makeTempDir().appendingPathComponent("m-120", isDirectory: true)
        // 160 Hz keeps the test fast while every number stays real: 30 s chunks, 120 min timeline.
        let rate = 160
        let chunkSamples = 30 * rate
        let total = 240 * chunkSamples
        let ring = TellAudioRingBuffer(maxDurationSeconds: 60, sampleRate: rate)
        let bridge = TellMeetingRecorder.AudioTapBridge(ringBuffer: ring)
        let spool = TellAudioSpool(directory: dir, chunkDurationSeconds: 30, sampleRate: rate, minFreeBytes: 0)
        XCTAssertNil(spool.maxBytes, "no artificial per-meeting size cap")
        XCTAssertNil(TellAudioSpool.defaultMaxBytes)
        XCTAssertEqual(bridge.begin(spool, keepingPreRoll: false), 0)

        let tap = 136 // ~0.85 s per delivery at 160 Hz
        var fed = 0
        var maxPending = 0
        while fed < total {
            let next = min(total, fed + tap)
            ring.append(numbered(fed..<next))
            bridge.pumpForTesting()
            maxPending = max(maxPending, spool.pendingSampleCount)
            fed = next
        }
        let summary = try spool.finalize()

        XCTAssertEqual(summary.chunkCount, 240)
        XCTAssertEqual(summary.totalSamples, total)
        XCTAssertEqual(summary.totalDuration, 120 * 60, accuracy: 0.001)
        XCTAssertEqual(try audio(of: summary.chunkURLs), numbered(0..<total), "zero loss, zero duplication")
        XCTAssertLessThan(maxPending, chunkSamples + tap, "RAM holds at most one chunk plus one delivery")
        XCTAssertEqual(ring.bufferedSampleCount, 0)
        XCTAssertEqual(ring.droppedFrames, 0)
        XCTAssertTrue(partials(in: dir).isEmpty)

        let manifest = try XCTUnwrap(TellAudioSpool.readManifest(in: dir))
        XCTAssertEqual(manifest.segments.count, 240)
        XCTAssertEqual(manifest.segments.map(\.sampleCount), Array(repeating: chunkSamples, count: 240))
        XCTAssertEqual(manifest.segments.last?.offsetSeconds ?? -1, 7_170, accuracy: 0.001, "1:59:30")
        XCTAssertEqual(manifest.state, .completed)
    }

    func testRecoveryKeepsLongestMatchingJournalAfterInterruptedRotation() throws {
        for count in [0, 100, 300, 450] {
            let dir = try makeTempDir()
            let chunk = WavWriter.data(samples: numbered(0..<1000), sampleRate: 1000, channels: 1)
            try chunk.write(to: dir.appendingPathComponent("chunk-001.wav"))
            // Two journals survived a rotation. The second one may have been truncated.
            try numbered(0..<1300).withUnsafeBytes { try Data($0).write(to: dir.appendingPathComponent("segment-001.pcm.partial")) }
            try numbered(1000..<(1000 + count)).withUnsafeBytes { try Data($0).write(to: dir.appendingPathComponent("segment-002.pcm.partial")) }
            for _ in 0..<2 {
                let recovered = try TellAudioSpool.recover(in: dir, sampleRate: 1000)
                XCTAssertFalse(recovered.hadReadError)
                XCTAssertEqual(try audio(of: recovered.chunkURLs), numbered(0..<max(1300, 1000 + count)))
            }
        }
    }

    func testConflictingRotationJournalsStayPartialAcrossRecovery() throws {
        let dir = try makeTempDir()
        let chunk = WavWriter.data(samples: numbered(0..<1000), sampleRate: 1000, channels: 1)
        try chunk.write(to: dir.appendingPathComponent("chunk-001.wav"))
        try numbered(0..<1300).withUnsafeBytes { try Data($0).write(to: dir.appendingPathComponent("segment-001.pcm.partial")) }
        try numbered(2000..<2300).withUnsafeBytes { try Data($0).write(to: dir.appendingPathComponent("segment-002.pcm.partial")) }
        for _ in 0..<2 {
            let recovered = try TellAudioSpool.recover(in: dir, sampleRate: 1000)
            XCTAssertTrue(recovered.hadReadError)
            XCTAssertEqual(partials(in: dir).count, 2)
            XCTAssertEqual(try audio(of: recovered.chunkURLs), numbered(0..<1000))
        }
    }

    func testKillAtEveryRotationStepRecoversEverySampleExactlyOnce() throws {
        let root = try makeTempDir()
        let dir = root.appendingPathComponent("live", isDirectory: true)
        let snapshots = root.appendingPathComponent("snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshots, withIntermediateDirectories: true)
        let spool = TellAudioSpool(directory: dir, chunkDurationSeconds: 1, sampleRate: 1_000, minFreeBytes: 0)
        let taken = OSAllocatedUnfairLock(initialState: [(step: String, copy: URL)]())
        spool.rotationProbeForTesting = { step in
            // The disk exactly as a kill at this point would leave it.
            let copy = snapshots.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.copyItem(at: dir, to: copy)
            taken.withLock { $0.append((step, copy)) }
        }

        try spool.start()
        try spool.append(numbered(0..<600))
        try spool.append(numbered(600..<1_300)) // rotates chunk-001, tail 300 samples
        let afterFirst = taken.withLock { $0 }
        try spool.append(numbered(1_300..<3_800)) // two chunks in one call, tail 800 samples
        let all = taken.withLock { $0 }

        XCTAssertEqual(all.map(\.step), ["chunkWritten", "nextPartialWritten", "chunkWritten", "chunkWritten", "nextPartialWritten"])
        for (index, snapshot) in all.enumerated() {
            let expected = index < afterFirst.count ? 1_300 : 3_800
            let result = try TellAudioSpool.recover(in: snapshot.copy, sampleRate: 1_000)
            XCTAssertFalse(result.hadReadError)
            XCTAssertEqual(
                try audio(of: result.chunkURLs),
                numbered(0..<expected),
                "kill after \(snapshot.step) #\(index): every sample exactly once"
            )
            XCTAssertTrue(partials(in: snapshot.copy).isEmpty)
        }

        // The live spool itself keeps going and ends with the same audio.
        let summary = try spool.finalize()
        XCTAssertEqual(try audio(of: summary.chunkURLs), numbered(0..<3_800))
    }

    func testWriteFailureKeepsSamplesInRingAndOverflowIsRecordedAsGap() throws {
        let dir = try makeTempDir().appendingPathComponent("m-enospc", isDirectory: true)
        let freeBytes = OSAllocatedUnfairLock(initialState: Int64(0))
        let ring = TellAudioRingBuffer(maxDurationSeconds: 1, sampleRate: 1_000)
        let bridge = TellMeetingRecorder.AudioTapBridge(ringBuffer: ring)
        let failures = OSAllocatedUnfairLock(initialState: [String]())
        let gaps = OSAllocatedUnfairLock(initialState: [TellAudioSpool.Manifest.GapRecord]())
        bridge.onSpoolFailure = { _, error in failures.withLock { $0.append(String(describing: error)) } }
        bridge.onGap = { _, gap in gaps.withLock { $0.append(gap) } }
        let spool = TellAudioSpool(
            directory: dir,
            chunkDurationSeconds: 0.5,
            sampleRate: 1_000,
            minFreeBytes: 1_000_000,
            freeSpaceProvider: { _ in freeBytes.withLock { $0 } }
        )
        _ = bridge.begin(spool, keepingPreRoll: false)
        bridge.drainSpoolQueueForTesting()

        ring.append(numbered(0..<400))
        bridge.pumpForTesting()
        XCTAssertEqual(ring.bufferedSampleCount, 400, "refused samples stay in the ring")
        XCTAssertEqual(spool.totalRecordedSamples, 0)
        XCTAssertEqual(failures.withLock { $0.count }, 1)
        XCTAssertTrue(partials(in: dir).isEmpty, "nothing half-journaled")

        // The spool stays blocked longer than the ring holds: 300 samples are overwritten.
        ring.append(numbered(400..<1_300))
        bridge.pumpForTesting()
        XCTAssertEqual(ring.droppedFrames, 300, "the forced wrap is counted")
        XCTAssertEqual(ring.bufferedSampleCount, 1_000)

        // Space comes back: everything the ring still holds is written, the lost part is a gap.
        freeBytes.withLock { $0 = 10_000_000_000 }
        bridge.pumpForTesting()
        XCTAssertEqual(ring.bufferedSampleCount, 0)
        XCTAssertEqual(gaps.withLock { $0 }, [.init(atSeconds: 0, seconds: 0.3, reason: .overflow)])
        let summary = try spool.finalize()
        XCTAssertEqual(try audio(of: summary.chunkURLs), numbered(300..<1_300))
        XCTAssertEqual(spool.timelineSeconds, 1.3, accuracy: 0.0001, "the timeline keeps the lost 0.3 s")
        let manifest = try XCTUnwrap(TellAudioSpool.readManifest(in: dir))
        XCTAssertEqual(manifest.gaps, [.init(atSeconds: 0, seconds: 0.3, reason: .overflow)])
        XCTAssertEqual(manifest.segments.first?.offsetSeconds ?? -1, 0.3, accuracy: 0.0001)
    }

    /// Astra P0 #1: a full disk (ENOSPC) refuses both the lock registry and the manifest, the old
    /// `Standard` manifest stays intact on disk, and the process dies. Recovery must still fail
    /// closed to `Lokal`, and the meeting must never be offered for sync.
    func testLokalEscalationFailureNeverConfirmsAndRecoveryFailsClosed() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let recorder = makeRecorder(dir: dir, companion: companion)
        XCTAssertEqual(recorder.startMeeting(), .directMoveColdStart)
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 7, count: 16_000))
        let folder = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(
                at: dir.appendingPathComponent("MeetingsAudio"),
                includingPropertiesForKeys: nil
            ).first
        )
        let manifestURL = folder.appendingPathComponent(TellAudioSpool.manifestFilename)
        let standardManifest = try Data(contentsOf: manifestURL)
        XCTAssertEqual(TellAudioSpool.readManifest(in: folder)?.isLocalOnly, false)

        // Neither the lock registry nor the manifest can be written; the old manifest stays readable.
        let store = companion.meetingStore
        for blocked in [store.lockedIDsURL, store.pendingLockedIDsURL] {
            try FileManager.default.createDirectory(at: blocked.appendingPathComponent("x"), withIntermediateDirectories: true)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        XCTAssertFalse(recorder.lockActiveMeeting(label: "POINT"))
        XCTAssertFalse(recorder.isLocalOnly, "the UI never shows a lock that is not on disk")
        XCTAssertEqual(recorder.lastError, "Lokal-Schutz konnte nicht gesichert werden.")
        XCTAssertEqual(recorder.activePrivacyDisplayLabel, "Standard")
        XCTAssertEqual(try Data(contentsOf: manifestURL), standardManifest, "the intact Standard manifest is all the disk has")
        let onDisk = try XCTUnwrap(TellAudioSpool.readManifest(in: folder))
        XCTAssertFalse(onDisk.isLocalOnly)
        XCTAssertEqual(onDisk.state, .recording)

        // Kill: no stop, no finalize, the pending lock in RAM is gone. After relaunch the disk has
        // space again, and nothing on it says `Lokal`.
        recorder.forceEmergencyStop(reason: "test-kill")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        for blocked in [store.lockedIDsURL, store.pendingLockedIDsURL] {
            try FileManager.default.removeItem(at: blocked)
        }
        XCTAssertNil(try store.loadLockedIDs()[meetingID])
        let relaunched = makeCompanion(in: dir)
        relaunched.reloadAll()
        let recorder2 = makeRecorder(dir: dir, companion: relaunched)
        XCTAssertEqual(recorder2.cleanupOrphanedStateOnLaunch(), 1)

        let recovered = try XCTUnwrap(relaunched.meetings.first { $0.id == meetingID })
        XCTAssertTrue(recovered.isLocalOnly, "an uncleanly ended recording recovers as Lokal")
        XCTAssertEqual(recovered.localLabel, TellAudioSpool.recoveredLocalFallbackLabel)
        XCTAssertEqual(TellAudioSpool.readManifest(in: folder)?.isLocalOnly, true)
        XCTAssertFalse(relaunched.meetingsForSync()?.contains { $0.id == meetingID } ?? true, "never synced as Standard")
        XCTAssertFalse(relaunched.meetingStore.loadStandardOnly().contains { $0.id == meetingID })
    }

    func testLokalEscalationWritesRegistryAndManifestBeforeConfirming() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let activity = MeetingActivity()
        let recorder = makeRecorder(dir: dir, companion: companion, activity: activity)
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 7, count: 8_000))

        XCTAssertTrue(recorder.lockActiveMeeting(label: "Kunde"))
        XCTAssertTrue(recorder.isLocalOnly)
        XCTAssertEqual(try companion.meetingStore.loadLockedIDs()[meetingID], "Kunde")
        let folder = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("MeetingsAudio"), includingPropertiesForKeys: nil).first
        )
        let manifest = try XCTUnwrap(TellAudioSpool.readManifest(in: folder))
        XCTAssertTrue(manifest.isLocalOnly)
        XCTAssertEqual(manifest.localLabel, "Kunde")
        let stopped = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped)
        XCTAssertEqual(saved.privacyDisplayLabel, "Lokal · Kunde")
    }

    func testFailedCommitNeverShowsSavedAndRelaunchRecoversTheMeeting() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let activity = MeetingActivity()
        let recorder = makeRecorder(dir: dir, companion: companion, activity: activity)
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        var prefill = TellMeetingPrefill(
            id: "evt-q4", title: "Quartalsplanung", people: ["Anna"], start: Date().addingTimeInterval(-60), end: Date().addingTimeInterval(3_600)
        )
        prefill.recurringSeriesId = "q4"
        prefill.attendees = [Attendee(name: "Anna", email: "anna@example.org", company: "Studio", role: "Host")]
        recorder.prefill = prefill
        recorder.ingestSamplesForTesting([Int16](repeating: 3, count: 16_000 * 2))

        // `meetings-standard.json` cannot be written.
        let standard = companion.meetingStore.standardURL
        try FileManager.default.createDirectory(at: standard.appendingPathComponent("x"), withIntermediateDirectories: true)

        _ = await recorder.stopMeeting()
        XCTAssertEqual(activity.finishCalls, 0, "never \"Meeting gesichert\" without a commit")
        XCTAssertEqual(activity.failCalls, 1)
        XCTAssertEqual(activity.stages, [.saving])
        XCTAssertEqual(recorder.lastError, TellMeetingRecorder.commitFailed)
        XCTAssertFalse(recorder.isStopping)

        // Next launch: the store is writable again and the meeting comes back from its folder.
        try FileManager.default.removeItem(at: standard)
        let relaunched = makeCompanion(in: dir)
        relaunched.reloadAll()
        XCTAssertFalse(relaunched.meetings.contains { $0.id == meetingID })
        XCTAssertEqual(makeRecorder(dir: dir, companion: relaunched).cleanupOrphanedStateOnLaunch(), 1)
        let recovered = try XCTUnwrap(relaunched.meetings.first { $0.id == meetingID })
        XCTAssertEqual(recovered.title, "Quartalsplanung")
        XCTAssertEqual(recovered.people, ["Anna"])
        XCTAssertEqual(recovered.attendees, prefill.attendees)
        XCTAssertEqual(recovered.calendarEventId, "evt-q4")
        XCTAssertEqual(recovered.recurringSeriesId, "q4")
        XCTAssertEqual(recovered.calendarEventTitle, "Quartalsplanung")
        XCTAssertEqual(recovered.audioChunkCount, 1)
        XCTAssertFalse(recovered.isLocalOnly, "a cleanly finalized Standard recording stays Standard")
    }

    func testSignalRequiresEightRecordedSecondsAndOnlyPublishesTransitions() async throws {
        let dir = try makeTempDir()
        let activity = MeetingActivity()
        var clock = Date(timeIntervalSince1970: 1_780_000_000)
        let recorder = makeRecorder(dir: dir, companion: makeCompanion(in: dir), activity: activity, now: { clock })
        recorder.isLocalOnly = true
        recorder.localLabel = "POINT"
        XCTAssertNotNil(recorder.startMeeting())
        func feed(_ amplitude: Int16, samples: Int) {
            clock.addTimeInterval(Double(samples) / 16_000)
            recorder.ingestSamplesForTesting(Array(repeating: amplitude, count: samples))
            recorder.checkCaptureWatchdog()
        }
        feed(0, samples: 8 * 16_000 - 1)
        XCTAssertTrue(activity.signals.isEmpty)
        feed(0, samples: 1)
        for _ in 0..<10 { feed(0, samples: 16_000) }
        XCTAssertEqual(activity.signals, ["Kein Ton"])
        feed(1_000, samples: 1_600)
        feed(50, samples: 8 * 16_000)
        XCTAssertEqual(activity.signals, ["Kein Ton", "Sehr leise"])
        _ = recorder.addMarker(label: "Vertrauliche Notiz")
        XCTAssertEqual(activity.signals.last, "Sehr leise")
        feed(2_000, samples: 12 * 16_000)
        XCTAssertEqual(activity.signals.last, "Aufnahme")
        feed(0, samples: 12 * 16_000)
        XCTAssertEqual(activity.signals.last, "Kein Ton")
        recorder.handleInterruptionBegan()
        XCTAssertFalse(recorder.handleInterruptionEnded(shouldResume: false))
        XCTAssertTrue(recorder.resumeMeeting())
        feed(0, samples: 7 * 16_000)
        XCTAssertEqual(activity.signals.last, "Aufnahme")
        _ = await recorder.stopMeeting()
        XCTAssertEqual(activity.signals, ["Kein Ton", "Sehr leise", "Sehr leise", "Aufnahme", "Kein Ton", "Aufnahme"])
        XCTAssertTrue(activity.labels.isEmpty)
        XCTAssertEqual(activity.stages, [.interrupted, .saving])
        XCTAssertEqual(activity.finishCalls, 1)
    }

    func testSignalUpdatesAreCoalescedAndInterruptionsStayImmediate() async throws {
        let dir = try makeTempDir()
        var clock = Date(timeIntervalSince1970: 1_780_000_000)
        let activity = MeetingActivity()
        let recorder = makeRecorder(dir: dir, companion: makeCompanion(in: dir), activity: activity, now: { clock })
        XCTAssertNotNil(recorder.startMeeting())
        func second(_ level: Int16) {
            clock.addTimeInterval(1)
            recorder.ingestSamplesForTesting(Array(repeating: level, count: 16_000))
            recorder.checkCaptureWatchdog()
        }
        for _ in 0..<8 { second(0) }
        XCTAssertEqual(activity.signals, ["Kein Ton"])
        for _ in 0..<11 { second(500) }
        XCTAssertEqual(activity.signals, ["Kein Ton"])
        second(500)
        XCTAssertEqual(activity.signals, ["Kein Ton", "Aufnahme"])
        for _ in 0..<8 { second(0) }
        for _ in 0..<4 { second(500) }
        XCTAssertEqual(activity.signals, ["Kein Ton", "Aufnahme"], "Discard obsolete warnings")
        for _ in 0..<8 { second(50) }
        XCTAssertEqual(activity.signals.last, "Sehr leise")
        recorder.handleInterruptionBegan()
        XCTAssertEqual(activity.stages, [.interrupted])
        XCTAssertTrue(recorder.resumeMeeting())
        XCTAssertEqual(activity.signals.last, "Aufnahme")
        _ = await recorder.stopMeeting()
        XCTAssertEqual(activity.finishCalls, 1)
    }

    func testLockScreenAcceptsOnlyKnownSignalText() throws {
        let titles: [(TellMeetingActivityAttributes.Stage, String)] = [
            (.warmReady, "Tell bereit"), (.recording, "Aufnahme läuft"), (.interrupted, "Aufnahme unterbrochen"),
            (.paused, "Pausiert"),
            (.saving, "Wird gesichert"), (.saved, "Meeting gesichert"), (.unsaved, "Noch nicht gesichert")
        ]
        for (stage, title) in titles {
            for input in ["Kein Ton", "Sehr leise", "POINT · Testkunde · Notiz · Transkript"] {
                let status = TellMeetingLiveActivityCoordinator.safeStatus(input, for: stage)
                var state = TellMeetingActivityAttributes.lockScreenState(
                    stage: stage, startedAt: Date(), includedPreRollSeconds: 60, markerCount: 7,
                    isLocalOnly: true, statusText: status
                )
                let encoded = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
                for forbidden in ["POINT", "Testkunde", "Notiz", "Transkript"] {
                    XCTAssertFalse(encoded.contains(forbidden))
                }
                XCTAssertNil(state.localLabel)
                let signal = stage == .recording && !input.contains("POINT") ? input : nil
                XCTAssertEqual(status == input, signal != nil)
                XCTAssertEqual(state.signal, signal)
                XCTAssertEqual(state.title, signal ?? title)
                state.statusText = input
                XCTAssertEqual(state.title, signal ?? title, "Untrusted payloads also use fixed titles")
            }
        }
    }

    func testOnlyRecognitionCopyIsLeveledAndFailuresRemainRetryable() async throws {
        let url = try makeTempDir().appendingPathComponent("chunk-001.wav")
        let samples = (0..<48_000).map { i in
            i % 8_000 < 4_000 ? Int16(70 * sin(Double(i) * 0.1)) : Int16(0)
        }
        let bytes = WavWriter.data(samples: samples)
        try bytes.write(to: url)
        let copy = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let result = await TellMeetingRecorder.transcribeMeetingAudio(url) { temporary in
            copy.withLock { $0 = temporary }
            let leveled = try WavReader.read16kMono(temporary.path)
            XCTAssertEqual(leveled.count, samples.count)
            XCTAssertNil(SpeechGate.pre(leveled))
            let attrs = try FileManager.default.attributesOfItem(atPath: temporary.path)
            // Some simulator runtimes omit data protection attributes entirely.
            #if !targetEnvironment(simulator)
            XCTAssertNotNil(attrs[.protectionKey])
            #endif
            if let protection = attrs[.protectionKey] {
                XCTAssertEqual(protection as? FileProtectionType, .complete)
            }
            throw CocoaError(.fileReadUnknown)
        }
        XCTAssertNil(result)
        let temporary = try XCTUnwrap(copy.withLock { $0 })
        XCTAssertNotEqual(temporary, url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        try WavWriter.data(samples: Array(repeating: 0, count: 48_000)).write(to: url)
        struct NoSpeech: NoSpeechError { let meansNoSpeech = true }
        let checked = OSAllocatedUnfairLock(initialState: false)
        let silence = await TellMeetingRecorder.transcribeMeetingAudio(url) { input in
            XCTAssertEqual(input, url)
            checked.withLock { $0 = true }
            throw await SpeechCheck.emptyError(NoSpeech(), for: input)
        }
        XCTAssertTrue(checked.withLock { $0 })
        XCTAssertEqual(silence, "")
        try Data([0, 1]).write(to: url)
        let corrupt = await TellMeetingRecorder.transcribeMeetingAudio(url) { _ in "Erfunden" }
        XCTAssertNil(corrupt)
    }

    func testSpeechInNoiseReachesTranscriberEvenWhenLevelerCannotIsolateIt() async throws {
        // Two changing speech bands in broadband noise. The total RMS hardly moves.
        var seed: UInt64 = 2026
        let samples = (0..<32_000).map { i -> Int16 in
            seed = seed &* 6364136223846793005 &+ 1
            let noise = Int16(truncatingIfNeeded: seed >> 32) / 28
            guard i % 5_120 < 3_200 else { return noise }
            let angle = 2 * Double.pi * Double(i) / 16_000
            let pitch = i % 10_240 < 5_120 ? 350.0 : 450.0
            return noise + Int16(850 * (sin(angle * pitch) + sin(angle * 1_250)))
        }
        let url = try makeTempDir().appendingPathComponent("chunk-001.wav")
        let data = WavWriter.data(samples: samples)
        try data.write(to: url)
        XCTAssertTrue(MeetingAudioLeveler.prepare(samples) == nil)
        XCTAssertTrue(try XCTUnwrap(InventedWords.Audibility(url: url)).soundsLikeSpeech)
        let result = await TellMeetingRecorder.transcribeMeetingAudio(url) { input in
            XCTAssertEqual(input, url)
            XCTAssertEqual(try Data(contentsOf: input), data)
            return await SpeechCheck.heard("Ja", in: input)
        }
        XCTAssertEqual(result, "Ja")
        let retry = await TellMeetingRecorder.transcribeMeetingAudio(url) { _ in throw SpeechCheck.NotUnderstood() }
        XCTAssertNil(retry)
    }

    func testForegroundDuringStopDoesNotMissTheHandoff() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let activity = MeetingActivity()
        var background = true
        activity.onFinish = { background = false }
        let recorder = makeRecorder(
            dir: dir, companion: companion, activity: activity, isInBackground: { background },
            transcribe: { _ in "Erkannt" }
        )
        recorder.startMeeting()
        recorder.ingestSamplesForTesting(numbered(0..<16_000))
        _ = await recorder.stopMeeting()
        await recorder.transcriptionWorker.waitUntilIdle()
        let meeting = try XCTUnwrap(companion.meetingStore.loadAll().first)
        XCTAssertFalse(meeting.needsTranscription)
        XCTAssertEqual(meeting.transcript.map(\.text), ["Erkannt"])
    }

    func testModelReadyResumesQueueWithoutAnotherForeground() async throws {
        try await checkTranscriptionResumes(unloadDuringLastChunk: false)
    }

    func testModelUnloadedDuringLastChunkRetriesOnceReady() async throws {
        try await checkTranscriptionResumes(unloadDuringLastChunk: true)
    }

    private func checkTranscriptionResumes(unloadDuringLastChunk: Bool) async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let model = MeetingModelReadiness()
        model.ready = unloadDuringLastChunk
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let recognized = expectation(description: "Model ready")
        let recorder = TellMeetingRecorder(
            audio: MeetingAudio(), companion: companion, activity: MeetingActivity(),
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            isWarmKeepaliveActive: { false }, isInBackground: { false }, isLowPowerMode: { true },
            transcribeChunk: { _ in
                let attempt = calls.withLock { $0 += 1; return $0 }
                if unloadDuringLastChunk && attempt == 1 {
                    await MainActor.run { model.ready = false }
                    return nil
                }
                recognized.fulfill()
                return "Erkannt"
            },
            isModelReady: { model.ready }
        )
        recorder.startMeeting()
        recorder.ingestSamplesForTesting(numbered(0..<16_000))
        _ = await recorder.stopMeeting()
        if unloadDuringLastChunk {
            await recorder.transcriptionWorker.waitUntilIdle()
        } else {
            recorder.resumePendingTranscriptionsIfPossible()
            XCTAssertTrue(recorder.transcriptionWorker.isIdle)
        }
        XCTAssertEqual(companion.meetings.first?.needsTranscription, true)
        model.ready = true
        await fulfillment(of: [recognized], timeout: 3)
        await recorder.transcriptionWorker.waitUntilIdle()
        let saved = try XCTUnwrap(companion.meetingStore.loadAll().first)
        XCTAssertFalse(saved.needsTranscription)
        XCTAssertEqual(saved.transcript.map(\.text), ["Erkannt"])
        XCTAssertEqual(calls.withLock { $0 }, unloadDuringLastChunk ? 2 : 1)
    }

    func testSavedIsShownOnlyAfterTheMeetingIsOnDisk() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let activity = MeetingActivity()
        let recorder = makeRecorder(dir: dir, companion: companion, activity: activity)
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 3, count: 16_000))
        var onDiskAtFinish: Bool?
        activity.onFinish = { onDiskAtFinish = companion.meetingStore.loadAll().contains { $0.id == meetingID } }

        _ = await recorder.stopMeeting()
        XCTAssertEqual(onDiskAtFinish, true)
        XCTAssertEqual(activity.stages, [.saving])
        XCTAssertEqual(activity.failCalls, 0)
    }

    func testKillAtMinute47RecoversTitleMarkersAndCalendarFromManifest() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        var clock = Date(timeIntervalSince1970: 1_780_000_000)
        let recorder = makeRecorder(dir: dir, companion: companion, now: { clock })
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        // Taken over from the calendar after the meeting started.
        recorder.prefill = TellMeetingPrefill(
            id: "evt-47",
            title: "Kunde Müller · Angebot",
            people: ["Frau Müller", "Ben"],
            start: clock.addingTimeInterval(-120),
            end: clock.addingTimeInterval(5_400)
        )
        clock = clock.addingTimeInterval(47 * 60)
        recorder.ingestSamplesForTesting([Int16](repeating: 9, count: 16_000 * 3))
        let marker = try XCTUnwrap(recorder.addMarker(label: "Preis vereinbart"))

        recorder.forceEmergencyStop(reason: "jetsam at minute 47")

        let relaunched = makeCompanion(in: dir)
        relaunched.reloadAll()
        XCTAssertEqual(makeRecorder(dir: dir, companion: relaunched).cleanupOrphanedStateOnLaunch(), 1)
        let recovered = try XCTUnwrap(relaunched.meetings.first { $0.id == meetingID })
        XCTAssertEqual(recovered.title, "Kunde Müller · Angebot")
        XCTAssertEqual(recovered.people, ["Frau Müller", "Ben"])
        XCTAssertEqual(recovered.markers.map(\.label), ["Preis vereinbart"])
        XCTAssertEqual(recovered.markers.first?.offsetSeconds ?? 0, marker.offsetSeconds, accuracy: 0.001)
        XCTAssertEqual(recovered.markers.first?.formattedTimestamp, "47:00")
        XCTAssertTrue(recovered.notes.contains("[47:00] Preis vereinbart"))
        XCTAssertTrue(recovered.needsTranscription)
    }

    func testRestartAfterKillTranscribesOnlyTheMissingChunk() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        var inBackground = true
        let gate = MeetingGate()
        let reachedLast = expectation(description: "first run reaches chunk-004")
        gate.onWait = { reachedLast.fulfill() }
        let firstRun = OSAllocatedUnfairLock(initialState: [String]())
        let recorder = makeRecorder(
            dir: dir,
            companion: companion,
            chunkSeconds: 1,
            isInBackground: { inBackground },
            transcribe: { url in
                let name = url.lastPathComponent
                firstRun.withLock { $0.append(name) }
                if name == "chunk-004.wav" { return await gate.wait() } // the process dies here
                return "Teil \(Int(name.dropFirst(6).prefix(3)) ?? 0)"
            }
        )
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 5, count: 16_000 * 3 + 8_000))
        let stopped = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped)
        XCTAssertEqual(saved.audioChunkCount, 4)

        inBackground = false
        recorder.resumePendingTranscriptionsIfPossible()
        await fulfillment(of: [reachedLast], timeout: 5)
        let folder = try meetingFolder(saved, in: dir)
        XCTAssertEqual(
            try TellTranscriptCheckpoints.load(in: folder).chunks.keys.sorted(),
            ["chunk-001.wav", "chunk-002.wav", "chunk-003.wav"],
            "each finished chunk is on disk the moment it is done"
        )

        // Relaunch: a new store and recorder read everything from disk.
        let relaunched = makeCompanion(in: dir)
        relaunched.reloadAll()
        let secondRun = OSAllocatedUnfairLock(initialState: [String]())
        let recorder2 = makeRecorder(
            dir: dir,
            companion: relaunched,
            chunkSeconds: 1,
            transcribe: { url in
                secondRun.withLock { $0.append(url.lastPathComponent) }
                return "Teil 4"
            }
        )
        recorder2.resumePendingTranscriptionsIfPossible()
        await recorder2.transcriptionWorker.waitUntilIdle()

        XCTAssertEqual(secondRun.withLock { $0 }, ["chunk-004.wav"], "chunks 1 to 3 are reused, not transcribed again")
        let done = try XCTUnwrap(relaunched.meetings.first { $0.id == meetingID })
        XCTAssertEqual(done.transcript.map(\.text), ["Teil 1", "Teil 2", "Teil 3", "Teil 4"])
        XCTAssertEqual(done.transcript.map(\.timestamp), ["00:00", "00:01", "00:02", "00:03"])
        XCTAssertEqual(done.transcript.map(\.chunkID), ["chunk-001", "chunk-002", "chunk-003", "chunk-004"])
        XCTAssertFalse(done.needsTranscription)
        gate.open()
        await recorder.transcriptionWorker.waitUntilIdle()
    }

    func testPartialRetryKeepsEveryChunkThatSucceededOnce() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let pass = OSAllocatedUnfairLock(initialState: 1)
        let recorder = makeRecorder(
            dir: dir,
            companion: companion,
            chunkSeconds: 1,
            isInBackground: { true },
            transcribe: { url in
                let first = pass.withLock { $0 } == 1
                switch url.lastPathComponent {
                case "chunk-001.wav": return first ? "Eins" : nil
                case "chunk-002.wav": return first ? nil : "Zwei"
                default: return nil
                }
            }
        )
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 1, count: 32_000))
        let stopped = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped)

        // Pass 1 in the foreground: chunk 1 succeeds, chunk 2 fails.
        let foreground = makeRecorder(
            dir: dir, companion: companion, chunkSeconds: 1, transcribe: { url in
                let first = pass.withLock { $0 } == 1
                switch url.lastPathComponent {
                case "chunk-001.wav": return first ? "Eins" : nil
                case "chunk-002.wav": return first ? nil : "Zwei"
                default: return nil
                }
            }
        )
        foreground.resumePendingTranscriptionsIfPossible()
        await foreground.transcriptionWorker.waitUntilIdle()
        XCTAssertEqual(companion.meetings.first { $0.id == meetingID }?.transcript.map(\.text), ["Eins"])

        // Pass 2 even without its checkpoint: chunk 1 now fails, chunk 2 succeeds.
        try FileManager.default.removeItem(at: TellTranscriptCheckpoints.url(in: try meetingFolder(saved, in: dir)))
        pass.withLock { $0 = 2 }
        foreground.resumePendingTranscriptionsIfPossible()
        await foreground.transcriptionWorker.waitUntilIdle()
        let merged = try XCTUnwrap(companion.meetings.first { $0.id == meetingID })
        XCTAssertEqual(merged.transcript.map(\.text), ["Eins", "Zwei"], "both chunks keep their text")
        XCTAssertEqual(merged.transcript.map(\.timestamp), ["00:00", "00:01"])
        XCTAssertTrue(merged.needsTranscription, "chunk 1 failed this pass, so the meeting is not done")
        _ = recorder
    }

    func testTranscriptionRunsStrictlySeriallyAcrossMeetingsAndRecorders() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let worker = TellMeetingTranscriptionWorker()
        let counter = OSAllocatedUnfairLock(initialState: (active: 0, maxActive: 0, calls: [String]()))
        let transcribe: @Sendable (URL) async -> String? = { url in
            counter.withLock { state in
                state.active += 1
                state.maxActive = max(state.maxActive, state.active)
                state.calls.append(url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent)
            }
            await Task.yield()
            counter.withLock { $0.active -= 1 }
            return "Text"
        }
        var inBackground = true
        let a = makeRecorder(dir: dir, companion: companion, chunkSeconds: 1, isInBackground: { inBackground }, transcribe: transcribe, worker: worker)
        let b = makeRecorder(dir: dir, companion: companion, chunkSeconds: 1, isInBackground: { inBackground }, transcribe: transcribe, worker: worker)
        for recorder in [a, b] {
            recorder.startMeeting()
            recorder.ingestSamplesForTesting([Int16](repeating: 2, count: 16_000 * 3))
            _ = await recorder.stopMeeting()
        }
        XCTAssertEqual(companion.meetings.filter(\.needsTranscription).count, 2)

        inBackground = false
        a.resumePendingTranscriptionsIfPossible()
        b.resumePendingTranscriptionsIfPossible()
        XCTAssertFalse(worker.enqueue(meetingID: companion.meetings[0].id) {}, "a meeting waits in the queue once")
        await worker.waitUntilIdle()

        let state = counter.withLock { $0 }
        XCTAssertEqual(state.maxActive, 1, "at most one chunk in the speech model")
        XCTAssertEqual(state.calls.count, 6)
        let folders = state.calls.map { $0.split(separator: "/")[0] }
        XCTAssertEqual(Set(folders.prefix(3)).count, 1, "one meeting after the other")
        XCTAssertEqual(Set(folders.suffix(3)).count, 1)
        XCTAssertTrue(companion.meetings.allSatisfy { !$0.needsTranscription })
    }

    func testFiveMinuteInterruptionAlignsTranscriptWithMarkers() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        var clock = Date(timeIntervalSince1970: 1_780_100_000)
        let worker = TellMeetingTranscriptionWorker()
        let recorder = makeRecorder(
            dir: dir,
            companion: companion,
            chunkSeconds: 2,
            now: { clock },
            transcribe: { url in url.lastPathComponent == "chunk-001.wav" ? "Vor dem Anruf" : "Nach dem Anruf" },
            worker: worker
        )
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 4, count: 32_000))

        clock = clock.addingTimeInterval(2)
        recorder.handleAudioSystemEvent(.interruptionBegan)
        await recorder.interruptionFlush?.value
        clock = clock.addingTimeInterval(300)
        recorder.handleAudioSystemEvent(.interruptionEnded(shouldResume: true))
        XCTAssertTrue(recorder.isRecording)
        recorder.ingestSamplesForTesting([Int16](repeating: 6, count: 32_000))
        clock = clock.addingTimeInterval(1)
        recorder.addMarker(label: "Nachfrage")

        let stopped = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped)
        await worker.waitUntilIdle()

        XCTAssertEqual(saved.markers.map(\.formattedTimestamp), ["00:02", "05:02", "05:03"])
        XCTAssertEqual(saved.markers.map(\.kind), [.interrupted, .resumed, .highlight])
        let done = try XCTUnwrap(companion.meetings.first { $0.id == meetingID })
        XCTAssertEqual(done.transcript.map(\.text), ["Vor dem Anruf", "Nach dem Anruf"])
        XCTAssertEqual(done.transcript.map(\.timestamp), ["00:00", "05:02"])
        XCTAssertEqual(done.transcript[1].timestamp, saved.markers[1].formattedTimestamp, "speech after the call sits at \"Fortgesetzt\"")
        let manifest = try XCTUnwrap(TellAudioSpool.readManifest(in: try meetingFolder(saved, in: dir)))
        XCTAssertEqual(manifest.gaps, [.init(atSeconds: 2, seconds: 300, reason: .interruption)])
    }

    func testStartMeetingIntentThrowsWhenTheMicrophoneDoesNotStart() async throws {
        let dir = try makeTempDir()
        let audio = MeetingAudio()
        audio.failsToStart = true
        let recorder = makeRecorder(dir: dir, companion: makeCompanion(in: dir), audio: audio)
        let bus = TellMeetingCommandBus()
        bus.register { command in await recorder.handleSystemCommand(command) }

        do {
            try await StartMeetingIntent.start(using: bus)
            XCTFail("a recording that did not start must not report success")
        } catch let failure as TellMeetingCommandFailure {
            XCTAssertEqual(failure.message, "Mikrofon konnte nicht gestartet werden.")
            XCTAssertEqual(failure.errorDescription, failure.message)
        }
        XCTAssertFalse(recorder.isMeetingActive)

        audio.failsToStart = false
        try await StartMeetingIntent.start(using: bus)
        XCTAssertTrue(recorder.isMeetingActive)
        _ = await recorder.stopMeeting()
    }

    func testLostInputRouteMarksAndRestartsCapture() throws {
        let dir = try makeTempDir()
        let audio = MeetingAudio()
        let recorder = makeRecorder(dir: dir, companion: makeCompanion(in: dir), audio: audio)
        recorder.startMeeting()
        XCTAssertEqual(audio.startMeetingTapCount, 1)

        recorder.handleAudioSystemEvent(.routeOldDeviceUnavailable(lostInput: false))
        XCTAssertTrue(recorder.markers.isEmpty, "an output-only change is not a gap")

        recorder.handleAudioSystemEvent(.routeOldDeviceUnavailable(lostInput: true))
        XCTAssertEqual(recorder.markers.map(\.label), ["Mikrofon gewechselt"])
        XCTAssertEqual(audio.startMeetingTapCount, 2, "capture restarts on the microphone that is left")
        XCTAssertTrue(recorder.isRecording)

        audio.failsToStart = true
        recorder.handleAudioSystemEvent(.routeOldDeviceUnavailable(lostInput: true))
        XCTAssertTrue(recorder.isInterrupted, "no microphone left: pause, never record nothing")
        XCTAssertEqual(recorder.lastError, TellMeetingRecorder.microphoneSilent)
    }

    func testWatchdogRestartsADeadTapThenPausesInsteadOfRecordingDeadAir() throws {
        let dir = try makeTempDir()
        let audio = MeetingAudio()
        var clock = Date(timeIntervalSince1970: 1_780_200_000)
        let recorder = makeRecorder(dir: dir, companion: makeCompanion(in: dir), audio: audio, now: { clock })
        recorder.startMeeting()
        recorder.ingestSamplesForTesting([Int16](repeating: 1, count: 1_600))
        XCTAssertFalse(recorder.checkCaptureWatchdog(), "audio arrived")

        clock = clock.addingTimeInterval(5)
        XCTAssertFalse(recorder.checkCaptureWatchdog(), "5 s without audio is still fine")
        clock = clock.addingTimeInterval(6)
        XCTAssertTrue(recorder.checkCaptureWatchdog())
        XCTAssertEqual(audio.startMeetingTapCount, 2, "first a clean tap restart")
        XCTAssertEqual(recorder.markers.map(\.label), ["Kurze Tonlücke"])
        XCTAssertTrue(recorder.isRecording)

        clock = clock.addingTimeInterval(11)
        XCTAssertTrue(recorder.checkCaptureWatchdog())
        XCTAssertTrue(recorder.isInterrupted)
        XCTAssertEqual(recorder.lastError, TellMeetingRecorder.microphoneSilent)
        XCTAssertEqual(recorder.markers.last?.label, "Aufnahme pausiert")
    }

    // MARK: - No duration cap, no stale "gesichert", chunks past 999

    func testNoStaleSavedNumericOrderPast999AndNoSizeCap() throws {
        XCTAssertNil(TellAudioSpool.defaultMaxBytes)

        for stage in [TellMeetingActivityAttributes.Stage.recording, .interrupted, .saving, .unsaved] {
            let state = TellMeetingActivityAttributes.ContentState(
                stage: stage, startedAt: Date().addingTimeInterval(-9 * 3600), warmExpiresAt: nil,
                includedPreRollSeconds: 0, markerCount: 0, isLocalOnly: false, localLabel: nil, statusText: ""
            )
            XCTAssertEqual(TellMeetingActivityAttributes.displayStage(of: state, isStale: true), stage, "\(stage) never turns into saved")
        }

        let dir = try makeTempDir().appendingPathComponent("m-long", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let urls = ["chunk-1001.wav", "chunk-999.wav", "preroll-000.wav", "chunk-1000.wav"].map { dir.appendingPathComponent($0) }
        XCTAssertEqual(
            TellAudioSpool.orderedAudioURLs(urls).map(\.lastPathComponent),
            ["preroll-000.wav", "chunk-999.wav", "chunk-1000.wav", "chunk-1001.wav"]
        )
        XCTAssertEqual(TellAudioSpool.chunkFilename(index: 1_000), "chunk-1000.wav")

        // Journals past 999 recover in numeric order with continuous offsets.
        for (index, value) in [(1_001, 3), (999, 1), (1_000, 2)] {
            try [Int16](repeating: Int16(value), count: 100).withUnsafeBytes { Data($0) }
                .write(to: dir.appendingPathComponent(TellAudioSpool.segmentPartialFilename(index: index)))
        }
        let recovered = try TellAudioSpool.recover(in: dir, sampleRate: 100)
        let wavs = recovered.chunkURLs.filter { $0.lastPathComponent.hasPrefix("chunk-") }
        XCTAssertEqual(wavs.map(\.lastPathComponent), ["chunk-999.wav", "chunk-1000.wav", "chunk-1001.wav"])
        XCTAssertEqual(try audio(of: wavs).map { Int($0) }, Array(repeating: 1, count: 100) + Array(repeating: 2, count: 100) + Array(repeating: 3, count: 100))
        XCTAssertEqual(
            TellAudioSpool.timeline(for: wavs, manifest: nil, sampleRate: 100).map(\.offsetSeconds),
            [0, 1, 2]
        )
    }

    func testInterruptionThenImmediateStopKeepsEveryTailSample() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let recorder = makeRecorder(dir: dir, companion: companion)
        recorder.startMeeting()
        recorder.ingestSamplesForTesting(numbered(0..<8_000))
        // The tap delivered the last 0.25 s; the spool queue has not read it yet.
        recorder.ringBuffer.append(numbered(8_000..<12_000))
        recorder.suspendSpoolQueueForTesting()

        recorder.handleAudioSystemEvent(.interruptionBegan)
        let stopping = Task { await recorder.stopMeeting() }
        try await waitUntil { recorder.isStopping }
        // Stop ran `setIdle()` a second time before the interruption's hand-off read the ring.
        XCTAssertEqual(recorder.ringBuffer.bufferedSampleCount, 4_000, "the second setIdle leaves the tail in the ring")

        recorder.resumeSpoolQueueForTesting()
        let stoppedMeeting = await stopping.value
        let saved = try XCTUnwrap(stoppedMeeting)
        let folder = try meetingFolder(saved, in: dir)
        let wavs = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }
        XCTAssertEqual(try audio(of: TellAudioSpool.orderedAudioURLs(wavs)), numbered(0..<12_000), "100 % of the tail")
        XCTAssertEqual(recorder.ringBuffer.bufferedSampleCount, 0, "zeroed once the tail is with the spool")
        XCTAssertTrue(partials(in: folder).isEmpty)
    }

    func testBridgeSecondIdleWaitsForTheQueuedHandOff() throws {
        let dir = try makeTempDir().appendingPathComponent("m-double-idle", isDirectory: true)
        let ring = TellAudioRingBuffer(maxDurationSeconds: 2, sampleRate: 1_000)
        let bridge = TellMeetingRecorder.AudioTapBridge(ringBuffer: ring)
        let spool = TellAudioSpool(directory: dir, chunkDurationSeconds: 30, sampleRate: 1_000, minFreeBytes: 0)
        _ = bridge.begin(spool, keepingPreRoll: false)
        bridge.drainSpoolQueueForTesting()
        ring.append(numbered(0..<1_500))

        bridge.suspendSpoolQueueForTesting()
        bridge.setIdle() // interruption
        bridge.setIdle() // stop, before the hand-off ran
        XCTAssertEqual(ring.bufferedSampleCount, 1_500)
        bridge.resumeSpoolQueueForTesting()
        bridge.drainSpoolQueueForTesting()

        let summary = try spool.finalize()
        XCTAssertEqual(try audio(of: summary.chunkURLs), numbered(0..<1_500))
        XCTAssertEqual(ring.bufferedSampleCount, 0)
    }

    func testPersistentDiskFullOnStopKeepsUnwrittenSamplesAndNeverSaysSaved() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let activity = MeetingActivity()
        let recorder = makeRecorder(dir: dir, companion: companion, activity: activity)
        let diskFull = OSAllocatedUnfairLock(initialState: false)
        recorder.spoolWriteFaultForTesting = {
            if diskFull.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        }
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting(numbered(0..<16_000)) // journaled

        diskFull.withLock { $0 = true }
        // The tap's last 0.5 s: in the ring, never journaled, and the disk refuses everything now.
        recorder.ringBuffer.append(numbered(16_000..<24_000))
        let stopped = await recorder.stopMeeting()
        let meeting = try XCTUnwrap(stopped)

        XCTAssertEqual(activity.finishCalls, 0, "never \"Meeting gesichert\" while audio is missing on disk")
        XCTAssertEqual(activity.failCalls, 1, "the Live Activity ends as .unsaved")
        XCTAssertTrue(meeting.isPartial)
        XCTAssertTrue(recorder.hasUnsavedMeeting, "a retryable save state")
        XCTAssertEqual(recorder.lastError, TellMeetingRecorder.audioHeldInMemory)
        XCTAssertFalse(recorder.isStopping, "a new meeting can start meanwhile")
        let folder = try meetingFolder(meeting, in: dir)
        XCTAssertEqual(
            recorder.cleanupOrphanedStateOnLaunch(), 0,
            "the folder is not recovered under the spool that still owns its last samples"
        )
        XCTAssertFalse(partials(in: folder).isEmpty, "the journaled part stays on disk for a crash")

        // Still full: nothing is lost, nothing is claimed.
        let stillFull = await recorder.retryUnsavedMeetings()
        XCTAssertEqual(stillFull, 0)
        XCTAssertTrue(recorder.hasUnsavedMeeting)

        // Space is back.
        diskFull.withLock { $0 = false }
        let retried = await recorder.retryUnsavedMeetings()
        XCTAssertEqual(retried, 1)
        XCTAssertFalse(recorder.hasUnsavedMeeting)
        XCTAssertNil(recorder.lastError)
        let saved = try XCTUnwrap(companion.meetings.first { $0.id == meetingID })
        XCTAssertFalse(saved.isPartial)
        XCTAssertFalse(saved.notes.contains(TellMeetingStatusNote.finalizeError))
        XCTAssertEqual(saved.audioChunkCount, 1)
        XCTAssertEqual(saved.duration ?? 0, 1.5, accuracy: 0.01)
        let wavs = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }
        XCTAssertEqual(try audio(of: TellAudioSpool.orderedAudioURLs(wavs)), numbered(0..<24_000), "every sample, once")
        XCTAssertTrue(partials(in: folder).isEmpty)
        XCTAssertEqual(TellAudioSpool.readManifest(in: folder)?.state, .completed)
        XCTAssertTrue(companion.meetingStore.loadAll().contains { $0.id == meetingID && !$0.isPartial })
    }

    func testJournalTakesRetainedSamplesAlongOnTheNextWrite() throws {
        let dir = try makeTempDir().appendingPathComponent("m-retain", isDirectory: true)
        let spool = TellAudioSpool(directory: dir, chunkDurationSeconds: 30, sampleRate: 1_000, minFreeBytes: 0)
        try spool.start()
        try spool.append(numbered(0..<100))
        spool.retainUnaccepted(numbered(100..<250))
        XCTAssertEqual(spool.unjournaledSampleCount, 150)
        try spool.append(numbered(250..<300))
        XCTAssertEqual(spool.unjournaledSampleCount, 0, "RAM-only samples are journaled as soon as the disk takes writes")
        // A kill now loses nothing.
        let recovered = try TellAudioSpool.recover(in: dir, sampleRate: 1_000)
        XCTAssertEqual(try audio(of: recovered.chunkURLs), numbered(0..<300))
    }

    func testExpiredStartIntentNeverRunsLater() async throws {
        let bus = TellMeetingCommandBus()
        do {
            try await bus.dispatch(.startOrToggleMeeting, timeout: .milliseconds(80))
            XCTFail("a start the app never saw must not report success")
        } catch let failure as TellMeetingCommandFailure {
            XCTAssertEqual(failure.message, "Meeting konnte nicht gestartet werden. Bitte Tell öffnen und erneut versuchen.")
        }

        let calls = MeetingCounter()
        bus.register { command in
            calls.record(command)
            return nil
        }

        XCTAssertEqual(calls.commands, [], "the timed-out start never toggles a meeting later")

        try await bus.dispatch(.startOrToggleMeeting)
        XCTAssertEqual(calls.commands, [.startOrToggleMeeting])
    }

    func testLockedCheckpointsDeferTranscriptionUntilUnlockAndUseCompleteProtection() async throws {
        XCTAssertEqual(TellTranscriptCheckpoints.fileProtection, .complete, "as protected as the Lokal meeting store")
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        var inBackground = true
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let recorder = makeRecorder(
            dir: dir, companion: companion, chunkSeconds: 1, isInBackground: { inBackground },
            transcribe: { _ in
                calls.withLock { $0 += 1 }
                return "Text"
            }
        )
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 3, count: 32_000))
        let stopped = await recorder.stopMeeting()
        let folder = try meetingFolder(try XCTUnwrap(stopped), in: dir)

        // Locked: the checkpoint file exists but cannot be read.
        let checkpointURL = TellTranscriptCheckpoints.url(in: folder)
        try FileManager.default.createDirectory(at: checkpointURL, withIntermediateDirectories: true)
        XCTAssertThrowsError(try TellTranscriptCheckpoints.load(in: folder))
        inBackground = false
        recorder.resumePendingTranscriptionsIfPossible()
        await recorder.transcriptionWorker.waitUntilIdle()
        XCTAssertEqual(calls.withLock { $0 }, 0, "nothing transcribed again or overwritten while locked")
        XCTAssertEqual(companion.meetings.first { $0.id == meetingID }?.needsTranscription, true)

        // Unlocked: the next foreground resumes.
        try FileManager.default.removeItem(at: checkpointURL)
        recorder.resumePendingTranscriptionsIfPossible()
        await recorder.transcriptionWorker.waitUntilIdle()
        XCTAssertEqual(calls.withLock { $0 }, 2)
        XCTAssertEqual(companion.meetings.first { $0.id == meetingID }?.needsTranscription, false)
        XCTAssertEqual(try TellTranscriptCheckpoints.load(in: folder).chunks.count, 2)
        let protection = try FileManager.default.attributesOfItem(atPath: checkpointURL.path)[.protectionKey] as? FileProtectionType
        if let protection { XCTAssertEqual(protection, .complete) }
    }

    func testCheckpointWriteFailureStopsTheWorkerAndKeepsEveryMeetingPending() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        var inBackground = true
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let recorder = makeRecorder(
            dir: dir, companion: companion, chunkSeconds: 1, isInBackground: { inBackground },
            transcribe: { _ in
                calls.withLock { $0 += 1 }
                return "Text"
            }
        )
        var folders: [URL] = []
        for _ in 0..<2 {
            recorder.startMeeting()
            recorder.ingestSamplesForTesting([Int16](repeating: 2, count: 48_000))
            let stopped = await recorder.stopMeeting()
            folders.append(try meetingFolder(try XCTUnwrap(stopped), in: dir))
        }
        // The disk takes no checkpoint (read-only folders).
        for folder in folders {
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        }
        addTeardownBlock {
            for folder in folders { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        }

        inBackground = false
        recorder.resumePendingTranscriptionsIfPossible()
        await recorder.transcriptionWorker.waitUntilIdle()
        XCTAssertEqual(calls.withLock { $0 }, 1, "the worker stops at the first checkpoint it cannot write")
        XCTAssertTrue(companion.meetings.allSatisfy(\.needsTranscription))

        for folder in folders {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        }
        recorder.resumePendingTranscriptionsIfPossible()
        await recorder.transcriptionWorker.waitUntilIdle()
        XCTAssertEqual(calls.withLock { $0 }, 7, "the unsaved chunk once more, then the other five")
        XCTAssertTrue(companion.meetings.allSatisfy { !$0.needsTranscription && $0.transcript.count == 3 })
    }

    func testTranscriptThatIsNotSavedKeepsNeedsTranscriptionInMemoryAndManifest() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        var inBackground = true
        let recorder = makeRecorder(
            dir: dir, companion: companion, chunkSeconds: 1, isInBackground: { inBackground },
            transcribe: { _ in "Text" }
        )
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 2, count: 16_000))
        let stopped = await recorder.stopMeeting()
        let folder = try meetingFolder(try XCTUnwrap(stopped), in: dir)

        // `meetings-standard.json` cannot be written.
        let standard = companion.meetingStore.standardURL
        try FileManager.default.removeItem(at: standard)
        try FileManager.default.createDirectory(at: standard.appendingPathComponent("x"), withIntermediateDirectories: true)
        inBackground = false
        recorder.resumePendingTranscriptionsIfPossible()
        await recorder.transcriptionWorker.waitUntilIdle()
        XCTAssertEqual(companion.meetings.first { $0.id == meetingID }?.needsTranscription, true, "in memory")
        XCTAssertEqual(TellAudioSpool.readManifest(in: folder)?.needsTranscription, true, "in the manifest")

        try FileManager.default.removeItem(at: standard)
        recorder.resumePendingTranscriptionsIfPossible()
        await recorder.transcriptionWorker.waitUntilIdle()
        XCTAssertEqual(companion.meetings.first { $0.id == meetingID }?.needsTranscription, false)
        XCTAssertEqual(TellAudioSpool.readManifest(in: folder)?.needsTranscription, false)
        XCTAssertEqual(companion.meetingStore.loadAll().first { $0.id == meetingID }?.needsTranscription, false)
    }

    func testPreRollAndChunkOneWithTheSameTimestampNeverReplaceEachOther() throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        companion.addMeeting(TellMeeting(id: "m-pre", title: "Vorlauf", start: Date()))
        func turn(_ chunk: String, _ text: String) -> TellTranscriptTurn {
            TellTranscriptTurn(id: "m-pre-\(chunk)", speaker: "Aufnahme", timestamp: "00:00", text: text, chunkID: chunk)
        }
        func texts() -> [String] { companion.meetings.first { $0.id == "m-pre" }?.transcript.map(\.text) ?? [] }

        // Pass 1: only the pre-roll worked. Pass 2: only chunk 1.
        companion.mergeMeetingTranscript(id: "m-pre", chunkTurns: [turn("preroll-000", "Vorlauf")], completed: false)
        companion.mergeMeetingTranscript(id: "m-pre", chunkTurns: [turn("chunk-001", "Eins")], completed: false)
        XCTAssertEqual(texts(), ["Vorlauf", "Eins"], "the same 00:00 never erases the other chunk")
        companion.mergeMeetingTranscript(id: "m-pre", chunkTurns: [turn("preroll-000", "Vorlauf, korrigiert")], completed: true)
        XCTAssertEqual(texts(), ["Vorlauf, korrigiert", "Eins"], "replaced by chunk, still in timeline order")
        XCTAssertEqual(
            companion.meetingStore.loadAll().first { $0.id == "m-pre" }?.transcript.map(\.chunkID),
            ["preroll-000", "chunk-001"]
        )

        // Transcripts from before Build 21 still decode, and their turns are replaced by timestamp.
        let legacy = try JSONDecoder().decode(
            TellTranscriptTurn.self,
            from: Data(#"{"id":"7F1C","speaker":"Aufnahme","timestamp":"00:30","text":"Alt"}"#.utf8)
        )
        XCTAssertNil(legacy.chunkID)
        companion.addMeeting(TellMeeting(id: "m-old", title: "Alt", start: Date(), transcript: [legacy]))
        companion.mergeMeetingTranscript(
            id: "m-old",
            chunkTurns: [TellTranscriptTurn(id: "m-old-chunk-002", speaker: "Aufnahme", timestamp: "00:30", text: "Neu", chunkID: "chunk-002")],
            completed: false
        )
        XCTAssertEqual(companion.meetings.first { $0.id == "m-old" }?.transcript.map(\.text), ["Neu"])
    }

    func testKillAfterACallKeepsTheGapBeforeTheRescuedChunkAndTheFullDuration() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        var clock = Date(timeIntervalSince1970: 1_780_300_000)
        let recorder = makeRecorder(dir: dir, companion: companion, chunkSeconds: 2, now: { clock })
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 4, count: 32_000)) // chunk-001
        clock = clock.addingTimeInterval(2)
        recorder.handleAudioSystemEvent(.interruptionBegan)
        await recorder.interruptionFlush?.value
        clock = clock.addingTimeInterval(300)
        XCTAssertTrue(recorder.handleInterruptionEnded(shouldResume: true))
        recorder.ingestSamplesForTesting([Int16](repeating: 6, count: 16_000)) // only in segment-002.pcm.partial
        recorder.forceEmergencyStop(reason: "jetsam after the call")

        let relaunched = makeCompanion(in: dir)
        relaunched.reloadAll()
        let worker = TellMeetingTranscriptionWorker()
        let recorder2 = makeRecorder(
            dir: dir, companion: relaunched, chunkSeconds: 2,
            transcribe: { url in url.lastPathComponent == "chunk-001.wav" ? "Vor dem Anruf" : "Nach dem Anruf" },
            worker: worker
        )
        XCTAssertEqual(recorder2.cleanupOrphanedStateOnLaunch(), 1)
        await worker.waitUntilIdle()

        let recovered = try XCTUnwrap(relaunched.meetings.first { $0.id == meetingID })
        XCTAssertEqual(recovered.duration ?? 0, 303, accuracy: 0.01, "2 s + 5 min call + 1 s, not 3 s of audio")
        XCTAssertEqual(recovered.audioChunkCount, 2)
        let manifest = try XCTUnwrap(TellAudioSpool.readManifest(in: try meetingFolder(recovered, in: dir)))
        XCTAssertEqual(manifest.segments.map(\.filename), ["chunk-001.wav", "chunk-002.wav"])
        XCTAssertEqual(manifest.segments.compactMap(\.offsetSeconds), [0, 302], "the rescued chunk sits behind the call")
        XCTAssertEqual(recovered.transcript.map(\.timestamp), ["00:00", "05:02"])
        XCTAssertEqual(recovered.transcript.map(\.text), ["Vor dem Anruf", "Nach dem Anruf"])
    }

    func testOverflowWhileTheDiskRefusesStaysAGapUntilItIsRecorded() throws {
        let dir = try makeTempDir().appendingPathComponent("m-pressure", isDirectory: true)
        let ring = TellAudioRingBuffer(maxDurationSeconds: 1, sampleRate: 1_000)
        let bridge = TellMeetingRecorder.AudioTapBridge(ringBuffer: ring)
        let gaps = OSAllocatedUnfairLock(initialState: [TellAudioSpool.Manifest.GapRecord]())
        bridge.onGap = { _, gap in gaps.withLock { $0.append(gap) } }
        let diskFull = OSAllocatedUnfairLock(initialState: false)
        let spool = TellAudioSpool(directory: dir, chunkDurationSeconds: 0.5, sampleRate: 1_000, minFreeBytes: 0)
        spool.writeFaultForTesting = { if diskFull.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) } }
        _ = bridge.begin(spool, keepingPreRoll: false)
        bridge.drainSpoolQueueForTesting()

        ring.append(numbered(0..<300))
        bridge.pumpForTesting() // journaled, waiting for its chunk
        diskFull.withLock { $0 = true }
        ring.append(numbered(300..<1_000))
        bridge.pumpForTesting()
        ring.append(numbered(1_000..<1_500)) // the ring wraps: 300..<500 are gone
        bridge.pumpForTesting() // the gap cannot be written either
        XCTAssertEqual(gaps.withLock { $0 }, [])
        XCTAssertEqual(ring.bufferedSampleCount, 1_000, "nothing after the gap is consumed before the gap is recorded")

        diskFull.withLock { $0 = false }
        bridge.pumpForTesting()
        XCTAssertEqual(gaps.withLock { $0 }, [.init(atSeconds: 0.3, seconds: 0.2, reason: .overflow)])
        let summary = try spool.finalize()
        XCTAssertEqual(try audio(of: summary.chunkURLs), numbered(0..<300) + numbered(500..<1_500))
        XCTAssertEqual(spool.timelineSeconds, 1.5, accuracy: 0.0001)
        let manifest = try XCTUnwrap(TellAudioSpool.readManifest(in: dir))
        XCTAssertEqual(manifest.gaps, [.init(atSeconds: 0.3, seconds: 0.2, reason: .overflow)])
        XCTAssertEqual(manifest.segments.map { $0.offsetSeconds ?? -1 }, [0, 0.5, 1.0])
    }

    func testFinalHandOffKeepsAnUnrecordableGapWithItsSamples() throws {
        let dir = try makeTempDir().appendingPathComponent("m-final-gap", isDirectory: true)
        let ring = TellAudioRingBuffer(maxDurationSeconds: 1, sampleRate: 1_000)
        let bridge = TellMeetingRecorder.AudioTapBridge(ringBuffer: ring)
        let diskFull = OSAllocatedUnfairLock(initialState: false)
        let spool = TellAudioSpool(directory: dir, chunkDurationSeconds: 0.5, sampleRate: 1_000, minFreeBytes: 0)
        spool.writeFaultForTesting = { if diskFull.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) } }
        _ = bridge.begin(spool, keepingPreRoll: false)
        bridge.drainSpoolQueueForTesting()
        ring.append(numbered(0..<300))
        bridge.pumpForTesting()

        diskFull.withLock { $0 = true }
        ring.append(numbered(300..<1_500)) // 300..<500 overwritten before the stop
        bridge.setIdle()
        bridge.drainSpoolQueueForTesting()
        XCTAssertEqual(ring.bufferedSampleCount, 0)
        XCTAssertEqual(spool.unjournaledSampleCount, 1_000, "the spool owns the tail, behind its gap")
        XCTAssertThrowsError(try spool.finalize())

        diskFull.withLock { $0 = false }
        let summary = try spool.finalize()
        XCTAssertEqual(try audio(of: summary.chunkURLs), numbered(0..<300) + numbered(500..<1_500))
        XCTAssertEqual(spool.unjournaledSampleCount, 0)
        let manifest = try XCTUnwrap(TellAudioSpool.readManifest(in: dir))
        XCTAssertEqual(manifest.gaps, [.init(atSeconds: 0.3, seconds: 0.2, reason: .overflow)])
        XCTAssertEqual(manifest.segments.map { $0.offsetSeconds ?? -1 }, [0, 0.5])
    }

    func testOverflowFoundWhileStoppingGetsItsMarkerInMeetingAndManifest() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let recorder = TellMeetingRecorder(
            audio: MeetingAudio(),
            companion: companion,
            activity: MeetingActivity(),
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            ringBufferSeconds: 1,
            chunkDurationSeconds: 30,
            isWarmKeepaliveActive: { false },
            isInBackground: { false }
        )
        recorder.startMeeting()
        recorder.ingestSamplesForTesting(numbered(0..<8_000))
        // 1.25 s into a 1 s ring before the stop's hand-off reads it: 0.25 s are overwritten.
        recorder.ringBuffer.append(numbered(8_000..<28_000))
        let stopped = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped)

        XCTAssertEqual(saved.markers.map(\.label), [TellMeetingRecorder.gapMarker])
        XCTAssertEqual(saved.markers.first?.offsetSeconds ?? -1, 0.5, accuracy: 0.0001)
        XCTAssertTrue(saved.notes.contains("[00:00] Lücke in der Aufnahme"))
        let manifest = try XCTUnwrap(TellAudioSpool.readManifest(in: try meetingFolder(saved, in: dir)))
        XCTAssertEqual(manifest.gaps, [.init(atSeconds: 0.5, seconds: 0.25, reason: .overflow)])
        XCTAssertEqual(manifest.markers?.map(\.label), [TellMeetingRecorder.gapMarker])
        let wavs = try FileManager.default.contentsOfDirectory(at: try meetingFolder(saved, in: dir), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }
        XCTAssertEqual(try audio(of: TellAudioSpool.orderedAudioURLs(wavs)), numbered(0..<8_000) + numbered(12_000..<28_000))
    }

    func testHardwareResamplingCarriesRemainderFramesWithoutDriftOverTenHours() throws {
        // Ten hours of 48 kHz in 4,096-frame callbacks are 421,875 callbacks, and each leaves one
        // frame over (4,096 = 3 · 1,365 + 1). Rounding per callback loses 140,625 samples = 8.8 s.
        // The same callbacks with the same remainder, in 4-frame buffers so the test stays fast:
        let callbacks = 421_875
        let format48 = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let small = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format48, frameCapacity: 4))
        small.frameLength = 4
        for i in 0..<4 { small.floatChannelData![0][i] = 0.25 }
        let ring = TellAudioRingBuffer(maxDurationSeconds: 1)
        for _ in 0..<callbacks { ring.appendHardwareBuffer(small) }
        let exact = Double(callbacks * 4) / 3
        let driftSeconds = abs(Double(ring.writeSequence) - exact) / 16_000
        XCTAssertLessThan(driftSeconds, 0.1, "10 h stay sample-accurate")
        XCTAssertEqual(Double(ring.writeSequence), exact, accuracy: 1)

        // Real 4,096-frame callbacks give exactly what one continuous buffer gives.
        let count = 30
        let big = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format48, frameCapacity: AVAudioFrameCount(4_096 * count)))
        big.frameLength = AVAudioFrameCount(4_096 * count)
        for i in 0..<(4_096 * count) { big.floatChannelData![0][i] = Float(sin(Double(i) * 0.013)) * 0.6 }
        let whole = TellAudioRingBuffer(maxDurationSeconds: 3)
        whole.appendHardwareBuffer(big)
        let streamed = TellAudioRingBuffer(maxDurationSeconds: 3)
        let piece = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format48, frameCapacity: 4_096))
        piece.frameLength = 4_096
        for callback in 0..<count {
            for i in 0..<4_096 { piece.floatChannelData![0][i] = big.floatChannelData![0][callback * 4_096 + i] }
            streamed.appendHardwareBuffer(piece)
        }
        XCTAssertEqual(streamed.bufferedSampleCount, 40_960, "30 · 4,096 / 3, nothing rounded away")
        XCTAssertEqual(streamed.snapshot(), whole.snapshot())

        // Other routes (44.1 kHz) carry their interpolation phase the same way.
        let format44 = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false))
        let odd = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format44, frameCapacity: 7))
        odd.frameLength = 7
        for i in 0..<7 { odd.floatChannelData![0][i] = 0.1 }
        let ring44 = TellAudioRingBuffer(maxDurationSeconds: 1)
        for _ in 0..<50_000 { ring44.appendHardwareBuffer(odd) }
        XCTAssertEqual(Double(ring44.writeSequence), 350_000 / 2.75625, accuracy: 2)
    }

    func testFolderRefusedAtStartIsPreparedAgainByTheRetry() throws {
        let root = try makeTempDir()
        // Stands in for ENOSPC while the folder is created: its parent cannot become a folder.
        let blocker = root.appendingPathComponent("full", isDirectory: false)
        try Data("x".utf8).write(to: blocker)
        let dir = blocker.appendingPathComponent("m-enospc", isDirectory: true)
        let spool = TellAudioSpool(directory: dir, chunkDurationSeconds: 30, sampleRate: 1_000, minFreeBytes: 0)

        XCTAssertThrowsError(try spool.start(preRoll: numbered(0..<100)))
        spool.retainUnaccepted(numbered(0..<100)) // what the bridge does with the pre-roll
        XCTAssertThrowsError(try spool.append(numbered(100..<200)), "still no folder")
        XCTAssertThrowsError(try spool.finalize(), "never claims a save into a missing folder")
        XCTAssertEqual(spool.unjournaledSampleCount, 100)

        // Space is freed: the next write prepares folder and manifest, then the audio.
        try FileManager.default.removeItem(at: blocker)
        try spool.append(numbered(100..<200))
        XCTAssertEqual(spool.unjournaledSampleCount, 0)
        XCTAssertEqual(TellAudioSpool.readManifest(in: dir)?.meetingID, "m-enospc", "manifest before audio")
        let summary = try spool.finalize()
        XCTAssertEqual(try audio(of: summary.chunkURLs), numbered(0..<200))
        XCTAssertEqual(TellAudioSpool.readManifest(in: dir)?.state, .completed)
    }

    func testRetryUnsavedSucceedsAfterTheMeetingFolderCouldNotBeCreated() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let recorder = makeRecorder(dir: dir, companion: companion)
        let root = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        try Data("x".utf8).write(to: root) // no meeting folder can be created
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting(numbered(0..<24_000))
        let stopMeeting = await recorder.stopMeeting()
        let stopped = try XCTUnwrap(stopMeeting)
        XCTAssertTrue(stopped.isPartial)
        XCTAssertTrue(recorder.hasUnsavedMeeting)

        try FileManager.default.removeItem(at: root)
        let retried = await recorder.retryUnsavedMeetings() // „Erneut sichern“
        XCTAssertEqual(retried, 1)
        XCTAssertFalse(recorder.hasUnsavedMeeting)
        XCTAssertNil(recorder.lastError)
        let saved = try XCTUnwrap(companion.meetings.first { $0.id == meetingID })
        XCTAssertFalse(saved.isPartial)
        let folder = try meetingFolder(saved, in: dir)
        let wavs = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }
        XCTAssertEqual(try audio(of: TellAudioSpool.orderedAudioURLs(wavs)), numbered(0..<24_000))
        XCTAssertEqual(TellAudioSpool.readManifest(in: folder)?.state, .completed)
    }

    func testCheckpointsOfEveryMeetingFolderAreUpgradedToCompleteProtection() throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let root = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        var checkpointURLs: [URL] = []
        for name in ["20261201-100000-m-done", "20261202-100000-m-open"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = TellTranscriptCheckpoints.url(in: folder)
            // As written before Build 21: readable while locked.
            try Data(#"{"chunks":{}}"#.utf8).write(to: url, options: [.completeFileProtectionUntilFirstUserAuthentication])
            checkpointURLs.append(url)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("20261203-100000-m-none"), withIntermediateDirectories: true)

        let upgraded = TellTranscriptCheckpoints.upgradeProtection(inRecordingsRoot: root)
        // The simulator may not report data protection; a device does.
        let protectionReadable = try FileManager.default.attributesOfItem(atPath: checkpointURLs[0].path)[.protectionKey] != nil
        if protectionReadable {
            XCTAssertEqual(Set(upgraded.map(\.lastPathComponent)), [TellTranscriptCheckpoints.filename])
            XCTAssertEqual(Set(upgraded.map { $0.deletingLastPathComponent().lastPathComponent }), ["20261201-100000-m-done", "20261202-100000-m-open"])
        }
        // Foreground and launch run it through the recorder, completed meetings included.
        let recorder = makeRecorder(dir: dir, companion: companion)
        recorder.cleanupOrphanedStateOnLaunch()
        for url in checkpointURLs {
            let protection = try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType
            if let protection { XCTAssertEqual(protection, .complete, url.path) }
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            XCTAssertNotNil(try? TellTranscriptCheckpoints.load(in: url.deletingLastPathComponent()), "still readable when unlocked")
        }
        if protectionReadable {
            XCTAssertEqual(TellTranscriptCheckpoints.upgradeProtection(inRecordingsRoot: root), [], "upgraded once")
        }
    }

    func testMeetingWithUnsavedRAMTailIsNeverTranscribedOrSummarizedEarly() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let worker = TellMeetingTranscriptionWorker()
        let recorder = makeRecorder(
            dir: dir, companion: companion, chunkSeconds: 1,
            transcribe: { url in
                calls.withLock { $0.append(url.lastPathComponent) }
                return "Teil \(url.lastPathComponent)"
            },
            worker: worker
        )
        let diskFull = OSAllocatedUnfairLock(initialState: false)
        recorder.spoolWriteFaultForTesting = {
            if diskFull.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        }
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting(numbered(0..<16_000)) // chunk-001.wav on disk
        diskFull.withLock { $0 = true }
        recorder.ringBuffer.append(numbered(16_000..<24_000)) // the tail only reaches RAM
        let stopMeeting = await recorder.stopMeeting()
        let stopped = try XCTUnwrap(stopMeeting)
        XCTAssertEqual(stopped.audioChunkCount, 1, "a partial WAV is on disk")
        XCTAssertTrue(recorder.hasUnsavedAudio(meetingID: meetingID))

        // Neither entry point queues it: not the stop, not foreground or launch.
        await worker.waitUntilIdle()
        recorder.resumePendingTranscriptionsIfPossible()
        recorder.cleanupOrphanedStateOnLaunch()
        await worker.waitUntilIdle()
        XCTAssertEqual(calls.withLock { $0 }, [])
        var pending = try XCTUnwrap(companion.meetings.first { $0.id == meetingID })
        XCTAssertTrue(pending.needsTranscription)
        XCTAssertTrue(pending.transcript.isEmpty)
        XCTAssertNil(pending.summary)
        XCTAssertNil(recorder.autoSummaryTask)

        // Space is back: the retry saves the tail, then queues the whole meeting once.
        diskFull.withLock { $0 = false }
        let retried = await recorder.retryUnsavedMeetings()
        XCTAssertEqual(retried, 1)
        await worker.waitUntilIdle()
        XCTAssertEqual(calls.withLock { $0 }, ["chunk-001.wav", "chunk-002.wav"])
        pending = try XCTUnwrap(companion.meetings.first { $0.id == meetingID })
        XCTAssertFalse(pending.needsTranscription)
        XCTAssertEqual(pending.transcript.map(\.text), ["Teil chunk-001.wav", "Teil chunk-002.wav"])
        await recorder.autoSummaryTask?.value
    }

    func testGapIsPersistedBeforeItIsCommittedAndRetriedExactlyOnce() throws {
        let dir = try makeTempDir().appendingPathComponent("m-gap-order", isDirectory: true)
        let spool = TellAudioSpool(directory: dir, chunkDurationSeconds: 0.5, sampleRate: 1_000, minFreeBytes: 0)
        try spool.start()
        try spool.append(numbered(0..<300))
        let manifestFails = OSAllocatedUnfairLock(initialState: true)
        spool.manifestWriteFaultForTesting = {
            if manifestFails.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        }

        XCTAssertThrowsError(try spool.noteGap(samples: 200, reason: .overflow))
        XCTAssertNil(spool.currentManifest.gaps, "not in memory either")
        XCTAssertEqual(spool.timelineSeconds, 0.3, accuracy: 0.0001, "timeline unchanged")
        XCTAssertNil(TellAudioSpool.readManifest(in: dir)?.gaps)

        manifestFails.withLock { $0 = false }
        let gap = try spool.noteGap(samples: 200, reason: .overflow)
        XCTAssertEqual(gap, .init(atSeconds: 0.3, seconds: 0.2, reason: .overflow))
        XCTAssertEqual(spool.timelineSeconds, 0.5, accuracy: 0.0001)
        XCTAssertEqual(spool.currentManifest.gaps, [.init(atSeconds: 0.3, seconds: 0.2, reason: .overflow)])
        XCTAssertEqual(TellAudioSpool.readManifest(in: dir)?.gaps, [.init(atSeconds: 0.3, seconds: 0.2, reason: .overflow)])
    }

    func testBridgeKeepsItsCursorWhenTheGapManifestCannotBeWritten() throws {
        let dir = try makeTempDir().appendingPathComponent("m-gap-cursor", isDirectory: true)
        let ring = TellAudioRingBuffer(maxDurationSeconds: 1, sampleRate: 1_000)
        let bridge = TellMeetingRecorder.AudioTapBridge(ringBuffer: ring)
        let gaps = OSAllocatedUnfairLock(initialState: [TellAudioSpool.Manifest.GapRecord]())
        bridge.onGap = { _, gap in gaps.withLock { $0.append(gap) } }
        let spool = TellAudioSpool(directory: dir, chunkDurationSeconds: 0.5, sampleRate: 1_000, minFreeBytes: 0)
        _ = bridge.begin(spool, keepingPreRoll: false)
        bridge.drainSpoolQueueForTesting()
        ring.append(numbered(0..<300))
        bridge.pumpForTesting()

        let manifestFails = OSAllocatedUnfairLock(initialState: true)
        spool.manifestWriteFaultForTesting = {
            if manifestFails.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        }
        ring.append(numbered(300..<1_500)) // 300..<500 overwritten
        bridge.pumpForTesting()
        bridge.pumpForTesting()
        XCTAssertEqual(gaps.withLock { $0 }, [])
        XCTAssertNil(spool.currentManifest.gaps)
        XCTAssertEqual(ring.bufferedSampleCount, 1_000, "the cursor stays in front of the gap")

        manifestFails.withLock { $0 = false }
        bridge.pumpForTesting()
        bridge.pumpForTesting()
        let gap = TellAudioSpool.Manifest.GapRecord(atSeconds: 0.3, seconds: 0.2, reason: .overflow)
        XCTAssertEqual(gaps.withLock { $0 }, [gap], "recorded once")
        let summary = try spool.finalize()
        XCTAssertEqual(try audio(of: summary.chunkURLs), numbered(0..<300) + numbered(500..<1_500))
        XCTAssertEqual(spool.timelineSeconds, 1.5, accuracy: 0.0001, "no double-counted gap")
        XCTAssertEqual(TellAudioSpool.readManifest(in: dir)?.gaps, [gap])
    }

    func testRecoveryRecordsLockOriginAndSkipsFoldersBookedForDeletion() throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let root = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let wav = WavWriter.data(samples: [Int16](repeating: 5, count: 16_000), sampleRate: 16_000, channels: 1)
        let orphan = root.appendingPathComponent("20261204-143000-m-orphan", isDirectory: true)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        try wav.write(to: orphan.appendingPathComponent("chunk-001.wav"))
        // A folder whose meeting another device deleted; its deletion is still booked.
        let removed = root.appendingPathComponent("20261204-150000-m-removed", isDirectory: true)
        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
        try wav.write(to: removed.appendingPathComponent("chunk-001.wav"))
        let stuck = removed.appendingPathComponent("stuck", isDirectory: true)
        try FileManager.default.createDirectory(at: stuck, withIntermediateDirectories: true)
        try Data([1]).write(to: stuck.appendingPathComponent("x"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stuck.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stuck.path) }
        try companion.meetingStore.savePendingFolderDeletions(["m-removed": removed.lastPathComponent])

        let recorder = makeRecorder(dir: dir, companion: companion)
        XCTAssertEqual(recorder.cleanupOrphanedStateOnLaunch(), 1, "only the orphan, never the removed meeting")
        XCTAssertFalse(companion.meetings.contains { $0.id == "m-removed" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: removed.path), "still stuck, still booked")
        XCTAssertEqual(try companion.meetingStore.loadPendingFolderDeletions(), ["m-removed": removed.lastPathComponent])

        let recovered = try XCTUnwrap(companion.meetings.first { $0.id == "m-orphan" })
        XCTAssertEqual(recovered.localLabel, TellAudioSpool.recoveredLocalFallbackLabel)
        XCTAssertEqual(try companion.meetingStore.loadLockOrigins()["m-orphan"], .recovered)
        XCTAssertTrue(companion.canReleaseRecoveredLock(recovered))

        // Unreadable booking: recovery waits instead of guessing.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stuck.path)
        try Data("{kaputt".utf8).write(to: companion.meetingStore.pendingFolderDeletionsURL)
        XCTAssertNil(companion.foldersPendingDeletion())
        XCTAssertEqual(makeRecorder(dir: dir, companion: companion).cleanupOrphanedStateOnLaunch(), 0)
        XCTAssertFalse(companion.meetings.contains { $0.id == "m-removed" })
    }

    func testTranscriptionStopsAtOnceInTheBackgroundAndResumesInTheForeground() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let background = OSAllocatedUnfairLock(initialState: true)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let worker = TellMeetingTranscriptionWorker()
        let recorder = makeRecorder(
            dir: dir, companion: companion, chunkSeconds: 1,
            isInBackground: { background.withLock { $0 } },
            transcribe: { _ in
                // Tell goes to the background while the first chunk is in the model.
                calls.withLock { $0 += 1 }
                background.withLock { $0 = true }
                return "Text"
            },
            worker: worker
        )
        recorder.startMeeting()
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 1, count: 48_000)) // 3 chunks
        _ = await recorder.stopMeeting()

        background.withLock { $0 = false }
        recorder.resumePendingTranscriptionsIfPossible()
        await worker.waitUntilIdle()
        XCTAssertEqual(calls.withLock { $0 }, 1, "no spin through the other chunks in the background")
        let folder = try meetingFolder(try XCTUnwrap(companion.meetings.first { $0.id == meetingID }), in: dir)
        XCTAssertEqual(try TellTranscriptCheckpoints.load(in: folder).chunks.count, 1, "the finished chunk is saved")
        XCTAssertEqual(companion.meetings.first { $0.id == meetingID }?.needsTranscription, true)
        XCTAssertNil(recorder.autoSummaryTask)

        background.withLock { $0 = false }
        let foreground = makeRecorder(
            dir: dir, companion: companion, chunkSeconds: 1,
            transcribe: { _ in
                calls.withLock { $0 += 1 }
                return "Text"
            },
            worker: worker
        )
        foreground.resumePendingTranscriptionsIfPossible()
        await worker.waitUntilIdle()
        XCTAssertEqual(calls.withLock { $0 }, 3, "only the two missing chunks")
        XCTAssertEqual(companion.meetings.first { $0.id == meetingID }?.needsTranscription, false)
        await foreground.autoSummaryTask?.value
    }

    func testAutoSummaryRunsOutsideTheWorkerAndSkipsLongOrLowPowerMeetings() async throws {
        XCTAssertTrue(TellMeetingRecorder.shouldAutoSummarize(duration: 59 * 60, isLowPowerMode: false))
        XCTAssertFalse(TellMeetingRecorder.shouldAutoSummarize(duration: 61 * 60, isLowPowerMode: false))
        XCTAssertFalse(TellMeetingRecorder.shouldAutoSummarize(duration: 8 * 3_600, isLowPowerMode: false))
        XCTAssertFalse(TellMeetingRecorder.shouldAutoSummarize(duration: 60, isLowPowerMode: true))

        let dir = try makeTempDir()
        let worker = TellMeetingTranscriptionWorker()
        var summariesStarted = 0
        var workerIdleAtSummary: [Bool] = []
        let companion = TellCompanionStore(
            historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
            meetingStore: TellMeetingStore(directory: dir),
            glossaryStore: TellGlossaryStore(directory: dir),
            snippetStore: TellSnippetStore(directory: dir),
            sync: TellSyncController(directory: dir.appendingPathComponent("sync", isDirectory: true)),
            makeSummarizer: {
                MainActor.assumeIsolated {
                    summariesStarted += 1
                    workerIdleAtSummary.append(worker.isIdle)
                }
                return TellMeetingSummarizer(enricher: ExtractiveEnricher())
            }
        )
        var clock = Date(timeIntervalSince1970: 1_780_300_000)
        var lowPower = false
        let recorder = TellMeetingRecorder(
            audio: MeetingAudio(),
            companion: companion,
            activity: MeetingActivity(),
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            chunkDurationSeconds: 1,
            now: { clock },
            isWarmKeepaliveActive: { false },
            isInBackground: { false },
            isLowPowerMode: { lowPower },
            transcribeChunk: { _ in "Wir liefern am Freitag 40 Stück an Kunde Meyer." },
            transcriptionWorker: worker
        )
        func record(seconds: TimeInterval) async throws -> String {
            recorder.startMeeting()
            let id = try XCTUnwrap(recorder.activeMeetingID)
            recorder.ingestSamplesForTesting([Int16](repeating: 1, count: 16_000))
            clock = clock.addingTimeInterval(seconds)
            _ = await recorder.stopMeeting()
            await worker.waitUntilIdle()
            await recorder.autoSummaryTask?.value
            return id
        }

        // Short meeting: summarized, but only once the transcription queue is free.
        let short = try await record(seconds: 120)
        XCTAssertEqual(summariesStarted, 1)
        XCTAssertEqual(workerIdleAtSummary, [true], "the worker slot is released before the language model runs")
        XCTAssertFalse(companion.meetings.first { $0.id == short }?.needsTranscription ?? true)

        // 61 minutes: transcribed completely, summary only on request.
        let long = try await record(seconds: 61 * 60)
        XCTAssertEqual(summariesStarted, 1, "no automatic summary for a long meeting")
        let longMeeting = try XCTUnwrap(companion.meetings.first { $0.id == long })
        XCTAssertFalse(longMeeting.needsTranscription)
        XCTAssertFalse(longMeeting.transcript.isEmpty)

        // Low Power Mode: same.
        lowPower = true
        let saving = try await record(seconds: 120)
        XCTAssertEqual(summariesStarted, 1, "no automatic summary in Low Power Mode")
        XCTAssertFalse(companion.meetings.first { $0.id == saving }?.needsTranscription ?? true)

        // „Zusammenfassen“ by hand still works for both.
        _ = await companion.summarizeMeeting(id: long)
        XCTAssertEqual(summariesStarted, 2)
    }
}

// MARK: - Fakes

@MainActor
private final class MeetingAudio: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var onKeepaliveAudioBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?
    var failsToStart = false
    var startMeetingTapCount = 0

    func requestPermission() async -> Bool { true }
    func startKeepalive() throws { isKeepaliveRunning = true }
    func stopKeepalive() { isKeepaliveRunning = false }
    func deactivateSession() { isKeepaliveRunning = false }
    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        throw CocoaError(.featureUnsupported)
    }

    func startMeetingTap(
        microphone: MicrophoneChoice,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {
        startMeetingTapCount += 1
        if failsToStart { throw CocoaError(.featureUnsupported) }
        onKeepaliveAudioBuffer = onBuffer
        isKeepaliveRunning = true
    }

    func stopMeetingTap() { isKeepaliveRunning = false }
}

@MainActor
@Observable
private final class MeetingModelReadiness {
    var ready = false
}

@MainActor
private final class MeetingActivity: TellMeetingActivityManaging {
    var stages: [TellMeetingActivityAttributes.Stage] = []
    var signals: [String] = []
    var labels: [String] = []
    var finishCalls = 0
    var failCalls = 0
    var onFinish: (() -> Void)?

    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {}
    func endWarmReady() {}
    func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {
        if let localLabel { labels.append(localLabel) }
    }
    func updateMeeting(
        stage: TellMeetingActivityAttributes.Stage,
        startedAt: Date,
        pausedAt: Date?,
        includedPreRollSeconds: Int,
        markerCount: Int,
        isLocalOnly: Bool,
        localLabel: String?,
        statusText: String
    ) {
        if let localLabel { labels.append(localLabel) }
        if stage == .recording {
            signals.append(statusText)
        } else {
            stages.append(stage)
        }
    }
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {
        if let localLabel { labels.append(localLabel) }
        finishCalls += 1
        onFinish?()
    }
    func failMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {
        failCalls += 1
    }
    func endImmediately() {}
}

/// Records commands a bus handler received.
@MainActor
private final class MeetingCounter {
    private(set) var commands: [TellMeetingSystemCommand] = []
    func record(_ command: TellMeetingSystemCommand) { commands.append(command) }
}

/// Holds a transcription call open, like a process that dies in the middle of it.
private final class MeetingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String?, Never>?
    var onWait: (@Sendable () -> Void)?

    func wait() async -> String? {
        await withCheckedContinuation { continuation in
            lock.withLock { self.continuation = continuation }
            onWait?()
        }
    }

    func open() {
        let pending = lock.withLock { () -> CheckedContinuation<String?, Never>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: nil)
    }
}
