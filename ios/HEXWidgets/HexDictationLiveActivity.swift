import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// Calm warm amber for Warm-Ready: Tell stays ready, nothing is being recorded.
private let warmAmber = Color(red: 1.0, green: 0x9F / 255.0, blue: 0x0A / 255.0)
private let recordingRed = Color(red: 1.0, green: 0x3B / 255.0, blue: 0x30 / 255.0)

struct HexDictationLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: HexDictationActivityAttributes.self) { context in
            LockScreenBanner(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(Color(red: 0x11 / 255.0, green: 0x13 / 255.0, blue: 0x16 / 255.0))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let stage = context.state.displayedStage(isStale: context.isStale)
            let isRecording = stage == .recording
            let isCooling = stage == .transcribing
            let isWarm = stage == .warmReady
            let markCore: Color? = isRecording ? recordingRed : (isWarm ? warmAmber : nil)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    LockScreenBanner(state: context.state, isStale: context.isStale)
                }
            } compactLeading: {
                HexMarkView(size: 16, color: .white, coreColor: markCore)
                    .padding(.leading, 3)
            } compactTrailing: {
                if isRecording {
                    Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color(red: 0.96, green: 0.94, blue: 0.89))
                        .frame(maxWidth: 44, alignment: .trailing)
                        .padding(.trailing, 3)
                } else if isWarm {
                    if let expires = context.state.expiresAt {
                        Text(timerInterval: Date.now...max(Date.now, expires), countsDown: true)
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(Color.white.opacity(0.8))
                            .frame(maxWidth: 44, alignment: .trailing)
                            .padding(.trailing, 3)
                    } else {
                        Image(systemName: "waveform")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(warmAmber)
                            .padding(.trailing, 4)
                    }
                } else {
                    Image(systemName: isCooling ? "ellipsis" : "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isCooling ? Color(red: 0.78, green: 0.86, blue: 0.97) : .white)
                        .padding(.trailing, 4)
                }
            } minimal: {
                HexMarkView(size: 15, color: .white, coreColor: markCore)
            }
            .keylineTint(isRecording ? recordingRed : (isWarm ? warmAmber : Color(red: 0.78, green: 0.86, blue: 0.97)))
        }
    }
}

private struct LockScreenBanner: View {
    let state: HexDictationActivityAttributes.ContentState
    let isStale: Bool

    /// Staleness never turns a recording or transcription into „Kopiert“ (`displayedStage`).
    private var activeStage: HexDictationActivityAttributes.Stage {
        state.displayedStage(isStale: isStale)
    }

    var body: some View {
        if activeStage == .warmReady {
            WarmReadyBanner(expiresAt: state.expiresAt)
        } else if activeStage == .readyToPaste {
            ReadyToPasteBanner()
        } else {
            dictationBody
        }
    }

    private var dictationBody: some View {
        HStack(spacing: 12) {
            if state.showsCopied(isStale: isStale) {
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color(red: 0x34 / 255.0, green: 0xC7 / 255.0, blue: 0x59 / 255.0))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.12), in: Circle())
                Text("Kopiert")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            } else {
                HexMarkView(
                    size: 20,
                    color: .white,
                    coreColor: activeStage == .recording ? recordingRed : nil
                )

                HexDotMatrixBadge(
                    columns: activeStage == .recording ? 21 : 17,
                    rows: 7,
                    pitch: 2.4,
                    cooling: activeStage == .transcribing
                )

                if activeStage == .recording {
                    Text(timerInterval: state.startedAt...Date.distantFuture, countsDown: false)
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.white.opacity(0.65))
                }
            }

            Spacer(minLength: 8)

            if state.showsRecordingControls(isStale: isStale) {
                HStack(spacing: 6) {
                    Button(intent: CancelHexDictationIntent()) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.7))
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Abbrechen")

                    Button(intent: StopHexDictationIntent()) {
                        Text("Fertig")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(red: 0x0A / 255.0, green: 0x0B / 255.0, blue: 0x0D / 255.0))
                            .padding(.horizontal, 14)
                            .frame(height: 34)
                            .background(Color.white.opacity(0.95), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Diktat beenden")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

/// A warm dictation finished while the keyboard was hidden: the text waits in the
/// keyboard's 1-tap chip. Shown for ~3 s before returning to Warm-Ready.
private struct ReadyToPasteBanner: View {
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Color(red: 0x34 / 255.0, green: 0xC7 / 255.0, blue: 0x59 / 255.0))
                .frame(width: 28, height: 28)
                .background(Color.white.opacity(0.12), in: Circle())
            Text("Fertig · Tastatur öffnen")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

/// Warm session: Tell stays ready and music keeps playing; one tap on "Aus" ends it.
private struct WarmReadyBanner: View {
    let expiresAt: Date?

    var body: some View {
        HStack(spacing: 12) {
            HexMarkView(size: 20, color: .white, coreColor: warmAmber)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Tell · Bereit")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                    if let expiresAt {
                        Text(timerInterval: Date.now...max(Date.now, expiresAt), countsDown: true)
                            .font(.system(size: 13, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(Color.white.opacity(0.68))
                            .frame(maxWidth: 52, alignment: .leading)
                    }
                }
                Text("Musik bleibt an")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.68))
            }
            .lineLimit(1)

            Spacer(minLength: 8)

            Button(intent: EndWarmSessionIntent()) {
                Text("Aus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 34)
                    .background(Color.white.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Bereitschaft beenden")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
