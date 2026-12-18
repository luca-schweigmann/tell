import AppIntents
import SwiftUI
import WidgetKit

/// Lock-Screen, Control Center, and Action Button control for Tell Meetings:
/// - Move 37 (Primary): When Warm Session is armed, promotes the 60 s RAM pre-roll in 0 ms.
/// - Direct Move (Fallback): When cold, invokes `StartMeetingIntent` (`AudioRecordingIntent`)
///   directly in the background.
@available(iOS 18.0, *)
struct TellMeetingControl: ControlWidget {
    static let kind = "app.usetell.Tell.control.meeting"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: StartMeetingIntent()) {
                Label("Meeting", systemImage: "record.circle.fill")
                Text("Tell")
            }
        }
        .displayName("Record meeting")
        .description("Starts a Tell meeting recording with one tap, including from the Lock Screen.")
    }
}
