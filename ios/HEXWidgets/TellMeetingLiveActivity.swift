import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

private let warning = Color(red: 1, green: 0.68, blue: 0.16)
private let success = Color(red: 0.19, green: 0.82, blue: 0.35)

private extension TellMeetingActivityAttributes.ContentState {
    var needsAttention: Bool {
        stage == .interrupted || stage == .unsaved || signal != nil
    }

    var tint: Color {
        switch stage {
        case .recording: signal == nil ? TellTheme.signalVermilion : warning
        case .interrupted, .unsaved: warning
        case .saved: success
        case .paused, .saving, .warmReady: .white
        }
    }

    var symbol: String? {
        switch stage {
        case .warmReady: nil
        case .recording:
            switch signal {
            case "Kein Ton": "exclamationmark.triangle.fill"
            case "Sehr leise": "speaker.wave.1.fill"
            default: nil
            }
        case .interrupted, .paused: "pause.fill"
        case .saving: "ellipsis"
        case .unsaved: "exclamationmark.triangle.fill"
        case .saved: "checkmark"
        }
    }
}

struct TellMeetingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TellMeetingActivityAttributes.self) { context in
            MeetingLockScreenBanner(state: context.state)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .activityBackgroundTint(Color(red: 0.067, green: 0.075, blue: 0.086))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    MeetingLockScreenBanner(state: state)
                        .padding(.horizontal, 6)
                        .padding(.top, 4)
                }
            } compactLeading: {
                MeetingGlyph(state: state)
                    .padding(.leading, 3)
            } compactTrailing: {
                if state.stage == .recording || state.stage == .paused {
                    MeetingTimer(state: state)
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: 58, alignment: .trailing)
                        .padding(.trailing, 3)
                } else if state.stage == .warmReady, let expires = state.warmExpiresAt {
                    Text(timerInterval: Date.now...max(Date.now, expires), countsDown: true)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(maxWidth: 44, alignment: .trailing)
                } else {
                    HexMarkView(size: 15, color: .white, coreColor: nil)
                        .accessibilityHidden(true)
                }
            } minimal: {
                MeetingGlyph(state: state)
            }
            .keylineTint(state.tint)
        }
    }
}

private struct MeetingGlyph: View {
    let state: TellMeetingActivityAttributes.ContentState

    var body: some View {
        Group {
            if let symbol = state.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(state.tint)
            } else {
                HexMarkView(size: 16, color: .white, coreColor: state.stage == .recording ? state.tint : nil)
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.title)
    }
}

private struct MeetingTimer: View {
    let state: TellMeetingActivityAttributes.ContentState

    var body: some View {
        Text(timerInterval: state.startedAt...Date.distantFuture, pauseTime: state.pausedAt, countsDown: false)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .foregroundStyle(.white.opacity(state.stage == .paused ? 0.7 : 1))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
    }
}

private struct MeetingLockScreenBanner: View {
    let state: TellMeetingActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                MeetingGlyph(state: state)
                    .accessibilityHidden(true)
                Text(state.title)
                    .foregroundStyle(state.needsAttention ? warning : .white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                if state.stage == .recording || state.stage == .paused {
                    if state.includedPreRollSeconds > 0 {
                        Text("+\(state.includedPreRollSeconds)s")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    MeetingTimer(state: state)
                        .frame(maxWidth: 88, alignment: .trailing)
                }
            }
            .font(.subheadline.weight(.semibold))

            if [.recording, .interrupted, .paused].contains(state.stage) {
                HStack(spacing: 8) {
                    if state.isLocalOnly {
                        HStack(spacing: 5) {
                            Image(systemName: "lock.fill").accessibilityHidden(true)
                            Text("Nur auf diesem iPhone")
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text("Standard")
                    }
                    Spacer(minLength: 0)
                    MeetingControls(isRecording: state.stage == .recording, markers: state.markerCount)
                        .layoutPriority(1)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
            } else if state.stage == .unsaved {
                Text("Tell öffnen, um die Aufnahme zu sichern.")
                    .font(.footnote)
                    .foregroundStyle(.white)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
}

private struct MeetingControls: View {
    let isRecording: Bool
    let markers: Int

    var body: some View {
        HStack(spacing: 8) {
            if isRecording {
                Button(intent: AddMeetingMarkerIntent()) {
                    Label {
                        if markers > 0 {
                            Text("\(markers)").monospacedDigit()
                        } else {
                            Text("Marker")
                        }
                    } icon: {
                        Image(systemName: "bookmark.fill")
                    }
                }
                .accessibilityLabel("Marker setzen")
                .accessibilityValue("\(markers) Marker")
                Button(intent: PauseMeetingIntent()) {
                    Image(systemName: "pause.fill")
                }
                .accessibilityLabel("Aufnahme pausieren")
            } else {
                Button(intent: ResumeMeetingIntent()) {
                    Label("Weiter", systemImage: "play.fill")
                }
                .accessibilityLabel("Aufnahme fortsetzen")
            }
            Button(intent: StopMeetingIntent()) {
                Text("Stopp")
            }
            .buttonStyle(MeetingButtonStyle(primary: true))
            .accessibilityLabel("Meeting beenden")
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(MeetingButtonStyle(primary: false))
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct MeetingButtonStyle: ButtonStyle {
    let primary: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(primary ? Color.black : .white)
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 44)
            .background(.white.opacity(primary ? 0.95 : 0.16), in: Capsule())
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}
