import SwiftUI
import UIKit

/// A page inside the `Einstellungen` sheet.
enum TellSettingsDestination: Hashable {
    case languages
    case deviceSync(showWords: Bool)
    case help
    case advanced(atTranslation: Bool)
}

private enum KeyboardChoice: CaseIterable {
    case full
    case dictationBar

    var label: String {
        switch self {
        case .full: String(localized: "Full")
        case .dictationBar: String(localized: "Dictation bar")
        }
    }
}

private extension DictationStyle {
    /// What the style does, short enough for one line beside its menu.
    var settingsHint: String {
        switch self {
        case .polished: String(localized: "Without filler words")
        case .casual: String(localized: "Like a chat")
        case .notes: String(localized: "As a list")
        case .verbatim: String(localized: "Word for word")
        }
    }
}

/// Settings sheet opened from the quiet gear icon: six rows, Erweitert under them, and last the
/// voluntary tip jar. What most people never change, Tell decides by itself (`ChangedSetting`).
struct TellSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    @Bindable var dictation: DictationController
    @Bindable var companion: TellCompanionStore
    var setupMonitor: KeyboardSetupMonitor
    @Binding var path: [TellSettingsDestination]
    let onRepeatOnboarding: () -> Void
    /// Settings › Help › „Tell kennenlernen“ einblenden: the start card returns in History.
    var onShowIntro: () -> Void = {}

    @State private var showAcknowledgements = false
    @State private var showFeedback = false
    @State private var fullKeyboard = FullKeyboardSettings().isEnabled
    @State private var keyboardLanguages = LanguageSettings().keyboardLanguages
    @State private var showTipJar = false
    private let tipJarCopy = TellTipJarCopy()

    var body: some View {
        NavigationStack(path: $path) {
            SettingsPageScaffold(title: "Settings") {
                if setupMonitor.needsAllowPasteSetting {
                    AllowPasteBanner(
                        openSettings: {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                setupMonitor.markOpenedAllowPasteSettings()
                                openURL(url)
                            }
                        },
                        dismiss: { setupMonitor.dismissAllowPasteSetting() }
                    )
                }

                SettingsCard {
                    SettingsMenuRow(
                        icon: "textformat",
                        title: String(localized: "Style"),
                        detail: dictation.style.settingsHint,
                        items: DictationStyle.allCases,
                        selected: dictation.style,
                        label: \.label
                    ) { dictation.setStyle($0) }
                    .accessibilityIdentifier("settings-style")

                    SettingsDivider(leading: 52)

                    link(.languages, icon: "globe", title: String(localized: "Languages"), detail: languageSummary)

                    SettingsDivider(leading: 52)

                    SettingsMenuRow(
                        icon: "keyboard",
                        title: String(localized: "Keyboard"),
                        items: KeyboardChoice.allCases,
                        selected: fullKeyboard ? .full : .dictationBar,
                        label: \.label
                    ) { choice in
                        fullKeyboard = choice == .full
                        FullKeyboardSettings().isEnabled = fullKeyboard
                    }

                    SettingsDivider(leading: 52)

                    SettingsIconRow(icon: "bolt") {
                        Toggle(isOn: instantStart) {
                            InstantStartSettingsLabel(dictation: dictation)
                        }
                        .tint(HexTheme.success)
                    }
                    .accessibilityIdentifier("settings-instant-start")

                    if dictation.warmDuration.keepsWarm {
                        SettingsDivider(leading: 52)
                        SettingsMenuRow(
                            icon: "timer",
                            title: String(localized: "Keep ready for"),
                            items: WarmSessionDuration.allCases.filter(\.keepsWarm),
                            selected: dictation.warmDuration,
                            label: \.title
                        ) { dictation.selectWarmDuration($0) }
                        .accessibilityIdentifier("settings-instant-start-duration")
                    }

                    SettingsDivider(leading: 52)

                    link(
                        .deviceSync(showWords: false),
                        icon: "arrow.triangle.2.circlepath",
                        title: String(localized: "Devices"),
                        detail: companion.sync.isConnected ? companion.sync.statusSummary : String(localized: "Not set up yet")
                    )

                    SettingsDivider(leading: 52)

                    link(.help, icon: "questionmark.circle", title: String(localized: "Help"))
                }

                SettingsCard {
                    link(
                        .advanced(atTranslation: false),
                        icon: "slider.horizontal.3",
                        title: String(localized: "Advanced")
                    )
                }

                // Last and quiet: the only place the tip jar opens, and it loads nothing before.
                SettingsCard {
                    Button { showTipJar = true } label: {
                        SettingsIconRow(icon: "heart") {
                            HStack(spacing: 12) {
                                SettingsRowLabel(title: tipJarCopy.title, detail: tipJarCopy.rowDetail)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(HexTheme.textMuted)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings-support-tell")
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(HexTheme.textBase)
                }
            }
            .navigationDestination(for: TellSettingsDestination.self) { destination in
                switch destination {
                case .languages:
                    LanguagesSettingsPage(dictation: dictation)
                case .deviceSync(let showWords):
                    TellDeviceSyncView(companion: companion, initiallyShowsWords: showWords)
                case .help:
                    helpPage
                case .advanced(let atTranslation):
                    AdvancedSettingsPage(
                        dictation: dictation,
                        fullAccessOn: setupMonitor.fullAccessOn,
                        opensAtTranslation: atTranslation
                    )
                }
            }
        }
        .tint(HexTheme.textBase)
        .sheet(isPresented: $showTipJar) {
            TellTipJarView(store: .shared)
        }
        .onAppear {
            reload()
        }
        .onChange(of: path) { _, _ in reload() }
        // Back from iOS Settings: every row and the Allow Paste banner show the new state at once.
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            setupMonitor.refresh()
            reload()
        }
    }

    private func reload() {
        fullKeyboard = FullKeyboardSettings().isEnabled
        keyboardLanguages = LanguageSettings().keyboardLanguages
    }

    private var instantStart: Binding<Bool> {
        Binding(
            get: { dictation.warmDuration.keepsWarm },
            set: { dictation.setInstantStart($0) }
        )
    }

    /// The dictation language, and the keyboard's where they were picked.
    /// Every name in the app's language ("Englisch", not "English" or "Englisch (Vereinigte Staaten)").
    private var languageSummary: String {
        Self.languageSummary(
            dictationLanguage: dictation.dictationLanguage,
            automaticLanguage: LanguageSettings().automaticDictationLanguage,
            keyboardLanguages: fullKeyboard ? keyboardLanguages.map(\.rawValue) : []
        )
    }

    /// Automatic always names what it picks: „Automatisch · Deutsch“, or „Folgt der Tastatur · …“ while
    /// Tell has not heard a language yet but the full keyboard has its own.
    static func languageSummary(dictationLanguage: String?, automaticLanguage: String?, keyboardLanguages: [String]) -> String {
        func name(_ id: String) -> String {
            SpeechLanguagePicker.shortNames(for: [id])[id] ?? SpeechLanguagePicker.displayName(for: id)
        }
        let keyboardNames = SpeechLanguagePicker.shortNames(for: keyboardLanguages)
        let keyboardList = keyboardLanguages.map { keyboardNames[$0] ?? $0 }.joined(separator: ", ")
        let spoken: String
        if let dictationLanguage {
            spoken = name(dictationLanguage)
        } else if let automaticLanguage {
            spoken = String(format: String(localized: "Automatic · %@"), name(automaticLanguage))
        } else if !keyboardLanguages.isEmpty {
            return String(format: String(localized: "Follows the keyboard · %@"), keyboardList)
        } else {
            spoken = String(localized: "Automatic")
        }
        guard !keyboardLanguages.isEmpty else { return spoken }
        return String(format: String(localized: "%@ · Keyboard: %@"), spoken, keyboardList)
    }

    private func link(
        _ destination: TellSettingsDestination,
        icon: String,
        title: String,
        detail: String? = nil
    ) -> some View {
        NavigationLink(value: destination) {
            SettingsIconRow(icon: icon) {
                HStack(spacing: 12) {
                    SettingsRowLabel(title: title, detail: detail)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(HexTheme.textMuted)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Hilfe

    private var helpPage: some View {
        SettingsPageScaffold(title: "Help") {
            SettingsCard {
                Button { showFeedback = true } label: {
                    SettingsLinkLabel(title: String(localized: "Report a problem or idea"), icon: "ladybug")
                }
                .buttonStyle(.plain)

                SettingsDivider(leading: 52)

                Button {
                    dismiss()
                    onRepeatOnboarding()
                } label: {
                    SettingsLinkLabel(title: String(localized: "Repeat setup"), icon: "arrow.counterclockwise")
                }
                .buttonStyle(.plain)

                SettingsDivider(leading: 52)

                Button {
                    onShowIntro()
                } label: {
                    SettingsLinkLabel(
                        title: String(localized: String.LocalizationValue(TellIntroCopy.showAgainKey)),
                        icon: "sparkles"
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings-show-intro")

                SettingsDivider(leading: 52)

                Button {
                    SafariSheet.present(HexLinks.privacyPolicy)
                } label: {
                    SettingsLinkLabel(
                        title: String(localized: "Privacy policy"),
                        icon: "lock",
                        trailingIcon: "arrow.up.right"
                    )
                }
                .buttonStyle(.plain)

                SettingsDivider(leading: 52)

                Button {
                    showAcknowledgements = true
                } label: {
                    SettingsLinkLabel(title: String(localized: "Licenses & notices"), icon: "doc.text")
                }
                .buttonStyle(.plain)
            }

            Text(verbatim: "Tell \(diagnostics.appVersion)")
                .frame(minHeight: 44)
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
                .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $showFeedback) {
            TellFeedbackSheet(diagnostics: diagnostics, localDiagnostics: localDiagnostics)
        }
        .sheet(isPresented: $showAcknowledgements) {
            AcknowledgementsView()
        }
    }

    private var diagnostics: TellFeedbackDiagnostics {
        .current(speechReady: dictation.speechModelOnDevice, syncConnected: companion.sync.isConnected)
    }

    /// „Diagnose kopieren“: a local support snapshot only. Keep the network feedback payload
    /// separate, and never copy probe logs, port names or meeting content.
    private var localDiagnostics: String {
        let info = diagnostics
        let route = TellAudioRoute.current()
        var lines = [
            String(format: String(localized: "Tell iOS %@"), info.appVersion),
            String(format: String(localized: "Keyboard last: %@"), KeyboardBridge().keyboardBuildInfo?.build ?? "?"),
            String(format: String(localized: "iOS %@ · %@"), info.osVersion, info.device),
            String(format: String(localized: "RAM: %@"), KeyboardProbeLog.memory()),
            String(format: String(localized: "Model: %@ · ready=%@"), dictation.engine.displayName, String(info.speechReady)),
            String(format: String(localized: "Meeting: active=%@"), String(TellMeetingRecorder.shared.isMeetingActive)),
            String(format: String(localized: "Audio: %@ · %@ · Microphone: %@"), route.category, route.mode, info.microphoneStatus),
            String(
                format: String(localized: "Device sync: %@"),
                info.syncConnected ? String(localized: "active") : String(localized: "off")
            ),
        ]
        if let last = TellWarmTelemetry.lastSummary(), let rate = last.percentPerHour {
            let perHour = rate.formatted(.number.precision(.fractionLength(1)))
            lines.append(String(
                format: String(localized: "Instant start last: %lld min, %@ % battery per hour, %lld dictations"),
                Int64(last.minutes.rounded()),
                perHour,
                Int64(last.dictations)
            ))
        }
        return lines.joined(separator: "\n")
    }
}

/// Settings' instant start label: the countdown while a session runs, otherwise what the
/// switch allows. Its own view, so the per-second countdown redraws only this label.
private struct InstantStartSettingsLabel: View {
    var dictation: DictationController

    var body: some View {
        SettingsRowLabel(
            title: String(localized: "Keep ready automatically"),
            detail: dictation.keyboardSessionEnabled
                ? InstantStartStatus.line(dictation)
                : String(localized: "Starts immediately, with an orange dot and a little more battery use.")
        )
    }
}
