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
    private static let signalVermilion = TellTheme.signalVermilion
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
                        HexMarkView(size: 12, color: .white, coreColor: dotColor(for: stage))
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
                    coreColor: isRecording ? Self.signalVermilion : (isInterrupted ? Self.interruptedAmber : nil)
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
                    coreColor: isRecording ? Self.signalVermilion : (isInterrupted ? Self.interruptedAmber : nil)
                )
            }
            .keylineTint(isRecording ? Self.signalVermilion : (isInterrupted ? Self.interruptedAmber : Color.white.opacity(0.35)))
        }
    }

    private func dotColor(for stage: TellMeetingActivityAttributes.Stage) -> Color? {
        switch stage {
        case .recording:
            Self.signalVermilion
        case .interrupted, .unsaved:
            Self.interruptedAmber
        case .saved:
            Self.savedGreen
        case .warmReady, .saving:
            nil
        }
    }

    private func expandedTitle(
        for state: TellMeetingActivityAttributes.ContentState,
        stage: TellMeetingActivityAttributes.Stage
    ) -> String {
        switch stage {
        case .warmReady: "Tell · Bereit"
        case .recording: state.isLocalOnly ? "Nur auf diesem iPhone" : "Meeting"
        case .interrupted: "Unterbrochen"
        default: "Meeting"
        }
    }
}

private struct MeetingLockScreenBanner: View {
    let state: TellMeetingActivityAttributes.ContentState
    let isStale: Bool

    private static let signalVermilion = TellTheme.signalVermilion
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
                HexMarkView(
                    size: 14,
                    color: .white,
                    coreColor: stage == .unsaved ? Self.interruptedAmber : nil
                )
                Text(state.statusText)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
            } else if stage == .warmReady {
                HStack(spacing: 8) {
                    HexMarkView(size: 14, color: .white, coreColor: nil)
                    Text("Tell · Bereit")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Spacer(minLength: 8)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        HexMarkView(
                            size: 14,
                            color: .white,
                            coreColor: stage == .interrupted ? Self.interruptedAmber : Self.signalVermilion
                        )
                        if stage == .recording {
                            Text(state.startedAt, style: .timer)
                                .font(.system(size: 16, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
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

                    // The mode, never a local customer name: those stay inside the open app.
                    HStack(spacing: 6) {
                        if state.isLocalOnly {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .accessibilityHidden(true)
                        }
                        Text(TellMeetingActivityAttributes.headline(of: state, isStale: isStale))
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if state.markerCount > 0 {
                            Text(verbatim: "· " + (state.markerCount == 1 ? "1 Marker" : "\(state.markerCount) Marker"))
                                .font(.system(size: 12, weight: .medium))
                                .monospacedDigit()
                        }
                    }
                    .foregroundStyle(stage == .interrupted ? Self.interruptedAmber : Color.white.opacity(0.78))
                    .lineLimit(1)
                }

                Spacer(minLength: 6)

                HStack(spacing: 6) {
                    if stage == .interrupted {
                        MeetingResumeButton()
                    } else {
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
                            .frame(minWidth: 44, minHeight: 44)
                            .background(Color.white.opacity(0.15), in: Capsule())
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .contentShape(Rectangle())
                        .accessibilityLabel("Marker setzen")
                    }

                    Button(intent: StopMeetingIntent()) {
                        Text("Stopp")
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(Color(red: 0x0A / 255.0, green: 0x0B / 255.0, blue: 0x0D / 255.0))
                            .padding(.horizontal, 12)
                            .frame(minWidth: 44, minHeight: 44)
                            .background(Color.white.opacity(0.95), in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Meeting beenden")
                }
                .layoutPriority(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

private struct MeetingExpandedBottomControls: View {
    let state: TellMeetingActivityAttributes.ContentState
    let stage: TellMeetingActivityAttributes.Stage

    private static let signalVermilion = TellTheme.signalVermilion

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
                    Text(TellMeetingActivityAttributes.headline(of: state))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.65))
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if stage == .interrupted {
                    MeetingResumeButton()
                } else {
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
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Color.white.opacity(0.15), in: Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(Rectangle())
                }

                Button(intent: StopMeetingIntent()) {
                    Text("Stopp")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(Color(red: 0x0A / 255.0, green: 0x0B / 255.0, blue: 0x0D / 255.0))
                        .padding(.horizontal, 12)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(Color.white.opacity(0.95), in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(Rectangle())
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

/// „Fortsetzen“ on a meeting an interruption paused.
private struct MeetingResumeButton: View {
    var body: some View {
        Button(intent: ResumeMeetingIntent()) {
            HStack(spacing: 4) {
                Image(systemName: "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text("Fortsetzen")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(minWidth: 44, minHeight: 44)
            .background(Color.white.opacity(0.15), in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Aufnahme fortsetzen")
    }
}
