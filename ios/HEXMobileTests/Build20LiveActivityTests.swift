import AVFAudio
import Foundation
import XCTest
@testable import Tell

/// Build 20: the warm session never shows a Meeting Live Activity, ends with one tap on "Aus",
/// and the Live Activity / main-screen copy carries no developer jargon.
@MainActor
final class Build20LiveActivityTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-build20-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - Warm session never launches a Meeting Live Activity

    func testWarmSessionArmsPreRollWithoutMeetingLiveActivity() throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let activity = Build20SpyMeetingActivity()
        let recorder = TellMeetingRecorder(
            audio: Build20Audio(),
            companion: TellCompanionStore(
                historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
                meetingStore: TellMeetingStore(directory: dir),
                glossaryStore: TellGlossaryStore(directory: dir),
                snippetStore: TellSnippetStore(directory: dir),
                sync: TellSyncController(directory: dir.appendingPathComponent("sync"))
            ),
            activity: activity,
            recordingsRoot: recordingsRoot,
            ringBufferSeconds: 60.0,
            chunkDurationSeconds: 30.0
        )

        recorder.updateWarmSessionState(isWarm: true, expiresAt: Date().addingTimeInterval(900))
        // Refreshes (after each dictation) must not launch one either.
        recorder.updateWarmSessionState(isWarm: true, expiresAt: Date().addingTimeInterval(900))

        XCTAssertTrue(recorder.isWarmArmed, "the RAM pre-roll stays armed for a later meeting")
        recorder.ingestSamplesForTesting([Int16](repeating: 100, count: 32_000))
        XCTAssertEqual(recorder.bufferedPreRollSeconds, 2)
        XCTAssertEqual(activity.showWarmReadyCalls, 0, "warm-only must never show TellMeetingLiveActivity")
        XCTAssertEqual(activity.startMeetingCalls, 0)

        recorder.updateWarmSessionState(isWarm: false, expiresAt: nil)
        XCTAssertFalse(recorder.isWarmArmed)
        XCTAssertEqual(recorder.ringBuffer.bufferedSampleCount, 0)
        XCTAssertEqual(activity.endWarmReadyCalls, 1, "orphaned pre-Build-20 warm activities still get cleared")
        XCTAssertEqual(activity.showWarmReadyCalls, 0)
    }

    // MARK: - 1-tap "Aus"

    func testEndWarmSessionCommandTurnsOffActiveWarmSession() async throws {
        let now = Date().timeIntervalSince1970
        let audio = Build20Audio()
        let controller = DictationController(
            audio: audio,
            keyboardBridge: KeyboardBridge(defaults: UserDefaults(suiteName: "build20-\(UUID().uuidString)")!),
            transcriber: Build20Transcriber(),
            transcriberFactory: { Build20Transcriber() },
            now: { now },
            autoPrepareOnInit: false
        )
        var reported: [Bool] = []
        controller.onWarmSessionChanged = { isWarm, _ in reported.append(isWarm) }

        controller.setWarmSession(.warm(expiresAt: now + 900))
        XCTAssertTrue(controller.keyboardSessionEnabled)

        _ = await controller.performSystemCommand(.endWarmSession)

        XCTAssertFalse(controller.keyboardSessionEnabled)
        XCTAssertEqual(controller.keyboardSessionRemaining, 0)
        XCTAssertEqual(reported, [true, false], "the meeting pre-roll is disarmed with it")
        XCTAssertFalse(audio.isKeepaliveRunning)

        // A second tap (or a stale Live Activity) is harmless.
        _ = await controller.performSystemCommand(.endWarmSession)
        XCTAssertFalse(controller.keyboardSessionEnabled)
    }

    func testEndWarmSessionIntentDispatchesEndWarmSession() {
        XCTAssertEqual(HexSystemCommand(rawValue: "endWarmSession"), .endWarmSession)
        XCTAssertFalse(EndWarmSessionIntent.isDiscoverable)
    }

    func testWarmReadyContentStateDecodesBuild19Payload() throws {
        let build19 = #"{"stage":"recording","startedAt":0,"subtitle":"x"}"#
        let state = try JSONDecoder().decode(
            HexDictationActivityAttributes.ContentState.self,
            from: Data(build19.utf8)
        )
        XCTAssertNil(state.expiresAt)
    }

    // MARK: - Source audit: no jargon left

    private func iosRoot() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("HEXMobile").path) else {
            throw XCTSkip("Host source files are not present on this runtime filesystem")
        }
        return root
    }

    func testLiveActivityAndMainScreensCarryNoJargon() throws {
        let files = [
            "HEXWidgets/TellMeetingLiveActivity.swift",
            "HEXMobile/Tell/TellMeetingLiveActivityCoordinator.swift",
            "HEXWidgets/HexDictationLiveActivity.swift",
            "HEXMobile/LiveActivityCoordinator.swift",
            "HEXMobile/Tell/TellMeetingsView.swift",
            "HEXMobile/Tell/TellDeviceSyncView.swift",
        ]
        let banned = [
            "60 s Puffer", "0 Bytes auf Disk", "Nur RAM", "0 Bytes Sync", "30-s-Blöcke", "0 iCloud",
            "Recording on this iPhone", "Transcribing locally", "Copied to clipboard",
        ]
        let root = try iosRoot()
        for file in files {
            let src = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            for phrase in banned {
                XCTAssertFalse(src.contains(phrase), "\(file) still says \"\(phrase)\"")
            }
        }
    }

    func testWarmSessionNeverCallsMeetingShowWarmReady() throws {
        let src = try String(
            contentsOf: try iosRoot().appendingPathComponent("HEXMobile/Tell/TellMeetingRecorder.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(src.contains("activity.showWarmReady("))
    }
}

// MARK: - Fakes

@MainActor
private final class Build20SpyMeetingActivity: TellMeetingActivityManaging {
    var showWarmReadyCalls = 0
    var endWarmReadyCalls = 0
    var startMeetingCalls = 0

    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) { showWarmReadyCalls += 1 }
    func endWarmReady() { endWarmReadyCalls += 1 }
    func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {
        startMeetingCalls += 1
    }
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

@MainActor
private final class Build20Audio: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var onKeepaliveAudioBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?

    func requestPermission() async -> Bool { true }
    func startKeepalive() throws { isKeepaliveRunning = true }
    func stopKeepalive() { isKeepaliveRunning = false }
    func deactivateSession() { isKeepaliveRunning = false }
    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        throw CocoaError(.featureUnsupported)
    }
}

private actor Build20Transcriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .appleSpeech
    let languageName = "Deutsch"

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {}
    func transcribe(_ audioURL: URL) async throws -> String { "" }
}
