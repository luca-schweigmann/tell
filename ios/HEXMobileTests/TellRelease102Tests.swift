import AVFAudio
import Foundation
import TellCore
import TellMeetings
import TellSync
import XCTest
@testable import Tell

// MARK: - Fakes

@MainActor
private final class R102Capture: ActiveAudioCapture {
    let url: URL
    var isRecording = true
    var currentTime: TimeInterval = 2

    init(url: URL) { self.url = url }

    func normalizedPowerLevel() -> Float { 0.5 }
    func stop() { isRecording = false }
}

@MainActor
private final class R102Audio: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var hasRecordPermission = false
    var permissionRequests = 0
    var keepaliveStarts = 0
    var deactivations = 0
    var coldPrepares: [MicrophoneChoice] = []

    func requestPermission() async -> Bool {
        permissionRequests += 1
        return true
    }

    func startKeepalive() throws {
        keepaliveStarts += 1
        isKeepaliveRunning = true
    }

    func stopKeepalive() { isKeepaliveRunning = false }

    func deactivateSession() {
        deactivations += 1
        isKeepaliveRunning = false
    }

    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        R102Capture(url: url)
    }

    func prepareColdCapture(microphone: MicrophoneChoice) {
        coldPrepares.append(microphone)
    }
}

private actor R102Transcriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .appleSpeech
    let languageName = "Deutsch"

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {}
    func transcribe(_ audioURL: URL) async throws -> String { "Mauritz kommt um zehn" }
}

private final class R102Session: AudioSessionControlling {
    enum Call: Equatable {
        case category(AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)
        case active(Bool, AVAudioSession.SetActiveOptions)
    }

    var calls: [Call] = []
    var isOtherAudioPlaying = true
    private(set) var category = AVAudioSession.Category.soloAmbient
    private(set) var mode = AVAudioSession.Mode.default
    private(set) var categoryOptions: AVAudioSession.CategoryOptions = []
    var microphones: [Microphone] { [] }
    var currentInputs: [Microphone] { [] }

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
        calls.append(.category(category, mode, options))
        self.category = category
        self.mode = mode
        categoryOptions = options
    }

    func prefer(_ microphone: Microphone?) throws {}

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        calls.append(.active(active, options))
    }
}

/// Tell iOS 1.0.2: Zero-Friction dictation (warm off by default, cold start without an async
/// hop, the session claimed only on the tap), the „Mauritz-Moment“ and the `tell-mcp` info.
@MainActor
final class TellRelease102Tests: XCTestCase {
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

    private func settle() async throws {
        for _ in 0..<8 { try await Task.sleep(for: .milliseconds(25)) }
    }

    private func makeController(audio: R102Audio) -> DictationController {
        let transcriber = R102Transcriber()
        return DictationController(
            audio: audio,
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            autoPrepareOnInit: false
        )
    }

    // MARK: Warm default

    func testWarmModeIsOffOnAFreshInstallAndAStoredChoiceStays() {
        let bridge = KeyboardBridge(defaults: defaults)
        XCTAssertEqual(KeyboardBridge.defaultWarmDuration, .off)
        XCTAssertEqual(bridge.warmDuration, .off, "fresh install: music is never held by a warm session")
        for chosen in WarmSessionDuration.allCases {
            bridge.warmDuration = chosen
            XCTAssertEqual(KeyboardBridge(defaults: defaults).warmDuration, chosen)
        }
    }

    func testAFreshInstallNeverWarmsByItselfWhenTellOpens() async throws {
        let audio = R102Audio()
        audio.hasRecordPermission = true
        let controller = makeController(audio: audio)
        controller.microphonePermissionGranted = { true }
        controller.prepareModel()
        try await settle()
        XCTAssertEqual(controller.phase, .ready)

        controller.appMovedToBackground()
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertEqual(audio.keepaliveStarts, 0, "no keepalive, so Spotify & Co. are never ducked by Tell")
        XCTAssertFalse(audio.isKeepaliveRunning)

        // An explicit choice still warms at once.
        controller.selectWarmDuration(.fifteenMinutes)
        try await settle()
        XCTAssertTrue(controller.warmSession.isWarm)
        controller.selectWarmDuration(.off)
        XCTAssertEqual(controller.warmSession, .cold)
    }

    // MARK: Cold start

    func testAColdStartWithTheMicrophoneAllowedRecordsInTheSameTurnAndReleasesAfterwards() async throws {
        let audio = R102Audio()
        audio.hasRecordPermission = true
        let controller = makeController(audio: audio)
        controller.prepareModel()
        try await settle()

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
        let audio = R102Audio()
        audio.hasRecordPermission = false
        let controller = makeController(audio: audio)
        controller.prepareModel()
        try await settle()

        controller.appBecameActive()
        XCTAssertTrue(audio.coldPrepares.isEmpty, "nothing readied before the microphone is allowed")

        controller.startRecording()
        XCTAssertFalse(controller.capture.isRecording, "waits on the permission answer")
        try await settle()
        XCTAssertEqual(audio.permissionRequests, 1)
        XCTAssertTrue(controller.capture.isRecording)
        controller.cancelCurrentJob()
    }

    /// The real audio manager: preparing sets the category but never activates the session
    /// (other apps keep playing), and the tap then only activates it.
    func testColdPreparationSetsTheCategoryWithoutActivatingAndTheTapOnlyActivates() throws {
        let session = R102Session()
        let audio = SystemAudioManager(session: session, voiceIsolation: VoiceIsolationSettings(defaults: defaults))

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

    func testOnboardingHasTheStartSettingsAndTheWordBeforeThePractice() {
        let pages = OnboardingPage.allCases
        let permissions = pages.firstIndex(of: .permissions)!
        XCTAssertEqual(pages[permissions + 1], .preferences)
        XCTAssertEqual(pages[permissions + 2], .word)
        XCTAssertLessThan(pages.firstIndex(of: .word)!, pages.firstIndex(of: .practice)!)
        XCTAssertTrue(OnboardingPage.word.isOptional, "the Mauritz-Moment is 100 % skippable")
        XCTAssertTrue(OnboardingPage.preferences.isOptional)
        XCTAssertEqual(OnboardingFixture.word.page, .word)
        XCTAssertEqual(OnboardingFixture.wordSaved.page, .word)
        XCTAssertEqual(OnboardingFixture.preferences.page, .preferences)
    }

    // MARK: tell-mcp

    func testTheAgentSnippetMatchesWhatTellDesktopWrites() {
        let snippet = TellAgentSetup.snippet
        XCTAssertTrue(snippet.contains("claude mcp add --scope user tell -- tell-mcp"))
        XCTAssertTrue(snippet.contains("codex mcp add tell -- tell-mcp"))
        // `MCPClient.jsonSnippet` (TellCore/TellMCP): sorted keys, no escaped slashes.
        XCTAssertTrue(snippet.contains(#"{"mcpServers":{"tell":{"args":[],"command":"tell-mcp"}}}"#))
        XCTAssertFalse(snippet.lowercased().contains("token"), "no token, no port: stdio only")
        XCTAssertEqual(TellAgentSetup.tools.count, 4)
    }
}
