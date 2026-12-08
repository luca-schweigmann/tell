import AppIntents
import SwiftUI
import WidgetKit

/// Control Center, Lock Screen and Action Button control: „Bereit“ opens a warm session
/// (`WarmHexKeyboardIntent`) in the background, or gives a running one its full time again.
@available(iOS 18.0, *)
struct TellWarmControl: ControlWidget {
    static let kind = "app.usetell.Tell.control.warm"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: WarmHexKeyboardIntent()) {
                Label("Bereit", systemImage: "waveform.badge.mic")
                Text("Tell")
            }
        }
        .displayName("Tell bereit halten")
        .description("Hält das Mikrofon für die gewählte Dauer bereit.")
    }
}
