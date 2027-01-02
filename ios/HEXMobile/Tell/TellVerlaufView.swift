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
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage(MobileProfiles.selectionKey, store: TellAppGroup.defaults) private var selectedProfile = ""
    @Bindable var dictation: DictationController
    @Bindable var companion: TellCompanionStore
    var setupMonitor: KeyboardSetupMonitor
    var keyboardSpeech: KeyboardSpeechPreparation
    let onOpenSetup: () -> Void
    let onOpenSettings: () -> Void
    @State private var held: KeyboardHeldDictation?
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

    var body: some View {
        let notice = priorityNotice
        NavigationStack {
            List {
                if let notice {
                    Section {
                        banner(notice)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }

                if showsInstantStart {
                    HistoryInstantStart(dictation: dictation)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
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

                if #unavailable(iOS 26) {
                    Section {
                        TellVerlaufStageBar(dictation: dictation, openSetup: openRemainingSetup)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                historySection
            }
            .animation(HexMotion.stageAnimation(reduceMotion: reduceMotion), value: stageMode)
            .task(id: copiedEntryID) {
                guard copiedEntryID != nil else { return }
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                copiedEntryID = nil
            }
            .tellCopiedFeedback(copiedEntryID) { $0 != nil }
            .tellCopiedFeedback(dictation.copied) { $0 }
            .modifier(HistoryRecordingEdge(dictation: dictation, fadesContent: !companion.history.isEmpty,
                                           openSetup: openRemainingSetup))
            .contentMargins(.top, 4, for: .scrollContent)
            .listSectionSpacing(16)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                companion.drainKeyboardSpool()
                refreshHeldDictation()
                setupMonitor.refresh()
            }
            .background(HexTheme.bgDeep.ignoresSafeArea())
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.large)
            .onChange(of: dictation.phase) { _, _ in
                dismissedFailure = nil
                refreshHeldDictation()
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { refreshHeldDictation() }
            }
            .task(id: held?.id) {
                guard let held, held.recordingID == nil else { return }
                let expiry = held.finishedAt + KeyboardHeldDictation.offerWindow
                do { try await Task.sleep(for: .seconds(max(0, expiry - Date().timeIntervalSince1970))) }
                catch { return }
                refreshHeldDictation()
            }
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
                if setupMonitor.keyboardWentMissing {
                    // A persistent speech error or a recovery must not block keyboard repair.
                    if notice != .missingKeyboard {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(LocalizedStringKey(OnboardingCopy.setupActionKey), action: onOpenSetup)
                                .accessibilityIdentifier("keyboard-missing-open-settings")
                        }
                    }
                } else if HistorySetup.showsSetupRow(stepsLeft: stepsLeft, sessionOn: dictation.keyboardSessionEnabled,
                                                     buttonSetsUp: dictation.primaryActionPreparesModel),
                          stageMode != .recording, stageMode != .transcribing {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Set up", action: onOpenSetup)
                            .accessibilityLabel(Text("Finish setup, \(stepsLeft) left"))
                    }
                }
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

    private var showsInstantStart: Bool {
        switch stageMode {
        case .recording, .transcribing: false
        case .preparing, .permission: dictation.keyboardSessionEnabled
        case .idle, .failed: dictation.keyboardSessionEnabled || !dictation.primaryActionPreparesModel
        }
    }

    private var stepsLeft: Int {
        setupMonitor.stepsLeft(modelReady: dictation.setupModelReady(keyboard: keyboardSpeech))
    }

    private func refreshHeldDictation() {
        held = HistoryNotice.uninserted(in: dictation.keyboardBridge, at: Date().timeIntervalSince1970)
    }

    /// Set up on the button below prepares the model itself; the sheet is for the steps besides it.
    private func openRemainingSetup() {
        if setupMonitor.stepsLeft(modelReady: true) > 0 { onOpenSetup() }
    }

    private var missingKeyboard: some View {
        KeyboardMissingBanner {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }

    private var priorityNotice: HistoryNotice? {
        var failure: String?
        if case .failed(let message) = dictation.phase, dismissedFailure != message { failure = message }
        return HistoryNotice.first(
            recoveries: dictation.pendingRecoveries.count, held: held, partial: dictation.recordingNotice,
            failure: failure, missingKeyboard: setupMonitor.keyboardWentMissing,
            needsPaste: setupMonitor.needsAllowPasteSetting, downloading: dictation.multilingualDownload.status != nil,
            language: dictation.languageNotice, warmHint: showsWarmOrangeDotHint
        )
    }

    @ViewBuilder
    private func banner(_ notice: HistoryNotice) -> some View {
        switch notice {
        case .recovery(let count):
            recoveryBanner(count: count)
        case .uninserted(let draft):
            TellNotice(
                icon: "doc.on.clipboard",
                detail: Text("Dictation not inserted"),
                action: .init(title: Text(copiedEntryID == draft.id ? "Copied" : "Copy")) {
                    refreshHeldDictation()
                    guard let held, held.id == draft.id else { return }
                    copy(id: held.id, text: held.text)
                }
            )
            .accessibilityIdentifier("history-uninserted")
        case .failure(let message):
            errorBanner(
                dictation.languageOffer == nil ? message : dictation.languageOfferLine ?? message,
                offer: dictation.languageOffer
            )
        case .missingKeyboard:
            missingKeyboard
        case .allowPaste:
            AllowPasteBanner(
                openSettings: {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                },
                dismiss: { setupMonitor.dismissAllowPasteSetting() }
            )
        case .download:
            MultilingualModelStatus(
                download: dictation.multilingualDownload,
                retry: { dictation.retryMultilingualParakeet() },
                turnOff: { dictation.turnOffMultilingualParakeet() },
                useMobileData: { dictation.useMobileDataForMultilingualParakeet() }
            )
        case .message(let message):
            noticeBanner(message)
        case .warmHint:
            warmOrangeDotHint
        }
    }

    private var showsWarmOrangeDotHint: Bool {
        dictation.keyboardSessionEnabled && !warmOrangeDotHintSeen
            && stageMode != .recording && stageMode != .transcribing
    }

    /// Shown once to explain the system microphone indicator.
    private var warmOrangeDotHint: some View {
        TellNotice(
            icon: "bolt.fill",
            detail: Text("Instant start keeps the microphone open. The orange dot shows when it’s on."),
            action: .init(title: Text("Got it"), identifier: "warm-orange-dot-hint-done") {
                withAnimation(HexMotion.settleAnimation(reduceMotion: reduceMotion)) {
                    warmOrangeDotHintSeen = true
                }
            }
        )
        .accessibilityIdentifier("warm-orange-dot-hint")
    }

    // MARK: - Chronological Dictation History

    @ViewBuilder
    private var historySection: some View {
        if companion.history.isEmpty {
            emptyState
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        } else {
            ForEach(companion.historyGroups) { group in
                Section {
                    ForEach(group.items) { entry in
                        historyRow(entry)
                            .listRowBackground(entry.id == freshEntryID ? HexTheme.warmMic.opacity(0.10) : HexTheme.bgBase)
                            .accessibilityIdentifier(entry.id == freshEntryID ? "history-row-fresh" : "history-row")
                            .listRowInsets(EdgeInsets(top: 10, leading: HistoryLayout.margin,
                                                      bottom: 10, trailing: 6))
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
        return HStack(spacing: 8) {
            Button { selectedID = entry.id } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: entry.text)
                        .font(.body)
                        .foregroundStyle(HexTheme.textBase)
                        .lineLimit(2)
                    Text(entry.createdAt, style: .time)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(HexTheme.textMuted)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityHint("Opens the whole dictation.")
            .accessibilityActions {
                Button("Copy") { copy(entry) }
                historyActions(entry)
            }

            Button { copy(entry) } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.subheadline)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: copied)
                    .foregroundStyle(copied ? HexTheme.textBase : HexTheme.textMuted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(copied ? String(localized: "Copied") : String(localized: "Copy"))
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
        copy(id: entry.id, text: entry.text)
    }

    private func copy(id: String, text: String) {
        companion.copyHistoryText(text)
        copiedEntryID = id
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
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
            dismiss: {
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

/// The list has one notice slot. Never acknowledge a keyboard draft just by displaying or copying it.
enum HistoryNotice: Equatable {
    case recovery(Int), uninserted(KeyboardHeldDictation), message(String), failure(String)
    case missingKeyboard, allowPaste, download, warmHint

    @MainActor static func uninserted(in bridge: KeyboardBridge, at now: TimeInterval) -> KeyboardHeldDictation? {
        guard let held = bridge.heldDictation, !bridge.hasDelivered(held.id),
              held.delivery(in: nil, at: now) == .offer else { return nil }
        return held
    }

    static func first(
        recoveries: Int, held: KeyboardHeldDictation?, partial: String?, failure: String?,
        missingKeyboard: Bool, needsPaste: Bool, downloading: Bool, language: String?, warmHint: Bool
    ) -> Self? {
        if recoveries > 0 { return .recovery(recoveries) }
        if let held { return .uninserted(held) }
        if let partial { return .message(partial) }
        if let failure { return .failure(failure) }
        if missingKeyboard { return .missingKeyboard }
        if needsPaste { return .allowPaste }
        if downloading { return .download }
        if let language { return .message(language) }
        return warmHint ? .warmHint : nil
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

    static let offKey = "Music keeps playing. Dictation starts instantly."
    static func verlaufLine(_ dictation: DictationController) -> String {
        dictation.keyboardSessionEnabled
            ? line(dictation)
            : String(localized: String.LocalizationValue(offKey))
    }
}

enum HistorySetup {
    static func showsSetupRow(stepsLeft: Int, sessionOn: Bool, buttonSetsUp: Bool) -> Bool {
        stepsLeft > 0 && !sessionOn && !buttonSetsUp
    }
}

/// The live session is independent of the default duration in Settings.
private struct HistoryInstantStart: View {
    let dictation: DictationController
    @State private var warmTap = false

    var body: some View {
        Toggle(isOn: Binding(
            get: { dictation.keyboardSessionEnabled },
            set: { on in
                guard on != dictation.keyboardSessionEnabled else { return }
                if FullKeyboardSettings().haptics { warmTap.toggle() }
                dictation.toggleWarmSession()
            }
        )) {
            Text("Instant start")
                .font(.subheadline.weight(.medium))
            if dictation.keyboardSessionEnabled {
                Text(InstantStartStatus.line(dictation))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(HexTheme.textMuted)
                    .accessibilityIdentifier("warm-toggle-subtitle")
            }
        }
        .tint(nil)
        .frame(minHeight: 44)
        .sensoryFeedback(.selection, trigger: warmTap)
        .accessibilityHint(dictation.keyboardSessionEnabled
            ? String(localized: "Releases the microphone.") : InstantStartStatus.verlaufLine(dictation))
        .accessibilityIdentifier("warm-toggle")
    }
}

private struct HistoryRecordingEdge: ViewModifier {
    let dictation: DictationController
    /// Only scrolling history fades into the recorder. A resting empty state keeps full
    /// contrast, even where its last line sits just above the recorder.
    let fadesContent: Bool
    let openSetup: () -> Void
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
                    HistoryRecorder(dictation: dictation, openSetup: openSetup)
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
    var openSetup: () -> Void = {}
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
                Button { dictation.performPrimaryAction(openSetup: openSetup) } label: {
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
                TellVerlaufStageBar(dictation: dictation, openSetup: openSetup)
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
    var openSetup: () -> Void = {}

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
                    dictation.performPrimaryAction(openSetup: openSetup)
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
