import SwiftUI

/// A settings page: a short scrolling column of cards under an inline title.
struct SettingsPageScaffold<Content: View>: View {
    let title: LocalizedStringKey
    /// The `id` of a row to start at instead of the top.
    var startsAt: String?
    @ViewBuilder var content: Content
    private static var end: String { "settings-page-end" }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    content
                    if SettingsSnapshotFixture.scrollsToEnd {
                        Color.clear.frame(height: 1).id(Self.end).accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: 500)
                .padding(.horizontal, HexTheme.pageMargin)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .containerRelativeFrame(.horizontal)
            }
            .onAppear {
                guard let startsAt else { return }
                DispatchQueue.main.async { proxy.scrollTo(startsAt, anchor: .top) }
            }
            .task {
                // `-end` scenes: rows a page adds once it appears (Erweitert's) grow it after the
                // first offset, so go to the real end once they are there.
                guard SettingsSnapshotFixture.scrollsToEnd else { return }
                try? await Task.sleep(for: .milliseconds(400))
                proxy.scrollTo(Self.end, anchor: .bottom)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        // Only the first offset starts at the end: a page shorter than the screen stays at the top
        // instead of sinking to the bottom with an empty space above it.
        .defaultScrollAnchor(SettingsSnapshotFixture.scrollsToEnd ? .bottom : .top, for: .initialOffset)
        .background(HexTheme.bgDeep.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(HexTheme.bgDeep, for: .navigationBar)
    }
}

/// Rows on `bgBase` with the theme's corner radius.
struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(
            HexTheme.bgBase,
            in: RoundedRectangle(cornerRadius: HexTheme.cardRadius, style: .continuous)
        )
    }
}

/// A small label above a card, such as Erweitert's "Tastatur".
struct SettingsSectionHeader: View {
    let title: LocalizedStringKey

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(HexTheme.textMuted)
            .padding(.leading, 16)
            .padding(.top, 12)
    }
}

struct SettingsDivider: View {
    var leading: CGFloat = 16
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Rectangle()
            .fill(HexTheme.borderWeak)
            .frame(height: 0.5)
            // The rows drop their icon at the largest text sizes.
            .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 16 : leading)
    }
}

/// A row's title, and its one-line description when it has one.
struct SettingsRowLabel: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.body)
                .foregroundStyle(HexTheme.textBase)
                .settingsRowTitle()
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .settingsRowDetail()
            }
        }
    }
}

/// A switch with its one-line description.
struct SettingsToggleRow: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool
    @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 54

    var body: some View {
        Toggle(isOn: $isOn) {
            SettingsRowLabel(title: title, detail: detail)
        }
        .tint(HexTheme.success)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: minHeight)
    }
}

/// A row that opens something: a page (chevron) or another app (arrow).
struct SettingsLinkLabel: View {
    let title: String
    var icon: String?
    var trailingIcon = "chevron.right"
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 54
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            if let icon, !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: icon)
                    .font(.body)
                    .foregroundStyle(HexTheme.textMuted)
                    .frame(width: iconWidth)
            }
            Text(title)
                .font(.body)
                .foregroundStyle(HexTheme.textBase)
            Spacer(minLength: 8)
            Image(systemName: trailingIcon)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(HexTheme.textMuted)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: minHeight)
        .contentShape(Rectangle())
    }
}

/// A row with one choice out of several in a menu. `icon` for the rows of the first page.
struct SettingsMenuRow<Item: Hashable>: View {
    var icon: String?
    let title: String
    var detail: String?
    let items: [Item]
    let selected: Item
    let label: KeyPath<Item, String>
    let onSelect: (Item) -> Void

    var body: some View {
        SettingsIconRow(icon: icon) {
            SettingsAdaptiveRow(stacksFrom: .accessibility1) {
                SettingsRowLabel(title: title, detail: detail)
            } control: {
                Menu {
                    ForEach(items, id: \.self) { item in
                        Button {
                            onSelect(item)
                        } label: {
                            if item == selected {
                                Label(item[keyPath: label], systemImage: "checkmark")
                            } else {
                                Text(item[keyPath: label])
                            }
                        }
                    }
                } label: {
                    SettingsMenuValue(value: selected[keyPath: label])
                }
                .accessibilityLabel(title)
                .accessibilityValue(selected[keyPath: label])
            }
        }
    }
}

/// A row's content, with the first page's leading icon when it has one.
struct SettingsIconRow<Content: View>: View {
    var icon: String?
    @ViewBuilder var content: Content
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 54
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            // The largest text sizes need the icon's width for the text.
            if let icon, !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: icon)
                    .font(.body)
                    .foregroundStyle(HexTheme.textMuted)
                    .frame(width: iconWidth)
                    .accessibilityHidden(true)
            }
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: minHeight)
    }
}

/// A red row that asks before it deletes something.
struct SettingsDeleteRow: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(role: .destructive, action: action) {
            Text(title)
                .font(.body)
                .foregroundStyle(HexTheme.danger)
                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A menu's current value with the up-down chevron.
struct SettingsMenuValue: View {
    let value: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 5) {
            Text(value)
                .font(.body)
                .foregroundStyle(HexTheme.textMuted)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                // Report the value's full width so `SettingsAdaptiveRow` stacks it under
                // the label instead of clipping it on narrow iPhones (390 pt).
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption.weight(.medium))
                .foregroundStyle(HexTheme.textMuted)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

extension DynamicTypeSize {
    /// From this text size up, settings rows put their segmented choice under the label and
    /// `SettingsSegments` fills the row's width.
    static var settingsSegmentsStack: DynamicTypeSize { .xxLarge }
}

extension EnvironmentValues {
    /// Inside a `SettingsAdaptiveRow` laid out side by side: the label's title keeps to one
    /// line, and only the title counts toward whether the row fits.
    @Entry var settingsRowSideBySide = false
    /// Inside a stacked `SettingsAdaptiveRow`: `SettingsSegments` fills the row's width.
    @Entry var settingsSegmentsFill = false
}

extension View {
    /// A settings row label's title: on one line while its row is side by side, so a title
    /// that would wrap beside the control stacks the row instead.
    func settingsRowTitle() -> some View {
        modifier(SettingsRowTitle())
    }

    /// A settings row label's description: it wraps beside the control without deciding
    /// whether the row fits.
    func settingsRowDetail() -> some View {
        modifier(SettingsRowDetail())
    }
}

private struct SettingsRowTitle: ViewModifier {
    @Environment(\.settingsRowSideBySide) private var sideBySide

    func body(content: Content) -> some View {
        if sideBySide {
            content
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        } else {
            content
        }
    }
}

private struct SettingsRowDetail: ViewModifier {
    @Environment(\.settingsRowSideBySide) private var sideBySide

    func body(content: Content) -> some View {
        if sideBySide {
            NoIdealWidth { content }
        } else {
            content
        }
    }
}

/// Lays its content out in the width it's given, but asks for none when asked for its ideal
/// width, as `ViewThatFits` does.
private struct NoIdealWidth: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        guard proposal.width != nil else {
            return CGSize(width: 0, height: content.sizeThatFits(proposal).height)
        }
        return content.sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// A row's label beside its control while the label's title fits on one line there,
/// otherwise (and always from `stacksFrom` up) the label above the control so neither is
/// squeezed.
struct SettingsAdaptiveRow<Label: View, Control: View>: View {
    var stacksFrom: DynamicTypeSize = .settingsSegmentsStack
    @ViewBuilder var label: Label
    @ViewBuilder var control: Control
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize >= stacksFrom {
            stacked
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    label
                    Spacer(minLength: 0)   // the 12 pt spacing on both sides already keeps 24 pt clear
                    control
                }
                .environment(\.settingsRowSideBySide, true)
                stacked
            }
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 8) {
            label
            control
                .environment(\.settingsSegmentsFill, true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension SettingsAdaptiveRow where Label == SettingsRowLabel {
    init(title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.init(label: { SettingsRowLabel(title: title, detail: detail) }, control: control)
    }
}

/// A small segmented control in the settings rows' style. Under a stacked row's label, and
/// from `.settingsSegmentsStack` up, it fills the width with equal segments, or, where a label
/// wouldn't fit on one line beside the others, puts the segments one under another.
struct SettingsSegments<Item: Hashable>: View {
    let items: [Item]
    let selected: Item
    let label: KeyPath<Item, String>
    let onSelect: (Item) -> Void
    @ScaledMetric(relativeTo: .subheadline) private var segmentHeight: CGFloat = 30
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.settingsSegmentsFill) private var fillsRow

    var body: some View {
        Group {
            if fillsRow || dynamicTypeSize >= .settingsSegmentsStack {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 2) { segments(fill: true, wraps: false) }
                    VStack(spacing: 2) { segments(fill: true, wraps: true) }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 2) { segments(fill: false, wraps: false) }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(spacing: 2) { segments(fill: true, wraps: true) }
                }
            }
        }
        .padding(2)
        .background(
            TellTheme.surfaceSubtle,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
    }

    private func segments(fill: Bool, wraps: Bool) -> some View {
        ForEach(items, id: \.self) { item in
            let isSelected = item == selected
            Button {
                onSelect(item)
            } label: {
                Text(item[keyPath: label])
                    .font(.subheadline.weight(.medium))
                    .lineLimit(wraps ? 2 : 1)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: !wraps, vertical: wraps)
                    .foregroundStyle(isSelected ? HexTheme.textBase : HexTheme.textMuted)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: fill ? .infinity : nil, minHeight: segmentHeight)
                    .background(
                        isSelected ? TellTheme.surfaceStrong : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }
}

/// Simulator scenes for the home screen and the settings (`--snap-state <name>`):
///
/// - `settings-home`: home, everything ready. `setup`: home, keyboard added but Full Access
///   not confirmed yet. `setup-sheet`: the same, with the setup sheet open;
///   `setup-sheet-microphone`: the sheet before iOS has asked for the microphone.
///   A scene with `-noaccess` (`setup-sheet-noaccess`) has the keyboard report Full Access off.
/// - `settings-start`, `settings-languages`, `settings-help`, `settings-advanced` open that
///   page with everything as Tell ships it; `-changed` as someone who changed a lot before,
///   `-end` starts scrolled to the end. `settings-advanced-confirm` opens Record typing logs'
///   consent dialog. `settings-languages-cohere` is an iPhone that gets `CohereOffer`.
///
/// `KeyboardSetupMonitor.refresh` and `DictationController` supply the matching state.
enum SettingsSnapshotFixture {
    static let scene: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "--snap-state"), idx + 1 < args.count else { return nil }
        let value = args[idx + 1]
        return value.hasPrefix("settings-") || value.hasPrefix("setup-sheet") || value.hasPrefix("model-card-") ? value : nil
    }()

    /// `settings-dictation-model-*` and `model-card-*` (Home's model card is gone): Erweitert at
    /// Spracherkennung, where the speech recognition and its download show. Only
    /// `settings-dictation-model-multilingual-downloading` stays on the Verlauf, with its banner.
    static var startsAtSpeechRecognition: Bool {
        guard let scene, scene != "settings-dictation-model-multilingual-downloading" else { return false }
        return scene.hasPrefix("settings-dictation-model-") || scene.hasPrefix("model-card-")
    }

    /// The settings path a scene opens, or nil when it leaves the settings closed.
    static var initialPath: [TellSettingsDestination]? {
        if startsAtSpeechRecognition { return [.advanced(atTranslation: false)] }
        return path(for: scene)
    }

    /// `settings-home` and `settings-start` both open the settings' first page.
    static func path(for scene: String?) -> [TellSettingsDestination]? {
        guard let scene, scene.hasPrefix("settings-") else { return nil }
        switch scene.dropFirst("settings-".count).split(separator: "-").first {
        case "start", "home": return []
        case "languages": return [.languages]
        case "help": return [.help]
        case "advanced": return [.advanced(atTranslation: false)]
        default: return nil
        }
    }

    static var showsSetupSheet: Bool {
        scene?.hasPrefix("setup-sheet") == true
    }

    /// `settings-advanced-confirm`: Record typing logs' consent dialog, open.
    static var confirmsTypingLogs: Bool {
        scene?.hasSuffix("-confirm") == true
    }

    static var scrollsToEnd: Bool {
        scene?.hasSuffix("-end") == true
    }

    /// Writes the page's switches to the App Group so every run renders the same.
    @MainActor
    static func applyDefaults() {
        guard let scene, scene.hasPrefix("settings-") else { return }
        let changed = scene.contains("-changed")
        for setting in ChangedSetting.allCases {
            setting.set(setting.standard)
        }
        if changed {
            CleanupTaggerSettings().isEnabled = false
            DictationNumberSettings().isEnabled = false
        }
        KeyboardBridge().warmDuration = .fifteenMinutes
        #if DEBUG
        CohereNanoSettings().isEnabled = false
        let shared = UserDefaults(suiteName: KeyboardBridge.appGroup)
        shared?.removeObject(forKey: CohereOffer.answeredKey)
        shared?.set(
            scene.contains("-cohere") ? KeyboardParakeetBudget.requiredLimit : nil,
            forKey: KeyboardParakeetSettings.keyboardLimitKey
        )
        #endif
        let keyboard = FullKeyboardSettings()
        keyboard.isEnabled = true
        // `--hex-key left` renders the page with the Hex key on the left.
        let args = ProcessInfo.processInfo.arguments
        keyboard.hexKeyOnLeft = args.firstIndex(of: FullKeyboardSettings.hexKeyLaunchArgument)
            .flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } == "left"
        keyboard.numberRow = changed
        keyboard.autocorrect = true
        keyboard.germanSpatialAutocorrect = true
        keyboard.commaPeriodKeys = false
        keyboard.quickAccents = false
        keyboard.emojiShortcodes = false
        keyboard.emojiLettersUnderEmojiKey = false
        keyboard.keyboardThemesEnabled = false
        keyboard.keyboardTheme = .automatic
        keyboard.suggestSwearWords = changed
        keyboard.haptics = true
        let emojiUsage = EmojiUsageStore()
        emojiUsage.clear()
        if changed {
            emojiUsage.record("🎉")
        }
        LanguageSettings().keyboardLanguages = changed ? [.german, .english] : []
        LanguageSettings().setLetterLayout(.qwerty, for: .english)
        LanguageSettings().currentKeyboardLanguage = nil
        LanguageSettings().dictationFollowsKeyboard = changed
        AppleIntelligenceCleanupSettings().isEnabled = false
        CustomVocabularySettings().terms = []
        DictationTranslationSettings().isEnabled = changed
        LiveDictationSettings().showsPreview = changed
        LiveDictationSettings().typesIntoField = false
        DictationTranslationSettings().targetLanguage = "en"
        TypingJournalSettings().isEnabled = true
        TypingJournalSettings().learnsPerLanguage = false
        TypingLogSettings().isEnabled = false
        HinglishSettings().isEnabled = false
        GreeklishSettings().isEnabled = false
        TwoLanguageDictationSettings().isEnabled = false
        AdaptiveTouchSettings().isEnabled = false
        // Settings scenes skip preparing a model, so this only draws the choice.
        MultilingualParakeetSettings().isEnabled = false
    }
}
