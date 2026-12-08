import SwiftUI
import UIKit

/// Tab 1 (`Verlauf`): Tell's bespoke `TellVoiceWaveSwiftUI` dictation stage bar + live transcript at the top,
/// followed by Tell's chronological day-grouped dictation history (keyboard spool + app + Mac)
/// with 1-tap Copy & Share and a quiet gear icon opening the Settings sheet.
struct TellVerlaufView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Bindable var dictation: DictationController
    @Bindable var companion: TellCompanionStore
    var setupMonitor: KeyboardSetupMonitor
    var keyboardSpeech: KeyboardSpeechPreparation
    let onOpenSetup: () -> Void
    let onOpenSettings: (SettingsPage?) -> Void

    @State private var copiedEntryID: String?
    @State private var confirmsDiscardingRecordings = false
    @State private var deleteFailed = false
    @AppStorage("tell.warmOrangeDotHintSeen") private var warmOrangeDotHintSeen = false

    private var stageMode: TellStageMode { TellStageMode(dictation.phase) }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical) {
                // Lazy: Verlauf keeps up to 5,000 dictations; only the rows on screen are built.
                LazyVStack(alignment: .leading, spacing: 16) {
                    // Own views: the 1-second recording and readiness ticks redraw only these, never the list below.
                    TellVerlaufStatusPillBar(
                        dictation: dictation,
                        setupMonitor: setupMonitor,
                        keyboardSpeech: keyboardSpeech,
                        onOpenSetup: onOpenSetup
                    )

                    if showsWarmOrangeDotHint {
                        warmOrangeDotHint
                            .transition(.opacity)
                    }

                    TellVerlaufStageBar(dictation: dictation)

                    if !dictation.transcript.isEmpty {
                        liveTranscriptCard
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    }

                    if case .failed(let message) = dictation.phase {
                        errorBanner(
                            dictation.languageOffer == nil ? message : dictation.languageOfferLine ?? message,
                            offer: dictation.languageOffer
                        )
                    } else if let notice = dictation.recordingNotice ?? dictation.languageNotice {
                        noticeBanner(notice)
                    }

                    if !dictation.pendingRecoveries.isEmpty {
                        recoveryBanner(count: dictation.pendingRecoveries.count)
                    }

                    MultilingualModelStatus(
                        download: dictation.multilingualDownload,
                        retry: { dictation.retryMultilingualParakeet() },
                        turnOff: { dictation.turnOffMultilingualParakeet() },
                        useMobileData: { dictation.useMobileDataForMultilingualParakeet() }
                    )

                    if setupMonitor.needsAllowPasteSetting {
                        AllowPasteBanner(
                            openSettings: {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    openURL(url)
                                }
                            },
                            dismiss: { setupMonitor.dismissAllowPasteSetting() }
                        )
                    }

                    historySection
                }
                .frame(maxWidth: 540)
                .padding(.horizontal, HexTheme.pageMargin)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .containerRelativeFrame(.horizontal)
                .animation(HexMotion.stageAnimation(reduceMotion: reduceMotion), value: stageMode)
                .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: dictation.transcript.isEmpty)
                .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: showsWarmOrangeDotHint)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                companion.drainKeyboardSpool()
                setupMonitor.refresh()
            }
            .background(HexTheme.bgDeep.ignoresSafeArea())
            .navigationTitle("Verlauf")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    TellMarkView(
                        size: 20,
                        color: HexTheme.textBase,
                        coreColor: (stageMode == .recording || dictation.keyboardSessionEnabled) ? HexTheme.warmMic : nil
                    )
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        onOpenSettings(nil)
                    } label: {
                        Image(systemName: "gearshape")
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .accessibilityLabel("Einstellungen")
                }
            }
            .alert("Der Eintrag ließ sich nicht löschen. Bitte freien Speicher prüfen und noch einmal versuchen.", isPresented: $deleteFailed) {
                Button("OK", role: .cancel) {}
            }
            .navigationDestination(for: String.self) { id in
                if let entry = companion.history.first(where: { $0.id == id }) {
                    TellVerlaufDetailView(entry: entry, companion: companion)
                }
            }
        }
    }

    private var showsWarmOrangeDotHint: Bool {
        dictation.keyboardSessionEnabled && !warmOrangeDotHintSeen
            && stageMode != .recording && stageMode != .transcribing
    }

    /// Shown once: what the orange dot in the status bar means and how to end it.
    private var warmOrangeDotHint: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Der orange Punkt oben zeigt, dass Tell sofort startklar bleibt und deine Musik weiterläuft. Ein Tipp auf „Aus“ beendet ihn sofort.")
                .font(.subheadline)
                .foregroundStyle(HexTheme.textBase)
                .fixedSize(horizontal: false, vertical: true)
            Button("Verstanden") {
                withAnimation(HexMotion.settleAnimation(reduceMotion: reduceMotion)) {
                    warmOrangeDotHintSeen = true
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(HexTheme.textBase)
            .frame(minHeight: 44)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HexTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: HexTheme.cardRadius, style: .continuous))
        .accessibilityIdentifier("warm-orange-dot-hint")
    }

    private var liveTranscriptCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(dictation.transcript)
                .font(.body)
                .lineSpacing(3)
                .foregroundStyle(HexTheme.textBase)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                Spacer()

                Button(dictation.copied ? "Kopiert" : "Kopieren") {
                    dictation.copyTranscript()
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(dictation.copied ? HexTheme.success : HexTheme.textBase)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .frame(minHeight: 30)
                .background(HexTheme.surfaceMuted, in: Capsule())

                ShareLink(item: dictation.transcript) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(HexTheme.textBase)
                        .frame(width: 32, height: 30)
                        .background(HexTheme.surfaceMuted, in: Circle())
                }

                Button("Leeren") {
                    withAnimation(HexMotion.settleAnimation(reduceMotion: reduceMotion)) {
                        dictation.clearTranscript()
                    }
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(HexTheme.textMuted)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .frame(minHeight: 30)
                .background(HexTheme.surfaceSubtle, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(
            HexTheme.bgBase,
            in: RoundedRectangle(cornerRadius: HexTheme.cardRadius, style: .continuous)
        )
    }

    // MARK: - Chronological Dictation History

    @ViewBuilder
    private var historySection: some View {
        if companion.history.isEmpty {
            VStack(spacing: 12) {
                TellMarkView(size: 28, color: HexTheme.textMuted)
                Text("Was du diktierst, landet hier.")
                    .font(.subheadline)
                    .foregroundStyle(HexTheme.textMuted)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
        } else {
            // Groups come ready from the store. Every row is its own child of the outer `LazyVStack`, so only the rows
            // on screen are built, also for a day with hundreds of dictations; the card is drawn per row.
            ForEach(companion.historyGroups) { group in
                Text(group.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(HexTheme.textMuted)
                    .padding(.leading, 4)
                    .padding(.top, 4)
                    .padding(.bottom, -8)
                ForEach(group.items) { entry in
                    historyCardRow(entry, isFirst: entry.id == group.items.first?.id, isLast: entry.id == group.items.last?.id)
                }
            }
        }
    }

    /// One row of a day's card: rounded at the day's first and last row, a divider above every other.
    private func historyCardRow(_ entry: TellHistoryEntry, isFirst: Bool, isLast: Bool) -> some View {
        VStack(spacing: 0) {
            if !isFirst { SettingsDivider() }
            historyRow(entry)
        }
        .background(
            HexTheme.bgBase,
            in: UnevenRoundedRectangle(
                topLeadingRadius: isFirst ? HexTheme.cardRadius : 0,
                bottomLeadingRadius: isLast ? HexTheme.cardRadius : 0,
                bottomTrailingRadius: isLast ? HexTheme.cardRadius : 0,
                topTrailingRadius: isFirst ? HexTheme.cardRadius : 0,
                style: .continuous
            )
        )
        // Rows of one day sit flush, as one card, inside the stack's 16-point spacing.
        .padding(.top, isFirst ? 0 : -16)
    }

    private func historyRow(_ entry: TellHistoryEntry) -> some View {
        HStack(alignment: .top, spacing: 12) {
            NavigationLink(value: entry.id) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.text)
                        .font(.body)
                        .foregroundStyle(HexTheme.textBase)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 6) {
                        Text(entry.createdAt.formatted(date: .omitted, time: .shortened))
                            .monospacedDigit()
                        Text("·")
                        Label(entry.source.label, systemImage: entry.source.icon)
                            .labelStyle(.titleOnly)
                    }
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 6) {
                let isCopied = copiedEntryID == entry.id
                Button {
                    companion.copyHistoryText(entry.text)
                    copiedEntryID = entry.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        if copiedEntryID == entry.id { copiedEntryID = nil }
                    }
                } label: {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(isCopied ? HexTheme.success : HexTheme.textMuted)
                        .frame(width: 34, height: 34)
                        .background(HexTheme.surfaceSubtle, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Kopieren")

                ShareLink(item: entry.text) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(HexTheme.textMuted)
                        .frame(width: 34, height: 34)
                        .background(HexTheme.surfaceSubtle, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Teilen")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contextMenu {
            Button("Kopieren", systemImage: "doc.on.doc") {
                companion.copyHistoryText(entry.text)
            }
            Button("Löschen", systemImage: "trash", role: .destructive) {
                deleteFailed = !companion.deleteHistory(entry)
            }
        }
    }

    private func errorBanner(_ message: String, offer: String?) -> some View {
        HStack(alignment: .center, spacing: 10) {
            HexStatusDot(color: HexTheme.danger, size: 7)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(HexTheme.textBase)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let offer {
                let name = Locale.current.localizedString(forIdentifier: offer) ?? offer
                Button("Nutze \(name)") {
                    dictation.useOfferedLanguage()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HexTheme.textBase)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(HexTheme.surfaceStrong, in: Capsule())
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(HexTheme.dangerSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// Recordings a dictation left without its text (a failed transcription, Tell ended mid-way).
    private func recoveryBanner(count: Int) -> some View {
        let busy = dictation.isRecoveringRecordings || dictation.phase == .recording || dictation.phase == .transcribing
        return HStack(spacing: 10) {
            Image(systemName: "waveform.badge.exclamationmark")
                .font(.subheadline)
                .foregroundStyle(HexTheme.textMuted)
            Text(count == 1 ? "Eine Aufnahme hat noch keinen Text." : "\(count) Aufnahmen haben noch keinen Text.")
                .font(.subheadline)
                .foregroundStyle(HexTheme.textBase)
                .frame(maxWidth: .infinity, alignment: .leading)
            if dictation.isRecoveringRecordings {
                ProgressView()
            } else {
                Button("Wiederherstellen") {
                    Task { await dictation.recoverPendingRecordings() }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HexTheme.textBase)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(HexTheme.surfaceStrong, in: Capsule())
                .buttonStyle(.plain)
                .disabled(busy)
                .contextMenu {
                    Button("Verwerfen", role: .destructive) { confirmsDiscardingRecordings = true }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(HexTheme.bgBase, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .confirmationDialog(
            "Aufnahmen ohne Text löschen?",
            isPresented: $confirmsDiscardingRecordings,
            titleVisibility: .visible
        ) {
            Button("Löschen", role: .destructive) { dictation.discardPendingRecordings() }
        }
    }

    private func noticeBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle")
                .font(.subheadline)
                .foregroundStyle(HexTheme.textMuted)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(HexTheme.textBase)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(HexTheme.bgBase, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// The dictation stage the Verlauf shows.
enum TellStageMode: Equatable {
    case idle, recording, transcribing, preparing, permission, failed

    init(_ phase: DictationController.Phase) {
        self = switch phase {
        case .recording: .recording
        case .transcribing: .transcribing
        case .preparingModel: .preparing
        case .requestingPermission: .permission
        case .failed: .failed
        case .modelRequired, .ready: .idle
        }
    }
}

/// Readiness pill or recording clock above the stage. Its own view: the clock and the remaining readiness tick every
/// second and redraw only this.
struct TellVerlaufStatusPillBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var dictation: DictationController
    var setupMonitor: KeyboardSetupMonitor
    var keyboardSpeech: KeyboardSpeechPreparation
    let onOpenSetup: () -> Void

    private var stageMode: TellStageMode { TellStageMode(dictation.phase) }

    private var setupStepsLeft: Int {
        setupMonitor.stepsLeft(modelReady: dictation.setupModelReady(keyboard: keyboardSpeech))
    }

    /// Keeps its height while a dictation runs, so the button below never moves under the finger.
    var body: some View {
        let isWarm = dictation.keyboardSessionEnabled
        let isDictating = stageMode == .recording || stageMode == .transcribing

        if setupStepsLeft > 0, !isWarm, !isDictating {
            SetupStatusRow(stepsLeft: setupStepsLeft, action: onOpenSetup)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if stageMode == .recording {
                    statusPill(
                        dot: HexTheme.danger,
                        text: HexTheme.formatClock(TimeInterval(dictation.recordingWholeSeconds))
                    )
                } else {
                    Button {
                        withAnimation(HexMotion.settleAnimation(reduceMotion: reduceMotion)) {
                            dictation.toggleWarmSession()
                        }
                    } label: {
                        statusPill(
                            dot: isWarm ? HexTheme.warmMic : HexTheme.textMuted,
                            text: isWarm
                                ? (dictation.warmDuration.isFocus ? "Bereit · Fokus · Musik bleibt an" : "Bereit · Musik bleibt an · \(dictation.keyboardSessionDisplayRemaining)")
                                : "Bereitschaft pausiert"
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(isWarm ? "Pausiert die Bereitschaft" : "Hält Tell bereit, Musik bleibt an")
                    .accessibilityIdentifier("warm-toggle")
                    .opacity(isDictating ? 0 : 1)
                    .disabled(isDictating)
                }
                Text("Geht auch über Kontrollzentrum oder Aktionstaste")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .opacity(isDictating ? 0 : 1)
                    .accessibilityHidden(isDictating)
            }
        }
    }

    private func statusPill(dot: Color, text: String) -> some View {
        HStack(spacing: 6) {
            HexStatusDot(color: dot, size: 6)
            Text(text)
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(HexTheme.textBase)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(minHeight: 28)
        .background(HexTheme.surfaceMuted, in: Capsule())
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

}

/// The Tell voice-wave stage with its controls. Its own view, so stage changes never redraw the Verlauf list.
struct TellVerlaufStageBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var dictation: DictationController

    @ScaledMetric(relativeTo: .body) private var stageWellHeight: CGFloat = 52
    @ScaledMetric(relativeTo: .body) private var stageControlHeight: CGFloat = 40
    private static let stageInset: CGFloat = 6
    @ScaledMetric(relativeTo: .body) private var stageCancelWidth: CGFloat = 40
    @ScaledMetric(relativeTo: .body) private var stageDoneWidth: CGFloat = 78
    @ScaledMetric(relativeTo: .body) private var stageIdleWidth: CGFloat = 108
    @ScaledMetric(relativeTo: .body) private var stageSetupWidth: CGFloat = 102

    private var stageMode: TellStageMode { TellStageMode(dictation.phase) }

    private var stageScopePhase: DotScopePhase {
        switch dictation.phase {
        case .recording: .recording
        case .transcribing: .processing
        case .preparingModel, .requestingPermission: .hidden
        case .failed: .failed
        case .modelRequired, .ready: .idle
        }
    }

    private var primaryActionLabel: String {
        dictation.primaryActionPreparesModel ? String(localized: "Einrichten") : String(localized: "Diktieren")
    }

    private var primaryActionIcon: String {
        dictation.primaryActionPreparesModel ? "arrow.down.circle" : "mic.fill"
    }

    private var activeWaveStyle: TellVoiceWaveStyle {
        TellVoiceWaveStyle.resolved()
    }

    var body: some View {
        let mode = stageMode
        let showScope = stageScopePhase != .hidden
        let showRecordingControls = mode == .recording
        let showIdleTrigger = mode == .idle || mode == .failed
        let showPreparing = mode == .preparing
        let showPermission = mode == .permission
        let idleWidth: CGFloat = (dictation.phase == .modelRequired || mode == .failed) ? stageSetupWidth : stageIdleWidth

        let leadInset: Float = showRecordingControls
            ? Float(Self.stageInset + stageCancelWidth + 6)
            : 0.0
        let trailInset: Float = if showRecordingControls {
            Float(Self.stageInset + stageDoneWidth + 6)
        } else if showIdleTrigger {
            Float(Self.stageInset + idleWidth + 6)
        } else {
            0.0
        }

        return ZStack {
            HexRecessedWell(isDark: colorScheme == .dark)

            TellVoiceWaveSwiftUI(
                phase: stageScopePhase,
                style: activeWaveStyle,
                look: .ios,
                leadingInset: CGFloat(leadInset),
                trailingInset: CGFloat(trailInset),
                edgeFade: 28,
                loudnessProvider: { [weak dictation] in dictation?.loudnessDB ?? -120.0 }
            )
            .clipShape(Capsule())
            .opacity(showScope ? 1.0 : 0.0)
            .allowsHitTesting(false)

            HStack(spacing: 10) {
                Button {
                    withAnimation(HexMotion.stageAnimation(reduceMotion: reduceMotion)) {
                        dictation.cancelCurrentJob()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(HexTheme.textMuted)
                        .frame(width: stageCancelWidth, height: stageControlHeight)
                        .background(HexTheme.surfaceMuted, in: Circle())
                        .frame(minWidth: 44, minHeight: stageWellHeight, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Abbrechen")
                .hexControlReveal(
                    showRecordingControls,
                    reduceMotion: reduceMotion,
                    scale: 0.90,
                    blur: 2.5,
                    anchor: .leading
                )

                Spacer(minLength: 0)

                Button {
                    withAnimation(HexMotion.stageAnimation(reduceMotion: reduceMotion)) {
                        dictation.finishRecording()
                    }
                } label: {
                    Text("Fertig")
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(HexTheme.textBase)
                        .frame(width: stageDoneWidth, height: stageControlHeight)
                        .background(HexTheme.surfaceStrong, in: Capsule())
                        .frame(minHeight: stageWellHeight, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hexControlReveal(
                    showRecordingControls,
                    reduceMotion: reduceMotion,
                    scale: 0.90,
                    blur: 2.5,
                    anchor: .trailing
                )
            }
            .padding(.horizontal, Self.stageInset)

            Group {
                if dictation.isLoadingModelLocally {
                    // The model is already here and only loads into memory: nothing downloads.
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(HexTheme.textMuted)
                        Text("Startet lokal…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(HexTheme.textMuted)
                            .lineLimit(1)
                    }
                } else {
                    HStack(spacing: 12) {
                        Text(dictation.modelPreparation.detail)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(HexTheme.textMuted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .layoutPriority(1)
                        ProgressView(value: dictation.modelPreparation.fractionCompleted)
                            .tint(HexTheme.textBase)
                    }
                }
            }
            .padding(.horizontal, 18)
            .hexControlReveal(showPreparing, reduceMotion: reduceMotion, scale: 0.96, blur: 2.0)

            Text("Mikrofonzugriff erlauben…")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(HexTheme.textMuted)
                .hexControlReveal(showPermission, reduceMotion: reduceMotion, scale: 0.96, blur: 2.0)

            Button {
                withAnimation(HexMotion.stageAnimation(reduceMotion: reduceMotion)) {
                    dictation.performPrimaryAction()
                }
            } label: {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    HStack(spacing: 6) {
                        Image(systemName: primaryActionIcon)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(HexTheme.textMuted)
                        Text(primaryActionLabel)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .padding(.horizontal, 12)
                    .frame(minWidth: idleWidth)
                    .frame(height: stageControlHeight)
                    .background(HexTheme.surfaceMuted, in: Capsule())
                }
                .padding(.horizontal, Self.stageInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .hexControlReveal(
                showIdleTrigger,
                reduceMotion: reduceMotion,
                scale: 0.92,
                blur: 2.5,
                anchor: .trailing
            )
        }
        .frame(height: stageWellHeight)
        .clipShape(Capsule())
    }
}

struct TellVerlaufDetailView: View {
    let entry: TellHistoryEntry
    @Bindable var companion: TellCompanionStore
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var deleteFailed = false

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 8) {
                    Text(entry.createdAt.formatted(date: .complete, time: .shortened))
                    Text("·")
                    Text(entry.source.label)
                }
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)

                Text(entry.text)
                    .font(.title3)
                    .lineSpacing(4)
                    .foregroundStyle(HexTheme.textBase)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(20)
            .containerRelativeFrame(.horizontal)
        }
        .background(HexTheme.bgDeep.ignoresSafeArea())
        .navigationTitle("Diktat")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(copied ? "Kopiert" : "Kopieren", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    companion.copyHistoryText(entry.text)
                    copied = true
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: entry.text)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Löschen", systemImage: "trash", role: .destructive) {
                    if companion.deleteHistory(entry) { dismiss() } else { deleteFailed = true }
                }
            }
        }
        .alert("Der Eintrag ließ sich nicht löschen. Bitte freien Speicher prüfen und noch einmal versuchen.", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        }
    }
}
