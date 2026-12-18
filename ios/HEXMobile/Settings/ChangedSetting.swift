import Foundation

/// What Tell decides by itself and the settings no longer offer. Someone who set one of these
/// differently before keeps it that way: it then shows under Erweitert › „Von dir geändert“,
/// so nobody is stuck with it, and everyone else never sees it.
enum ChangedSetting: CaseIterable {
    case cleanup
    case lowercase
    case lists
    case punctuation
    case numbers
    case period
    case words
    case spatialAutocorrect
    case autoCapitalization
    case swipeTyping
    case keyPopups
    case keyFlicks
    case emojiKey
    case emojiSuggestions
    case warmLiveActivity

    /// Those set differently from what Tell does by itself.
    @MainActor
    static func changed(defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) -> [ChangedSetting] {
        let fullKeyboard = FullKeyboardSettings(defaults: defaults).isEnabled
        return allCases.filter { setting in
            guard fullKeyboard || !setting.needsFullKeyboard else { return false }
            return setting.isOn(defaults: defaults) != setting.standard
        }
    }

    var standard: Bool {
        switch self {
        case .lowercase: false
        case .warmLiveActivity: KeyboardBridge.defaultShowWarmLiveActivity
        default: true
        }
    }

    private var needsFullKeyboard: Bool {
        switch self {
        case .spatialAutocorrect, .autoCapitalization, .swipeTyping, .keyPopups, .keyFlicks, .emojiSuggestions: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .cleanup: "Ähms entfernen"
        case .lowercase: String(localized: "Lowercase")
        case .lists: String(localized: "Format lists")
        case .punctuation: String(localized: "Spoken punctuation")
        case .numbers: String(localized: "Numbers as digits")
        case .period: String(localized: "End with a period")
        case .words: "Wörter beim Diktieren nutzen"
        case .spatialAutocorrect: String(localized: "Spatial autocorrect")
        case .autoCapitalization: String(localized: "Auto-capitalization")
        case .swipeTyping: String(localized: "Swipe typing")
        case .keyPopups: String(localized: "Key pop-ups")
        case .keyFlicks: String(localized: "Key flicks")
        case .emojiKey: String(localized: "Emoji key")
        case .emojiSuggestions: String(localized: "Emoji suggestions")
        case .warmLiveActivity: String(localized: "Live Activity while ready")
        }
    }

    var detail: String? {
        self == .cleanup ? "„Ausformuliert“ macht es immer" : nil
    }

    @MainActor
    func isOn(defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) -> Bool {
        let keyboard = FullKeyboardSettings(defaults: defaults)
        return switch self {
        case .cleanup: CleanupTaggerSettings(defaults: defaults).isEnabled
        case .lowercase: DictationLowercaseSettings(defaults: defaults).isEnabled
        case .lists: DictationListSettings(defaults: defaults).isEnabled
        case .punctuation: DictationPunctuationSettings(defaults: defaults).isEnabled
        case .numbers: DictationNumberSettings(defaults: defaults).isEnabled
        case .period: DictationPeriodSettings(defaults: defaults).isEnabled
        case .words: CustomVocabularySettings(defaults: defaults).isEnabled
        case .spatialAutocorrect: keyboard.spatialAutocorrect
        case .autoCapitalization: keyboard.autoCapitalization
        case .swipeTyping: keyboard.swipeTyping
        case .keyPopups: keyboard.keyPopups
        case .keyFlicks: keyboard.keyFlicks
        case .emojiKey: keyboard.emojiKey
        case .emojiSuggestions: keyboard.emojiSuggestions
        case .warmLiveActivity: KeyboardBridge(defaults: defaults).showWarmLiveActivity
        }
    }

    @MainActor
    func set(_ on: Bool, defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) {
        let keyboard = FullKeyboardSettings(defaults: defaults)
        switch self {
        case .cleanup: CleanupTaggerSettings(defaults: defaults).isEnabled = on
        case .lowercase: DictationLowercaseSettings(defaults: defaults).isEnabled = on
        case .lists: DictationListSettings(defaults: defaults).isEnabled = on
        case .punctuation: DictationPunctuationSettings(defaults: defaults).isEnabled = on
        case .numbers: DictationNumberSettings(defaults: defaults).isEnabled = on
        case .period: DictationPeriodSettings(defaults: defaults).isEnabled = on
        case .words: CustomVocabularySettings(defaults: defaults).isEnabled = on
        case .spatialAutocorrect: keyboard.spatialAutocorrect = on
        case .autoCapitalization: keyboard.autoCapitalization = on
        case .swipeTyping: keyboard.swipeTyping = on
        case .keyPopups: keyboard.keyPopups = on
        case .keyFlicks: keyboard.keyFlicks = on
        case .emojiKey: keyboard.emojiKey = on
        case .emojiSuggestions: keyboard.emojiSuggestions = on
        case .warmLiveActivity: KeyboardBridge(defaults: defaults).showWarmLiveActivity = on
        }
    }
}
