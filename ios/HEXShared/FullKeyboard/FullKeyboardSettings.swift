import Foundation

/// How hard the keys' haptic tap is (Settings › Keyboard › Strength). Light by default: testers
/// found Medium, the default until TestFlight in November 2026, too strong.
nonisolated enum KeyHapticStrength: String, CaseIterable, Sendable {
    case light
    case medium
    case strong
}

/// Settings › Keyboard › Auto-start, while the dictation bar is chosen: whether the bar starts
/// dictating by itself as it shows, so Dictate needs no tap.
nonisolated enum DictationBarAutoStart: String, CaseIterable, Sendable {
    case never
    /// Only when you switch to Hex from another keyboard in the same field
    /// (`KeyboardSwitchGuess`), not when a field opens with Hex already chosen.
    case whenSwitching
    case always
}

/// The full keyboard's switches in the shared App Group.
///
/// Without Full Access an iPhone may not let the keyboard read the App Group (the simulator
/// does), so every switch's default must work there: the full keyboard, which types
/// without Full Access.
@MainActor
struct FullKeyboardSettings {
    private enum Key {
        static let fullKeyboard = "experiments.fullKeyboard"
        static let autocorrect = "settings.keyboardAutocorrect"
        static let autoCapitalization = "settings.keyboardAutoCapitalization"
        static let spatialAutocorrect = "experiments.spatialAutocorrect"
        static let germanSpatialAutocorrect = "experiments.germanSpatialAutocorrect"
        static let keyPopups = "settings.keyboardKeyPopups"
        static let haptics = "settings.keyboardHaptics"
        static let hapticStrength = "settings.keyboardHapticStrength"
        static let suggestSwearWords = "settings.keyboardSuggestSwearWords"
        static let emoji = "experiments.emoji"
        static let emojiSuggestions = "settings.keyboardEmojiSuggestions"
        static let swipeTyping = "experiments.swipeTyping"
        static let swipeMoreLanguages = "experiments.swipeMoreLanguages"
        static let hexKeyOnLeft = "settings.keyboardHexKeyLeft"
        static let numberRow = "settings.keyboardNumberRow"
        static let keyFlicks = "settings.keyboardKeyFlicks"
        static let dictationBarAutoStart = "settings.dictationBarAutoStart"
    }

    /// One App Group store for this process. Building `UserDefaults(suiteName:)` per settings
    /// read hit `cfprefsd` at keyboard polling rate; every settings type reuses this handle.
    nonisolated(unsafe) static let sharedGroupDefaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)

    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = FullKeyboardSettings.sharedGroupDefaults) {
        self.defaults = defaults
    }

    /// Settings › Keyboard: Full (true) or Dictation bar (false). The full keyboard (letters,
    /// numbers, symbols, autocorrect and the Hex key) by default; the dictation bar (space,
    /// delete, return and Dictate) only once it was chosen. Stored as
    /// `experiments.fullKeyboard`, from when the full keyboard was an experiment: unset or
    /// true is the full keyboard and false the dictation bar, so testers who never touched
    /// the experiment get the full keyboard and those who turned it off keep the bar.
    var isEnabled: Bool {
        get { defaults?.object(forKey: Key.fullKeyboard) as? Bool ?? true }
        nonmutating set { defaults?.set(newValue, forKey: Key.fullKeyboard) }
    }

    /// Settings › Keyboard › Auto-capitalization, as Apple's switch of the same name. On by
    /// default: shift turns itself on where the field asks (the start of a field or sentence,
    /// after "." "!" "?"). Off, Hex never adds a capital you didn't type: shift stays off
    /// whatever the field's `autocapitalizationType`, and autocorrect and swipe typing keep
    /// words lowercase ("i", "i'm", "monday") unless they're your own spelling. Dictation
    /// keeps its own Lowercase setting.
    var autoCapitalization: Bool {
        get { defaults?.object(forKey: Key.autoCapitalization) as? Bool ?? true }
        nonmutating set { defaults?.set(newValue, forKey: Key.autoCapitalization) }
    }

    /// Cautious autocorrect on space. On by default.
    var autocorrect: Bool {
        get { defaults?.object(forKey: Key.autocorrect) as? Bool ?? true }
        nonmutating set { defaults?.set(newValue, forKey: Key.autocorrect) }
    }

    /// Settings › Keyboard › Spatial autocorrect: autocorrect reads your taps with a language
    /// model (`TypingDecoder`) instead of `UITextChecker`'s one-edit guesses, in English,
    /// Spanish and French (France). On by default. Stored as `experiments.spatialAutocorrect`, from when it was an
    /// experiment (off by default) that only its switch ever wrote: unset or true is on and
    /// false off, so testers who never touched it get it and those who turned it off keep it off.
    var spatialAutocorrect: Bool {
        get { defaults?.object(forKey: Key.spatialAutocorrect) as? Bool ?? true }
        nonmutating set { defaults?.set(newValue, forKey: Key.spatialAutocorrect) }
    }

    /// German spatial autocorrect: lets the Deutsch layout read your
    /// taps with the German model Android ships (`TypingDecoder`), as English, Spanish and
    /// French already do. The dictionary and predictions can still use word frequencies
    /// with spatial decoding off.
    var germanSpatialAutocorrect: Bool {
        get { defaults?.object(forKey: Key.germanSpatialAutocorrect) as? Bool ?? true }
        nonmutating set { defaults?.set(newValue, forKey: Key.germanSpatialAutocorrect) }
    }

    /// The typing model the keyboard may read `language`'s taps with: its bundled model, with
    /// German's only while both Spatial autocorrect and the German experiment are on; English
    /// never waits on the experiment.
    func typingModel(for language: KeyboardLanguage) -> TypingDecoderModel? {
        if language == .german, !(spatialAutocorrect && germanSpatialAutocorrect) { return nil }
        return TypingDecoderModel.bundled(language.rawValue)
    }

    /// Whether a swipe reads `language`'s layout: English as ever, and with Swipe typing in
    /// more languages (on by default) German too while its model is chosen
    /// (`typingModel(for:)`). Elsewhere a drag stays a slide to another key.
    func swipesIn(_ language: KeyboardLanguage) -> Bool {
        swipeMoreLanguages ? typingModel(for: language) != nil : language.supportsSwipeTyping
    }

    /// Suggestions and autocorrect may offer swear words (`OffensiveWords`); slurs never.
    /// Off by default, like Apple's keyboard.
    var suggestSwearWords: Bool {
        get { defaults?.bool(forKey: Key.suggestSwearWords) ?? false }
        nonmutating set { defaults?.set(newValue, forKey: Key.suggestSwearWords) }
    }

    /// The enlarged letter that pops up over a pressed key. On by default.
    var keyPopups: Bool {
        get { defaults?.object(forKey: Key.keyPopups) as? Bool ?? true }
        nonmutating set { defaults?.set(newValue, forKey: Key.keyPopups) }
    }

    /// A light tap under your finger for each key press. On by default.
    var haptics: Bool {
        get { defaults?.object(forKey: Key.haptics) as? Bool ?? true }
        nonmutating set { defaults?.set(newValue, forKey: Key.haptics) }
    }

    /// Settings › Keyboard › Strength, under Haptics: how hard each key's tap is. Light until
    /// you choose one; a choice is kept, whichever it is.
    var hapticStrength: KeyHapticStrength {
        get { defaults?.string(forKey: Key.hapticStrength).flatMap(KeyHapticStrength.init(rawValue:)) ?? .light }
        nonmutating set { defaults?.set(newValue.rawValue, forKey: Key.hapticStrength) }
    }

    /// Settings › Keyboard › Emoji key: the emoji key on the full keyboard and the dictation
    /// bar, whose panel suggests emoji for what you just typed, from what the words mean and
    /// what you use. On by default. Stored as `experiments.emoji`, from when it was an
    /// experiment (off by default) that only its switch ever wrote: unset or true is on and
    /// false off, so testers who turned it off keep it off. It used to be the strip's emoji
    /// suggestions too (`emojiSuggestions`), which follow it until they are set.
    var emojiKey: Bool {
        get { defaults?.object(forKey: Key.emoji) as? Bool ?? true }
        nonmutating set {
            // Suggestions never set keep the value they had from this switch, so turning the
            // key off leaves them as they were.
            if defaults?.object(forKey: Key.emojiSuggestions) == nil {
                defaults?.set(emojiKey, forKey: Key.emojiSuggestions)
            }
            defaults?.set(newValue, forKey: Key.emoji)
        }
    }

    /// Settings › Keyboard › Emoji suggestions: the strip's emoji for the word typed ("cry"
    /// offers 😭) and just finished, with or without the emoji key. Unset, it follows `emojiKey`, the one switch both used to
    /// be, so whoever had emoji on or off keeps both as they were, in the app
    /// and the keyboard alike, whichever runs first.
    var emojiSuggestions: Bool {
        get { defaults?.object(forKey: Key.emojiSuggestions) as? Bool ?? emojiKey }
        nonmutating set { defaults?.set(newValue, forKey: Key.emojiSuggestions) }
    }

    /// Settings › Keyboard › Swipe typing: slide through a word's letters to type it, on the
    /// English and Spanish layouts (`SwipeTyping`), and with Swipe typing in more languages on
    /// also every layout with a typing model (`swipesIn(_:)`). On by default. Stored as
    /// `experiments.swipeTyping`, from when it was an experiment (off by default): unset or
    /// true is on and false off, so testers who turned it off keep it off.
    var swipeTyping: Bool {
        get { defaults?.object(forKey: Key.swipeTyping) as? Bool ?? true }
        nonmutating set { defaults?.set(newValue, forKey: Key.swipeTyping) }
    }

    /// Swipe typing in more languages: a swipe reads the layout
    /// language's own word list wherever one is bundled, not only on English and Spanish (see
    /// `swipesIn(_:)`). Off by default, like every experiment. Stored as
    /// `experiments.swipeMoreLanguages`; off, only English and Spanish swipe as before.
    var swipeMoreLanguages: Bool {
        get { defaults?.object(forKey: Key.swipeMoreLanguages) as? Bool ?? true }
        nonmutating set { defaults?.set(newValue, forKey: Key.swipeMoreLanguages) }
    }

    /// Settings › Keyboard › Hex key: Right (false, the default) or Left. Left puts the Hex key
    /// at the strip's leading end, for people who type with their left thumb; everything
    /// tied to it (the recording bar's ✕ and ✓, its menu, the Full Access hint) follows.
    var hexKeyOnLeft: Bool {
        get { defaults?.bool(forKey: Key.hexKeyOnLeft) ?? false }
        nonmutating set { defaults?.set(newValue, forKey: Key.hexKeyOnLeft) }
    }

    /// Settings › Keyboard › Number row: 1 to 0 in a row of their own above the letters on an
    /// iPhone, on every page but 123 (whose top row is the same digits). Off by default, where
    /// the keys stay exactly on Apple's rows; on, the keyboard grows upward by the row and every
    /// row below stays where it was (`KeyboardMetrics.withNumberRow`).
    var numberRow: Bool {
        get { defaults?.bool(forKey: Key.numberRow) ?? false }
        nonmutating set { defaults?.set(newValue, forKey: Key.numberRow) }
    }

    /// Settings › Keyboard › Key flicks (iPad): pulling a docked iPad key down types the
    /// character over its letter, as Apple's keyboard does (`KeyboardFlicks`). On by default, as
    /// Apple's Enable Key Flicks is; a keyboard extension can't read that one.
    var keyFlicks: Bool {
        get { defaults?.object(forKey: Key.keyFlicks) as? Bool ?? true }
        nonmutating set { defaults?.set(newValue, forKey: Key.keyFlicks) }
    }

    /// Settings › Keyboard › Auto-start: when the dictation bar starts dictating by itself.
    /// When switching by default.
    var dictationBarAutoStart: DictationBarAutoStart {
        get {
            defaults?.string(forKey: Key.dictationBarAutoStart).flatMap(DictationBarAutoStart.init(rawValue:))
                ?? .whenSwitching
        }
        nonmutating set { defaults?.set(newValue.rawValue, forKey: Key.dictationBarAutoStart) }
    }

    /// Where the full keyboard's Hex key sits for `hexKeyOnLeft`.
    var hexKeyPlacement: HexKeyPlacement {
        hexKeyOnLeft ? .stripLeading : .stripTrailing
    }
}

/// Pacing for the keyboard's two clocks: the 30 Hz level tick (in-memory only) and the
/// App Group fallback poll, which stays quiet outside active dictations.
nonisolated enum KeyboardPolling {
    static let levelInterval: TimeInterval = 1.0 / 30
    static let activeBridgeInterval: TimeInterval = 0.25
    static let idleBridgeInterval: TimeInterval = 5
    static let settingsSyncInterval: TimeInterval = 3.0
}

/// Decides when `FullKeyboardView.syncSettings()` may run again: at once on appearing and on
/// a defaults change, otherwise at most once per `interval`.
nonisolated struct KeyboardSettingsSyncGate: Sendable {
    static let interval = KeyboardPolling.settingsSyncInterval
    private var lastSync: TimeInterval?

    @discardableResult
    mutating func syncIfDue(
        now: TimeInterval,
        settingsChanged: Bool = false,
        force: Bool = false
    ) -> Bool {
        if force || settingsChanged || lastSync.map({ now - $0 >= Self.interval }) ?? true {
            lastSync = now
            return true
        }
        return false
    }

    mutating func markSynced(at now: TimeInterval) {
        lastSync = now
    }

    mutating func reset() {
        lastSync = nil
    }
}
