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

    /// TestFlight builds 15 and 17 ended here: a tap block that inherited the main actor traps on
    /// its first buffer. CoreAudio calls this one for real, from its own thread.
    func testTheInstalledTapRunsOffTheMainThread() async throws {
        let engine = AVAudioEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4_096)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)

        let hub = AudioTapHub()
        let heard = expectation(description: "heard")
        heard.assertForOverFulfill = false
        hub.meeting = { _, _ in
            XCTAssertFalse(Thread.isMainThread)
            heard.fulfill()
        }
        hub.prepare(sampleRate: 48_000)
        SystemAudioManager.installHardwareTap(on: engine.mainMixerNode, bufferSize: 4_096, format: format) { buffer, time in
            hub.receive(buffer, time)
        }
        try engine.start()
        player.play()
        nonisolated(unsafe) let rendering = engine
        DispatchQueue.global(qos: .userInitiated).async {
            guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096) else { return }
            for _ in 0..<20 { _ = try? rendering.renderOffline(4_096, to: output) }
        }
        await fulfillment(of: [heard], timeout: 10)
        engine.mainMixerNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// The meeting's own callback too, from a background queue.
    func testTheMeetingsTapBlockRunsOnABackgroundQueue() async throws {
        let (recorder, audio, _) = try makeRecorder()
        XCTAssertEqual(recorder.startMeeting(), .directMoveColdStart)
        let onBuffer = try XCTUnwrap(audio.onKeepaliveAudioBuffer)
        nonisolated(unsafe) let buffer = try buffer()
        await withCheckedContinuation { continuation in
            DispatchQueue(label: "tap").async {
                for _ in 0..<20 { onBuffer(buffer, AVAudioTime(hostTime: 0)) }
                continuation.resume()
            }
        }
        let stopped = await recorder.stopMeeting()
        let meeting = try XCTUnwrap(stopped)
        let folder = audio.root.appendingPathComponent(try XCTUnwrap(meeting.audioDirectoryName))
        let samples = TellAudioSpool.wavSampleCount(at: folder.appendingPathComponent("chunk-001.wav"))
        XCTAssertEqual(samples, 20 * 1_600, "2 s at 16 kHz, nothing lost")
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
        // 200 ms before the tap, 1 s spoken, and the 100 ms buffer being filled at the stop.
        XCTAssertEqual(Double(recording.length) / 16_000, 1.3, accuracy: 0.005)
        XCTAssertEqual(meetingBuffers.withLock { $0 }, 25)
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

    /// Turbo reads a long dictation while it's recorded.
    func testTheRecordingIsReadableWhileItGrows() async throws {
        let hub = AudioTapHub()
        hub.prepare(sampleRate: 48_000)
        let (file, url) = try file(hub)
        hub.start(file)
        let buffer = try buffer()
        for _ in 0..<50 { hub.receive(buffer, AVAudioTime(hostTime: 0)) }
        var reader = TellGrowingWAV()
        var read = 0
        for _ in 0..<40 where read < 64_000 {
            try await Task.sleep(for: .milliseconds(50))
            read += reader.readNew(from: url).count
        }
        XCTAssertGreaterThan(read, 64_000, "most of 5 s at 16 kHz")
        file.closeNow()
        await file.finished()
    }

    // MARK: - Incomplete recordings

    private func record(writeBuffer: @escaping @Sendable (AVAudioFile, AVAudioPCMBuffer) throws -> Void, seconds: Int = 1) async throws -> (CaptureResult, URL, Int) {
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
        let (result, _, _) = try await record(writeBuffer: { file, buffer in
            if file.length == 0 { Thread.sleep(forTimeInterval: 0.5) }
            try file.write(from: buffer)
        }, seconds: 30)
        XCTAssertTrue(result.isPartial)
    }

    func testAnIncompleteDictationGivesItsTextAndKeepsItsRecording() async throws {
        for failureReason in [nil, "write failed"] {
            let (controller, audio, _) = try await makeController()
            audio.result = CaptureResult(failureReason: failureReason)
            controller.startRecording()
            try await wait { controller.phase == .recording }
            let url = try XCTUnwrap(audio.captures.first?.url)
            let kept = DictationController.incompleteRecordingsDirectory.appendingPathComponent(url.lastPathComponent)
            defer { try? FileManager.default.removeItem(at: kept) }
            // The recording ended by itself, right after it began.
            audio.onUnexpectedCaptureEnd?(url, true)
            try await wait { controller.phase == .ready }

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
            try await wait { controller.keyboardSessionEnabled }

            // An engine lost before touch-down takes the permission-await path.
            audio.isKeepaliveRunning = false
            audio.holdsPermission = true
            bridge.send(.start, jobID: "job", style: .polished)
            controller.processPendingKeyboardCommandForTesting()
            XCTAssertEqual(controller.phase, .requestingPermission)
            try await wait { audio.permission != nil }
            bridge.send(.stop, jobID: "other", style: .polished)
            controller.processPendingKeyboardCommandForTesting()
            XCTAssertEqual(controller.phase, .requestingPermission, "Another dictation's command")

            bridge.send(kind, jobID: "job", style: .polished)
            controller.processPendingKeyboardCommandForTesting()
            XCTAssertEqual(controller.phase, .ready)
            audio.answerPermission()
            try await Task.sleep(for: .milliseconds(100))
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
        try await wait { audio.permission != nil }
        bridge.send(.cancel, jobID: "job", style: .polished)
        controller.processPendingKeyboardCommandForTesting()
        audio.answerPermission()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertTrue(audio.captures.isEmpty)
        XCTAssertFalse(audio.isKeepaliveRunning)
    }

    func testShortPartialWarmCaptureIsPreservedNotDeleted() async throws {
        let (controller, audio, _) = try await makeController()
        audio.result = CaptureResult(failureReason: "disk full")
        controller.startRecording()
        try await wait { controller.phase == .recording }
        let rawURL = try XCTUnwrap(audio.captures.last?.url)
        // PipeFakeCapture reports currentTime == 0.1 (< 0.3 s minCaptureDuration): evenIfShort == false
        // must still await finish() and keep the partial recording instead of deleting it.
        controller.finishRecording(evenIfShort: false)
        try await wait { controller.phase == .ready }
        let kept = DictationController.incompleteRecordingsDirectory.appendingPathComponent(rawURL.lastPathComponent)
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
            transcriberFactory: { PipeFakeTranscriber() }, autoPrepareOnInit: false
        )
        controller.prepareModel()
        try await wait { controller.phase == .ready }
        return (controller, audio, bridge)
    }

    private func wait(for condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "timed out")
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

    func testACommandReachesTheAppAtOnceUntilItStopsListening() async throws {
        let received = expectation(description: "received once")
        var observer: KeyboardSignalObserver? = KeyboardSignalObserver(.command) { received.fulfill() }
        XCTAssertNotNil(observer)
        KeyboardBridge(defaults: nil).send(.start, jobID: "1", style: .polished)
        await fulfillment(of: [received], timeout: 2)
        observer = nil
        KeyboardBridge(defaults: nil).send(.stop, jobID: "1", style: .polished)
        try await Task.sleep(for: .milliseconds(100))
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
    var result = CaptureResult()
    var captures: [PipeFakeCapture] = []

    func requestPermission() async -> Bool {
        if holdsPermission { await withCheckedContinuation { permission = $0 } }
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
    func updateMeeting(stage: TellMeetingActivityAttributes.Stage, startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?, statusText: String) {}
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {}
    func endImmediately() {}
}
