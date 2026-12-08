import Foundation

/// Voice isolation stays off in Tell (D-020): `.voiceChat` mode put Bluetooth headphones into
/// call quality and quietened other audio while dictating. The Labs switch is gone, and a
/// value an older build stored is ignored, so the app records in `.measurement` and the
/// keyboard asks WebKit for no voice processing.
nonisolated struct VoiceIsolationSettings {
    static let enabledKey = "experiments.voiceIsolation"

    init(defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) {}

    var isEnabled: Bool { false }
}
