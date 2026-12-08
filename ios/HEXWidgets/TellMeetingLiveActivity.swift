import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// Lock-Screen Banner & Dynamic Island Live Activity for Tell Meetings (`D-009`, `D-019 E1`):
/// - `.warmReady`: legacy fallback only (Build 20 shows Warm-Ready in `HexDictationLiveActivity`);
///   an orphaned pre-Build-20 activity renders a calm `"Tell · Bereit"` until it is cleared.
/// - `.recording` / `.interrupted`: Signal Vermilion recording dot, live duration timer, optional
///   `"+60s"` pre-roll badge, marker count, interruption notice, and interactive **Marker** / **Stopp** buttons.
struct TellMeetingLiveActivity: Widget {
    private static let signalVermilion = Color(red: 1.0, green: 0x3B / 255.0, blue: 0x30 / 255.0)
    private static let interruptedAmber = Color(red: 1.0, green: 0x9F / 255.0, blue: 0x0A / 255.0)
    private static let savedGreen = Color(red: 0x34 / 255.0, green: 0xC7 / 255.0, blue: 0x59 / 255.0)
    private static let bannerBackground = Color(red: 0x11 / 255.0, green: 0x13 / 255.0, blue: 0x16 / 255.0)

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TellMeetingActivityAttributes.self) { context in
            MeetingLockScreenBanner(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(Self.bannerBackground)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let stage = TellMeetingActivityAttributes.displayStage(of: context.state, isStale: context.isStale)
            let isRecording = stage == .recording
            let isWarm = stage == .warmReady
            let isInterrupted = stage == .interrupted

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(dotColor(for: stage))
                            .frame(width: 8, height: 8)
                        Text(expandedTitle(for: context.state, stage: stage))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(.leading, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    HStack(spacing: 6) {
                        if isRecording {
                            if context.state.includedPreRollSeconds > 0 {
                                Text("+\(context.state.includedPreRollSeconds)s")
                                    .font(.system(size: 11, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(Color.white.opacity(0.85))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.white.opacity(0.14), in: Capsule())
                            }
                            Text(context.state.startedAt, style: .timer)
                                .font(.system(size: 13, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .frame(minWidth: 38, alignment: .trailing)
                        } else if isWarm, let expires = context.state.warmExpiresAt {
                            Text(timerInterval: Date.now...max(Date.now, expires), countsDown: true)
                                .font(.system(size: 13, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(Color.white.opacity(0.75))
                        } else if isInterrupted {
                            Text("Pausiert")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Self.interruptedAmber)
                        }
                    }
                    .padding(.trailing, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    MeetingExpandedBottomControls(state: context.state, stage: stage)
                }
            } compactLeading: {
                HexMarkView(
                    size: 16,
                    color: .white,
                    coreColor: isRecording ? Self.signalVermilion : ((isInterrupted || isWarm) ? Self.interruptedAmber : nil)
                )
                .padding(.leading, 3)
            } compactTrailing: {
                if isRecording {
                    Text(context.state.startedAt, style: .timer)
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color(red: 0.96, green: 0.94, blue: 0.89))
                        .frame(maxWidth: 48, alignment: .trailing)
                        .padding(.trailing, 3)
                } else if isWarm, let expires = context.state.warmExpiresAt {
                    Text(timerInterval: Date.now...max(Date.now, expires), countsDown: true)
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.white.opacity(0.8))
                        .frame(maxWidth: 44, alignment: .trailing)
                        .padding(.trailing, 3)
                } else if isInterrupted {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Self.interruptedAmber)
                        .padding(.trailing, 4)
                } else if stage == .saving {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.7))
                        .padding(.trailing, 4)
                } else if stage == .unsaved {
                    Image(systemName: "exclamationmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Self.interruptedAmber)
                        .padding(.trailing, 4)
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Self.savedGreen)
                        .padding(.trailing, 4)
                }
            } minimal: {
                HexMarkView(
                    size: 15,
                    color: .white,
                    coreColor: isRecording ? Self.signalVermilion : ((isInterrupted || isWarm) ? Self.interruptedAmber : nil)
                )
            }
            .keylineTint(isRecording ? Self.signalVermilion : (isInterrupted ? Self.interruptedAmber : Color.white.opacity(0.35)))
        }
    }

    private func dotColor(for stage: TellMeetingActivityAttributes.Stage) -> Color {
        switch stage {
        case .recording:
            Self.signalVermilion
        case .warmReady, .interrupted:
            Self.interruptedAmber
        case .saving:
            Color.white.opacity(0.6)
        case .unsaved:
            Self.interruptedAmber
        case .saved:
            Self.savedGreen
        }
    }

    private func expandedTitle(
        for state: TellMeetingActivityAttributes.ContentState,
        stage: TellMeetingActivityAttributes.Stage
    ) -> String {
        if stage == .warmReady {
            return "Tell · Bereit"
        }
        if state.isLocalOnly {
            let label = state.localLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return label.isEmpty ? "Lokal" : "Lokal · \(label)"
        }
        return "Meeting"
    }
}

private struct MeetingLockScreenBanner: View {
    let state: TellMeetingActivityAttributes.ContentState
    let isStale: Bool

    private static let signalVermilion = Color(red: 1.0, green: 0x3B / 255.0, blue: 0x30 / 255.0)
    private static let interruptedAmber = Color(red: 1.0, green: 0x9F / 255.0, blue: 0x0A / 255.0)
    private static let savedGreen = Color(red: 0x34 / 255.0, green: 0xC7 / 255.0, blue: 0x59 / 255.0)

    private var stage: TellMeetingActivityAttributes.Stage {
        TellMeetingActivityAttributes.displayStage(of: state, isStale: isStale)
    }

    var body: some View {
        HStack(spacing: 12) {
            if stage == .saved {
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Self.savedGreen)
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.12), in: Circle())
                Text("Meeting gesichert")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 4)
            } else if stage == .saving || stage == .unsaved {
                // Build 21: never "gesichert" before the meeting is committed.
                Circle()
                    .fill(stage == .unsaved ? Self.interruptedAmber : Color.white.opacity(0.6))
                    .frame(width: 8, height: 8)
                Text(state.statusText)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
            } else if stage == .warmReady {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Self.interruptedAmber)
                        .frame(width: 8, height: 8)
                    Text("Tell · Bereit")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Spacer(minLength: 8)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(stage == .interrupted ? Self.interruptedAmber : Self.signalVermilion)
                            .frame(width: 8, height: 8)

                        if stage == .recording {
                            Text(state.startedAt, style: .timer)
                                .font(.system(size: 16, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                        } else {
                            Text("Unterbrochen")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Self.interruptedAmber)
                        }

                        if state.includedPreRollSeconds > 0 {
                            Text("+\(state.includedPreRollSeconds)s")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(Color.white.opacity(0.88))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.14), in: Capsule())
                        }
                    }

                    HStack(spacing: 6) {
                        if state.isLocalOnly {
                            Label(localDisplayLabel, systemImage: "lock.fill")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.72))
                        }
                        if state.markerCount > 0 {
                            Text(state.markerCount == 1 ? "1 Marker" : "\(state.markerCount) Marker")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(Color.white.opacity(0.72))
                        } else if stage == .interrupted {
                            Text("Aufnahme pausiert")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.68))
                        } else if !state.isLocalOnly {
                            Text("Tell · Lokal gesichert")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.6))
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                        }
                    }
                    .lineLimit(1)
                }

                Spacer(minLength: 6)

                HStack(spacing: 6) {
                    Button(intent: AddMeetingMarkerIntent()) {
                        HStack(spacing: 4) {
                            Image(systemName: "bookmark.fill")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Marker")
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .background(Color.white.opacity(0.15), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("Marker setzen")

                    Button(intent: StopMeetingIntent()) {
                        Text("Stopp")
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(Color(red: 0x0A / 255.0, green: 0x0B / 255.0, blue: 0x0D / 255.0))
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                            .background(Color.white.opacity(0.95), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("Meeting beenden")
                }
                .layoutPriority(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var localDisplayLabel: String {
        let label = state.localLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return label.isEmpty ? "Lokal" : "Lokal · \(label)"
    }
}

private struct MeetingExpandedBottomControls: View {
    let state: TellMeetingActivityAttributes.ContentState
    let stage: TellMeetingActivityAttributes.Stage

    private static let signalVermilion = Color(red: 1.0, green: 0x3B / 255.0, blue: 0x30 / 255.0)

    var body: some View {
        HStack(spacing: 8) {
            if stage == .warmReady {
                Text("Tell · Bereit")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.65))
                Spacer()
            } else if stage == .recording || stage == .interrupted {
                if state.markerCount > 0 {
                    Text(state.markerCount == 1 ? "1 Marker" : "\(state.markerCount) Marker")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Color.white.opacity(0.72))
                } else {
                    Text(stage == .interrupted ? "Aufnahme pausiert" : "Lokal gesichert")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.65))
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Button(intent: AddMeetingMarkerIntent()) {
                    HStack(spacing: 4) {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Marker")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(Color.white.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)

                Button(intent: StopMeetingIntent()) {
                    Text("Stopp")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(Color(red: 0x0A / 255.0, green: 0x0B / 255.0, blue: 0x0D / 255.0))
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .background(Color.white.opacity(0.95), in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            } else {
                Text(stage == .saved ? "Meeting gesichert" : state.statusText)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer()
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 4)
    }
}
