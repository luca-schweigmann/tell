import SwiftUI
import UIKit

/// Single choice for live dictation feedback on iOS 26+: off or preview in the keyboard.
/// Live typing into the host field is gone in Build 35; an old "into field" preference
/// migrates to the safe keyboard preview and the setting is written back to preview/off.
enum LiveDictationMode: String, CaseIterable {
    case off
    case preview

    var label: String {
        switch self {
        case .off: String(localized: "Off")
        case .preview: String(localized: "Preview")
        }
    }

    static func read(from settings: LiveDictationSettings = LiveDictationSettings()) -> LiveDictationMode {
        if settings.showsPreview || settings.legacyTypesIntoField { return .preview }
        return .off
    }

    func write(to settings: LiveDictationSettings = LiveDictationSettings()) {
        settings.showsPreview = self == .preview
        settings.typesIntoField = false
    }
}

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

    var label: String {
        switch self {
        case .cohere: String(localized: "Standard (Recommended)")
        case .denglisch: String(localized: "Multilingual")
        case .apple: String(localized: "Apple (built in)")
        }
    }

    @MainActor
    var detail: String {
        switch self {
        case .cohere:
            String(
                format: String(localized: "Most accurate on this iPhone · 14 languages, %@"),
                CohereNanoDownload.downloadSize
            )
        case .denglisch:
            String(
                format: String(localized: "25 languages, even mixed, %@"),
                ParakeetUltraTranscriber.downloadSize
            )
        case .apple:
            String(localized: "No download, ready right away")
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
    static let speechRecognitionRow = "speech-recognition"

    private var startRow: String? {
        if opensAtTranslation { return Self.translationRow }
        return SettingsSnapshotFixture.startsAtSpeechRecognition ? Self.speechRecognitionRow : nil
    }
    /// The Strength row is always there once Haptics is on, also on a fresh install at default Light.
    static func showsHapticStrength(hapticsOn: Bool) -> Bool { hapticsOn }
    @State private var revision = 0
    /// Read when the page opens, so a row doesn't vanish under the finger that turns it back.
    @State private var changed: [ChangedSetting] = []
    @State private var offersCohereMode = false
    @State private var offersCohereLanguage = false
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
            offersCohereLanguage = CohereNanoSettings().language != nil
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

            // While the keyboard records by itself (iOS 26 and later).
            if #available(iOS 26.0, *) {
                SettingsDivider()
                let liveMode = { _ = revision; return LiveDictationMode.read() }()
                SettingsMenuRow(
                    title: String(localized: "Live words"),
                    detail: String(localized: "Shows the text while you speak"),
                    items: LiveDictationMode.allCases,
                    selected: liveMode,
                    label: \.label
                ) { mode in
                    mode.write()
                    revision += 1
                }
            }

            SettingsDivider()

            // With a car, headset or headphones connected (`MicrophoneRoute`).
            SettingsMenuRow(
                title: String(localized: "Microphone"),
                detail: String(localized: "For car and headset"),
                items: MicrophoneChoice.allCases,
                selected: dictation.microphone,
                label: \.label
            ) { dictation.setMicrophone($0) }

            // Always reachable while Tell stays ready, not only for whoever changed it before.
            if dictation.warmDuration.keepsWarm {
                SettingsDivider()
                SettingsMenuRow(
                    title: String(localized: "Instant start duration"),
                    items: WarmSessionDuration.allCases.filter(\.keepsWarm),
                    selected: dictation.warmDuration,
                    label: \.title
                ) { dictation.selectWarmDuration($0) }
            }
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

    /// Both downloads need at least 8 GB of memory (`D-021`); one already on stays.
    private var offlineModels: [OfflineSpeechModel] {
        OfflineSpeechModel.allCases.filter { model in
            switch model {
            case .apple: true
            case .denglisch: MultilingualParakeetSettings.fits() || preciseDenglisch
            case .cohere: MultilingualParakeetSettings.fits() || cohereNano
            }
        }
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
            .id(Self.speechRecognitionRow)

        SettingsCard {
            VStack(spacing: 0) {
                ForEach(Array(offlineModels.enumerated()), id: \.offset) { index, choice in
                    if index > 0 { SettingsDivider() }
                    offlineModelRow(choice, isSelected: choice == model)
                    // A model's status sits right under its own row, never under a neighbour.
                    if choice == .cohere, cohereNano { cohereRows }
                    if choice == .denglisch, preciseDenglisch { multilingualStatus }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings-offline-model")
        }
        .onChange(of: preciseDenglisch) { _, enabled in
            let currentEffective = KeyboardParakeetSettings.isPreciseDenglischEnabled()
            let currentUltra = MultilingualParakeetSettings().isEnabled
            let currentKbd = KeyboardParakeetSettings().isEnabled
            guard enabled != currentEffective || enabled != currentUltra || enabled != currentKbd else { return }
            SpeechModelDownloadNetwork.shared.forgetMobileData()
            KeyboardParakeetSettings.setPreciseDenglisch(enabled)
            KeyboardParakeetSettings().setKeyboardState(nil)
            dictation.multilingualParakeetChanged()
        }
        .onChange(of: cohereNano) { _, enabled in
            dictation.setCohereNano(enabled: enabled)
        }
    }

    private func offlineModelRow(_ choice: OfflineSpeechModel, isSelected: Bool) -> some View {
        Button {
            cohereNano = choice == .cohere
            // The standard offline model keeps the multilingual fallback where it was:
            // it dictates what the standard model can't.
            if choice != .cohere { preciseDenglisch = choice == .denglisch }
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

        if offersCohereLanguage {
            SettingsDivider()
            SettingsMenuRow(
                title: String(localized: "Language"),
                items: [nil] + CohereLanguage.allCases.map(Optional.some),
                selected: cohere.language,
                label: \.settingsName
            ) { language in
                // The language also names the one the steps after recognition use, so Tell
                // gets ready anew.
                CohereNanoSettings().language = language
                revision += 1
                dictation.cohereLanguageChanged()
            }
        }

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

private extension Optional where Wrapped == CohereLanguage {
    var settingsName: String {
        self?.displayName ?? String(localized: "Automatic")
    }
}
