import SwiftUI
import TellShared
import UIKit

/// Einstellungen › Sprachen › Diktat: Automatic, the first iPhone language Apple Speech
/// transcribes, or any language `SpeechTranscriber` or `DictationTranscriber` has (before
/// iOS 26, any language Apple's recognizer has on the iPhone: `OnDeviceSpeechLanguages`).
/// Remove a quick-switch language takes a language off the keyboard's quick switch.
struct DictationLanguageRow: View {
    @Bindable var dictation: DictationController
    /// A line above the row, under the one before it in the same card.
    var divided = true
    @Environment(\.scenePhase) private var scenePhase
    @State private var options: [SpeechLanguageOption] = []
    @State private var automaticName: String?
    /// While Automatic follows the space bar, the line naming each keyboard language's
    /// dictation language ("Follows keyboard: English (US) · Spanish (US)").
    @State private var followsKeyboard: String?
    /// The keyboard's quick switch (`LanguageSettings.keyboardLanguageChoices`).
    @State private var keyboardChoices: [String] = []
    /// Before iOS 26: where the languages come from.
    @State private var listsOnDeviceLanguages = false

    var body: some View {
        VStack(spacing: 0) {
            if divided { LanguageRowDivider() }
            SettingsAdaptiveRow(stacksFrom: .accessibility1) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Dictation language")
                        .font(.body)
                        .foregroundStyle(HexTheme.textBase)
                        .settingsRowTitle()
                    if dictation.dictationLanguage == nil, let detail = followsKeyboard ?? automaticName {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                            .lineLimit(followsKeyboard == nil ? 1 : 2)
                            .settingsRowDetail()
                    }
                }
            } control: {
                Menu {
                    Button {
                        dictation.setDictationLanguage(nil)
                    } label: {
                        if dictation.dictationLanguage == nil {
                            Label("Automatic", systemImage: "checkmark")
                        } else {
                            Text("Automatic")
                        }
                    }
                    if !keyboardChoices.isEmpty {
                        // The keyboard's quick switch: take a language off it here too.
                        Menu("Remove a quick-switch language") {
                            ForEach(keyboardChoices, id: \.self) { id in
                                Button(role: .destructive) {
                                    let settings = LanguageSettings()
                                    settings.removeDictationLanguage(id)
                                    if dictation.dictationLanguage != nil, settings.dictationLanguage == nil {
                                        dictation.setDictationLanguage(nil)
                                    }
                                    // The switch's chips and the "Follows keyboard" line
                                    // both change when a language comes off.
                                    refreshLanguageChoices()
                                } label: {
                                    Text(name(for: id))
                                }
                            }
                        }
                    }
                    Divider()
                    ForEach(options) { option in
                        Button {
                            dictation.setDictationLanguage(option.id)
                        } label: {
                            if dictation.dictationLanguage == option.id {
                                Label(name(for: option.id), systemImage: "checkmark")
                            } else {
                                Text(name(for: option.id))
                            }
                        }
                    }
                } label: {
                    LanguageMenuValue(value: selectedName)
                }
                .accessibilityLabel("Dictation language")
                .accessibilityValue(selectedName)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: 48)
            if listsOnDeviceLanguages {
                Text("To add a language, turn on its keyboard and dictation in Settings › General › Keyboard.")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
        }
        .onChange(of: dictation.dictationLanguage) { _, _ in
            refreshLanguageChoices()
        }
        // The keyboard may have switched the language while Hex was away: re-read the
        // choices and what Automatic follows whenever Hex comes back to the foreground.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await reloadLanguages()
        }
    }

    @MainActor
    private func reloadLanguages() async {
        dictation.followDictationLanguageSetting()
        guard #available(iOS 26.0, *) else {
            // Apple's on-device recognizer (OnDeviceSpeechTranscriber); the keyboard's quick
            // switch is iOS 26's.
            options = OnDeviceSpeechLanguages.options()
            listsOnDeviceLanguages = true
            refreshLanguageChoices()
            automaticName = OnDeviceSpeechLanguages.automatic().map { name(for: $0) }
            return
        }
        options = await AppleSpeechLanguages.options()
        refreshLanguageChoices()
        automaticName = await AppleSpeechLanguages.automatic().map { name(for: $0.identifier) }
    }

    @MainActor
    private func refreshLanguageChoices() {
        guard #available(iOS 26.0, *) else {
            // The keyboard's quick switch is iOS 26's.
            keyboardChoices = []
            followsKeyboard = nil
            return
        }
        let settings = LanguageSettings()
        keyboardChoices = settings.keyboardLanguageChoices()
        followsKeyboard = followsKeyboardSummary(settings)
    }

    /// "Follows keyboard: English (US) · Spanish (US)" while Automatic dictates in the space
    /// bar's language: each keyboard language's dictation language, short.
    private func followsKeyboardSummary(_ settings: LanguageSettings) -> String? {
        guard settings.keyboardDictationLanguage() != nil else { return nil }
        let preferred = Locale.preferredLanguages
        let region = Locale.current.region?.identifier
        var names: [String] = []
        for language in settings.keyboardLanguages {
            guard let identifier = settings.dictationLanguage(
                for: language,
                preferred: preferred,
                region: region
            ) else { continue }
            names.append(name(for: identifier))
        }
        guard !names.isEmpty else { return nil }
        return String(localized: "Follows keyboard: \(names.joined(separator: " · "))")
    }

    private var selectedName: String {
        guard let id = dictation.dictationLanguage else { return String(localized: "Automatic") }
        return name(for: id)
    }

    /// Every language this row names, as the keyboard names it (`SpeechLanguagePicker.shortNames`).
    private func name(for id: String) -> String {
        SpeechLanguagePicker.shortNames(for: [id], among: options.map(\.id))[id]
            ?? SpeechLanguagePicker.displayName(for: id)
    }
}

/// What Automatic picks on this iPhone now: the dictation language's layout.
@MainActor
private func automaticKeyboardLanguage() -> KeyboardLanguage {
    KeyboardLanguage.automatic(
        dictationLanguage: LanguageSettings().effectiveDictationLanguage,
        inputModes: UITextInputMode.activeInputModes.compactMap(\.primaryLanguage),
        preferredLanguages: Locale.preferredLanguages
    )
}

/// Einstellungen › Sprachen: the dictation language, and for the full keyboard Automatic (the
/// dictation language's layout) or one or more languages ticked and dragged into order; with
/// two or more the space bar switches between them, and Switch dictation too makes dictation follow. The iPhone's own
/// keyboards' and languages' layouts are offered first. Ticking a language while Automatic
/// is on keeps Automatic's language beside it; unticking the last goes back to Automatic.
struct LanguagesSettingsPage: View {
    @Bindable var dictation: DictationController
    private let fullKeyboard = FullKeyboardSettings().isEnabled
    @State private var chosen = LanguageSettings().keyboardLanguages
    @State private var switchDictation = LanguageSettings().dictationFollowsKeyboard
    @State private var letterLayouts = LanguageSettings().letterLayouts
    /// The offline model takes several languages at once, Apple Speech one.
    @State private var cohereNano = CohereNanoSettings().isEnabled
    private let preciseDenglisch = KeyboardParakeetSettings.isPreciseDenglischEnabled()
    #if DEBUG
    @State private var showsCohere = CohereNanoSettings().isEnabled || CohereOffer.isOffered()
    #endif
    private let automatic = automaticKeyboardLanguage()
    private let suggested = KeyboardLanguage.suggested(
        inputModes: UITextInputMode.activeInputModes.compactMap(\.primaryLanguage),
        preferred: Locale.preferredLanguages
    )

    /// Only with Apple's recognition: Mixed languages already takes several at once.
    static func showsSeveralLanguagesHint(cohere: Bool, denglisch: Bool, fits: Bool) -> Bool {
        fits && OfflineSpeechModel.current(cohere: cohere, denglisch: denglisch) == .apple
    }

    var body: some View {
        let onPhone = suggested.filter { !chosen.contains($0) }
        let others = KeyboardLanguage.allCases.filter { !chosen.contains($0) && !onPhone.contains($0) }
        List {
            Section {
                if cohereNano {
                    SpokenLanguagesRow(dictation: dictation)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(HexTheme.bgBase)
                }
                DictationLanguageRow(dictation: dictation, divided: false)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(HexTheme.bgBase)
            } header: {
                if fullKeyboard { LanguageSectionHeader(title: "What do you speak?") }
            } footer: {
                if Self.showsSeveralLanguagesHint(
                    cohere: cohereNano, denglisch: preciseDenglisch, fits: MultilingualParakeetSettings.fits()
                ) {
                    Text("For multiple languages, choose Advanced › Speech recognition › Best accuracy.")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                }
            }

            #if DEBUG
            if showsCohere {
                Section {
                    CohereOfferCard(dictation: dictation, isOn: $cohereNano, dismiss: { showsCohere = false })
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(HexTheme.bgBase)
                }
            }
            #endif

            if fullKeyboard {
                keyboardSections(onPhone: onPhone, others: others)
            }
        }
        // Always in edit mode, so the chosen languages show their drag handles.
        .environment(\.editMode, .constant(.active))
        .listSectionSpacing(12)
        .contentMargins(.top, 8, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(HexTheme.bgDeep.ignoresSafeArea())
        .navigationTitle("Languages")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(HexTheme.bgDeep, for: .navigationBar)
        .onChange(of: switchDictation) { _, on in
            LanguageSettings().dictationFollowsKeyboard = on
        }
        .onAppear {
            cohereNano = CohereNanoSettings().isEnabled
            chosen = LanguageSettings().keyboardLanguages
            switchDictation = LanguageSettings().dictationFollowsKeyboard
            letterLayouts = LanguageSettings().letterLayouts
        }
    }

    @ViewBuilder
    private func keyboardSections(onPhone: [KeyboardLanguage], others: [KeyboardLanguage]) -> some View {
        // What the keyboard types in: Automatic, or the languages ticked, in one card.
        Section {
            LanguageChoiceRow(
                title: String(localized: "Automatic"),
                detail: String(localized: "\(appLanguageName(automatic)), same as dictation"),
                mark: chosen.isEmpty ? .chosen : .choice
            ) {
                choose([])
            }
            ForEach(chosen, id: \.self) { language in
                languageRow(language)
            }
            .onMove { from, to in
                var next = chosen
                next.move(fromOffsets: from, toOffset: to)
                choose(next)
            }
            // A row added in edit mode gets no drag handle until its rows are rebuilt.
            .id(chosen.map(\.rawValue).joined(separator: ","))
        } header: {
            LanguageSectionHeader(title: "What do you type in?")
        } footer: {
            if chosen.count > 1 {
                Text("Slide the space bar to switch. Hold it first to move the cursor.")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
            }
        }

        if chosen.count > 1, #available(iOS 26.0, *) {
            Section {
                Toggle(isOn: $switchDictation) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Switch dictation too")
                            .font(.body)
                            .foregroundStyle(HexTheme.textBase)
                        Text("Dictate in the keyboard's language")
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                    }
                }
                .tint(nil)
                .listRowBackground(HexTheme.bgBase)
            }
        }

        if !arranged.isEmpty {
            Section {
                ForEach(arranged, id: \.self) { language in
                    layoutRow(language)
                }
            } header: {
                LanguageSectionHeader(title: "Layout")
            } footer: {
                Text("Accents and autocorrect still follow the language.")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
            }
        }

        if !onPhone.isEmpty {
            Section {
                ForEach(onPhone, id: \.self) { language in
                    languageRow(language)
                }
            } header: {
                LanguageSectionHeader(title: "On this iPhone")
            }
        }

        if !others.isEmpty {
            Section {
                ForEach(others, id: \.self) { language in
                    languageRow(language)
                }
            } header: {
                LanguageSectionHeader(title: "More languages")
            }
        }
    }

    /// Each selected language can have its own letter layout.
    private var arranged: [KeyboardLanguage] {
        (chosen.isEmpty ? [automatic] : chosen).filter { $0.letterLayouts.count > 1 }
    }

    private func layoutRow(_ language: KeyboardLanguage) -> some View {
        let current = language.offered(letterLayouts[language.rawValue].flatMap(KeyboardLetterLayout.init(rawValue:)))
        return HStack(spacing: 12) {
            Text(appLanguageName(language))
                .font(.body)
                .foregroundStyle(HexTheme.textBase)
            Spacer(minLength: 8)
            Menu {
                ForEach(language.letterLayouts, id: \.self) { letters in
                    Button {
                        LanguageSettings().setLetterLayout(letters, for: language)
                        letterLayouts = LanguageSettings().letterLayouts
                    } label: {
                        if letters == current {
                            Label(layoutName(letters, of: language), systemImage: "checkmark")
                        } else {
                            Text(layoutName(letters, of: language))
                        }
                    }
                }
            } label: {
                LanguageMenuValue(value: layoutName(current, of: language))
            }
            // „Layout für Englisch“, not just „Englisch“: the language row above already has that name.
            .accessibilityLabel(String(localized: "Layout for \(appLanguageName(language))"))
            .accessibilityValue(layoutName(current, of: language))
        }
        .frame(minHeight: 34)
        .listRowBackground(HexTheme.bgBase)
        .listRowSeparatorTint(HexTheme.borderWeak)
    }

    private func languageRow(_ language: KeyboardLanguage) -> some View {
        // Named in the app's language, as everywhere else in Settings.
        LanguageChoiceRow(
            title: appLanguageName(language),
            detail: nil,
            mark: chosen.contains(language) ? .chosen : .add
        ) {
            toggle(language)
        }
    }

    /// The keyboard's name for a layout (`KeyboardLanguage.layoutName`), with the language in
    /// the app's language: "QWERTZ (Deutsch)" on a German iPhone, "QWERTZ (German)" on an English one.
    private func layoutName(_ letters: KeyboardLetterLayout, of language: KeyboardLanguage) -> String {
        guard letters == .own else { return language.layoutName(letters) }
        return language == .german ? "QWERTZ (\(appLanguageName(language)))" : appLanguageName(language)
    }

    private func toggle(_ language: KeyboardLanguage) {
        if let index = chosen.firstIndex(of: language) {
            var next = chosen
            next.remove(at: index)
            choose(next)
        } else if chosen.isEmpty {
            // From Automatic: keep the language it was typing in, and add this one.
            choose(language == automatic ? [language] : [automatic, language])
        } else {
            choose(chosen + [language])
        }
    }

    private func choose(_ languages: [KeyboardLanguage]) {
        chosen = languages
        LanguageSettings().keyboardLanguages = languages
    }
}

/// A language's name in the app's language ("Englisch" in German, "English" in English).
@MainActor
private func appLanguageName(_ language: KeyboardLanguage) -> String {
    SpeechLanguagePicker.shortNames(for: [language.rawValue])[language.rawValue] ?? language.displayName
}

/// What a language row's mark says: chosen (a filled check), the other choice of the same kind
/// (an empty ring, as Automatic beside ticked languages), or one more to add (a plus).
private enum LanguageRowMark {
    case chosen, choice, add

    var symbol: String {
        switch self {
        case .chosen: "checkmark.circle.fill"
        case .choice: "circle"
        case .add: "plus.circle"
        }
    }
}

/// A row that is ticked or not: a filled check circle when chosen; a plus where tapping adds
/// the language, so an empty ring never stands alone without saying what it does.
private struct LanguageChoiceRow: View {
    let title: String
    let detail: String?
    let mark: LanguageRowMark
    let action: () -> Void

    private var isChosen: Bool { mark == .chosen }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: mark.symbol)
                    .font(.title3)
                    .foregroundStyle(isChosen ? HexTheme.success : HexTheme.textMuted)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body)
                        .foregroundStyle(HexTheme.textBase)
                    if let detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityHint(mark == .add ? Text("Adds it to the keyboard") : Text(""))
        .listRowBackground(HexTheme.bgBase)
        .listRowSeparatorTint(HexTheme.borderWeak)
    }
}

/// A section's small label, as the settings pages' `SettingsSectionHeader`.
private struct LanguageSectionHeader: View {
    let title: LocalizedStringKey

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(HexTheme.textMuted)
            .textCase(nil)
    }
}

/// The settings card's row divider.
private struct LanguageRowDivider: View {
    var body: some View {
        Rectangle()
            .fill(HexTheme.borderWeak)
            .frame(height: 0.5)
            .padding(.leading, 16)
    }
}

/// A menu's current value with the up-down chevron, as the settings card's other menus show it.
private struct LanguageMenuValue: View {
    let value: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 5) {
            Text(value)
                .font(.body)
                .foregroundStyle(HexTheme.textMuted)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption.weight(.medium))
                .foregroundStyle(HexTheme.textMuted)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

/// Every language spoken: one, several, or Automatic; the menu stays open to pick more than one.
/// The same row under Sprachen and under Erweitert › Spracherkennung, while the offline model
/// (`CohereNanoSettings`) dictates.
struct SpokenLanguagesRow: View {
    let dictation: DictationController
    @State private var languages = CohereNanoSettings().languages

    var body: some View {
        SettingsIconRow(icon: nil) {
            SettingsAdaptiveRow(stacksFrom: .accessibility1) {
                SettingsRowLabel(
                    title: String(localized: "Language"),
                    detail: String(localized: "Choose every language you speak.")
                )
            } control: {
                Menu {
                    Toggle(String(localized: "Automatic"), isOn: Binding(
                        get: { languages.codes.isEmpty },
                        set: { _ in choose(LanguageSelection()) }
                    ))
                    ForEach(CohereLanguage.allCases, id: \.self) { language in
                        Toggle(language.displayName, isOn: Binding(
                            get: { languages.codes.contains(language.rawValue) },
                            set: { _ in choose(languages.toggling(language.rawValue)) }
                        ))
                    }
                } label: {
                    SettingsMenuValue(value: languages.settingsName)
                }
                .menuActionDismissBehavior(.disabled)
                .accessibilityLabel(String(localized: "Language"))
                .accessibilityValue(languages.settingsName)
            }
        }
        .accessibilityIdentifier("settings-spoken-languages")
        // The other page's row may have changed them.
        .onAppear { languages = CohereNanoSettings().languages }
    }

    private func choose(_ picked: LanguageSelection) {
        // The languages also name the one the steps after recognition use, so Tell gets ready anew.
        CohereNanoSettings().languages = picked
        languages = CohereNanoSettings().languages
        dictation.cohereLanguageChanged()
    }
}

extension LanguageSelection {
    /// "Automatic", "German, English", or "German, English +2".
    @MainActor var settingsName: String {
        let names = codes.map { CohereLanguage(rawValue: $0)?.displayName ?? $0 }
        guard !names.isEmpty else { return String(localized: "Automatic") }
        let shown = names.prefix(2).joined(separator: ", ")
        return names.count > 2 ? "\(shown) +\(names.count - 2)" : shown
    }
}
