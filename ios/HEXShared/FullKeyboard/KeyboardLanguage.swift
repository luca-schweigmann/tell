import Foundation

/// The full keyboard's letters: English and German (Build 16 keeps only these two). Each language
/// is its letter rows, its long-press accents, and the spelling dictionary its autocorrect uses,
/// matching Apple's keyboard for it. English types on QWERTY, German on its own QWERTZ with
/// ü ö ä keys.
nonisolated enum KeyboardLanguage: String, CaseIterable, Sendable {
    case english = "en"
    case german = "de"

    /// Its own name, as Apple's keyboard list shows it.
    var displayName: String {
        switch self {
        case .english: "English"
        case .german: "Deutsch"
        }
    }

    /// Its name on the space bar.
    var shortName: String { displayName }

    /// The label on the key that returns from numbers/symbols or emoji to the letter layer.
    var lettersKeyLabel: String { "ABC" }

    /// The language its dictionary is for.
    var baseLanguage: String {
        String(rawValue.prefix { $0 != "-" })
    }

    /// The BCP 47 identifier the keyboard reports as its input mode's language
    /// (`UIInputViewController.primaryLanguage`, which supersedes the Info.plist's
    /// `PrimaryLanguage`), so the host's spelling and autocorrection follow the language
    /// typing: the language's usual region, as `dictationLanguage` falls back to.
    var inputModeLanguage: String {
        switch self {
        case .english: "en-US"
        case .german: "de-DE"
        }
    }

    /// The Apple Speech language (BCP 47) to dictate in while this layout types (Settings ›
    /// Keyboard › Languages › Switch dictation too): the iPhone's own region where it has one
    /// for the language (English on a British iPhone is en-GB), else the language's usual
    /// one, among `supported` (what Apple Speech transcribes here; empty when not listed yet).
    func dictationLanguage(
        supported: [String],
        preferred: [String],
        region: String? = Locale.current.region?.identifier
    ) -> String? {
        func key(_ identifier: String) -> String {
            identifier.replacingOccurrences(of: "_", with: "-").lowercased()
        }
        let mine = preferred.filter { Self.matching($0)?.baseLanguage == baseLanguage }
        let candidates = mine + [inputModeLanguage]
        guard !supported.isEmpty else { return candidates.first }
        let offered = Dictionary(supported.map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
        for candidate in candidates {
            if let found = offered[key(candidate)] { return found }
        }
        return supported.first { Self.matching($0)?.baseLanguage == baseLanguage }
    }

    /// The three letter rows of the language's own layout (its `defaultLetterLayout`), lowercase.
    var letterRows: [[String]] { letterRows(defaultLetterLayout) }

    /// The major version of the iOS Hex runs on, for where Apple's keyboard was measured to differ
    /// between versions: the iPhone's key rows (`KeyboardMetrics.appleRowsAreIOS26`). Tests set it.
    nonisolated(unsafe) static var systemMajorVersion = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

    /// The three letter rows on `letters` (Settings › Keyboard › Languages › Layout), lowercase,
    /// or on the language's own layout where it doesn't offer `letters`. Rows 1 and 2 may hold
    /// 11 keys (German's own layout); row 3 sits between shift and delete.
    func letterRows(_ letters: KeyboardLetterLayout) -> [[String]] {
        let rows: [String] = switch offered(letters) {
        case .own: ownLetterRows
        case .qwerty: ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        case .qwertz: ["qwertzuiop", "asdfghjkl", "yxcvbnm"]
        case .azerty: ["azertyuiop", "qsdfghjklm", "wxcvbn"]
        }
        return rows.map { $0.map(String.init) }
    }

    /// The layouts Settings › Keyboard › Languages › Layout offers for this language, its own
    /// (today's, `defaultLetterLayout`) first, then the rest in the order Apple's Keyboard
    /// Layout list shows them (iOS 27.0 simulator, black box).
    var letterLayouts: [KeyboardLetterLayout] {
        switch self {
        case .english: [.qwerty, .azerty, .qwertz]
        case .german: [.own, .qwertz, .qwerty, .azerty]
        }
    }

    /// The layout the language types on until another is chosen: the one Hex always had.
    var defaultLetterLayout: KeyboardLetterLayout { letterLayouts[0] }

    /// `letters` where this language offers it, else its own layout.
    func offered(_ letters: KeyboardLetterLayout?) -> KeyboardLetterLayout {
        guard let letters, letterLayouts.contains(letters) else { return defaultLetterLayout }
        return letters
    }

    /// What Settings names `letters` for this language: Apple's names, and for a language's
    /// own layout with letters of its own, its arrangement and the language ("QWERTZ – Deutsch").
    func layoutName(_ letters: KeyboardLetterLayout) -> String {
        switch letters {
        case .qwerty: "QWERTY"
        case .qwertz: "QWERTZ"
        case .azerty: "AZERTY"
        case .own: self == .german ? "QWERTZ – \(displayName)" : displayName
        }
    }

    private var ownLetterRows: [String] {
        switch self {
        case .english: ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        case .german: ["qwertzuiopü", "asdfghjklöä", "yxcvbnm"]
        }
    }

    /// Letter keys held for more letters, as the system keyboard's long-press options for this
    /// language were observed (iOS 27.2 simulator: every key held for about 3 s with a real
    /// touch, the callout read from the accessibility tree). Base letter first, then the others
    /// as its callout shows them, read from the base's side: left to right on a left-hand key,
    /// right to left on a right-hand one, as Hex's callout opens the other way there and so
    /// shows them in the same left-to-right order. A letter not listed holds nothing, as on the
    /// system keyboard.
    var letterHolds: [String: [String]] {
        switch self {
        case .english:
            [
                "w": ["w", "ŵ"],
                "e": ["e", "ë", "é", "è", "ê", "ě", "ẽ", "ē", "ė", "ę"],
                "r": ["r", "ř"],
                "t": ["t", "ț", "ť", "þ"],
                "y": ["y", "ý", "ŷ", "ÿ"],
                "u": ["u", "ū", "ǔ", "û", "ù", "ú", "ü", "ũ", "ű", "ů", "ų"],
                "i": ["i", "ǐ", "î", "ì", "í", "ï", "ĩ", "ī", "ı", "į"],
                "o": ["o", "ô", "ò", "ó", "ö", "ǒ", "œ", "ø", "õ", "ō", "ő"],
                "a": ["a", "à", "á", "â", "ä", "ǎ", "æ", "ã", "å", "ā", "ă", "ą"],
                "s": ["s", "ß", "ş", "ș", "ś", "š"],
                "d": ["d", "ď", "ð"],
                "g": ["g", "ğ", "ġ"],
                "h": ["h", "ħ"],
                "k": ["k", "ķ"],
                "l": ["l", "ł", "ļ", "ľ"],
                "z": ["z", "ź", "ž", "ż"],
                "c": ["c", "ç", "ć", "č", "ċ"],
                "n": ["n", "ñ", "ń", "ņ", "ň"],
            ]
        case .german:
            [
                "e": ["e", "é", "è", "ê", "ë", "ė"],
                "u": ["u", "û", "ù", "ú", "ū"],
                "i": ["i", "î", "ï", "í", "ī", "ì"],
                "o": ["o", "ô", "ò", "ó", "õ", "œ", "ø", "ō"],
                "a": ["a", "à", "á", "â", "æ", "ã", "å", "ā"],
                "s": ["s", "ß", "ś", "š"],
                "y": ["y", "ÿ"],
                "c": ["c", "ç", "ć", "č"],
                "n": ["n", "ñ", "ń"],
            ]
        }
    }

    /// Settings › Labs › Quick accents: the accent a held letter picks first, where the
    /// language has one clear most-used spelling rather than whatever the system callout lists
    /// next to the key (`AccentCatalog.primaryVariant`). Lowercase base → lowercase variant; a
    /// value a key doesn't actually hold is ignored and the callout's own next option stands.
    var quickAccentPrimaries: [String: String] {
        switch self {
        case .english: ["a": "á", "e": "é", "i": "í", "o": "ó", "u": "ú"]
        case .german: [:]
        }
    }

    /// `letterHolds` on `letters`. A plain layout leaves out the keys the language's own has
    /// for its letters (German's ä ö ü), and Apple's keyboard then holds each right after its
    /// base letter (iOS 27.0 simulator, German QWERTZ and QWERTY: A Ä À Á…, O Ö Ô…, U Ü Û…), so
    /// Hex's does too. Every other hold stays the language's.
    func letterHolds(on letters: KeyboardLetterLayout) -> [String: [String]] {
        var holds = letterHolds
        let shown = Set(letterRows(letters).joined())
        for letter in ownLetterRows.joined().map(String.init) where !shown.contains(letter) {
            let base = String(letter.decomposedStringWithCanonicalMapping.unicodeScalars.prefix(1).map(Character.init))
            guard base != letter, shown.contains(base) else { continue }
            var list = holds[base] ?? [base]
            list.removeAll { $0 == letter }
            list.insert(letter, at: 1)
            holds[base] = list
        }
        return holds
    }

    /// The 123 and #+= keys whose held options on this language's system keyboard differ from
    /// English's (`AccentCatalog`), observed the same way. The pages themselves are English's.
    var symbolHolds: [String: [String]] {
        switch self {
        case .english:
            [:]
        case .german:
            [
                "\"": ["\"", "„", "“", "”", "«", "»"],
                "'": ["'", "’", "‚", "‹", "›", "‘", "`"],
            ]
        }
    }

    /// `UITextChecker` language codes to try, best first.
    var spellCheckCandidates: [String] {
        switch self {
        case .english: ["en_US", "en"]
        case .german: ["de", "de_DE"]
        }
    }

    /// The first candidate the iPhone has a dictionary for, or nil: then autocorrect and
    /// suggestions stay off rather than "correcting" this language into another.
    func spellCheckLanguage(available: [String]) -> String? {
        spellCheckCandidates.first { available.contains($0) }
    }

    /// The `UITextChecker` dictionary for a dictation language ("de-AT", "en-GB"),
    /// or nil when the iPhone has none for it.
    static func spellCheckLanguage(forDictation identifier: String, available: [String]) -> String? {
        if let code = matching(identifier)?.spellCheckLanguage(available: available) {
            return code
        }
        let underscored = identifier.replacingOccurrences(of: "-", with: "_")
        let base = underscored.split(separator: "_").first.map(String.init) ?? underscored
        return [underscored, base].first { available.contains($0) }
            ?? available.first { $0.hasPrefix(base + "_") }
    }

    /// Whether the built-in English contractions and typo list apply.
    var usesEnglishFixes: Bool { self == .english }

    /// Two-letter words common enough that autocorrect fixes a two-letter non-word one
    /// neighbouring key from one of them ("tk" -> "to"), commonest first. Empty where no list
    /// has been chosen yet: then two-letter words are left alone, as before.
    var commonTwoLetterWords: [String] {
        switch self {
        case .english:
            ["to", "of", "in", "it", "is", "be", "as", "at", "so", "we", "he", "by", "or", "on",
             "do", "if", "me", "my", "up", "an", "go", "no", "us", "am"]
        case .german:
            []
        }
    }

    /// Unaccented spellings space puts the accent back on, where the plain spelling is no word
    /// of the language at all. None in English or German.
    var accentRestorations: [String: String] { [:] }

    /// Accented forms whose plain spelling is a common word of its own, offered in the
    /// suggestion strip and never put in by space. None in English or German.
    var accentSuggestions: [String: String] { [:] }

    /// Each letter's (row, column) for autocorrect's neighbouring-key cost on `letters`, with
    /// rows shifted as the keys are.
    func keyCoordinates(_ letters: KeyboardLetterLayout? = nil) -> [Character: (Double, Double)] {
        var map: [Character: (Double, Double)] = [:]
        let letters = offered(letters)
        // AZERTY's row 2 runs edge to edge, and its row 3 starts under e (W under E).
        let offsets = switch letters {
        case .azerty: [0.0, 0.0, 2.0]
        default: [0.0, 0.5, 1.5]
        }
        for (row, letters) in letterRows(letters).enumerated() {
            for (column, letter) in letters.enumerated() {
                guard let character = letter.first else { continue }
                map[character] = (Double(row), Double(column) + offsets[row])
            }
        }
        return map
    }

    /// The layout for a language identifier ("en-GB", "de_AT"), if any: English or German.
    static func matching(_ identifier: String) -> KeyboardLanguage? {
        let code = identifier.lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map(String.init) ?? ""
        switch code {
        case "en": return .english
        case "de": return .german
        default: return nil
        }
    }

    /// The layouts of the iPhone's own keyboards, then of its preferred languages, in that
    /// order and once each: what Settings › Keyboard › Languages offers first.
    static func suggested(inputModes: [String], preferred: [String]) -> [KeyboardLanguage] {
        var seen = Set<KeyboardLanguage>()
        return (inputModes + preferred).compactMap { matching($0) }.filter { seen.insert($0).inserted }
    }

    /// Automatic follows the dictation language: its layout, or English for a language
    /// without one (Hebrew). Before any dictation language is known, the first
    /// iPhone keyboard, then preferred language, that has a layout. Hex's own input mode
    /// says nothing here: the keyboard reports the language typing there
    /// (`FullKeyboardView.syncLanguage`), so following it would only repeat the choice
    /// already made.
    static func automatic(
        dictationLanguage: String?,
        inputModes: [String],
        preferredLanguages: [String]
    ) -> KeyboardLanguage {
        if let dictationLanguage {
            return matching(dictationLanguage) ?? .german
        }
        for identifier in inputModes + preferredLanguages {
            if let language = matching(identifier) {
                return language
            }
        }
        return .german
    }
}

/// How a language's letters are arranged (Settings › Keyboard › Languages › Layout), as
/// Apple's Keyboard Layout list offers them for it. The plain ones hold only the 26 letters, in
/// both languages (iOS 27.0 simulator: the same rows, bottom row and 123 pages as the language's
/// own layout); a language's other letters are then held on their base letter
/// (`letterHolds(on:)`).
nonisolated enum KeyboardLetterLayout: String, CaseIterable, Sendable {
    /// The language's own keys, with letters of their own (German's ü ö ä).
    case own
    case qwerty
    case qwertz
    case azerty
}

/// Settings › Keyboard › Languages as the keys use it: the languages the space bar switches
/// between, in order, and the one typing now.
nonisolated struct KeyboardLanguageList: Equatable, Sendable {
    let languages: [KeyboardLanguage]
    let current: KeyboardLanguage

    /// `chosen` empty is Automatic: one language, the dictation language's (`automatic`).
    /// `stored` is the language last switched to, kept only while it is still chosen; else
    /// the first one.
    static func resolve(
        chosen: [KeyboardLanguage],
        stored: KeyboardLanguage?,
        automatic: @autoclosure () -> KeyboardLanguage
    ) -> KeyboardLanguageList {
        var seen = Set<KeyboardLanguage>()
        let languages = chosen.filter { seen.insert($0).inserted }
        guard let first = languages.first else {
            let only = automatic()
            return KeyboardLanguageList(languages: [only], current: only)
        }
        let current = stored.flatMap { languages.contains($0) ? $0 : nil } ?? first
        return KeyboardLanguageList(languages: languages, current: current)
    }

    /// Two or more: the space bar names the language and switches it.
    var switches: Bool { languages.count > 1 }

    /// The language whose letters and long presses the keys show while `current` types. Apple
    /// types English and German on one bilingual keyboard laid out as the first of the two
    /// (iOS 27.2 simulator, black box: German added to the English keyboard is QWERTY with
    /// English's long presses; English added to the German keyboard keeps QWERTZ – German's
    /// ü ö ä keys). So with both chosen, both type on whichever comes first, and the space bar
    /// switches the language they autocorrect and dictate in.
    var layout: KeyboardLanguage {
        languages.first ?? current
    }

    /// The language a swipe along the space bar goes to: `step` 1 the next, -1 the one
    /// before, round the list.
    func switched(by step: Int) -> KeyboardLanguage {
        guard let index = languages.firstIndex(of: current), !languages.isEmpty else { return current }
        let count = languages.count
        return languages[((index + step) % count + count) % count]
    }

    /// The space bar's label while it switches: the current language's name.
    var spaceLabel: String? {
        switches ? current.shortName : nil
    }

    /// Bilingual autocorrect's second language while `current` types: the other chosen language,
    /// when both have a dictionary on this iPhone (`available` is
    /// `UITextChecker.availableLanguages`). Nil with one language.
    func partner(available: [String]) -> KeyboardLanguage? {
        guard current.spellCheckLanguage(available: available) != nil else { return nil }
        return languages.first {
            $0.baseLanguage != current.baseLanguage && $0.spellCheckLanguage(available: available) != nil
        }
    }
}
