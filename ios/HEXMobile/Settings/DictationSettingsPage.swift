import SwiftUI

/// Single choice for live dictation feedback on iOS 26+: off, preview in the keyboard bar,
/// or typing live into the text field. Backed by `LiveDictationSettings`'s existing keys so
/// existing preferences migrate without data loss.
enum LiveDictationMode: String, CaseIterable {
    case off
    case preview
    case typeIntoField

    var label: String {
        switch self {
        case .off: String(localized: "Off")
        case .preview: String(localized: "In bar")
        case .typeIntoField: String(localized: "Into field")
        }
    }

    var detail: String? {
        switch self {
        case .off, .preview: nil
        case .typeIntoField: String(localized: "Words can change until you stop")
        }
    }

    static func read(from settings: LiveDictationSettings = LiveDictationSettings()) -> LiveDictationMode {
        if settings.typesIntoField { return .typeIntoField }
        if settings.showsPreview { return .preview }
        return .off
    }

    func write(to settings: LiveDictationSettings = LiveDictationSettings()) {
        switch self {
        case .off:
            settings.showsPreview = false
            settings.typesIntoField = false
        case .preview:
            settings.showsPreview = true
            settings.typesIntoField = false
        case .typeIntoField:
            settings.showsPreview = false
            settings.typesIntoField = true
        }
    }
}

/// Settings › Dictation: Style and Language first, then Formatting (hiding controls Verbatim
/// ignores), live words, cleanup/vocabulary, and the speech model + microphone.
struct DictationSettingsPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var dictation: DictationController
    /// From Home's speech model card: the page starts at Speech model in keyboard.
    var opensAtSpeechModel = false
    static let speechModelRow = "speech-model-in-keyboard"
    @State private var revision = 0
    /// Route B (`D-021`): Single opt-in toggle ("Präzise · Denglisch" = Parakeet Ultra) visible
    /// only on ≥ 8 GB iPhones; OFF by default so all users start instantly on Apple `SpeechAnalyzer`.
    @State private var preciseDenglisch = KeyboardParakeetSettings.normalizeRouteBIfNeeded()
    private let preciseDenglischSupported = MultilingualParakeetSettings.fits()

    private var showsStyleFormatting: Bool {
        dictation.style != .verbatim
    }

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

    private var liveMode: LiveDictationMode {
        _ = revision
        return LiveDictationMode.read()
    }

    private var customVocabularyOn: Bool {
        _ = revision
        return CustomVocabularySettings().isEnabled
    }

    var body: some View {
        SettingsPageScaffold(title: "Dictation", startsAt: opensAtSpeechModel ? Self.speechModelRow : nil) {
            SettingsCard {
                HStack(spacing: 12) {
                    SettingsRowLabel(title: String(localized: "Style"))
                    Spacer(minLength: 8)
                    Menu {
                        ForEach(DictationStyle.allCases, id: \.self) { candidate in
                            Button {
                                dictation.setStyle(candidate)
                            } label: {
                                if dictation.style == candidate {
                                    Label(candidate.label, systemImage: "checkmark")
                                } else {
                                    Text(candidate.label)
                                }
                            }
                        }
                    } label: {
                        SettingsMenuValue(value: dictation.style.label)
                    }
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 48)

                DictationLanguageRow(dictation: dictation)

                SettingsDivider()

                TranslateDictationRow()
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(minHeight: 50)
            }

            SettingsSectionHeader(title: "Formatting")

            SettingsCard {
                // After the style, on every path (`DictationPipeline`). Casual lowercases sentence
                // starts by itself, which read as this switch not working (TestFlight build 149).
                SettingsToggleRow(
                    title: String(localized: "Lowercase"),
                    detail: dictation.style == .casual
                        ? String(localized: "Casual starts sentences lowercase anyway. Pick Polished for capitals.")
                        : nil,
                    isOn: toggleBinding(
                        { DictationLowercaseSettings().isEnabled },
                        { DictationLowercaseSettings().isEnabled = $0 }
                    )
                )

                SettingsDivider()

                // Inside the style, on every path (`SpokenLists`).
                SettingsToggleRow(
                    title: String(localized: "Format lists"),
                    detail: String(localized: "Say “first, second” or “bullet” for a list"),
                    isOn: toggleBinding(
                        { DictationListSettings().isEnabled },
                        { DictationListSettings().isEnabled = $0 }
                    )
                )

                // Spoken punctuation, Numbers as digits, and End with a period are ignored in
                // Verbatim, so hide them when Verbatim is active.
                if showsStyleFormatting {
                    SettingsDivider()

                    SettingsToggleRow(
                        title: String(localized: "Spoken punctuation"),
                        detail: String(localized: "Say “comma” or “question mark”"),
                        isOn: toggleBinding(
                            { DictationPunctuationSettings().isEnabled },
                            { DictationPunctuationSettings().isEnabled = $0 }
                        )
                    )

                    SettingsDivider()

                    SettingsToggleRow(
                        title: String(localized: "Numbers as digits"),
                        detail: String(localized: "“Five point five” becomes 5.5"),
                        isOn: toggleBinding(
                            { DictationNumberSettings().isEnabled },
                            { DictationNumberSettings().isEnabled = $0 }
                        )
                    )

                    SettingsDivider()

                    SettingsToggleRow(
                        title: String(localized: "End with a period"),
                        detail: String(localized: "Off still keeps ? and !"),
                        isOn: toggleBinding(
                            { DictationPeriodSettings().isEnabled },
                            { DictationPeriodSettings().isEnabled = $0 }
                        )
                    )
                }
            }

            // While the keyboard records by itself (iOS 26 and later): one 3-way choice for live
            // words instead of two interacting switches.
            if #available(iOS 26.0, *) {
                SettingsCard {
                    SettingsAdaptiveRow(
                        title: String(localized: "Live words"),
                        detail: liveMode.detail
                    ) {
                        SettingsSegments(
                            items: LiveDictationMode.allCases,
                            selected: liveMode,
                            label: \.label,
                            onSelect: { mode in
                                mode.write()
                                revision += 1
                            }
                        )
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(minHeight: 50)
                }
            }

            SettingsCard {
                SettingsToggleRow(
                    title: String(localized: "Clean up what I say"),
                    detail: String(localized: "Drops ums, repeats and corrected words"),
                    isOn: toggleBinding(
                        { CleanupTaggerSettings().isEnabled },
                        { CleanupTaggerSettings().isEnabled = $0 }
                    )
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: String(localized: "Custom vocabulary"),
                    detail: String(localized: "Spell names and terms your way"),
                    isOn: toggleBinding(
                        { CustomVocabularySettings().isEnabled },
                        { CustomVocabularySettings().isEnabled = $0 }
                    )
                )

                if customVocabularyOn {
                    CustomVocabularyEditor()
                        .padding(.horizontal, 16)
                        .padding(.top, 2)
                        .padding(.bottom, 14)
                }

                HexWordsRows(isOn: customVocabularyOn)
            }

            // Route B (`D-021`): Apple SpeechAnalyzer is the zero-download default for everyone.
            // Only ≥ 8 GB iPhones show the single understandable upgrade toggle "Präzise · Denglisch".
            if preciseDenglischSupported {
                SettingsCard {
                    SettingsToggleRow(
                        title: String(localized: "Präzise · Denglisch"),
                        detail: String(localized: "Eigenes Offline-Modell (632 MB) für Deutsch & Englisch gemischt. Bei wenig Speicher nutzt Tell automatisch Apple."),
                        isOn: $preciseDenglisch
                    )
                    .accessibilityIdentifier("settings-precise-denglisch-toggle")

                    if preciseDenglisch {
                        MultilingualModelStatus(
                            download: dictation.multilingualDownload,
                            retry: { dictation.retryMultilingualParakeet() },
                            turnOff: {
                                preciseDenglisch = false
                            },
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
                }
                .id(Self.speechModelRow)
            }

            // Keep mic warm and the microphone itself, apart from the speech model.
            SettingsSectionHeader(title: "Microphone")

            SettingsCard {
                VStack(alignment: .leading, spacing: 4) {
                    SettingsAdaptiveRow(title: String(localized: "Keep mic warm")) {
                        SettingsSegments(
                            items: WarmSessionDuration.allCases,
                            selected: dictation.warmDuration,
                            label: \.shortLabel,
                            onSelect: { duration in
                                withAnimation(HexMotion.settleAnimation(reduceMotion: reduceMotion)) {
                                    dictation.selectWarmDuration(duration)
                                }
                            }
                        )
                    }
                    // A privacy point too: the microphone stays open for the time picked.
                    // Under the row, full width: beside the four segments it wrapped to three
                    // lines.
                    // 1.0.2: honest about both sides of the trade-off; Aus is the default.
                    Text(dictation.warmDuration.keepsWarm
                        ? "Tell hält das Mikrofon ab App-Start bereit (oranger Punkt), Musik läuft auch beim Diktieren weiter. Je nach Kopfhörer kann iOS sie dabei leiser stellen. Bei gesperrtem iPhone schläft die Bereitschaft nach 5 Min ein, Fokus pausiert unter 20 % Akku."
                        : "Aus (Standard): Das Mikrofon öffnet sich erst, wenn du diktierst, und wird danach sofort freigegeben. Spotify, Musik und Podcasts bleiben sonst unberührt und spielen nach dem Diktat direkt weiter.")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(minHeight: 50)

                if dictation.warmDuration.keepsWarm {
                    SettingsDivider()

                    SettingsToggleRow(
                        title: "Live-Aktivität im Sperrbildschirm",
                        detail: "Aus blendet sie nur aus, das Mikrofon bleibt bereit.",
                        isOn: Binding(
                            get: { dictation.showWarmLiveActivity },
                            set: { dictation.setShowWarmLiveActivity($0) }
                        )
                    )
                    .accessibilityIdentifier("warm-live-activity-toggle")
                }

                if let last = TellWarmTelemetry.lastSummary(), let rate = last.percentPerHour {
                    SettingsDivider()
                    Text("Zuletzt: \(Int(last.minutes.rounded())) Min bereit, \(rate.formatted(.number.precision(.fractionLength(1)))) % Akku pro Stunde, \(last.dictations) Diktate")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(HexTheme.textMuted)
                        .accessibilityIdentifier("warm-telemetry-last")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }

                SettingsDivider()

                // With a car, headset or headphones connected (`MicrophoneRoute`).
                HStack(spacing: 12) {
                    SettingsRowLabel(
                        title: String(localized: "Microphone"),
                        detail: dictation.microphone.detail
                    )
                    Spacer(minLength: 8)
                    Menu {
                        ForEach(MicrophoneChoice.allCases, id: \.self) { candidate in
                            Button {
                                dictation.setMicrophone(candidate)
                            } label: {
                                if dictation.microphone == candidate {
                                    Label(candidate.label, systemImage: "checkmark")
                                } else {
                                    Text(candidate.label)
                                }
                            }
                        }
                    } label: {
                        SettingsMenuValue(value: dictation.microphone.label)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(minHeight: 50)
            }
        }
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: customVocabularyOn)
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: showsStyleFormatting)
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
        .onAppear {
            preciseDenglisch = KeyboardParakeetSettings.normalizeRouteBIfNeeded()
            revision += 1
        }
    }
}
