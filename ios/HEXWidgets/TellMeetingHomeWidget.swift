import AppIntents
import SwiftUI
import WidgetKit

/// Home-Screen- und Lock-Screen-Widget für Tell Meetings: ein Tippen startet die Aufnahme.
/// Der Button ruft `RecordMeetingIntent` auf: ein reiner Start-Befehl (`.startMeeting`). Läuft
/// schon ein Meeting, stoppt das Widget es nie, sondern öffnet Tell beim laufenden Meeting.
@available(iOS 18.0, *)
struct TellMeetingHomeWidget: Widget {
    static let kind = "app.usetell.Tell.widget.meeting"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: TellMeetingHomeProvider()) { _ in
            TellMeetingHomeWidgetView()
        }
        .configurationDisplayName("Record meeting")
        .description("Starts a Tell meeting recording with one tap from the Home Screen.")
        .supportedFamilies([.systemSmall, .accessoryCircular])
    }
}

/// Der Inhalt ist statisch; es gibt nichts zu aktualisieren.
struct TellMeetingHomeEntry: TimelineEntry {
    let date: Date
}

struct TellMeetingHomeProvider: TimelineProvider {
    func placeholder(in context: Context) -> TellMeetingHomeEntry {
        TellMeetingHomeEntry(date: .now)
    }

    func getSnapshot(in context: Context, completion: @escaping (TellMeetingHomeEntry) -> Void) {
        completion(TellMeetingHomeEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TellMeetingHomeEntry>) -> Void) {
        completion(Timeline(entries: [TellMeetingHomeEntry(date: .now)], policy: .never))
    }
}

@available(iOS 18.0, *)
private struct TellMeetingHomeWidgetView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular:
            Button(intent: RecordMeetingIntent()) {
                TellMarkView(size: 26, color: .primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Record meeting")
            .containerBackground(for: .widget) { AccessoryWidgetBackground() }
        default:
            VStack(alignment: .leading, spacing: 0) {
                TellMarkView(size: 34, color: .primary)
                    .accessibilityHidden(true)

                Spacer(minLength: 8)

                Text("Meeting")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Button(intent: RecordMeetingIntent()) {
                    Text("Record")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 44)
                        .background(TellTheme.signalVermilionFill, in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
                .contentShape(Rectangle())
                .accessibilityLabel("Record meeting")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .containerBackground(.fill.tertiary, for: .widget)
        }
    }
}
