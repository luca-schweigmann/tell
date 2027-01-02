import AVFAudio
import os
import XCTest
@testable import Tell

/// The one microphone tap behind the warm session, its dictations and meetings.
@MainActor
final class WarmAudioPipeTests: XCTestCase {
    private let frames: AVAudioFrameCount = 4_800

    private func buffer(rate: Double = 48_000, frequency: Double = 440) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<Int(frames) { samples[i] = Float(sin(2 * .pi * frequency * Double(i) / rate)) * 0.5 }
        return buffer
    }

    private func file(_ hub: AudioTapHub, rate: Double = 48_000) throws -> (WarmDictationFile, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let file = try WarmDictationFile(url: url, sampleRate: rate, onClose: { hub.remove($0) }, onWriteFailure: {
            XCTFail("write failed")
        })
        return (file, url)
    }

    func testADictationHasItsPreRollItsTailAndLeavesTheMeetingAlone() async throws {
        let hub = AudioTapHub()
        let meetingBuffers = OSAllocatedUnfairLock(initialState: 0)
        hub.meeting = { _, _ in meetingBuffers.withLock { $0 += 1 } }
        hub.prepare(sampleRate: 48_000)
        let buffer = try buffer()
        let time = AVAudioTime(hostTime: 0)
        for _ in 0..<10 { hub.receive(buffer, time) }

        let (file, url) = try file(hub)
        hub.start(file)
        for _ in 0..<10 { hub.receive(buffer, time) }
        XCTAssertEqual(file.powerDB, -9, accuracy: 0.5, "a half-scale sine")
        file.stop()
        for _ in 0..<5 { hub.receive(buffer, time) }
        await file.finished()

        let recording = try AVAudioFile(forReading: url)
        XCTAssertEqual(recording.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(recording.fileFormat.channelCount, 1)
        XCTAssertEqual(recording.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int, 16)
        // 200 ms pre-roll, 1 second spoken, exactly one 100 ms in-flight buffer.
        XCTAssertEqual(Double(recording.length) / 16_000, 1.3, accuracy: 0.005)
        XCTAssertEqual(meetingBuffers.withLock { $0 }, 25)
    }

    /// Tell hears the tap a moment after the touch, longer while it's busy: the recording
    /// still begins 200 ms before the touch, up to the two seconds the microphone keeps.
    func testADictationStartedLateStillBeginsJustBeforeTheTouch() async throws {
        XCTAssertEqual(AudioTapHub.heardSeconds(lag: 0), 0.2, accuracy: 1e-9)
        XCTAssertEqual(AudioTapHub.heardSeconds(lag: -5), 0.2, accuracy: 1e-9, "a clock behind counts as on time")
        XCTAssertEqual(AudioTapHub.heardSeconds(lag: 0.35), 0.55, accuracy: 1e-9)
        XCTAssertEqual(AudioTapHub.heardSeconds(lag: 9), 2.0, accuracy: 1e-9, "never more than the ring holds")
        XCTAssertEqual(AudioTapHub.heardSeconds(lag: .nan), 0.2, accuracy: 1e-9)

        for (lag, expected) in [(0.0, 1.2), (0.4, 1.6), (1.5, 2.7), (3.0, 3.0)] {
            let hub = AudioTapHub()
            hub.prepare(sampleRate: 48_000)
            let buffer = try buffer()
            let time = AVAudioTime(hostTime: 0)
            for _ in 0..<30 { hub.receive(buffer, time) } // 3 s heard before the dictation
            let (file, url) = try file(hub)
            hub.start(file, lag: lag)
            for _ in 0..<10 { hub.receive(buffer, time) }
            file.stop()
            // A buffer that started after Stop cannot extend the recording.
            hub.receive(buffer, AVAudioTime(hostTime: mach_absolute_time() + 1))
            await file.finished()
            // What was heard before plus 1 s spoken.
            let seconds = Double(try AVAudioFile(forReading: url).length) / 16_000
            XCTAssertEqual(seconds, expected, accuracy: 0.005, "lag \(lag)")
        }
    }

    /// Build 36: stopping flushes the ring and current frames immediately, without waiting
    /// 250 ms for another hardware buffer that may never arrive.
    func testStoppingFlushesBufferedAudioWithoutWaitingForAnotherBuffer() async throws {
        let hub = AudioTapHub()
        hub.prepare(sampleRate: 48_000)
        let buffer = try buffer()
        for _ in 0..<2 { hub.receive(buffer, AVAudioTime(hostTime: 0)) } // 200 ms heard before the touch
        let (file, url) = try file(hub)
        hub.start(file)
        for _ in 0..<10 { hub.receive(buffer, AVAudioTime(hostTime: 0)) }
        let started = Date()
        file.stop()
        await file.finished()
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 0.2, "no 250 ms tail wait")
        // 200 ms pre-roll + 1 s spoken, all already in the ring at stop time.
        XCTAssertEqual(Double(try AVAudioFile(forReading: url).length) / 16_000, 1.2, accuracy: 0.005)
    }

    func testTheNewestSamplesOfARingAreTakenInOrder() throws {
        let ring = HardwareSampleRing(sampleRate: 10, seconds: 1)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 10, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 14))
        buffer.frameLength = 14
        for i in 0..<14 { buffer.floatChannelData![0][i] = Float(i) }
        ring.append(buffer) // keeps 4...13
        let newest = HardwareSampleRing(sampleRate: 10, seconds: 1)
        newest.append(ring, newest: 3)
        var out = [Float](repeating: -1, count: 10)
        let taken = out.withUnsafeMutableBufferPointer { newest.take(into: $0.baseAddress!, capacity: 10) }
        XCTAssertEqual(Array(out.prefix(taken)), [11, 12, 13])
        let all = HardwareSampleRing(sampleRate: 10, seconds: 1)
        all.append(ring, newest: 99)
        XCTAssertEqual(all.count, 10)
    }

    /// A resampler that fell behind fills the output from what it holds and never asks for the
    /// small buffer behind it. That one was lost, up to 60 ms of speech.
    func testASmallBufferAfterAFullOneIsNeverLost() throws {
        for rate in [48_000.0, 24_000] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
            let target = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
            let converter = try XCTUnwrap(AVAudioConverter(from: format, to: target))
            var sent = 0
            var written = 0
            func convert(_ input: OneShotInput, _ frames: Int) {
                let capacity = AVAudioFrameCount(Double(frames) * 16_000 / rate) + 64
                let (outputs, error) = converter.convertAll(input, capacity: capacity)
                XCTAssertNil(error)
                written += outputs.reduce(0) { $0 + Int($1.frameLength) }
            }
            for _ in 0..<30 {
                for size in [AVAudioFrameCount(4_800)] + Array(repeating: 480, count: 10) {
                    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: size))
                    buffer.frameLength = size
                    sent += Int(size)
                    convert(OneShotInput(buffer), Int(size))
                }
            }
            convert(OneShotInput(nil, atEnd: true), 8_192)
            XCTAssertEqual(Double(written) / 16_000, Double(sent) / rate, accuracy: 0.001, "at \(rate) Hz")
        }
    }

    func testADictationCarriesOnWhenAirPodsChangeTheRate() async throws {
        let hub = AudioTapHub()
        hub.prepare(sampleRate: 48_000)
        let (file, url) = try file(hub)
        hub.start(file)
        let time = AVAudioTime(hostTime: 0)
        let wide = try buffer()
        for _ in 0..<10 { hub.receive(wide, time) }
        hub.prepare(sampleRate: 24_000)
        let narrow = try buffer(rate: 24_000)
        for _ in 0..<5 { hub.receive(narrow, time) }
        // The microphone closed: no last buffer comes, and the file still ends.
        file.stop()
        await file.finished()
        XCTAssertEqual(Double(try AVAudioFile(forReading: url).length) / 16_000, 2, accuracy: 0.01)
    }

    /// What was said is on disk while it's still recorded, so a crash loses at most the tail.
    func testTheRecordingIsReadableWhileItGrows() async throws {
        let hub = AudioTapHub()
        hub.prepare(sampleRate: 48_000)
        let (file, url) = try file(hub)
        hub.start(file)
        let buffer = try buffer()
        for _ in 0..<50 { hub.receive(buffer, AVAudioTime(hostTime: 0)) }
        // 16-bit mono at 16 kHz: two bytes a sample.
        var written = 0
        try await waitUntil(seconds: 2) {
            written = (try? Data(contentsOf: url).count / 2) ?? 0
            return written > 64_000
        }
        XCTAssertGreaterThan(written, 64_000, "most of 5 s at 16 kHz")
        file.closeNow()
        await file.finished()
    }

    // MARK: - Incomplete recordings

    private func record(writeBuffer: @escaping @Sendable (AVAudioFile, AVAudioPCMBuffer) throws -> Void, seconds: Int = 1, didSubmitBuffers: () -> Void = {}) async throws -> (CaptureResult, URL, Int) {
        let hub = AudioTapHub()
        hub.prepare(sampleRate: 48_000)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let file = try WarmDictationFile(
            url: url, sampleRate: 48_000, onClose: { hub.remove($0) },
            onWriteFailure: { failures.withLock { $0 += 1 } }, writeBuffer: writeBuffer
        )
        hub.start(file)
        let buffer = try buffer()
        for _ in 0..<(seconds * 10) { hub.receive(buffer, AVAudioTime(hostTime: 0)) }
        didSubmitBuffers()
        file.stop()
        return (await file.finished(), url, failures.withLock { $0 })
    }

    func testAFailedWriteMakesTheRecordingPartialAndKeepsWhatWasWritten() async throws {
        let (complete, _, _) = try await record(writeBuffer: { try $0.write(from: $1) })
        XCTAssertFalse(complete.isPartial)

        let (result, url, failures) = try await record(writeBuffer: { file, buffer in
            if file.length > 0 { throw CocoaError(.fileWriteOutOfSpace) }
            try file.write(from: buffer)
        })
        XCTAssertTrue(result.isPartial)
        XCTAssertEqual(failures, 1)
        XCTAssertGreaterThan(try AVAudioFile(forReading: url).length, 0)
    }

    func testADiskTooSlowForTheBufferMakesTheRecordingPartial() async throws {
        let submitted = DispatchSemaphore(value: 0)
        let (result, _, _) = try await record(writeBuffer: { file, buffer in
            if file.length == 0 { submitted.wait() }
            try file.write(from: buffer)
        }, seconds: 30, didSubmitBuffers: { submitted.signal() })
        XCTAssertTrue(result.isPartial)
    }

    func testAnIncompleteDictationGivesItsTextAndKeepsItsRecording() async throws {
        for failureReason in [nil, "write failed"] {
            let (controller, audio, _) = try await makeController()
            audio.result = CaptureResult(failureReason: failureReason)
            controller.startRecording()
            try await waitUntil { controller.phase == .recording }
            let url = try XCTUnwrap(audio.captures.first?.url)
            let kept = controller.recordings.incompleteDirectory.appendingPathComponent(url.lastPathComponent)
            defer { try? FileManager.default.removeItem(at: kept) }
            // The recording ended by itself, right after it began.
            audio.onUnexpectedCaptureEnd?(url, true)
            try await waitUntil { controller.phase == .ready }

            XCTAssertEqual(controller.transcript, "Verified.")
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(FileManager.default.fileExists(atPath: kept.path), failureReason != nil)
            XCTAssertEqual(controller.recordingNotice != nil, failureReason != nil)
        }
    }

    // MARK: - The keyboard changes its mind while the microphone opens

    func testStopOrCancelWhileOpeningKeepsTheMicrophoneFromRecording() async throws {
        for kind in [KeyboardCommandKind.stop, .cancel] {
            let (controller, audio, bridge) = try await makeController()
            controller.toggleWarmSession()
            try await waitUntil { controller.keyboardSessionEnabled }

            // An engine lost before touch-down takes the permission-await path.
            audio.isKeepaliveRunning = false
            audio.holdsPermission = true
            bridge.send(.start, jobID: "job", style: .polished)
            controller.processPendingKeyboardCommandForTesting()
            XCTAssertEqual(controller.phase, .requestingPermission)
            try await waitUntil { audio.permission != nil }
            bridge.send(.stop, jobID: "other", style: .polished)
            controller.processPendingKeyboardCommandForTesting()
            XCTAssertEqual(controller.phase, .requestingPermission, "Another dictation's command")

            bridge.send(kind, jobID: "job", style: .polished)
            controller.processPendingKeyboardCommandForTesting()
            XCTAssertEqual(controller.phase, .ready)
            audio.answerPermission()
            try await waitUntil { audio.permissionReturned }
            XCTAssertEqual(controller.phase, .ready)
            XCTAssertTrue(audio.captures.isEmpty)
            XCTAssertTrue(audio.isKeepaliveRunning, "The warm session goes on")
            controller.endWarmSession()
        }
    }

    func testCancelWhileAHandoffOpensTheMicrophoneLeavesItClosed() async throws {
        let (controller, audio, bridge) = try await makeController()
        controller.setWarmDuration(.fifteenMinutes)
        audio.holdsPermission = true
        controller.handleKeyboardLaunch(.startRecording(jobID: "job", requestedAt: Date().timeIntervalSince1970, style: .polished))
        try await waitUntil { audio.permission != nil }
        bridge.send(.cancel, jobID: "job", style: .polished)
        controller.processPendingKeyboardCommandForTesting()
        audio.answerPermission()
        try await waitUntil { audio.permissionReturned }
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertTrue(audio.captures.isEmpty)
        XCTAssertFalse(audio.isKeepaliveRunning)
    }

    func testShortPartialWarmCaptureIsPreservedNotDeleted() async throws {
        let (controller, audio, _) = try await makeController()
        audio.result = CaptureResult(failureReason: "disk full")
        controller.startRecording()
        try await waitUntil { controller.phase == .recording }
        let rawURL = try XCTUnwrap(audio.captures.last?.url)
        // PipeFakeCapture reports currentTime == 0.1 (< 0.3 s minCaptureDuration): evenIfShort == false
        // must still await finish() and keep the partial recording instead of deleting it.
        controller.finishRecording(evenIfShort: false)
        try await waitUntil { controller.phase == .ready }
        let kept = controller.recordings.incompleteDirectory.appendingPathComponent(rawURL.lastPathComponent)
        let preserved = FileManager.default.fileExists(atPath: rawURL.path)
            || FileManager.default.fileExists(atPath: kept.path)
        XCTAssertTrue(preserved, "Partial recording shorter than 300 ms must never be silently deleted")
        try? FileManager.default.removeItem(at: kept)
    }

    private func makeController() async throws -> (DictationController, PipeFakeAudio, KeyboardBridge) {
        let suite = "pipe.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let bridge = KeyboardBridge(defaults: UserDefaults(suiteName: suite))
        let audio = PipeFakeAudio(root: FileManager.default.temporaryDirectory)
        let controller = DictationController(
            audio: audio, keyboardBridge: bridge, transcriber: PipeFakeTranscriber(),
            transcriberFactory: { PipeFakeTranscriber() }, autoPrepareOnInit: false,
            recordings: .forTest()
        )
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }
        return (controller, audio, bridge)
    }

    // MARK: - Live words

    func testAStalledRecogniserHoldsALimitedAmountOfAudio() async {
        let queue = LiveAudioQueue<Int>(limit: 32)
        let added = (0..<10_000).filter { queue.add($0) }
        XCTAssertEqual(added, Array(0..<32))
        queue.finish()
        var waiting: [Int] = []
        for await chunk in queue.chunks { waiting.append(chunk) }
        XCTAssertEqual(waiting, added)
    }

    func testLiveAudioQueueRejectsChunksAfterFinish() {
        let queue = LiveAudioQueue<Int>(limit: 4)
        XCTAssertTrue(queue.add(1))
        queue.finish()
        XCTAssertFalse(queue.add(2), "a terminated stream never reports enqueued")
    }

    func testEndingTheSameWarmFileTwiceIsHarmless() async throws {
        let hub = AudioTapHub()
        hub.prepare(sampleRate: 48_000)
        let buffer = try buffer()
        for _ in 0..<2 { hub.receive(buffer, AVAudioTime(hostTime: 0)) }
        let (file, url) = try file(hub)
        hub.start(file)
        for _ in 0..<10 { hub.receive(buffer, AVAudioTime(hostTime: 0)) }
        file.stop()
        file.stop()
        file.closeNow()
        let result = await file.finished()
        XCTAssertFalse(result.isPartial)
        XCTAssertEqual(Double(try AVAudioFile(forReading: url).length) / 16_000, 1.2, accuracy: 0.005)
    }

    // MARK: - Meetings beside a warm session

    func testStoppingAMeetingKeepsTheWarmSession() async throws {
        let (recorder, audio, _) = try makeRecorder(isWarm: true)
        recorder.updateWarmSessionState(isWarm: true, expiresAt: Date().addingTimeInterval(600))
        XCTAssertEqual(recorder.startMeeting(), .move37WarmPreRoll)
        XCTAssertEqual(audio.keeps, 1, "the warm session's end can't close the meeting's microphone")
        let stopped = await recorder.stopMeeting()
        XCTAssertNotNil(stopped)
        XCTAssertEqual(audio.deactivations, 0)
        XCTAssertTrue(recorder.isWarmArmed)
        XCTAssertNotNil(audio.onKeepaliveAudioBuffer, "the pre-roll listens again")
    }

    /// The warm session's own Live Activity is no meeting left by a crash.
    func testTheMeetingControlStartsAMeetingWhileWarm() async throws {
        let (recorder, _, activity) = try makeRecorder(isWarm: true)
        recorder.updateWarmSessionState(isWarm: true, expiresAt: Date().addingTimeInterval(600))
        activity.hasOrphanedLiveActivity = true
        await recorder.handleSystemCommand(.startOrToggleMeeting)
        XCTAssertEqual(recorder.activeStartPath, .move37WarmPreRoll)
        await recorder.stopMeeting()
    }

    private func makeRecorder(isWarm: Bool = false) throws -> (TellMeetingRecorder, PipeFakeAudio, PipeFakeActivity) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pipe-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let companion = TellCompanionStore(
            historyStore: TellHistoryStore(directory: root, spool: TellDictationSpool(container: root)),
            meetingStore: TellMeetingStore(directory: root),
            glossaryStore: TellGlossaryStore(directory: root),
            snippetStore: TellSnippetStore(directory: root),
            sync: TellSyncController(directory: root.appendingPathComponent("sync"))
        )
        let audio = PipeFakeAudio(root: root.appendingPathComponent("audio"))
        audio.isKeepaliveRunning = isWarm
        let activity = PipeFakeActivity()
        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: companion,
            activity: activity,
            recordingsRoot: audio.root,
            microphoneChoice: { .automatic },
            isWarmKeepaliveActive: { isWarm },
            isInBackground: { true }
        )
        return (recorder, audio, activity)
    }
}

@MainActor
private final class PipeFakeAudio: AudioManaging {
    let root: URL
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var onKeepaliveAudioBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?
    var keeps = 0
    var deactivations = 0

    init(root: URL) { self.root = root }

    var holdsPermission = false
    var permission: CheckedContinuation<Void, Never>?
    var permissionReturned = false
    var result = CaptureResult()
    var captures: [PipeFakeCapture] = []

    func requestPermission() async -> Bool {
        if holdsPermission {
            await withCheckedContinuation { permission = $0 }
            permissionReturned = true
        }
        return true
    }
    func answerPermission() {
        permission?.resume()
        permission = nil
    }
    func startKeepalive() throws { isKeepaliveRunning = true }
    func stopKeepalive() { isKeepaliveRunning = false }
    func deactivateSession() { deactivations += 1 }
    func keepForMeeting() { keeps += 1 }
    func stopMeetingTap() {}
    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        try Data("wav".utf8).write(to: url)
        let capture = PipeFakeCapture(url: url, result: result)
        captures.append(capture)
        return capture
    }
}

@MainActor
private final class PipeFakeCapture: ActiveAudioCapture {
    let url: URL
    let result: CaptureResult
    var isRecording = true
    let currentTime: TimeInterval = 0.1

    init(url: URL, result: CaptureResult) {
        self.url = url
        self.result = result
    }

    func normalizedPowerLevel() -> Float { 0.5 }
    func stop() { isRecording = false }
    func finish() async -> CaptureResult { result }
}

private actor PipeFakeTranscriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .appleSpeech
    let languageName = "English"
    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {}
    func transcribe(_ audioURL: URL) async throws -> String { "verified" }
}

@MainActor
private final class PipeFakeActivity: TellMeetingActivityManaging {
    var hasOrphanedLiveActivity = false
    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {}
    func endWarmReady() {}
    func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {}
    func updateMeeting(stage: TellMeetingActivityAttributes.Stage, startedAt: Date, pausedAt: Date?, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?, statusText: String) {}
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {}
    func endImmediately() {}
}
