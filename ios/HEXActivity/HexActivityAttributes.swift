import ActivityKit
import AppIntents
import Foundation

nonisolated struct HexDictationActivityAttributes: ActivityAttributes {
    nonisolated enum Stage: String, Codable, Hashable, Sendable {
        case recording
        case transcribing
        case copied
        /// Build 37 D1: a warm dictation finished while the keyboard was hidden — the text is
        /// ready for the keyboard's 1-tap chip; shown briefly before returning to `.warmReady`.
        case readyToPaste
        /// Warm session (Build 20): Tell stays ready with music playing, 1-tap "Aus".
        case warmReady
    }

    nonisolated struct ContentState: Codable, Hashable, Sendable {
        var stage: Stage
        var startedAt: Date
        var subtitle: String
        /// When the warm session ends on its own; `nil` for Fokus or any other stage.
        var expiresAt: Date? = nil

        /// The stage the Lock Screen and Dynamic Island show. Staleness never changes it: a
        /// recording or transcription that went stale still reads as that (never „Kopiert“,
        /// which only `.copied` shows), and Warm-Ready stays Warm-Ready.
        func displayedStage(isStale: Bool) -> Stage {
            stage
        }

        /// Whether the recording's controls (Abbrechen, Fertig) and timer show.
        func showsRecordingControls(isStale: Bool) -> Bool {
            displayedStage(isStale: isStale) == .recording
        }

        /// Whether „Kopiert“ shows: only once the text really was copied.
        func showsCopied(isStale: Bool) -> Bool {
            displayedStage(isStale: isStale) == .copied
        }

        /// Whether the completion banner „Fertig · Tastatur öffnen“ shows for a warm dictation
        /// that finished with the keyboard hidden.
        func showsReadyToPaste(isStale: Bool) -> Bool {
            displayedStage(isStale: isStale) == .readyToPaste
        }
    }

    var sessionID: String
}

nonisolated enum HexSystemCommand: String, Codable, Sendable {
    case toggleDictation
    case stopDictation
    case cancelDictation
    case warmSession
    case endWarmSession
}

/// Bridges Live Activity and Control Center intents back into the main app's controller.
actor HexSystemCommandBus {
    static let shared = HexSystemCommandBus()

    private var handler: (@MainActor @Sendable (HexSystemCommand) async -> String?)?

    func register(_ handler: @escaping @MainActor @Sendable (HexSystemCommand) async -> String?) {
        self.handler = handler
    }

    /// An intent that launched Tell in the background can arrive before the app registered
    /// its handler (`HEXMobileApp.init`): it waits up to `registrationWait` for it.
    static let registrationWait: Duration = .seconds(2)

    @discardableResult
    func dispatch(_ command: HexSystemCommand) async -> String? {
        try? await send(command)
    }

    /// Like `dispatch`, but throws `tellNotReady` when Tell never answered, so an intent can say so
    /// instead of returning nothing. `nil` is the command's own answer (nothing to return, or it could not start).
    func send(_ command: HexSystemCommand) async throws -> String? {
        let deadline = ContinuousClock.now + Self.registrationWait
        while handler == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard let handler else { throw HexSystemCommandError.tellNotReady }
        return await handler(command)
    }
}

/// What an Action Button, Control Center or Shortcuts intent tells the person when it can't do its job.
nonisolated enum HexSystemCommandError: Error, Equatable, CustomLocalizedStringResourceConvertible {
    /// Tell did not answer in time (launched in the background and not ready yet).
    case tellNotReady
    /// Dictation could not start: busy, no microphone access, or the model failed.
    case dictationDidNotStart
    /// The ready mode could not start.
    case warmSessionDidNotStart

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .tellNotReady:
            "Tell hat nicht rechtzeitig geantwortet. Öffne Tell einmal und versuche es dann noch einmal."
        case .dictationDidNotStart:
            "Das Diktat konnte nicht starten. Öffne Tell, dort steht, was fehlt."
        case .warmSessionDidNotStart:
            "Tell konnte sich nicht bereit halten. Öffne Tell, dort steht, was fehlt."
        }
    }
}

nonisolated struct StopHexDictationIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Diktat beenden"
    static let description = IntentDescription("Stoppt die Aufnahme, transkribiert lokal und kopiert den Text.")
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        _ = try await HexSystemCommandBus.shared.send(.stopDictation)
        return .result()
    }
}

nonisolated struct CancelHexDictationIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Diktat abbrechen"
    static let description = IntentDescription("Verwirft die Aufnahme.")
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        _ = try await HexSystemCommandBus.shared.send(.cancelDictation)
        return .result()
    }
}

nonisolated struct EndWarmSessionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Bereitschaft beenden"
    static let description = IntentDescription("Beendet die Mikrofon-Bereitschaft von Tell sofort.")
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        _ = try await HexSystemCommandBus.shared.send(.endWarmSession)
        return .result()
    }
}
