import AppIntents
import SwiftUI
import WidgetKit

@available(iOS 18.0, *)
struct HexDictationControl: ControlWidget {
    static let kind = "app.usetell.Tell.control.dictate"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: ToggleHexControlIntent()) {
                Label("Diktieren", systemImage: "mic.fill")
                Text("Tell")
            }
        }
        .displayName("Mit Tell diktieren")
        .description("Startet oder beendet lokales Diktieren und kopiert den Text.")
    }
}
