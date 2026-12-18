import AVFAudio
import Speech
import UIKit
import XCTest
@testable import Tell

@MainActor
final class FakeAudioCapture: ActiveAudioCapture {
    let url: URL
    private(set) var readinessChecks = 0
    private var recording = true
    var isRecording: Bool {
        get { readinessChecks += 1; return recording }
        set { recording = newValue }
    }
    var currentTime: TimeInterval
    var power: Float = 0.6

    init(url: URL, initialDuration: TimeInterval = 1.2) {
        self.url = url
        self.currentTime = initialDuration
        FileManager.default.createFile(atPath: url.path, contents: Data("wav".utf8))
    }

    func normalizedPowerLevel() -> Float {
        power
    }

    func stop() {
        isRecording = false
    }
}

@MainActor
final class FakeAudioManager: AudioManaging {
    var isKeepaliveRunning = false
    var hasRecordPermission = false
    var permissionGranted = true
    var permissionRequests = 0
    var holdsPermission = false
    private var permissionWaiters: [CheckedContinuation<Bool, Never>] = []

    func answerPermission() {
        let waiters = permissionWaiters
        permissionWaiters.removeAll()
        waiters.forEach { $0.resume(returning: permissionGranted) }
    }
    var onBeginCapture: (() -> Void)?
    var keepaliveShouldThrow = false
    var keepaliveError: Error = CocoaError(.coderInvalidValue)
    var nextCaptureDuration: TimeInterval = 1.4
    var nextCaptureIsRecording = true
    /// A microphone that doesn't start, as in the simulator: the recorder fails in `record`.
    var captureShouldThrow = false
    var deactivateCount = 0
    var createdCaptures: [FakeAudioCapture] = []
    var keepaliveStarts = 0
    /// The Settings › Microphone choice each capture was asked to record from.
    var captureMicrophones: [MicrophoneChoice] = []

    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?

    func requestPermission() async -> Bool {
        permissionRequests += 1
        if holdsPermission {
            return await withCheckedContinuation { permissionWaiters.append($0) }
        }
        return permissionGranted
    }

    func startKeepalive() throws {
        keepaliveStarts += 1
        if keepaliveShouldThrow {
            isKeepaliveRunning = false
            throw keepaliveError
        }
        isKeepaliveRunning = true
    }

    func stopKeepalive() {
        isKeepaliveRunning = false
    }

    func deactivateSession() {
        isKeepaliveRunning = false
        deactivateCount += 1
    }

    func beginCapture(
        at url: URL,
        maxDuration: TimeInterval,
        microphone: MicrophoneChoice
    ) throws -> any ActiveAudioCapture {
        onBeginCapture?()
        captureMicrophones.append(microphone)
        isKeepaliveRunning = false
        if captureShouldThrow {
            throw CocoaError(.fileWriteUnknown)
        }
        let capture = FakeAudioCapture(url: url, initialDuration: nextCaptureDuration)
        capture.isRecording = nextCaptureIsRecording
        createdCaptures.append(capture)
        return capture
    }
}

/// A preparation that never answers, as Speech or its asset store not answering.
actor SilentTranscriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .appleSpeech
    let languageName = "English"
    nonisolated let cancelled = XCTestExpectation(description: "Preparation cancelled")
    private(set) var preparationCancelled = false

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {
        do {
            try await waitForCancellation()
        } catch {
            preparationCancelled = true
            cancelled.fulfill()
            throw error
        }
    }

    func transcribe(_ audioURL: URL) async throws -> String { "" }
}

actor ControlledTranscriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .appleSpeech
    nonisolated let displayName = "Controlled Speech"
    let languageName = "English"

    private var preparation: AsyncStream<Void>?
    func holdPreparation() -> AsyncStream<Void>.Continuation {
        let (events, gate) = AsyncStream<Void>.makeStream()
        preparation = events
        return gate
    }

    nonisolated let suspended = XCTestExpectation(description: "Transcription suspended")
    private var gate: CheckedContinuation<String, Error>?
    private var pendingResume: String?
    private var cannedOutput = "ship the build"
    private var suspendNext = false
    private var nextError: Error?

    func failNext(with error: Error) {
        nextError = error
    }

    func armSuspension() {
        suspendNext = true
        pendingResume = nil
    }

    func setCannedOutput(_ text: String) {
        cannedOutput = text
    }

    func resumeSuspended(with text: String) {
        if let continuation = gate {
            gate = nil
            continuation.resume(returning: text)
        } else {
            pendingResume = text
        }
    }

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {
        if let preparation {
            for await _ in preparation {}
            try Task.checkCancellation()
        }
        progressHandler(ModelPreparationProgress(fractionCompleted: 1, detail: "Ready"))
    }

    func transcribe(_ audioURL: URL) async throws -> String {
        if let error = nextError {
            nextError = nil
            throw error
        }
        if suspendNext {
            suspendNext = false
            if let early = pendingResume {
                pendingResume = nil
                return early
            }
            return try await withCheckedThrowingContinuation { continuation in
                gate = continuation
                suspended.fulfill()
            }
        }
        return cannedOutput
    }

    func transcribe(_ audioURL: URL, vocabulary: [String]) async throws -> String {
        return try await transcribe(audioURL)
    }
}

/// A transcriber whose model can't be got ready, such as a language Apple Speech can't install.
actor UnpreparableTranscriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .appleSpeech
    let languageName = "Russian"
    let error: Error

    init(error: Error) {
        self.error = error
    }

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {
        throw error
    }

    func transcribe(_ audioURL: URL) async throws -> String {
        throw error
    }
}

@MainActor
class DictationControllerTestCase: XCTestCase {
    var suiteName = ""
    var defaults: UserDefaults!
    private var appGroup: AppGroupPin?

    override func setUp() async throws {
        suiteName = "hex.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        appGroup = try AppGroupPin()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        appGroup?.restore()
        appGroup = nil
    }
}

/// The App Group as a fresh install has it, for one test, and back as it was afterwards.
/// The controller, the pipeline and the keyboard view read their switches there themselves
/// (`CleanupTaggerSettings`, `FullKeyboardSettings`, `LanguageSettings`), and simulators keep it
/// between runs: a switch some earlier build or QA run turned off ("experiments.cleanupTagger",
/// "experiments.germanSpatialAutocorrect") would otherwise decide what a test sees.
nonisolated final class AppGroupPin {
    private let group: UserDefaults
    private let before: [String: Any]

    init() throws {
        group = try XCTUnwrap(UserDefaults(suiteName: KeyboardBridge.appGroup))
        before = group.persistentDomain(forName: KeyboardBridge.appGroup) ?? [:]
        group.setPersistentDomain([:], forName: KeyboardBridge.appGroup)
    }

    func restore() {
        group.setPersistentDomain(before, forName: KeyboardBridge.appGroup)
    }
}

extension DictationRecordings {
    /// Every controller in a test records into its own temporary folder: the default is the app's real one, and on an
    /// iPhone that is the person's.
    static func forTest() -> DictationRecordings {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TellTests/\(UUID().uuidString)", isDirectory: true)
        return DictationRecordings(directory: folder.appendingPathComponent("Recordings", isDirectory: true),
                                   incompleteDirectory: folder.appendingPathComponent("IncompleteDictations", isDirectory: true))
    }
}
