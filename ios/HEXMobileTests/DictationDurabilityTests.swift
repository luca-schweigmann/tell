import AVFAudio
import Foundation
import XCTest
@testable import Tell

@MainActor
final class DictationDurabilityTests: XCTestCase {
    func testTwentyMinuteDictationsAreNeverCutAtSixtySecondsOnAnyPath() async throws {
        XCTAssertGreaterThanOrEqual(DictationController.maxCaptureDuration, 1_200)
        let (controller, audio, _, bridge, _) = try await makeController()

        // Tell itself.
        controller.startRecording()
        try await waitUntil { controller.phase == .recording }
        let capture = try XCTUnwrap(audio.captures.last)
        for seconds: TimeInterval in [59.75, 61, 600, 1_200] {
            capture.currentTime = seconds
            try await waitUntil { controller.recordingDuration == seconds }
            XCTAssertEqual(controller.phase, .recording, "cut at \(seconds) s")
        }
        capture.currentTime = DictationController.maxCaptureDuration
        try await waitUntil { controller.phase == .ready }
        XCTAssertFalse(controller.transcript.isEmpty, "a 20-minute dictation ends with its text")

        // The warm keyboard.
        controller.toggleWarmSession()
        try await waitUntil { controller.keyboardSessionEnabled }
        bridge.send(.start, jobID: "kb", style: .polished, document: UUID())
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .recording }
        controller.cancelCurrentJob()

        // The Action Button, Control Center and Siri.
        _ = await controller.performSystemCommand(.toggleDictation)
        try await waitUntil { controller.phase == .recording }
        _ = await controller.performSystemCommand(.cancelDictation)
        controller.endWarmSession()

        XCTAssertEqual(audio.maxDurations.count, 3)
        for limit in audio.maxDurations {
            XCTAssertGreaterThanOrEqual(limit, 1_200, "the recorder's own limit")
        }
    }

    func testATranscriptionErrorKeepsTheRecordingForRecovery() async throws {
        let (controller, audio, transcriber, _, recordings) = try await makeController()
        await transcriber.setFailure(CocoaError(.fileReadCorruptFile))
        controller.startRecording()
        try await waitUntil { controller.phase == .recording }
        let url = try XCTUnwrap(audio.captures.last?.url)
        controller.finishRecording()
        try await waitUntil { if case .failed = controller.phase { true } else { false } }

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "a failed transcription never deletes the recording")
        XCTAssertEqual(recordings.note(for: url)?.needsRecovery, true)
        XCTAssertEqual(controller.pendingRecoveries.map(\.id), [url.lastPathComponent])
    }

    /// Apple Speech wrote in a script the dictation language doesn't use: nothing is inserted or
    /// saved, neither after the dictation nor by recovery, and the recording waits.
    func testAppleSpeechsForeignScriptKeepsTheRecordingAndSavesNothing() async throws {
        let languages = LanguageSettings()
        let before = languages.dictationLanguage
        languages.dictationLanguage = "de-DE"
        defer { languages.dictationLanguage = before }
        XCTAssertEqual(CohereNanoSettings().expectedLanguages.codes, ["de"], "the check reads this setting")

        let (controller, audio, transcriber, _, recordings) = try await makeController()
        var saved: [String] = []
        controller.onDictationRecorded = { text, _, _, _, _ in
            saved.append(text)
            return true
        }
        await transcriber.setText("Hallo 先生")
        controller.startRecording()
        try await waitUntil { controller.phase == .recording }
        let url = try XCTUnwrap(audio.captures.last?.url)
        controller.finishRecording()
        try await waitUntil { if case .failed = controller.phase { true } else { false } }
        XCTAssertTrue(controller.transcript.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(recordings.note(for: url)?.needsRecovery, true)

        await controller.recoverPendingRecordings()
        XCTAssertEqual(saved, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "recovery holds to the same rule")

        await transcriber.setText("Hallo Welt")
        await controller.recoverPendingRecordings()
        XCTAssertEqual(saved.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testARecorderThatEndsUnsuccessfullyIsTranscribedAndItsAudioKept() async throws {
        let (controller, audio, transcriber, _, recordings) = try await makeController()

        // What the recorder wrote is transcribed, and kept as a partial recording.
        audio.nextResult = CaptureResult(failureReason: "recorder stopped")
        controller.startRecording()
        try await waitUntil { controller.phase == .recording }
        let first = try XCTUnwrap(audio.captures.last?.url)
        audio.onUnexpectedCaptureEnd?(first, false)
        try await waitUntil { controller.phase == .ready }
        XCTAssertFalse(controller.transcript.isEmpty)
        let kept = recordings.incompleteDirectory.appendingPathComponent(first.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), "the recorder's partial audio stays")

        // And when that transcription fails too, the recording waits for recovery.
        audio.nextResult = CaptureResult()
        await transcriber.setFailure(CocoaError(.fileReadCorruptFile))
        controller.startRecording()
        try await waitUntil { controller.phase == .recording }
        let second = try XCTUnwrap(audio.captures.last?.url)
        audio.onUnexpectedCaptureEnd?(second, false)
        try await waitUntil { if case .failed = controller.phase { true } else { false } }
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
        try await waitUntil { controller.phase == .recording }
        let failed = try XCTUnwrap(audio.captures.last?.url)
        controller.finishRecording()
        try await waitUntil { controller.phase == .ready }
        XCTAssertTrue(FileManager.default.fileExists(atPath: failed.path))
        XCTAssertEqual(recordings.note(for: failed)?.needsRecovery, true)

        // The next one saves: its recording goes.
        controller.startRecording()
        try await waitUntil { controller.phase == .recording }
        let saved = try XCTUnwrap(audio.captures.last?.url)
        controller.finishRecording()
        try await waitUntil { controller.phase == .ready }
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertNil(recordings.note(for: saved))
    }

    func testAppRecordingsStartInADurableFolderWithANoteBeforeTheFirstAudio() async throws {
        let shared = DictationRecordings()
        XCTAssertFalse(shared.directory.path.hasPrefix(FileManager.default.temporaryDirectory.path), "never /tmp")
        XCTAssertTrue(shared.directory.path.hasSuffix("Application Support/Tell/Recordings"))
        _ = try shared.makeURL(generation: 1)
        XCTAssertEqual(try shared.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        let (controller, audio, _, _, recordings) = try await makeController()
        controller.startRecording()
        try await waitUntil { controller.phase == .recording }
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

        // After the third failed try it stops by itself: file and entry stay.
        KeyboardInterruptedRecording.noteFailedAttempt(jobID: "retry", at: 2_031, defaults: defaults)
        XCTAssertNil(KeyboardInterruptedRecording.nextDue(now: 2_031 + 29, excluding: [], defaults: defaults))
        XCTAssertEqual(KeyboardInterruptedRecording.nextDue(now: 2_031 + 30, excluding: [], defaults: defaults)?.jobID, "retry")
        XCTAssertTrue(KeyboardInterruptedRecording.pausedForManualRecovery(now: 2_700, defaults: defaults).isEmpty)
        KeyboardInterruptedRecording.noteFailedAttempt(jobID: "retry", at: 2_700, defaults: defaults)
        XCTAssertNil(KeyboardInterruptedRecording.nextDue(now: 20_000, excluding: [], defaults: defaults))
        XCTAssertEqual(KeyboardInterruptedRecording.pausedForManualRecovery(now: 2_700, defaults: defaults).map(\.jobID), ["retry"])

        // Past a day its automatic retries pause too.
        XCTAssertNil(KeyboardInterruptedRecording.nextDue(
            now: 1_000 + KeyboardInterruptedRecording.keptFor + 1, excluding: [], defaults: defaults
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.url.path))
        XCTAssertEqual(KeyboardInterruptedRecording.loadAll(defaults: defaults).map(\.jobID), ["retry"])
    }

    func testABacklogFromAnEarlierVersionPausesAtOnceAndLetsANewRecordingThrough() throws {
        let defaults = try makeDefaults()
        for (id, tries) in [("old-a", 271), ("old-b", 100)] {
            var record = try makeKeyboardRecording(jobID: id, at: 1_000, defaults: defaults)
            record.attempts = tries
            record.lastAttemptAt = 1_500
            record.save(defaults: defaults)
        }
        XCTAssertNil(KeyboardInterruptedRecording.nextDue(now: 9_000, excluding: [], defaults: defaults))
        try makeKeyboardRecording(jobID: "new", at: 8_000, defaults: defaults)
        XCTAssertEqual(KeyboardInterruptedRecording.nextDue(now: 9_000, excluding: [], defaults: defaults)?.jobID, "new")
        XCTAssertEqual(Set(KeyboardInterruptedRecording.pausedForManualRecovery(now: 9_000, defaults: defaults).map(\.jobID)),
                       ["old-a", "old-b"])
    }

    func testATryThatEndsWithItsKeyboardCountsAndOneThatMadeWayDoesNot() throws {
        let defaults = try makeDefaults()
        let record = try makeKeyboardRecording(jobID: "heavy", at: 1_000, defaults: defaults)
        func due(_ now: TimeInterval) -> Bool { KeyboardInterruptedRecording.nextDue(now: now, excluding: [], defaults: defaults) != nil }
        func paused(_ now: TimeInterval) -> Bool { !KeyboardInterruptedRecording.pausedForManualRecovery(now: now, defaults: defaults).isEmpty }

        // A new dictation stopped it: as if it never ran.
        KeyboardInterruptedRecording.beginTry(jobID: "heavy", at: 1_010, defaults: defaults)
        KeyboardInterruptedRecording.dropTry(jobID: "heavy", defaults: defaults)
        XCTAssertTrue(due(1_011))
        XCTAssertNil(KeyboardInterruptedRecording.load(defaults: defaults)?.attempts)

        // iOS ended the keyboard three times while it tried: no endless loop.
        KeyboardInterruptedRecording.beginTry(jobID: "heavy", at: 2_000, defaults: defaults)
        XCTAssertFalse(due(2_029))
        XCTAssertTrue(due(2_030))
        KeyboardInterruptedRecording.beginTry(jobID: "heavy", at: 2_030, defaults: defaults)
        XCTAssertFalse(due(2_059))
        XCTAssertTrue(due(2_060))
        KeyboardInterruptedRecording.beginTry(jobID: "heavy", at: 2_060, defaults: defaults)
        XCTAssertFalse(paused(2_130), "it may still be running")
        XCTAssertTrue(paused(2_900))
        XCTAssertFalse(due(50_000))
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.url.path))
    }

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
        let repaired = try AVAudioFile(forReading: killed)
        XCTAssertEqual(repaired.fileFormat.sampleRate, 16_000, accuracy: 1)
        XCTAssertEqual(repaired.length, 16_000)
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

    func testStreamingResamplerProduces16kMonoWithExactLengthAndFrequency() throws {
        for rate in [48_000.0, 44_100.0] {
            let source = Self.sinePCM(rate: rate, frequency: 1_000, amplitude: 0.5, seconds: 1)
            var streamed = KeyboardStreamingResampler(sourceRate: rate)
            var output = Data()
            let chunks = [1, 7, 128, 513, 64, 1_024]
            var offset = 0
            var index = 0
            while offset < source.count {
                let byteCount = min(chunks[index % chunks.count] * 2, source.count - offset)
                output.append(streamed.append(source.subdata(in: offset..<(offset + byteCount))))
                offset += byteCount
                index += 1
            }
            output.append(streamed.finish())
            XCTAssertEqual(output.count / 2, 16_000, "1 s at \(rate) Hz")
            XCTAssertEqual(streamed.finish().count, 0, "the finish tail flushes only once")

            // One chunk and many tiny chunks must give exactly the same samples.
            var whole = KeyboardStreamingResampler(sourceRate: rate)
            var wholeOutput = whole.append(source)
            wholeOutput.append(whole.finish())
            XCTAssertEqual(output, wholeOutput, "chunk boundaries at \(rate) Hz")

            let samples = Self.int16Samples(output)
            let middle = Array(samples[160..<(samples.count - 160)])
            let rms = sqrt(middle.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(middle.count))
            XCTAssertEqual(rms, 0.5 * 32_768 / sqrt(2), accuracy: 250, "1 kHz amplitude at \(rate) Hz")
            let rising = zip(middle, middle.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
            XCTAssertLessThanOrEqual(abs(rising - 980), 2, "1 kHz stays 1 kHz in 0.98 s at \(rate) Hz")
            let peak = samples.map { abs(Int($0)) }.max() ?? 0
            XCTAssertLessThan(peak, 16_800, "no clipping of a half-scale sine at \(rate) Hz")
        }
    }

    func testStreamingResamplerFiltersAliasesAndNeverWrapsFullScale() {
        // A 10 kHz tone is above the 16 kHz Nyquist and must not alias into the speech band.
        let aliasInput = Self.sinePCM(rate: 48_000, frequency: 10_000, amplitude: 0.5, seconds: 1)
        var aliasResampler = KeyboardStreamingResampler(sourceRate: 48_000)
        var aliasOutput = aliasResampler.append(aliasInput)
        aliasOutput.append(aliasResampler.finish())
        let alias = Self.int16Samples(aliasOutput)
        let aliasRMS = sqrt(alias.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(alias.count))
        XCTAssertLessThan(aliasRMS, 100, "10 kHz is stopped instead of aliasing at \(aliasRMS)")

        // Full-scale DC and a full-scale 1 kHz sine must stay bounded, never wrap around.
        for value in [Int16.max, Int16.min] {
            var resampler = KeyboardStreamingResampler(sourceRate: 48_000)
            var output = resampler.append(Self.pcmData([Int16](repeating: value, count: 4_800)))
            output.append(resampler.finish())
            let samples = Self.int16Samples(output)
            XCTAssertEqual(samples.count, 1_600)
            XCTAssertTrue(samples.allSatisfy { $0 == value }, "\(value) stays \(value)")
        }
        let full = Self.sinePCM(rate: 48_000, frequency: 1_000, amplitude: 1, seconds: 1)
        var fullResampler = KeyboardStreamingResampler(sourceRate: 48_000)
        var fullOutput = fullResampler.append(full)
        fullOutput.append(fullResampler.finish())
        let fullSamples = Self.int16Samples(fullOutput)
        let fullRMS = sqrt(fullSamples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(fullSamples.count))
        XCTAssertEqual(fullRMS, 32_768 / sqrt(2), accuracy: 400, "full-scale sine keeps its level without wrapping")
        XCTAssertTrue(fullSamples.allSatisfy { Int($0) >= Int(Int16.min) && Int($0) <= Int(Int16.max) })
    }

    func testStreamingResamplerPasses16kThroughAndWritesA16kWAV() throws {
        let input = Self.pcmData([0, 1_000, -1_000, 32_767, -32_768])
        var pass = KeyboardStreamingResampler(sourceRate: 16_000)
        XCTAssertEqual(pass.append(input), input, "16 kHz PCM needs no resampling")
        XCTAssertEqual(pass.finish().count, 0)

        let dir = try makeTempDir()
        let url = dir.appendingPathComponent("streamed.wav")
        var resampler = KeyboardStreamingResampler(sourceRate: 48_000)
        let pcmFile = try KeyboardPCMFile(url: url, sampleRate: resampler.targetRate)
        let source = Self.sinePCM(rate: 48_000, frequency: 440, amplitude: 0.4, seconds: 0.1)
        var output = resampler.append(source)
        output.append(resampler.finish())
        XCTAssertTrue(pcmFile.append(output))
        _ = pcmFile.close()

        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(file.length, 1_600)
        let direct = try XCTUnwrap(KeyboardAudioFile.read16kMono(url))
        XCTAssertEqual(direct.count, 1_600)
    }

    func testKeyboardAudioFileReads16kDirectlyAndLeaves48kForResampling() throws {
        let dir = try makeTempDir()
        let samples = (0..<1_600).map { Int16((sin(Double($0) * 0.1) * 12_000).rounded()) }
        let data = Self.pcmData(samples)

        let fast = dir.appendingPathComponent("fast.wav")
        let fastFile = try KeyboardPCMFile(url: fast, sampleRate: 16_000)
        XCTAssertTrue(fastFile.append(data))
        _ = fastFile.close()
        let direct = try XCTUnwrap(KeyboardAudioFile.read16kMono(fast))
        XCTAssertEqual(direct.count, samples.count)
        XCTAssertEqual(direct[100], Float(samples[100]) / 32_768, accuracy: 1e-3)
        XCTAssertEqual(direct[200], Float(samples[200]) / 32_768, accuracy: 1e-3)

        let legacy = dir.appendingPathComponent("legacy.wav")
        let legacyFile = try KeyboardPCMFile(url: legacy, sampleRate: 48_000)
        XCTAssertTrue(legacyFile.append(Self.sinePCM(rate: 48_000, frequency: 440, amplitude: 0.4, seconds: 0.1)))
        _ = legacyFile.close()
        XCTAssertNil(try KeyboardAudioFile.read16kMono(legacy), "48 kHz recordings keep the converter fallback")
    }

    private static func sinePCM(rate: Double, frequency: Double, amplitude: Double, seconds: Double) -> Data {
        let frames = Int((rate * seconds).rounded())
        let samples = (0..<frames).map { index in
            Int16((amplitude * 32_767 * sin(2 * Double.pi * frequency * Double(index) / rate)).rounded())
        }
        return pcmData(samples)
    }

    private static func pcmData(_ samples: [Int16]) -> Data {
        samples.withUnsafeBufferPointer { buffer in
            Data(bytes: buffer.baseAddress!, count: buffer.count * MemoryLayout<Int16>.size)
        }
    }

    private static func int16Samples(_ data: Data) -> [Int16] {
        let count = data.count / 2
        var samples = [Int16](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            for index in 0..<count {
                samples[index] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
            }
        }
        return samples
    }

    func testAFailedHistorySaveKeepsTheSpoolUntilASaveSucceeds() throws {
        let dir = try makeTempDir()
        let spool = TellDictationSpool(container: dir)
        XCTAssertTrue(spool.enqueue(TellHistoryEntry(id: "kb-1", text: "Erstes Diktat.", createdAt: Date(timeIntervalSince1970: 1), source: .keyboard)))
        XCTAssertTrue(spool.enqueue(TellHistoryEntry(id: "kb-2", text: "Zweites Diktat.", createdAt: Date(timeIntervalSince1970: 2), source: .keyboard)))

        XCTAssertFalse(spool.enqueue(TellHistoryEntry(id: "kb-empty", text: "   ", source: .keyboard)))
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

        // Verlauf can be read, but the save itself fails.
        try FileManager.default.removeItem(at: historyDir)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        XCTAssertTrue(try store.loadForMutation().isEmpty)
        XCTAssertThrowsError(try store.ingestSpoolDurably())
        XCTAssertEqual(spool.pendingCount(), 2, "a failed save keeps every entry for the next try")

        // The next save works: each entry lands once, then the spool is empty.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: historyDir.path)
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
    }

    func testAWarmKeyboardDictationGoesInByItselfOnlyIntoItsOwnField() async throws {
        let (controller, _, _, bridge, _) = try await makeController()
        controller.toggleWarmSession()
        try await waitUntil { controller.keyboardSessionEnabled }
        let fieldA = UUID()
        let fieldB = UUID()

        bridge.send(.start, jobID: "kb-a", style: .polished, document: fieldA)
        XCTAssertEqual(bridge.latestCommand()?.document, fieldA, "the start carries the keyboard's field")
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .recording }
        bridge.send(.stop, jobID: "kb-a", style: .polished, document: fieldA)
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { bridge.snapshot().resultID != nil }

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
        XCTAssertEqual(held.delivery(in: fieldA, at: now), .offer, "never silently inserted, even into the original field")
        XCTAssertEqual(held.delivery(in: fieldB, at: now), .offer)
        XCTAssertEqual(held.delivery(in: nil, at: now), .offer)
        let heldUnnamed = KeyboardHeldDictation(id: "u", text: "Text.", heard: nil, document: nil, finishedAt: now)
        XCTAssertEqual(heldUnnamed.delivery(in: fieldA, at: now), .offer)

        controller.endWarmSession()
    }

    /// Build 37 D1: a warm dictation that finishes after the keyboard closed keeps its text
    /// durably as a `KeyboardHeldDictation` (1-tap chip even after 30 s or an app relaunch)
    /// while the Live Activity shows the completion stage instead of vanishing.
    func testAWarmDictationFinishedWhileKeyboardHiddenHoldsDraftAndShowsReadyToPaste() async throws {
        let spy = DurabilityLiveActivitySpy()
        let (controller, audio, _, bridge, _) = try await makeController(liveActivity: spy)
        controller.toggleWarmSession()
        try await waitUntil { controller.keyboardSessionEnabled }
        let field = UUID()
        let t0 = Date().timeIntervalSince1970
        bridge.recordKeyboardShown(at: t0 - 2, document: field)
        bridge.recordKeyboardHidden(at: t0 - 1)
        XCTAssertFalse(bridge.isKeyboardShown())

        bridge.send(.start, jobID: "hidden-warm", style: .polished, document: field)
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .recording }
        let capture = try XCTUnwrap(audio.captures.last)
        capture.currentTime = 2
        bridge.send(.stop, jobID: "hidden-warm", style: .polished)
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .ready }

        let now = Date().timeIntervalSince1970
        let snapshot = bridge.snapshot()
        let transcript = try XCTUnwrap(controller.transcript.isEmpty ? nil : controller.transcript)
        let held = try XCTUnwrap(bridge.heldDictation)
        XCTAssertEqual(held.text, transcript)
        XCTAssertEqual(held.document, field)
        XCTAssertEqual(held.id, snapshot.resultID)
        XCTAssertGreaterThan(held.finishedAt, t0 - 1)

        // Live Activity stage instead of endImmediately(), and still warm afterwards.
        XCTAssertEqual(spy.stage, .readyToPaste)
        XCTAssertTrue(spy.calls.contains(.finishReadyToPaste))
        XCTAssertFalse(spy.calls.contains(.endImmediately))
        XCTAssertTrue(controller.keyboardSessionEnabled)

        // Same field within 30 s still auto-inserts through the app result.
        XCTAssertTrue(snapshot.canAutoInsert(in: field, at: now + 1))
        // Past 30 s the durable draft still offers the 1-tap chip, even from a fresh bridge
        // (new keyboard process after an app relaunch).
        XCTAssertFalse(snapshot.canAutoInsert(in: field, at: now + 45))
        let freshBridge = KeyboardBridge(defaults: try XCTUnwrap(bridge.sharedDefaults))
        XCTAssertEqual(freshBridge.heldDictation?.id, held.id)
        XCTAssertEqual(freshBridge.heldDictationToOffer(in: field, at: now + 45)?.id, held.id)
    }

    func testAnUnconfirmedTouchDownRecordingIsDroppedByTellItself() async throws {
        let (controller, audio, _, bridge, recordings) = try await makeController()
        controller.provisionalGrace = 0.3
        controller.toggleWarmSession()
        try await waitUntil { controller.keyboardSessionEnabled }

        // Touch-down, then the keyboard dies: nothing more arrives.
        bridge.send(.start, jobID: "touch", style: .polished, document: UUID(), provisional: true)
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .recording }
        XCTAssertTrue(controller.isAwaitingKeyboardConfirmation)
        let url = try XCTUnwrap(audio.captures.last?.url)
        try await waitUntil { controller.phase == .ready }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(recordings.note(for: url))
        XCTAssertNil(bridge.snapshot().jobID)
        XCTAssertTrue(controller.keyboardSessionEnabled, "the warm session goes on")

        // A tap confirms it: it records past the grace and finishes normally.
        bridge.send(.start, jobID: "tap", style: .polished, document: UUID(), provisional: true)
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .recording }
        bridge.send(.confirm, jobID: "tap", style: .polished)
        controller.processPendingKeyboardCommandForTesting()
        XCTAssertFalse(controller.isAwaitingKeyboardConfirmation)
        let confirmed = try XCTUnwrap(audio.captures.last)
        confirmed.currentTime = 2
        try await waitUntil { controller.recordingDuration == 2 }
        XCTAssertEqual(controller.phase, .recording)
        bridge.send(.stop, jobID: "tap", style: .polished)
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .ready }
        XCTAssertFalse(controller.transcript.isEmpty)

        // A confirm whose touch-down start Tell missed records as a confirmed start.
        bridge.send(.confirm, jobID: "missed", style: .polished, document: UUID())
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .recording }
        XCTAssertFalse(controller.isAwaitingKeyboardConfirmation)
        XCTAssertEqual(bridge.snapshot().jobID, "missed")
        controller.cancelCurrentJob()
        controller.endWarmSession()
    }

    // MARK: - Meeting / Warm-Ready handoff

    func testAMeetingHidesWarmReadyAndItsEndBringsItBack() async throws {
        let spy = DurabilityLiveActivitySpy()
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
            activity: DurabilityMeetingActivity(),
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
        try await waitUntil { controller.keyboardSessionEnabled }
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
    }

    func testOnlyTheUsersCancelOrNoSpeechDeletesARecording() throws {
        // The keyboard's watchdog cancels a stuck transcription: a technical cancellation.
        XCTAssertFalse(EmptyCapture.deletesRecording(after: CancellationError(), cancelledByUser: false),
                       "a timeout's CancellationError keeps the WAV queued")
        XCTAssertFalse(EmptyCapture.deletesRecording(after: CocoaError(.fileReadCorruptFile), cancelledByUser: false))
        XCTAssertTrue(EmptyCapture.deletesRecording(after: CancellationError(), cancelledByUser: true), "the person's cancel")
        XCTAssertTrue(EmptyCapture.deletesRecording(after: DurabilityNoSpeech(), cancelledByUser: false), "nothing was said")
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
    }

    func testAnAppTranscriptionCancelledByTheSystemKeepsItsRecording() async throws {
        let (controller, audio, transcriber, _, recordings) = try await makeController()
        await transcriber.setFailure(CancellationError())
        controller.startRecording()
        try await waitUntil { controller.phase == .recording }
        let url = try XCTUnwrap(audio.captures.last?.url)
        controller.finishRecording()
        try await waitUntil { if case .failed = controller.phase { true } else { false } }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "a CancellationError nobody asked for keeps the WAV")
        XCTAssertEqual(recordings.note(for: url)?.needsRecovery, true)
    }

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
            try await waitUntil { controller.phase == .recording }
            bridge.send(.stop, jobID: jobID, style: .polished)
            controller.processPendingKeyboardCommandForTesting()
            try await waitUntil { bridge.snapshot().resultID != nil && controller.phase == .ready }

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
            try await waitUntil { controller.phase == .ready }
        }
    }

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
        let audio = DurabilityAudio()
        let transcriber = DurabilityTranscriber()
        let controller = DictationController(
            audio: audio,
            keyboardBridge: KeyboardBridge(defaults: try makeDefaults()),
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            autoPrepareOnInit: false,
            recordings: recordings
        )
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }
        controller.startRecording()
        try await waitUntil { if case .failed = controller.phase { true } else { false } }
        XCTAssertEqual(controller.phase, .failed(DictationController.storageFailureMessage), line: line)
        XCTAssertEqual(DictationController.storageFailureMessage, "Aufnahme konnte nicht vorbereitet werden. Bitte freien Speicher prüfen.")
        XCTAssertTrue(audio.captures.isEmpty, "the microphone never opened", line: line)
    }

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
        try await waitUntil { controller.phase == .recording }
        let url = try XCTUnwrap(audio.captures.last?.url)
        controller.finishRecording()
        try await waitUntil { controller.phase == .ready }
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

    func testShortRegularCapturesWithAudioAreKeptAndOnlyEmptyOnesDropped() throws {
        let short: Int64 = 1_600 // 0.1 s at 16 kHz, e.g. "Ja" after music starts
        XCTAssertFalse(EmptyCapture.discardsCapture(frames: short, sampleRate: 16_000, endedByError: false),
                       "a short regular stop with audio goes to recognition, never silently deleted")
        XCTAssertFalse(EmptyCapture.discardsCapture(frames: short, sampleRate: 16_000, endedByError: true),
                       "WebKit's crash, a full disk or a lost route keep the 0.1 s written")
        XCTAssertFalse(EmptyCapture.discardsCapture(frames: 1, sampleRate: 16_000, endedByError: false))
        XCTAssertFalse(EmptyCapture.discardsCapture(frames: 1, sampleRate: 16_000, endedByError: true))
        XCTAssertTrue(EmptyCapture.discardsCapture(frames: 0, sampleRate: 16_000, endedByError: true), "nothing written")
        XCTAssertTrue(EmptyCapture.discardsCapture(frames: 0, sampleRate: 16_000, endedByError: false), "empty tap")
        XCTAssertFalse(EmptyCapture.discardsCapture(frames: 16_000, sampleRate: 16_000, endedByError: false))
    }

    /// Build 35: the finished text is persisted as an open keyboard draft BEFORE any cleanup.
    /// The WAV and recovery queue entry stay protected (`delivered: false`) until insertText
    /// actually ran and markDelivered/completeDelivery cleans them up.
    func testPersistedKeyboardDraftSurvivesUntilMarkDelivered() throws {
        let defaults = try makeDefaults()
        let record = try makeKeyboardRecording(jobID: "draft", at: 1_000, defaults: defaults)
        let dir = try makeTempDir()
        let spool = TellDictationSpool(container: dir)
        let originalTimestamp = 1_000.0
        let entry = KeyboardInterruptedRecording.historyEntry(
            jobID: "draft", text: "Ja.", language: "de-DE", seconds: 0.25,
            createdAt: Date(timeIntervalSince1970: originalTimestamp)
        )

        XCTAssertTrue(KeyboardInterruptedRecording.persistTranscript(
            entry, jobID: "draft", delivered: false, spool: spool, defaults: defaults
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.url.path),
                      "WAV stays protected until insertText really ran")
        let kept = try XCTUnwrap(KeyboardInterruptedRecording.load(defaults: defaults))
        XCTAssertEqual(kept.spooled, true, "text is durably in Verlauf")
        XCTAssertEqual(kept.delivered, false, "open draft, not delivered yet")
        XCTAssertEqual(spool.pendingCount(), 1)

        // The durable keyboard draft carries the original timestamp and manual-offer metadata.
        let draft = KeyboardHeldDictation(
            id: "result-draft", text: "Ja.", heard: "ja", document: nil,
            finishedAt: originalTimestamp, recordingID: "draft", language: "de-DE", seconds: 0.25
        )
        let bridge = KeyboardBridge(defaults: defaults)
        bridge.heldDictation = draft
        XCTAssertEqual(bridge.heldDictationToOffer(in: nil, at: originalTimestamp + 86_400)?.finishedAt, originalTimestamp)
        XCTAssertNil(bridge.takeHeldDictationToInsert(in: nil, at: originalTimestamp + 1), "always manual")

        // insertText succeeded: markDelivered clears WAV + recovery entry, Verlauf keeps the text.
        XCTAssertTrue(KeyboardInterruptedRecording.markDelivered(jobID: "draft", defaults: defaults))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.url.path))
        XCTAssertNil(KeyboardInterruptedRecording.load(defaults: defaults))
        XCTAssertEqual(spool.pendingCount(), 1)

        // The chip-delivery path (completeDelivery) does the same for its recording.
        let second = try makeKeyboardRecording(jobID: "draft-chip", at: 2_000, defaults: defaults)
        let chipDraft = KeyboardHeldDictation(
            id: "result-chip", text: "Hallo.", heard: "hallo", document: nil,
            finishedAt: 2_000, recordingID: "draft-chip", language: "de-DE", seconds: 0.2
        )
        KeyboardInterruptedRecording.completeDelivery(of: chipDraft, spool: spool, defaults: defaults)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.url.path))
        XCTAssertNil(KeyboardInterruptedRecording.load(defaults: defaults))
        XCTAssertEqual(spool.pendingCount(), 2)
        XCTAssertEqual(spool.peekPending().entries.map(\.id),
                       [KeyboardInterruptedRecording.historyEntryID(jobID: "draft-chip"),
                        KeyboardInterruptedRecording.historyEntryID(jobID: "draft")])
    }

    func testDismissingDraftAfterSpoolFailureKeepsAudioForHistoryOnly() throws {
        let defaults = try makeDefaults()
        let record = try makeKeyboardRecording(jobID: "dismiss", at: 1_000, defaults: defaults)
        let dir = try makeTempDir()
        let blocked = dir.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let entry = KeyboardInterruptedRecording.historyEntry(
            jobID: record.jobID, text: "Hallo.", language: "de-DE", seconds: record.seconds,
            createdAt: Date(timeIntervalSince1970: record.at)
        )
        XCTAssertFalse(KeyboardInterruptedRecording.persistTranscript(
            entry, jobID: record.jobID, delivered: false, spool: TellDictationSpool(container: blocked), defaults: defaults
        ))

        let bridge = KeyboardBridge(defaults: defaults)
        bridge.heldDictation = KeyboardHeldDictation(
            id: "draft", text: entry.text, heard: "hallo", document: nil, finishedAt: record.at, recordingID: record.jobID
        )
        XCTAssertEqual(bridge.heldDictation?.recordingID, record.jobID)
        bridge.dismissHeldDictation()
        XCTAssertNil(bridge.heldDictation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.url.path))
        let kept = try XCTUnwrap(KeyboardInterruptedRecording.load(defaults: defaults))
        XCTAssertEqual(kept.delivered, true, "Recovery must not offer the dismissed draft again")
        XCTAssertEqual(kept.spooled, false)

        let spool = TellDictationSpool(container: dir)
        XCTAssertTrue(KeyboardInterruptedRecording.persistTranscript(
            entry, jobID: record.jobID, delivered: true, spool: spool, defaults: defaults
        ))
        XCTAssertEqual(spool.peekPending().entries, [entry])
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.url.path))
        XCTAssertNil(KeyboardInterruptedRecording.load(defaults: defaults))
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

    func testAusDuringAConfirmedDictationEndsOnlyReadinessAndWarmReadyHidesWhileItRecords() async throws {
        let spy = DurabilityLiveActivitySpy()
        let (controller, audio, _, bridge, _) = try await makeController(liveActivity: spy)
        controller.toggleWarmSession()
        try await waitUntil { controller.keyboardSessionEnabled }
        XCTAssertEqual(spy.stage, .warmReady)
        // This test is about a dictation finished while the keyboard is still on screen.
        bridge.recordKeyboardShown(at: Date().timeIntervalSince1970 + 600)

        // A dictation while warm: Warm-Ready gives way to recording, and comes back after.
        bridge.send(.start, jobID: "kb-1", style: .polished, document: UUID())
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .recording }
        XCTAssertEqual(spy.stage, .recording, "Warm-Ready's „Aus“ never stands beside a recording")
        XCTAssertFalse(spy.isWarmReadyVisible)
        bridge.send(.stop, jobID: "kb-1", style: .polished)
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .ready }
        XCTAssertEqual(spy.stage, .warmReady, "back to Warm-Ready while warm")

        // „Aus“ while a confirmed dictation records: readiness ends, the dictation goes on.
        bridge.send(.start, jobID: "kb-2", style: .polished, document: UUID())
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .recording }
        let capture = try XCTUnwrap(audio.captures.last)
        _ = await controller.performSystemCommand(.endWarmSession)
        XCTAssertFalse(controller.keyboardSessionEnabled, "readiness is off")
        XCTAssertEqual(controller.phase, .recording, "the confirmed dictation is not cut off")
        XCTAssertTrue(capture.isRecording, "its microphone is still open")
        capture.currentTime = 3
        try await waitUntil { controller.recordingDuration == 3 }
        XCTAssertEqual(controller.phase, .recording)

        // The keyboard still finishes it, and only then is the microphone released.
        bridge.send(.stop, jobID: "kb-2", style: .polished)
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .ready }
        XCTAssertFalse(controller.transcript.isEmpty, "its text came through")
        XCTAssertNotNil(bridge.snapshot().resultID)
        XCTAssertFalse(audio.isKeepaliveRunning, "the warm keepalive ends after the dictation")
        XCTAssertNil(spy.stage, "no Warm-Ready after „Aus“")

        // An unconfirmed touch-down is still dropped by „Aus“.
        controller.toggleWarmSession()
        try await waitUntil { controller.keyboardSessionEnabled }
        bridge.send(.start, jobID: "touch", style: .polished, document: UUID(), provisional: true)
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .recording }
        _ = await controller.performSystemCommand(.endWarmSession)
        XCTAssertEqual(controller.phase, .ready)
    }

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
            try await waitUntil { controller.phase == .recording }
            XCTAssertEqual(audio.captures.count, 1, "\(ending): records straight away, no keepalive first")
            XCTAssertTrue(controller.warmSession.isWarm)

            if ending == "finish" {
                controller.finishRecording(evenIfShort: true)
            } else {
                bridge.send(.cancel, jobID: job, sentAt: Date().timeIntervalSince1970)
                controller.processPendingKeyboardCommandForTesting()
            }
            try await waitUntil { controller.phase == .ready }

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
            try await waitUntil { controller.phase == .recording }
            XCTAssertEqual(audio.captures.count, 1, "\(ending): records straight away")
            XCTAssertFalse(controller.warmSession.isWarm, "\(ending): one-shot, never warm")

            if ending == "finish" {
                controller.finishRecording(evenIfShort: true)
            } else {
                bridge.send(.cancel, jobID: job, sentAt: Date().timeIntervalSince1970)
                controller.processPendingKeyboardCommandForTesting()
            }
            try await waitUntil { controller.phase == .ready }

            XCTAssertFalse(controller.warmSession.isWarm, "\(ending): stays cold")
            XCTAssertFalse(audio.isKeepaliveRunning, "\(ending): microphone released")
            XCTAssertFalse(bridge.snapshot().isAvailable, "\(ending): the keyboard records itself next time")
        }
    }

    // MARK: - Helpers

    private func makeController(
        liveActivity: (any DictationLiveActivityManaging)? = nil,
        warmLiveActivityOptedIn: Bool = true
    ) async throws -> (DictationController, DurabilityAudio, DurabilityTranscriber, KeyboardBridge, DictationRecordings) {
        let dir = try makeTempDir()
        let recordings = DictationRecordings(
            directory: dir.appendingPathComponent("Recordings", isDirectory: true),
            incompleteDirectory: dir.appendingPathComponent("IncompleteDictations", isDirectory: true)
        )
        let bridge = KeyboardBridge(defaults: try makeDefaults())
        // Build 29: the idle Ready Live Activity is opt-in; most tests here exercise it opted in.
        if warmLiveActivityOptedIn { bridge.showWarmLiveActivity = true }
        let audio = DurabilityAudio()
        let transcriber = DurabilityTranscriber()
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
        try await waitUntil { controller.phase == .ready }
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
}

// MARK: - Fakes

@MainActor
private final class DurabilityCapture: ActiveAudioCapture {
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
private final class DurabilityAudio: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var captures: [DurabilityCapture] = []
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
        let capture = DurabilityCapture(url: url)
        capture.result = nextResult
        captures.append(capture)
        return capture
    }
}

private actor DurabilityTranscriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .appleSpeech
    let languageName = "English"
    private var failure: Error?
    private var failsAlways = false
    private var text = "ship the build"

    func setText(_ text: String) { self.text = text }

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
        return text
    }
}

@MainActor
private final class DurabilityMeetingActivity: TellMeetingActivityManaging {
    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {}
    func endWarmReady() {}
    func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {}
    func updateMeeting(
        stage: TellMeetingActivityAttributes.Stage,
        startedAt: Date,
        pausedAt: Date?,
        includedPreRollSeconds: Int,
        markerCount: Int,
        isLocalOnly: Bool,
        localLabel: String?,
        statusText: String
    ) {}
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {}
    func endImmediately() {}
}

private struct DurabilityNoSpeech: NoSpeechError {
    var meansNoSpeech: Bool { true }
}

/// Follows `LiveActivityCoordinator`'s rules for which stage shows, and records every call.
@MainActor
private final class DurabilityLiveActivitySpy: DictationLiveActivityManaging {
    enum Call: Equatable {
        case startRecording, markTranscribing, finishCopied, finishReadyToPaste, showWarmReady, endWarmReady, endImmediately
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

    func finishReadyToPaste() {
        calls.append(.finishReadyToPaste)
        stage = .readyToPaste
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

/// Words the speech model heard never vanish with their recording because a step after it
/// (word replacements, Clean up what I say, a translation) left nothing to insert.
extension DictationDurabilityTests {
    func testOnlyHesitationsMayLeaveNothingToInsert() {
        XCTAssertFalse(EmptyCapture.cleanupEmptiedSpeech(heard: "Um, uh.", formatted: "", language: "en-US"))
        XCTAssertFalse(EmptyCapture.cleanupEmptiedSpeech(heard: "Ähm … öhm.", formatted: "", language: "de-DE"))
        XCTAssertFalse(EmptyCapture.cleanupEmptiedSpeech(heard: "", formatted: "", language: "de-DE"))
        XCTAssertFalse(EmptyCapture.cleanupEmptiedSpeech(heard: "Ship it", formatted: "Ship it.", language: "en-US"),
                       "text to insert is no loss")
        XCTAssertTrue(EmptyCapture.cleanupEmptiedSpeech(heard: "Nein, nein, Montag.", formatted: "", language: "de-DE"))
        // German "um" is a word ("um acht"), never a hesitation there.
        XCTAssertTrue(EmptyCapture.cleanupEmptiedSpeech(heard: "Um acht", formatted: " ", language: "de-DE"))
        XCTAssertTrue(EmptyCapture.cleanupEmptiedSpeech(heard: "42", formatted: "", language: "en-US"))
    }

    /// The in-memory history cache still notices external writes and corruption: another
    /// writer or a torn file invalidates it instead of returning stale or overwriting data.
    func testHistoryCacheNoticesExternalRewriteAndCorruption() throws {
        let dir = try makeTempDir()
        let store = TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir))
        let first = TellHistoryEntry(id: "first", text: "Erster.", createdAt: Date(timeIntervalSince1970: 1), source: .app)
        try store.save([first])
        XCTAssertEqual(store.load().map(\.id), ["first"])

        let second = TellHistoryEntry(id: "second", text: "Zweiter.", createdAt: Date(timeIntervalSince1970: 2), source: .app)
        try JSONEncoder.tell.encode([second]).write(to: store.url, options: .atomic)
        XCTAssertEqual(store.load().map(\.id), ["second"], "an external rewrite is not hidden by the cache")

        try Data("[{\"id\":\"torn\",\"text\":".utf8).write(to: store.url, options: .atomic)
        XCTAssertThrowsError(try store.loadForMutation())
        XCTAssertTrue(store.load().isEmpty)
    }

    func testARecordingWhoseWordsTheStepsTookWaitsForTell() throws {
        let defaults = try makeDefaults()
        let record = try makeKeyboardRecording(jobID: "emptied", at: 1_000, defaults: defaults)
        KeyboardInterruptedRecording.keepForTell(jobID: "emptied", at: 1_005, defaults: defaults)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.url.path), "the audio stays")
        XCTAssertNil(KeyboardInterruptedRecording.nextDue(now: 50_000, excluding: [], defaults: defaults),
                     "trying again would give the same nothing")
        XCTAssertEqual(KeyboardInterruptedRecording.pausedForManualRecovery(now: 1_010, defaults: defaults).map(\.jobID),
                       ["emptied"], "Tell lists it to convert or discard")
    }
}
