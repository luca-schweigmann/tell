import SwiftUI
import TellShared
import UIKit

private extension DictationBarAutoStart {
    var label: String {
        switch self {
        case .never: String(localized: "Never")
        case .whenSwitching: String(localized: "On switch")
        case .always: String(localized: "Always")
        }
    }
}

private extension KeyHapticStrength {
    var label: String {
        switch self {
        case .light: String(localized: "Light")
        case .medium: String(localized: "Medium")
        case .strong: String(localized: "Strong")
        }
    }
}

private enum HexKeySide: CaseIterable {
    case left
    case right

    var label: String {
        switch self {
        case .left: String(localized: "Left")
        case .right: String(localized: "Right")
        }
    }
}

/// Erweitert › Offline-Modell: one choice for the speech model that Tell downloads.
enum OfflineSpeechModel: CaseIterable {
    case cohere
    case denglisch
    case apple

    /// The best offline model dictates while both are on; Multilingual then stays as its fallback.
    static func current(cohere: Bool, denglisch: Bool) -> OfflineSpeechModel {
        cohere ? .cohere : denglisch ? .denglisch : .apple
    }

    /// Both downloads need at least 8 GB of memory (`D-021`); one already on stays.
    static func availableModels(fitsLargeOffline: Bool, cohere: Bool, denglisch: Bool) -> [OfflineSpeechModel] {
        allCases.filter { model in
            switch model {
            case .apple: true
            case .denglisch: fitsLargeOffline || denglisch
            case .cohere: fitsLargeOffline || cohere
            }
        }
    }

    /// Only Apple's fits this iPhone: a line that says why, not a choice of one.
    static func showsSingleOptionNote(_ models: [OfflineSpeechModel]) -> Bool {
        models == [.apple]
    }

    /// Its download status shows only while it is the choice in use, not while it is on as
    /// the fallback of the best one.
    static func showsMultilingualStatus(cohere: Bool, denglisch: Bool) -> Bool {
        current(cohere: cohere, denglisch: denglisch) == .denglisch
    }

    /// Multilingual stays on as the fallback of the best one only once it is on the iPhone. Still
    /// downloading, it goes off: its status is hidden then, so nobody could see or stop it.
    static func keepsMultilingualFallbackWhenChoosingCohere(wasEnabled: Bool, isDownloaded: Bool) -> Bool {
        wasEnabled && isDownloaded
    }

    enum ToggleStep: Equatable {
        case setCohere(Bool)
        case setMultilingual(Bool)
    }

    /// What a tap on `choice` changes, off before on: turning Multilingual off drops a load beside
    /// the engine that dictates (`modelPrepGeneration`), so after Cohere it would drop Cohere's.
    static func switchSteps(
        to choice: OfflineSpeechModel,
        currentCohere: Bool,
        currentMultilingual: Bool,
        isMultilingualDownloaded: Bool
    ) -> [ToggleStep] {
        let cohere = choice == .cohere
        let multilingual = switch choice {
        case .cohere:
            keepsMultilingualFallbackWhenChoosingCohere(
                wasEnabled: currentMultilingual,
                isDownloaded: isMultilingualDownloaded
            )
        case .denglisch: true
        case .apple: false
        }
        var steps: [ToggleStep] = []
        if currentCohere, !cohere { steps.append(.setCohere(false)) }
        if currentMultilingual, !multilingual { steps.append(.setMultilingual(false)) }
        if !currentCohere, cohere { steps.append(.setCohere(true)) }
        if !currentMultilingual, multilingual { steps.append(.setMultilingual(true)) }
        return steps
    }

    static var singleOptionNote: String {
        String(localized: "Ready right away with no download. Higher-accuracy offline recognition needs an iPhone with at least 8 GB of memory.")
    }

    var label: String {
        switch self {
        case .cohere: String(localized: "Best accuracy (Recommended)")
        case .denglisch: String(localized: "Mixed languages")
        case .apple: String(localized: "Apple (ready now)")
        }
    }

    @MainActor
    var detail: String {
        switch self {
        case .cohere:
            String(
                format: String(localized: "German, English and 12 more languages offline (%@)."),
                CohereNanoDownload.downloadSize
            )
        case .denglisch:
            String(
                format: String(localized: "Mix German and English. 25 languages offline (%@)."),
                ParakeetUltraTranscriber.downloadSize
            )
        case .apple:
            String(localized: "No download. Less accurate with technical terms.")
        }
    }
}

/// Einstellungen › Erweitert: everything most people never need, in a few groups with at most
/// one line of explanation per row. What Tell decides by itself is not here, except for someone
/// who set it differently before (`ChangedSetting`).
struct AdvancedSettingsPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var dictation: DictationController
    /// `KeyboardSetupMonitor.fullAccessOn`.
    let fullAccessOn: Bool
    /// From the keyboard's note after a dictation it couldn't translate: starts at that row.
    var opensAtTranslation = false

    static let translationRow = "translation"

    private var startRow: String? {
        opensAtTranslation ? Self.translationRow : nil
    }
    /// The Strength row is always there once Haptics is on, also on a fresh install at default Light.
    static func showsHapticStrength(hapticsOn: Bool) -> Bool { hapticsOn }
    @State private var revision = 0
    /// Read when the page opens, so a row doesn't vanish under the finger that turns it back.
    @State private var changed: [ChangedSetting] = []
    @State private var offersCohereMode = false
    @State private var cohereNano = CohereNanoSettings().isEnabled
    @State private var preciseDenglisch = KeyboardParakeetSettings.normalizeRouteBIfNeeded()
    @State private var emojiHistoryEmpty = EmojiUsageStore().isEmpty
    @State private var confirmingClearEmoji = false

    /// Tell is an iPhone app, so on an iPad its idiom says phone; the device's model doesn't.
    /// There the keyboard has Apple's iPad rows and no number row.
    private static let runsOnIPad = UIDevice.current.model.hasPrefix("iPad")

    private func toggleBinding(_ get: @escaping () -> Bool, _ set: @escaping (Bool) -> Void) -> Binding<Bool> {
        Binding(
            get: {
                _ = revision
                return get()
            },
            set: { value in
                set(value)
                revision += 1
            }
        )
    }

    private func keyboardBinding(_ keyPath: WritableKeyPath<FullKeyboardSettings, Bool>) -> Binding<Bool> {
        toggleBinding(
            { FullKeyboardSettings()[keyPath: keyPath] },
            { value in
                var current = FullKeyboardSettings()
                current[keyPath: keyPath] = value
            }
        )
    }

    var body: some View {
        SettingsPageScaffold(title: "Advanced", startsAt: startRow) {
            if !changed.isEmpty { changedSection }
            dictationSection
            keyboardSection
            offlineModelSection
            TypingDataSection()
        }
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: cohereNano)
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: preciseDenglisch)
        .onAppear {
            changed = ChangedSetting.changed().filter { $0 != .keyFlicks || Self.runsOnIPad }
            offersCohereMode = CohereNanoSettings().transcriptMode != .clean
            cohereNano = CohereNanoSettings().isEnabled
            preciseDenglisch = KeyboardParakeetSettings.normalizeRouteBIfNeeded()
            emojiHistoryEmpty = EmojiUsageStore().isEmpty
            revision += 1
        }
    }

    // MARK: Von dir geändert

    @ViewBuilder private var changedSection: some View {
        SettingsSectionHeader(title: "Changed by you")

        SettingsCard {
            ForEach(Array(changed.enumerated()), id: \.element) { index, setting in
                if index > 0 { SettingsDivider() }
                SettingsToggleRow(
                    title: setting.title,
                    detail: setting.detail,
                    isOn: toggleBinding(
                        { setting.isOn() },
                        { on in
                            if setting == .warmLiveActivity {
                                dictation.setShowWarmLiveActivity(on)
                            } else {
                                setting.set(on)
                            }
                        }
                    )
                )
            }
        }
        .accessibilityIdentifier("settings-changed")
    }

    // MARK: Diktat

    @ViewBuilder private var dictationSection: some View {
        SettingsSectionHeader(title: "Dictation")

        SettingsCard {
            TranslateDictationRow()
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(minHeight: 50)
                .id(Self.translationRow)

            SettingsDivider()

            // With a car, headset or headphones connected (`MicrophoneRoute`).
            SettingsMenuRow(
                title: String(localized: "Microphone"),
                detail: String(localized: "For car and headset"),
                items: MicrophoneChoice.allCases,
                selected: dictation.microphone,
                label: \.label
            ) { dictation.setMicrophone($0) }
        }
    }

    // MARK: Tastatur

    @ViewBuilder private var keyboardSection: some View {
        let keyboard = { _ = revision; return FullKeyboardSettings() }()

        SettingsSectionHeader(title: "Keyboard")

        SettingsCard {
            if keyboard.isEnabled {
                SettingsToggleRow(title: String(localized: "Autocorrect"), isOn: keyboardBinding(\.autocorrect))
                SettingsDivider()
                SettingsToggleRow(
                    title: String(localized: "Suggest swear words"),
                    isOn: keyboardBinding(\.suggestSwearWords)
                )
                SettingsDivider()
                if !Self.runsOnIPad {
                    SettingsToggleRow(title: String(localized: "Number row"), isOn: keyboardBinding(\.numberRow))
                    SettingsDivider()
                }
                SettingsMenuRow(
                    title: String(localized: "Tell key"),
                    items: HexKeySide.allCases,
                    selected: keyboard.hexKeyOnLeft ? .left : .right,
                    label: \.label
                ) { side in
                    FullKeyboardSettings().hexKeyOnLeft = side == .left
                    revision += 1
                }
            } else {
                SettingsMenuRow(
                    title: String(localized: "Auto-start"),
                    items: DictationBarAutoStart.allCases,
                    selected: keyboard.dictationBarAutoStart,
                    label: \.label
                ) { choice in
                    FullKeyboardSettings().dictationBarAutoStart = choice
                    revision += 1
                }
            }

            SettingsDivider()

            SettingsToggleRow(
                title: String(localized: "Haptics"),
                detail: fullAccessOn ? nil : String(localized: "Needs Full Access"),
                isOn: keyboardBinding(\.haptics)
            )

            if Self.showsHapticStrength(hapticsOn: keyboard.haptics) {
                SettingsDivider()
                SettingsMenuRow(
                    title: String(localized: "Haptic strength"),
                    items: KeyHapticStrength.allCases,
                    selected: keyboard.hapticStrength,
                    label: \.label
                ) { strength in
                    FullKeyboardSettings().hapticStrength = strength
                    revision += 1
                    // One key tick at it, as the keyboard's keys will feel.
                    UIImpactFeedbackGenerator(style: FullKeyboardView.keyTickStyle(strength))
                        .impactOccurred(intensity: FullKeyboardView.keyTickIntensity(strength))
                }
            }

            if !emojiHistoryEmpty {
                SettingsDivider()
                SettingsDeleteRow(title: String(localized: "Clear emoji history")) {
                    confirmingClearEmoji = true
                }
                .confirmationDialog("Clear emoji history?", isPresented: $confirmingClearEmoji, titleVisibility: .visible) {
                    Button("Clear", role: .destructive) {
                        EmojiUsageStore().clear()
                        emojiHistoryEmpty = true
                    }
                }
            }
        }
    }

    // MARK: Offline-Modell

    private var offlineModels: [OfflineSpeechModel] {
        OfflineSpeechModel.availableModels(
            fitsLargeOffline: MultilingualParakeetSettings.fits(),
            cohere: cohereNano,
            denglisch: preciseDenglisch
        )
    }

    @ViewBuilder private var multilingualStatus: some View {
        MultilingualModelStatus(
            download: dictation.multilingualDownload,
            retry: { dictation.retryMultilingualParakeet() },
            turnOff: { preciseDenglisch = false },
            useMobileData: { dictation.useMobileDataForMultilingualParakeet() }
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 12)

        KeyboardParakeetStatus(
            download: KeyboardParakeetDownload.shared,
            multilingual: true,
            offersMobileData: true
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    @ViewBuilder private var offlineModelSection: some View {
        let model = OfflineSpeechModel.current(cohere: cohereNano, denglisch: preciseDenglisch)

        // Every choice readable at once, the one in use ticked: no menu value that looks greyed out.
        SettingsSectionHeader(title: "Speech recognition")

        SettingsCard {
            VStack(spacing: 0) {
                if OfflineSpeechModel.showsSingleOptionNote(offlineModels) {
                    SettingsRowLabel(title: OfflineSpeechModel.apple.label, detail: OfflineSpeechModel.singleOptionNote)
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .accessibilityElement(children: .combine)
                } else {
                    ForEach(Array(offlineModels.enumerated()), id: \.offset) { index, choice in
                        if index > 0 { SettingsDivider() }
                        offlineModelRow(choice, isSelected: choice == model)
                        // Only the choice in use has a status, right under its own row.
                        if choice == .cohere, model == .cohere { cohereRows }
                        if choice == .denglisch,
                           OfflineSpeechModel.showsMultilingualStatus(cohere: cohereNano, denglisch: preciseDenglisch) {
                            multilingualStatus
                        }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings-offline-model")
        }
        // For the status rows' Turn off; after `selectOfflineModel` both find nothing left to do.
        .onChange(of: preciseDenglisch) { _, enabled in
            applyPreciseDenglisch(enabled)
        }
        .onChange(of: cohereNano) { _, enabled in
            dictation.setCohereNano(enabled: enabled)
        }
    }

    private func applyPreciseDenglisch(_ enabled: Bool) {
        let currentEffective = KeyboardParakeetSettings.isPreciseDenglischEnabled()
        let currentUltra = MultilingualParakeetSettings().isEnabled
        let currentKbd = KeyboardParakeetSettings().isEnabled
        guard enabled != currentEffective || enabled != currentUltra || enabled != currentKbd else { return }
        // Its row also offers mobile data for the keyboard's model, kept as `.english`.
        SpeechModelDownloadNetwork.shared.forgetMobileData(for: .multilingual)
        SpeechModelDownloadNetwork.shared.forgetMobileData(for: .english)
        KeyboardParakeetSettings.setPreciseDenglisch(enabled)
        KeyboardParakeetSettings().setKeyboardState(nil)
        dictation.multilingualParakeetChanged()
    }

    /// Applies each step right away: SwiftUI doesn't promise the order of two `onChange`.
    private func selectOfflineModel(_ choice: OfflineSpeechModel) {
        let steps = OfflineSpeechModel.switchSteps(
            to: choice,
            currentCohere: cohereNano,
            currentMultilingual: preciseDenglisch,
            isMultilingualDownloaded: ParakeetUltraModel.isDownloaded()
        )
        for step in steps {
            switch step {
            case .setCohere(let enabled):
                cohereNano = enabled
                dictation.setCohereNano(enabled: enabled)
            case .setMultilingual(let enabled):
                preciseDenglisch = enabled
                applyPreciseDenglisch(enabled)
            }
        }
    }

    private func offlineModelRow(_ choice: OfflineSpeechModel, isSelected: Bool) -> some View {
        Button {
            selectOfflineModel(choice)
        } label: {
            HStack(spacing: 12) {
                SettingsRowLabel(title: choice.label, detail: choice.detail)
                Spacer(minLength: 8)
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(HexTheme.textBase)
                    .opacity(isSelected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder private var cohereRows: some View {
        let cohere = { _ = revision; return CohereNanoSettings() }()

        if offersCohereMode {
            SettingsDivider()
            SettingsMenuRow(
                title: String(localized: "Transcript"),
                items: CohereTranscriptMode.allCases,
                selected: cohere.transcriptMode,
                label: \.label
            ) { mode in
                CohereNanoSettings().transcriptMode = mode
                revision += 1
            }
        }

        SettingsDivider()
        SpokenLanguagesRow(dictation: dictation)

        MultilingualModelStatus(
            download: dictation.cohereDownload.transfer,
            statusText: dictation.cohereDownload.status,
            turnOffLabel: "Turn off",
            identifier: "offline-model",
            retry: { dictation.retryCohereNano() },
            turnOff: { cohereNano = false },
            useMobileData: { dictation.useMobileDataForCohereNano() }
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }
}
