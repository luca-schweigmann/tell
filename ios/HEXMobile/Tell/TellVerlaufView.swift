import SwiftUI
import TellShared
import UIKit

private enum HistoryLayout {
    static let margin: CGFloat = 16
    static let recorderGap: CGFloat = 20
    static let recorderHeight: CGFloat = 60 + 8 + recorderGap
}

/// Tab 1 (`Verlauf`): Tell's bespoke `TellVoiceWaveSwiftUI` dictation stage bar + live transcript at the top,
/// followed by Tell's chronological day-grouped dictation history (keyboard spool + app + Mac)
/// with 1-tap Copy and a quiet gear icon opening the Settings sheet.
struct TellVerlaufView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage(MobileProfiles.selectionKey, store: TellAppGroup.defaults) private var selectedProfile = ""
    @Bindable var dictation: DictationController
    @Bindable var companion: TellCompanionStore
    var setupMonitor: KeyboardSetupMonitor
    var keyboardSpeech: KeyboardSpeechPreparation
    let onOpenSetup: () -> Void
    let onOpenSettings: () -> Void
    /// „Tell kennenlernen“: the start card for new users (nil hides it, as in tests).
    var intro: TellIntroChecklist?
    var onIntro: (TellIntroStation) -> Void = { _ in }

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var selectedID: String?
    @State private var sharing: TellHistoryEntry?
    @State private var deleting: TellHistoryEntry?
    @State private var copiedEntryID: String?
    @State private var confirmsDiscardingRecordings = false
    @State private var deleteFailed = false
    @State private var dismissedFailure: String?
    /// The entry a dictation just added: gently highlighted in the list instead of a second copy above it.
    @State private var freshEntryID: String?
    @AppStorage("tell.warmOrangeDotHintSeen") private var warmOrangeDotHintSeen = false

    private var stageMode: TellStageMode { TellStageMode(dictation.phase) }

    /// The status row (instant start, setup) sits in its own card, as on the other tabs' cards.
    /// A cold start only loads the model (the bar below says so): no empty card up here.
    private var showsStatusCard: Bool {
        stageMode != .recording && stageMode != .transcribing
            && !TellVerlaufStatusPillBar.isQuiet(dictation: dictation, setupMonitor: setupMonitor,
                                                 keyboardSpeech: keyboardSpeech)
    }

    var body: some View {
        NavigationStack {
            List {
                if showsStatusCard {
                    Section {
                        status
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(HexTheme.bgBase)
                    }
                }

                if !companion.sync.profiles.isEmpty {
                    Section {
                        let choices = TellProfileChoice.all(companion.sync.profiles)
                        SettingsMenuRow(
                            icon: "person.crop.circle",
                            title: String(localized: "Dictation profile"),
                            items: choices,
                            selected: TellProfileChoice.selected(selectedProfile, in: choices),
                            label: \.name
                        ) { selectedProfile = $0.id }
                        // A dictation keeps the profile it started with: switch between dictations only.
                        .disabled(stageMode == .recording || stageMode == .transcribing)
                        .accessibilityIdentifier("tell.profile")
                        .onChange(of: selectedProfile) { _, _ in dictation.followDictationLanguageSetting() }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(HexTheme.bgBase)
                    }
                }

                if let intro, showsIntro {
                    Section {
                        TellIntroCard(checklist: intro, onOpen: onIntro)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(HexTheme.bgBase)
                    }
                }

                if #unavailable(iOS 26) {
                    Section {
                        TellVerlaufStageBar(dictation: dictation)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                if hasTopContent {
                    Section {
                        VStack(spacing: 16) {
                            priorityNotice
                        }
                        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: showsWarmOrangeDotHint)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }

                historySection
            }
            .animation(HexMotion.stageAnimation(reduceMotion: reduceMotion), value: stageMode)
            .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: intro?.isVisible)
            .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: copiedEntryID)
            .tellCopiedFeedback(copiedEntryID) { $0 != nil }
            .tellCopiedFeedback(dictation.copied) { $0 }
            .modifier(HistoryRecordingEdge(dictation: dictation, fadesContent: !companion.history.isEmpty))
            .contentMargins(.top, 4, for: .scrollContent)
            .listSectionSpacing(16)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                companion.drainKeyboardSpool()
                setupMonitor.refresh()
            }
            .background(HexTheme.bgDeep.ignoresSafeArea())
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.large)
            .onChange(of: dictation.phase) { _, _ in dismissedFailure = nil }
            .onChange(of: companion.history.first?.id) { old, new in
                guard let new, old != nil, new != old else { return }
                freshEntryID = new
            }
            .task(id: freshEntryID) {
                guard freshEntryID != nil else { return }
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                withAnimation(HexMotion.settleAnimation(reduceMotion: reduceMotion)) { freshEntryID = nil }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        onOpenSettings()
                    } label: {
                        Image(systemName: "gearshape")
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .alert("Couldn't delete the entry. Check free storage and try again.", isPresented: $deleteFailed) {
                Button("OK", role: .cancel) {}
            }
            .sheet(item: $sharing) { HistoryShareSheet(text: $0.text) }
            .confirmationDialog("Delete dictation?", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), titleVisibility: .visible, presenting: deleting) { entry in
                Button("Delete", role: .destructive) { deleteFailed = !companion.deleteHistory(entry) }
            }
            .navigationDestination(item: $selectedID) { id in
                if let entry = companion.history.first(where: { $0.id == id }) {
                    TellVerlaufDetailView(entry: entry, companion: companion)
                }
            }
        }
    }

    private var status: some View {
        TellVerlaufStatusPillBar(dictation: dictation, setupMonitor: setupMonitor,
                                 keyboardSpeech: keyboardSpeech, onOpenSetup: onOpenSetup)
    }

    private var missingKeyboard: some View {
        KeyboardMissingBanner {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }

    /// A model error can persist until a language becomes available. Keep the
    /// independent route to re-enable a missing keyboard visible in that case.
    @ViewBuilder
    private var priorityNotice: some View {
        // An open recording comes first: its words are only safe once restored. No setup hint pushes it away.
        if !dictation.pendingRecoveries.isEmpty {
            recoveryBanner(count: dictation.pendingRecoveries.count)
        }
        if case .failed(let message) = dictation.phase, dismissedFailure != message {
            errorBanner(
                dictation.languageOffer == nil ? message : dictation.languageOfferLine ?? message,
                offer: dictation.languageOffer
            )
            if setupMonitor.keyboardWentMissing { missingKeyboard }
        } else if setupMonitor.keyboardWentMissing {
            missingKeyboard
        } else if !dictation.pendingRecoveries.isEmpty {
            EmptyView()
        } else if setupMonitor.needsAllowPasteSetting {
            AllowPasteBanner(
                openSettings: {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                },
                dismiss: { setupMonitor.dismissAllowPasteSetting() }
            )
        } else if dictation.multilingualDownload.status != nil {
            MultilingualModelStatus(
                download: dictation.multilingualDownload,
                retry: { dictation.retryMultilingualParakeet() },
                turnOff: { dictation.turnOffMultilingualParakeet() },
                useMobileData: { dictation.useMobileDataForMultilingualParakeet() }
            )
        } else if let notice = dictation.recordingNotice ?? dictation.languageNotice {
            noticeBanner(notice)
        } else if showsWarmOrangeDotHint {
            warmOrangeDotHint
                .transition(.opacity)
        }
    }

    /// Mirrors `priorityNotice`, so an empty section never leaves a gap above the history.
    private var hasTopContent: Bool {
        if case .failed(let message) = dictation.phase, dismissedFailure != message { return true }
        return setupMonitor.keyboardWentMissing
            || !dictation.pendingRecoveries.isEmpty
            || setupMonitor.needsAllowPasteSetting
            || dictation.multilingualDownload.status != nil
            || (dictation.recordingNotice ?? dictation.languageNotice) != nil
            || showsWarmOrangeDotHint
    }

    private var showsWarmOrangeDotHint: Bool {
        dictation.keyboardSessionEnabled && !warmOrangeDotHintSeen
            && stageMode != .recording && stageMode != .transcribing
    }

    /// Shown once: what the orange dot in the status bar means and how to end it.
    private var warmOrangeDotHint: some View {
        TellNotice(
            icon: "bolt.fill",
            detail: Text("So Tell is ready now, it keeps the microphone open. That is the orange dot at the top. Turn off Ready now above to release it."),
            action: .init(title: Text("Got it"), identifier: "warm-orange-dot-hint-done") {
                withAnimation(HexMotion.settleAnimation(reduceMotion: reduceMotion)) {
                    warmOrangeDotHintSeen = true
                }
            }
        )
        .accessibilityIdentifier("warm-orange-dot-hint")
    }

    // MARK: - Chronological Dictation History

    /// The start card shows, except while a dictation records or transcribes.
    private var showsIntro: Bool {
        intro?.isVisible == true && stageMode != .recording && stageMode != .transcribing
    }

    @ViewBuilder
    private var historySection: some View {
        if companion.history.isEmpty {
            // While the first dictation records, the calm empty state stays as the anchor.
            // Beside the start card it doesn't: the card already says what to do, „Ready now“
            // and Dictate already carry the apple, and below the card the empty state's apple
            // was cut by the recorder's edge with its sentence hidden behind Dictate (Astra
            // audit, Build 47). It comes back once the card is done or hidden.
            if !showsIntro {
                emptyState
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        } else {
            ForEach(companion.historyGroups) { group in
                Section {
                    ForEach(group.items) { entry in
                        historyRow(entry)
                            .listRowBackground(entry.id == freshEntryID ? HexTheme.warmMic.opacity(0.10) : HexTheme.bgBase)
                            .accessibilityIdentifier(entry.id == freshEntryID ? "history-row-fresh" : "history-row")
                            .listRowInsets(EdgeInsets(top: 12, leading: HistoryLayout.margin,
                                                      bottom: 2, trailing: 6))
                            .listRowSeparatorTint(HexTheme.borderWeak)
                    }
                } header: {
                    Text(group.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(HexTheme.textMuted)
                        .textCase(nil)
                }
            }
        }
    }

    /// One calm sentence and the one next step, which the button below already offers.
    /// The empty state's sentence matches what the button below can do right now.
    private var emptyText: String {
        if dictation.primaryActionPreparesModel {
            return String(localized: "Tap Set up below. Then you can dictate here and in any app.")
        }
        switch stageMode {
        case .recording, .transcribing:
            return String(localized: "Your text lands here in a moment.")
        case .preparing:
            return String(localized: "Tell is starting. In a moment you can dictate here and in any app.")
        default:
            return String(localized: "Tap Dictate below or use the Tell keyboard in any app. Your text lands here.")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            TellQuietState(
                title: String(localized: "No dictations yet"),
                text: emptyText,
                arrow: true,
                topPadding: 40
            )
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("verlauf-empty")
    }

    private func historyRow(_ entry: TellHistoryEntry) -> some View {
        let copied = copiedEntryID == entry.id
        return VStack(alignment: .leading, spacing: 2) {
            Button { selectedID = entry.id } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: entry.text)
                        .font(.body)
                        .lineSpacing(2)
                        .foregroundStyle(HexTheme.textBase)
                        // Large text needs more lines, or the preview stops after a few words.
                        .lineLimit(typeSize.isAccessibilitySize ? 8 : 3)
                }
                .multilineTextAlignment(.leading)
                .padding(.trailing, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityHint("Opens the whole dictation.")
            .accessibilityActions {
                Button("Copy") { copy(entry) }
                historyActions(entry)
            }

            HStack(spacing: 0) {
                Text(entry.createdAt, style: .time)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(HexTheme.textMuted)
                Spacer()
                Button { copy(entry) } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                        .foregroundStyle(copied ? HexTheme.textBase : HexTheme.textMuted)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(copied ? String(localized: "Copied") : String(localized: "Copy"))
                Button { sharing = entry } label: {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Share")
            }
            .font(.body)
            .foregroundStyle(HexTheme.textMuted)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") { copy(entry) }
            historyActions(entry)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // iOS uses white glyphs here even when the app tint resolves to white.
            historyActions(entry)
                .tint(Color(white: 0.30))
        }
    }

    @ViewBuilder
    private func historyActions(_ entry: TellHistoryEntry) -> some View {
        Button("Share", systemImage: "square.and.arrow.up") { sharing = entry }
        Button("Delete", systemImage: "trash", role: .destructive) { deleting = entry }
    }

    private func copy(_ entry: TellHistoryEntry) {
        companion.copyHistoryText(entry.text)
        copiedEntryID = entry.id
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if copiedEntryID == entry.id { copiedEntryID = nil }
        }
    }

    /// Text first, the one action under it. A language Tell can't use yet is a hint with a way
    /// out, not an error; only a real failure marks its symbol red.
    private func errorBanner(_ message: String, offer: String?) -> some View {
        let action: TellNotice.Action? = offer.map { offer in
            let name = SpeechLanguagePicker.shortNames(for: [offer])[offer] ?? SpeechLanguagePicker.displayName(for: offer)
            return .init(title: Text(String(format: String(localized: "Use %@ instead"), name))) {
                dictation.useOfferedLanguage()
            }
        }
        return TellNotice(
            icon: offer == nil ? "exclamationmark.triangle" : "globe",
            error: offer == nil,
            detail: Text(message),
            action: action,
            dismiss: dictation.pendingRecoveries.isEmpty ? nil : {
                if case .failed(let message) = dictation.phase { dismissedFailure = message }
            }
        )
    }

    /// Recordings a dictation left without its text (a failed transcription, Tell ended mid-way).
    private func recoveryBanner(count: Int) -> some View {
        let recovering = dictation.isRecoveringRecordings
        return TellRecoveryRow(
            status: TellRecoveryBannerCopy.status(count: count, recovering: recovering),
            action: TellRecoveryBannerCopy.action,
            recovering: recovering,
            // While the local model loads, the stage bar below carries the only spinner.
            showsSpinner: recovering && dictation.phase != .preparingModel,
            busy: recovering || dictation.phase == .recording || dictation.phase == .transcribing,
            restore: { Task { await dictation.recoverPendingRecordings() } },
            discard: { confirmsDiscardingRecordings = true }
        )
        .confirmationDialog(
            "Delete recordings without text?",
            isPresented: $confirmsDiscardingRecordings,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { dictation.discardPendingRecordings() }
        }
    }

    private func noticeBanner(_ message: String) -> some View {
        TellNotice(icon: "info.circle", detail: Text(message))
    }
}

/// The Verlauf's rescue row: how many recordings wait for their text, and the one way to get it.
/// The count is never truncated („43 Aufnahmen g…“ in Build 42 at 375 pt): the status wraps to a
/// second line before it loses a letter, and the row grows with it.
struct TellRecoveryRow: View {
    let status: String
    let action: String
    let recovering: Bool
    let showsSpinner: Bool
    let busy: Bool
    let restore: () -> Void
    let discard: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Image(systemName: "waveform.badge.exclamationmark")
                .font(.subheadline)
                .foregroundStyle(HexTheme.textMuted)
            Text(verbatim: status)
                .font(.subheadline)
                .foregroundStyle(HexTheme.textBase)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            if recovering {
                if showsSpinner {
                    ProgressView()
                }
            } else {
                Button(action: restore) {
                    // „Wiederherstellen“: short enough that the count keeps its room beside it.
                    Text(verbatim: action)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HexTheme.textBase)
                .buttonStyle(.plain)
                .disabled(busy)
                .contextMenu {
                    Button("Discard", role: .destructive, action: discard)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(HexTheme.bgBase, in: RoundedRectangle(cornerRadius: HexTheme.cardRadius, style: .continuous))
    }
}

/// The words of the Verlauf's rescue row, apart from its layout so tests can measure them.
enum TellRecoveryBannerCopy {
    static func status(count: Int, recovering: Bool) -> String {
        switch (recovering, count == 1) {
        case (true, true):
            String(localized: "1 recording will be recovered…")
        case (true, false):
            String(format: String(localized: "%lld recordings will be recovered…"), Int64(count))
        case (false, true):
            String(localized: "1 recording saved")
        case (false, false):
            String(format: String(localized: "%lld recordings saved"), Int64(count))
        }
    }

    static var action: String { String(localized: "Restore") }
}

private struct HistoryShareSheet: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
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

/// What instant start is doing now, in the same words on the Verlauf and in Settings.
@MainActor
enum InstantStartStatus {
    static func line(_ dictation: DictationController) -> String {
        if dictation.keyboardSessionEnabled {
            if dictation.warmDuration.isFocus { return String(localized: "On until you turn it off") }
            let seconds = Int(ceil(dictation.keyboardSessionRemaining))
            if seconds >= 90 {
                return String(format: String(localized: "On · %lld min left"), Int64((seconds + 59) / 60))
            }
            return String(format: String(localized: "On · %@ left"), dictation.keyboardSessionDisplayRemaining)
        }
        // The line always agrees with the switch beside it: no session, no „paused“ next to a switch.
        return String(localized: "Off")
    }

    /// History's line under „Jetzt bereit“: a bare „Aus“ says nothing to a new user, so off
    /// names what the switch is for. Settings keeps the short line beside its own label.
    static func verlaufLine(_ dictation: DictationController) -> String {
        dictation.keyboardSessionEnabled
            ? line(dictation)
            : String(localized: String.LocalizationValue(TellIntroCopy.readyNowOffKey))
    }
}

/// The Verlauf's status row: instant start as a real switch, or the setup and loading states.
/// Its own view, so the per-second countdown never redraws the history list.
struct TellVerlaufStatusPillBar: View {
    @State private var warmTap = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var dictation: DictationController
    var setupMonitor: KeyboardSetupMonitor
    var keyboardSpeech: KeyboardSpeechPreparation
    let onOpenSetup: () -> Void

    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 54
    @Environment(\.dynamicTypeSize) private var typeSize

    private var stageMode: TellStageMode { TellStageMode(dictation.phase) }

    private var setupStepsLeft: Int {
        setupMonitor.stepsLeft(modelReady: dictation.setupModelReady(keyboard: keyboardSpeech))
    }

    /// Loading a model that is already here, with no setup step open: one calm loading state
    /// (the bar below), so the row has nothing to say.
    static func isQuiet(dictation: DictationController, setupMonitor: KeyboardSetupMonitor,
                        keyboardSpeech: KeyboardSpeechPreparation) -> Bool {
        let setupOpen = setupMonitor.stepsLeft(modelReady: dictation.setupModelReady(keyboard: keyboardSpeech)) > 0
            && !dictation.keyboardSessionEnabled
        return TellStageMode(dictation.phase) == .preparing && dictation.isLoadingModelLocally && !setupOpen
    }

    var body: some View {
        HStack(spacing: 0) {
            if stageMode == .recording {
                HStack(spacing: 8) {
                    mark
                    Text(HexTheme.formatClock(TimeInterval(dictation.recordingWholeSeconds)))
                        .contentTransition(reduceMotion ? .identity : .numericText())
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Recording")
                .accessibilityValue(HexTheme.formatClock(TimeInterval(dictation.recordingWholeSeconds)))
            } else if stageMode == .transcribing {
                HStack(spacing: 8) {
                    mark
                    Text("Transcribing…")
                    Spacer(minLength: 0)
                }
            } else if setupStepsLeft > 0, !dictation.keyboardSessionEnabled {
                TellAppleTarget()
                Button(action: onOpenSetup) {
                    HStack(spacing: 12) {
                        Text("Set up")
                            .foregroundStyle(HexTheme.textBase)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(HexTheme.textMuted)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: rowHeight - 16, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Finish setup, \(setupStepsLeft) left"))
            } else if Self.isQuiet(dictation: dictation, setupMonitor: setupMonitor, keyboardSpeech: keyboardSpeech) {
                // Not shown: the Verlauf drops the card while the model only loads.
                EmptyView()
            } else if !dictation.keyboardSessionEnabled && (stageMode == .preparing || stageMode == .permission) {
                HStack(spacing: 12) {
                    mark.frame(width: iconWidth)
                    Text("Preparing")
                    Spacer(minLength: 0)
                }
            } else {
                // At accessibility sizes „Jetzt bereit“ needs the whole width, or it breaks mid-word.
                if !typeSize.isAccessibilitySize { TellAppleTarget() }
                readinessToggle
            }
        }
        .font(.body)
        .foregroundStyle(HexTheme.textBase)
        .buttonStyle(.plain)
        .monospacedDigit()
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: rowHeight)
        .sensoryFeedback(.selection, trigger: warmTap)
    }

    private var mark: some View {
        TellMarkView(size: 21, color: HexTheme.textBase,
                     coreColor: stageMode == .recording ? HexTheme.warmMic : nil)
            .accessibilityHidden(true)
    }

    /// A real switch: the state is what it shows, not a command to read.
    private var readinessToggle: some View {
        let warm = dictation.keyboardSessionEnabled
        return Toggle(isOn: Binding(
            get: { dictation.keyboardSessionEnabled },
            set: { on in
                guard on != dictation.keyboardSessionEnabled else { return }
                if FullKeyboardSettings().haptics { warmTap.toggle() }
                withAnimation(HexMotion.settleAnimation(reduceMotion: reduceMotion)) {
                    dictation.toggleWarmSession()
                }
            }
        )) {
            HStack(spacing: 12) {
                // `TellAppleTarget` leads the row; no second symbol beside it.
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ready now")
                        .font(.body)
                        .foregroundStyle(HexTheme.textBase)
                    Text(InstantStartStatus.verlaufLine(dictation))
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        // Build 45 (Spec §3): the full purpose wraps (two lines at 375 pt), never cut with „…“.
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .accessibilityIdentifier("warm-toggle-subtitle")
                }
            }
        }
        .tint(HexTheme.success)
        .accessibilityHint(warm ? String(localized: "Releases the microphone.") : String(localized: "Keeps the microphone ready for the Tell keyboard."))
        .accessibilityIdentifier("warm-toggle")
    }
}

private struct HistoryRecordingEdge: ViewModifier {
    let dictation: DictationController
    /// Only scrolling history fades into the recorder. A resting empty state keeps full
    /// contrast, even where its last line sits just above the recorder.
    let fadesContent: Bool
    /// Grows with the text size, as the Dictate button does, so no text shows through it.
    @ScaledMetric(relativeTo: .headline) private var recorderHeight: CGFloat = HistoryLayout.recorderHeight

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.listStyle(.insetGrouped)
                .scrollEdgeEffectStyle(.soft, for: .bottom)
                .contentMargins(.bottom, recorderHeight, for: .scrollContent)
                // The system tracks the tab bar. Soften the extra height of
                // the recorder on the scrolling content alone.
                .mask {
                    VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: fadesContent ? [.black, .black.opacity(0.08), .clear] : [.black],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: recorderHeight)
                    }
                    // Reach under the navigation bar so the large title stays visible.
                    .ignoresSafeArea(edges: .top)
                }
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    HistoryRecorder(dictation: dictation)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, HistoryLayout.margin)
                        .padding(.top, 8)
                        .padding(.bottom, HistoryLayout.recorderGap)
                }
        } else {
            content.listStyle(.insetGrouped)
        }
    }
}

@available(iOS 26, *)
struct HistoryRecorder: View {
    let dictation: DictationController
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    private var solid: Bool { opaque || contrast == .increased }

    /// Done was tapped: the recorder keeps its shape for 0.46 s while the voice
    /// pulls tight into the arrow and leaves (`TellVoiceRibbon`).
    @State private var wasRecording = false
    /// The glass Done's size, so its plain twin takes exactly its place.
    @State private var doneSize = CGSize(width: 88, height: 52)

    var body: some View {
        let mode = TellStageMode(dictation.phase)
        // Derived in the body, so the first transcribing frame already keeps the recorder's shape.
        let releasing = mode == .transcribing && wasRecording && !still && !size.isAccessibilitySize
        Group {
            switch releasing && mode == .transcribing ? .recording : mode {
            case .idle, .failed:
                let setup = dictation.primaryActionPreparesModel
                Button { dictation.performPrimaryAction() } label: {
                    HStack(spacing: 8) {
                        if setup {
                            Image(systemName: "arrow.down.circle")
                        } else {
                            TellMarkView(size: 21, color: HexTheme.textContrast).accessibilityHidden(true)
                        }
                        Text(setup ? String(localized: "Set up") : String(localized: "Dictate"))
                    }
                    .font(.headline)
                    .foregroundStyle(HexTheme.textContrast)
                    .frame(minHeight: 44)
                    .padding(.horizontal, 14)
                    .contentShape(Rectangle())
                }
                .modifier(RecordingAction(solid: solid))
                .transition(HistoryRecorder.swap)
            case .recording:
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 10) {
                        HStack(spacing: 8) {
                            CancelDictationButton(confirmation: dictation.cancelConfirmation, action: dictation.cancelTapped) {
                                Image(systemName: "xmark").frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .opacity(releasing ? 0 : 1)
                            // Always a living sign of the recording, at large text too: the voice keeps 56 pt.
                            TellVoiceRibbon(phase: releasing ? .released : .live,
                                            meter: { [weak dictation] in dictation?.loudnessDB ?? -120 },
                                            shaftRatio: 0.2)
                                .frame(minWidth: 56, maxWidth: .infinity).frame(height: 44)
                            Text(HexTheme.formatClock(TimeInterval(dictation.recordingWholeSeconds)))
                                .monospacedDigit().font(.subheadline).fixedSize()
                                .accessibilityLabel("Recording").accessibilityValue(HexTheme.formatClock(TimeInterval(dictation.recordingWholeSeconds)))
                                .opacity(releasing ? 0 : 1)
                        }
                        .padding(.trailing, 14).frame(minHeight: 52)
                        .background { if solid { Capsule().fill(.background).stroke(.primary) } }
                        .glassEffect(solid ? .identity : .regular, in: .capsule)
                        if releasing {
                            // Done leaves with the arrow. Glass ignores opacity, so a plain twin fades out.
                            ReleasedDone(accessibilitySize: size.isAccessibilitySize, size: doneSize)
                                .transition(.identity)
                        } else {
                            Button { dictation.finishRecording() } label: {
                                doneLabel
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }.accessibilityLabel("Done").modifier(RecordingAction(solid: solid))
                            .onGeometryChange(for: CGSize.self) { $0.size } action: { doneSize = $0 }
                            .transition(.identity)
                        }
                    }.fixedSize(horizontal: false, vertical: true)
                    .allowsHitTesting(!releasing)
                }
                .transition(HistoryRecorder.swap)
            case .transcribing:
                HStack { ProgressView(); Text("Transcribing…") }
                    .padding(.horizontal, 20).frame(minHeight: 52)
                    .background { if solid { Capsule().fill(.background).stroke(.primary) } }
                    .glassEffect(solid ? .identity : .regular, in: .capsule)
                    .transition(HistoryRecorder.swap)
            case .preparing, .permission:
                TellVerlaufStageBar(dictation: dictation)
                    .transition(HistoryRecorder.swap)
            }
        }
        .animation(still ? .easeOut(duration: 0.1) : .smooth(duration: 0.26), value: mode)
        .animation(.smooth(duration: 0.26), value: wasRecording)
        .task(id: mode) {
            switch mode {
            case .recording:
                wasRecording = true
            case .transcribing:
                guard wasRecording else { return }
                // The arrow has left the pill well before its flight ends: no empty frame after it.
                do { try await Task.sleep(for: TellVoiceRibbon.draw + TellVoiceRibbon.flight * 0.7) } catch { return }
                wasRecording = false
            default:
                wasRecording = false
            }
        }
    }
}

@available(iOS 26, *)
extension HistoryRecorder {
    /// One content in the recorder's place at a time. The outgoing one leaves at once and only
    /// the new one fades in: in Build 42 „Wandle um…“ with its spinner and „Diktieren“ with its
    /// apple sat on top of each other for about three frames while both faded.
    static let swap: AnyTransition = .asymmetric(insertion: .opacity, removal: .identity)
}

@available(iOS 26, *)
private extension HistoryRecorder {
    @ViewBuilder var doneLabel: some View {
        Group {
            if size.isAccessibilitySize { Image(systemName: "checkmark") }
            else { Text("Done").fixedSize() }
        }
        .font(.headline)
        .foregroundStyle(HexTheme.textContrast)
    }
}

/// The Done button's look without glass, fading while the voice pulls into the arrow.
private struct ReleasedDone: View {
    let accessibilitySize: Bool
    let size: CGSize
    @State private var gone = false

    var body: some View {
        Group {
            if accessibilitySize { Image(systemName: "checkmark") }
            else { Text("Done").fixedSize() }
        }
        .font(.headline)
        .foregroundStyle(HexTheme.textContrast)
        .frame(width: size.width, height: size.height)
        .background(HexTheme.bgContrast, in: .capsule)
        .opacity(gone ? 0 : 1)
        .accessibilityHidden(true)
        .onAppear { withAnimation(.easeIn(duration: 0.2)) { gone = true } }
    }
}

/// Idle and finished actions stay monochrome; Signal Vermilion belongs to active voice state.
@available(iOS 26, *)
private struct RecordingAction: ViewModifier {
    let solid: Bool
    func body(content: Content) -> some View {
        let tint = HexTheme.bgContrast
        if solid {
            content.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(tint)
        } else {
            content.buttonStyle(.glassProminent).tint(tint)
        }
    }
}

/// The Tell voice-wave stage with its controls. Its own view, so stage changes never redraw the Verlauf list.
struct TellVerlaufStageBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var dictation: DictationController

    @ScaledMetric(relativeTo: .body) private var stageWellHeight: CGFloat = TellRecordingCapsule.height
    @ScaledMetric(relativeTo: .body) private var stageControlHeight: CGFloat = TellRecordingCapsule.control
    private static let stageInset: CGFloat = TellRecordingCapsule.inset
    @ScaledMetric(relativeTo: .body) private var stageCancelWidth: CGFloat = TellRecordingCapsule.control
    @ScaledMetric(relativeTo: .body) private var stageDoneWidth: CGFloat = TellRecordingCapsule.doneWidth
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
        dictation.primaryActionPreparesModel ? String(localized: "Set up") : String(localized: "Dictate")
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

        let cancelWidth = dictation.cancelConfirmation.isArmed ? CancelConfirmation.promptWidth : stageCancelWidth
        let leadInset: Float = showRecordingControls
            ? Float(Self.stageInset + cancelWidth + TellRecordingCapsule.waveGap)
            : 0.0
        let trailInset: Float = if showRecordingControls {
            Float(Self.stageInset + stageDoneWidth + TellRecordingCapsule.waveGap)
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
                edgeFade: TellRecordingCapsule.edgeFade,
                loudnessProvider: { [weak dictation] in dictation?.loudnessDB ?? -120.0 }
            )
            .clipShape(Capsule())
            .opacity(showScope ? 1.0 : 0.0)
            .allowsHitTesting(false)

            HStack(spacing: 10) {
                CancelDictationButton(confirmation: dictation.cancelConfirmation) {
                    withAnimation(HexMotion.stageAnimation(reduceMotion: reduceMotion)) {
                        dictation.cancelTapped()
                    }
                } icon: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(HexTheme.textMuted)
                        .frame(width: stageCancelWidth, height: stageControlHeight)
                        .background(Color(uiColor: TellRecordingCapsule.controlFill(dark: colorScheme == .dark, primary: false)), in: Circle())
                        .frame(minWidth: 44, minHeight: stageWellHeight, alignment: .leading)
                        .contentShape(Rectangle())
                }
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
                    Text("Done")
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(HexTheme.textBase)
                        .frame(width: stageDoneWidth, height: stageControlHeight)
                        .background(Color(uiColor: TellRecordingCapsule.controlFill(dark: colorScheme == .dark, primary: true)), in: Capsule())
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
                        Text("Preparing…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(HexTheme.textMuted)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text("Preparing…"))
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

            Text("Allow microphone access…")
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
    @State private var confirmsDelete = false
    @State private var deleteFailed = false
    @State private var fixingWord: FixingWord?
    @State private var fixFailed = false

    private struct FixingWord: Identifiable {
        let index: Int
        let heard: String
        var id: Int { index }
    }

    /// The entry as stored now, so a fixed word shows at once.
    private var current: TellHistoryEntry {
        companion.history.first { $0.id == entry.id } ?? entry
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 8) {
                    Text(entry.createdAt.formatted(date: .complete, time: .shortened))
                    Text("·")
                    Text(entry.source.localizedLabel)
                }
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)

                TellTappableWordsText(text: current.text) { index in
                    let words = TellWordFix.words(in: current.text)
                    guard words.indices.contains(index) else { return }
                    fixingWord = FixingWord(index: index, heard: words[index].word)
                }
                .font(.title3)
                .lineSpacing(4)
                .foregroundStyle(HexTheme.textBase)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("history-detail-text")

                Text("Tap a word to fix how it is spelled.")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
            }
            .padding(20)
            .containerRelativeFrame(.horizontal)
        }
        .background(HexTheme.bgDeep.ignoresSafeArea())
        .navigationTitle("Dictation")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(copied ? String(localized: "Copied") : String(localized: "Copy"), systemImage: copied ? "checkmark" : "doc.on.doc") {
                    companion.copyHistoryText(current.text)
                    copied = true
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: current.text)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Delete", systemImage: "trash", role: .destructive) { confirmsDelete = true }
                    .confirmationDialog("Delete dictation?", isPresented: $confirmsDelete, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) {
                            if companion.deleteHistory(entry) { dismiss() } else { deleteFailed = true }
                        }
                    }
            }
        }
        .alert("Couldn't delete the entry. Check free storage and try again.", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert("Couldn't save the change. Check free storage and try again.", isPresented: $fixFailed) {
            Button("OK", role: .cancel) {}
        }
        .sheet(item: $fixingWord) { word in
            TellWordFixSheet(companion: companion, heard: word.heard) { written in
                let fixed = TellWordFix.replacingWord(at: word.index, in: current.text, with: written)
                if fixed != current.text, !companion.correctHistoryText(current, to: fixed) { fixFailed = true }
            }
        }
    }
}

/// One row of History's profile menu: the default profile (`id` empty) or a profile from the Mac.
struct TellProfileChoice: Hashable {
    let id: String
    let name: String

    /// The default profile first, named as the keyboard's menu names it, then the Mac's profiles.
    static func all(_ profiles: [DictationProfile]) -> [TellProfileChoice] {
        [TellProfileChoice(id: "", name: String(localized: "Default profile"))]
            + profiles.map { TellProfileChoice(id: $0.id.uuidString, name: $0.name) }
    }

    /// A selection whose profile the Mac deleted or renamed away shows as the default profile,
    /// the one dictation then uses (`MobileProfiles.active`), never as an empty menu.
    static func selected(_ id: String, in choices: [TellProfileChoice]) -> TellProfileChoice {
        choices.first { $0.id == id } ?? choices[0]
    }
}
