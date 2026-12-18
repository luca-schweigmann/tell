import AVFAudio
import Foundation
import TellShared
import XCTest
@testable import Tell

// MARK: - Fakes

@MainActor
private final class ColdStartCapture: ActiveAudioCapture {
    let url: URL
    var isRecording = true
    var currentTime: TimeInterval = 2

    init(url: URL) { self.url = url }

    func normalizedPowerLevel() -> Float { 0.5 }
    func stop() { isRecording = false }
}

@MainActor
private final class ColdStartAudio: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var hasRecordPermission = false
    var permissionRequests = 0
    var keepaliveStarts = 0
    var failKeepalive = false
    var deactivations = 0
    var coldPrepares: [MicrophoneChoice] = []

    func requestPermission() async -> Bool {
        permissionRequests += 1
        return true
    }

    func startKeepalive() throws {
        keepaliveStarts += 1
        if failKeepalive { throw CocoaError(.coderInvalidValue) }
        isKeepaliveRunning = true
    }

    func stopKeepalive() { isKeepaliveRunning = false }

    func deactivateSession() {
        deactivations += 1
        isKeepaliveRunning = false
    }

    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        ColdStartCapture(url: url)
    }

    func prepareColdCapture(microphone: MicrophoneChoice) {
        coldPrepares.append(microphone)
    }
}

private actor ColdStartTranscriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .appleSpeech
    let languageName = "Deutsch"

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {}
    func transcribe(_ audioURL: URL) async throws -> String { "Mauritz kommt um zehn" }
}

@MainActor
final class ColdCaptureTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var directory: URL!

    override func setUp() async throws {
        suiteName = "tell.tests.r102.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("tell-1.0.2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeController(audio: ColdStartAudio) -> DictationController {
        let transcriber = ColdStartTranscriber()
        return DictationController(
            audio: audio,
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
    }

    func testFailedAutoWarmReleasesAudioAndForegroundRetryWorks() async throws {
        let audio = ColdStartAudio()
        audio.hasRecordPermission = true
        let controller = makeController(audio: audio)
        controller.microphonePermissionGranted = { true }
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }
        controller.setWarmDuration(.fifteenMinutes)
        audio.failKeepalive = true
        let before = audio.deactivations
        controller.appBecameActive()
        XCTAssertEqual(audio.deactivations, before + 1)
        XCTAssertFalse(controller.warmSession.isWarm)
        audio.failKeepalive = false
        controller.appMovedToBackground()
        controller.appBecameActive()
        XCTAssertTrue(controller.warmSession.isWarm)
        controller.endWarmSession()
    }

    func testLockedDeviceSkipsInactiveColdPreparationUntilUnlock() {
        let audio = ColdStartAudio()
        audio.hasRecordPermission = true
        let controller = makeController(audio: audio)
        controller.deviceDidLock()
        controller.prepareColdStartIfEligible()
        XCTAssertTrue(audio.coldPrepares.isEmpty)
        controller.deviceDidUnlock()
        controller.prepareColdStartIfEligible()
        XCTAssertEqual(audio.coldPrepares, [.automatic])
        XCTAssertEqual(audio.keepaliveStarts, 0)
    }

    // MARK: Cold start

    func testAColdStartWithTheMicrophoneAllowedRecordsInTheSameTurnAndReleasesAfterwards() async throws {
        let audio = ColdStartAudio()
        audio.hasRecordPermission = true
        let controller = makeController(audio: audio)
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }

        // Foreground prepares the capture path without claiming the session or warming.
        controller.appBecameActive()
        XCTAssertFalse(audio.coldPrepares.isEmpty, "cold path readied in the foreground")
        XCTAssertEqual(audio.keepaliveStarts, 0)

        controller.startRecording()
        // No `await` in between: the tap reaches `.recording` synchronously.
        XCTAssertTrue(controller.capture.isRecording)
        XCTAssertEqual(audio.permissionRequests, 0, "no async permission hop once allowed")
        let latency = try XCTUnwrap(controller.lastStartLatency)
        XCTAssertEqual(latency.path, "cold")
        XCTAssertLessThan(latency.milliseconds, 120, "Zero-Friction budget: tap → recording under 120 ms")

        let deactivationsBefore = audio.deactivations
        controller.cancelCurrentJob()
        XCTAssertFalse(controller.capture.isRecording)
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertGreaterThan(audio.deactivations, deactivationsBefore, "the session is let go right after, so music resumes")
        XCTAssertFalse(audio.isKeepaliveRunning)
    }

    func testAColdStartStillAsksForTheMicrophoneTheFirstTime() async throws {
        let audio = ColdStartAudio()
        audio.hasRecordPermission = false
        let controller = makeController(audio: audio)
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }

        controller.appBecameActive()
        XCTAssertTrue(audio.coldPrepares.isEmpty, "nothing readied before the microphone is allowed")

        controller.startRecording()
        XCTAssertFalse(controller.capture.isRecording, "waits on the permission answer")
        try await waitUntil { controller.capture.isRecording }
        XCTAssertEqual(audio.permissionRequests, 1)
        XCTAssertTrue(controller.capture.isRecording)
        controller.cancelCurrentJob()
    }

    /// The real audio manager: preparing sets the category but never activates the session
    /// (other apps keep playing), and the tap then only activates it.
    func testColdPreparationSetsTheCategoryWithoutActivatingAndTheTapOnlyActivates() throws {
        let session = WarmStartSession()
        session.isOtherAudioPlaying = true
        let audio = SystemAudioManager(session: session, voiceIsolation: VoiceIsolationSettings(defaults: defaults))

        // Build 42: music plays, so opening Tell leaves the audio session entirely alone.
        audio.prepareColdCapture(microphone: .automatic)
        XCTAssertEqual(session.calls, [], "no setCategory/setActive while other audio plays")

        session.isOtherAudioPlaying = false
        audio.prepareColdCapture(microphone: .automatic)
        XCTAssertEqual(session.calls.count, 1)
        guard case .category(.playAndRecord, _, let options) = session.calls.first else {
            return XCTFail("expected the capture category, got \(session.calls)")
        }
        XCTAssertTrue(options.contains(.mixWithOthers))
        XCTAssertFalse(options.contains(.duckOthers), "never ducks Spotify & Co.")
        XCTAssertFalse(session.calls.contains { if case .active = $0 { return true } else { return false } })

        session.calls.removeAll()
        try audio.configureAudioSession(recordingFrom: .automatic)
        XCTAssertEqual(session.calls, [.active(true, [])], "the tap only activates: the category was already set")

        session.calls.removeAll()
        audio.deactivateSession()
        XCTAssertEqual(session.calls, [.active(false, .notifyOthersOnDeactivation)])
    }

    // MARK: Der Mauritz-Moment

    private func makeCompanion() -> TellCompanionStore {
        TellCompanionStore(
            historyStore: TellHistoryStore(directory: directory, spool: TellDictationSpool(container: directory)),
            meetingStore: TellMeetingStore(directory: directory),
            glossaryStore: TellGlossaryStore(directory: directory),
            snippetStore: TellSnippetStore(directory: directory),
            sync: TellSyncController(directory: directory.appendingPathComponent("sync", isDirectory: true))
        )
    }

    func testRememberWordSavesTheTermAndItsHeardFormIntoTheRealGlossary() throws {
        let companion = makeCompanion()
        XCTAssertEqual(companion.rememberWord("  Mauritz ", heardAs: "Moritz"), .saved("Mauritz"))
        XCTAssertTrue(companion.glossary.terms.contains("Mauritz"))
        XCTAssertEqual(companion.glossary.aliases["moritz"], "Mauritz")

        // On disk, as Wörter and sync read it.
        let stored = TellGlossaryStore(directory: directory).load()
        XCTAssertTrue(stored.terms.contains("Mauritz"))
        XCTAssertEqual(stored.aliases["moritz"], "Mauritz")

        // Again: nothing changes; another heard form keeps the written one.
        XCTAssertEqual(companion.rememberWord("mauritz", heardAs: "Moritz"), .alreadyKnown("Mauritz"))
        XCTAssertEqual(companion.rememberWord("mauritz", heardAs: "Mohritz"), .saved("Mauritz"))
        XCTAssertEqual(companion.glossary.aliases["mohritz"], "Mauritz")
        XCTAssertEqual(companion.glossary.terms.filter { $0.lowercased() == "mauritz" }.count, 1)

        // Without a heard form, a term alone; nothing for blanks or a second line.
        XCTAssertEqual(companion.rememberWord("Supabase"), .saved("Supabase"))
        XCTAssertEqual(companion.rememberWord("   "), .invalid)
        XCTAssertEqual(companion.rememberWord("zwei\nZeilen"), .invalid)
    }
}
