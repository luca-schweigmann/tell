import AppIntents
import Foundation

/// Shared between TellIOS and TellWidgets so Control Center, Lock Screen, and Action Button
/// controls can start or finish dictation in Tell. `AudioRecordingIntent` + `LiveActivityIntent`
/// let iOS start the microphone from the background, and `.background` keeps Control Center's
/// dictate button from needlessly pulling Tell to the front (like `DictateWithHexIntent`).
@available(iOS 18.0, *)
nonisolated struct ToggleHexControlIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Mit Tell diktieren"
    static let description = IntentDescription("Startet oder beendet lokales Diktieren und kopiert den Text.")
    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .background
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        guard try await HexSystemCommandBus.shared.send(.toggleDictation) != nil else {
            throw HexSystemCommandError.dictationDidNotStart
        }
        return .result()
    }
}

/// „Tell bereit halten“: opens a short, manual warm session (for the selected duration)
/// from Control Center or before a meeting without bringing Tell to the front: `AudioRecordingIntent`
/// lets iOS start the microphone from the background, and the Live Activity shows the countdown.
/// Never auto-triggered on AirPods/CarPlay (D-020).
@available(iOS 18.0, *)
nonisolated struct WarmHexKeyboardIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Tell bereit halten"
    static let description = IntentDescription(
        "Hält Tell für die gewählte Dauer bereit, z. B. für mehrere Diktate am Stück."
    )
    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .background
    /// Available for Back Tap, Action Button and Shortcuts automations.
    static let isDiscoverable = true
    /// Background readiness only: never bring Tell to the foreground.
    static var openAppWhenRun: Bool { false }

    init() {}

    func perform() async throws -> some IntentResult {
        guard try await HexSystemCommandBus.shared.send(.warmSession) != nil else {
            throw HexSystemCommandError.warmSessionDidNotStart
        }
        return .result()
    }
}
