import AppIntents
import Foundation

/// Action Button, Back Tap, Siri, and Shortcuts entry point.
/// Conforms to `AudioRecordingIntent` + `LiveActivityIntent` so iOS permits
/// starting or stopping background microphone dictation with a Live Activity.
nonisolated struct DictateWithHexIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Mit Tell diktieren"
    static let description = IntentDescription(
        "Einmal drücken zum Aufnehmen, erneut drücken zum lokalen Transkribieren und Kopieren."
    )

    @available(iOS 26.0, *) static let supportedModes: IntentModes = .background

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let output = try await HexSystemCommandBus.shared.send(.toggleDictation) else {
            throw HexSystemCommandError.dictationDidNotStart
        }
        return .result(value: output)
    }
}

nonisolated struct HexShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: DictateWithHexIntent(),
            phrases: [
                "Mit \(.applicationName) diktieren",
                "\(.applicationName) Diktat starten",
            ],
            shortTitle: "Diktieren",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: WarmHexKeyboardIntent(),
            phrases: [
                "\(.applicationName) bereit halten",
                "\(.applicationName) für Diktate bereit halten",
                "\(.applicationName) Mikrofon bereit halten",
            ],
            shortTitle: "Bereit",
            systemImageName: "waveform.badge.mic"
        )
        AppShortcut(
            intent: StartMeetingIntent(),
            phrases: [
                "\(.applicationName) Meeting aufnehmen",
                "\(.applicationName) Meeting starten",
            ],
            shortTitle: "Meeting",
            systemImageName: "record.circle"
        )
    }
}
