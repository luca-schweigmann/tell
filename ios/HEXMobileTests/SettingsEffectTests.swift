import UIKit
import XCTest
@testable import Tell

/// Every switch of the settings changes what Tell does, not just where the switch stands: each
/// test sets it as the settings page does, in the shared App Group, and then types on the real
/// keyboard view or runs the real text pipeline, which read it there themselves.
/// `docs/klickwege-ios.md` names the test for each switch.
@MainActor
final class SettingsEffectTests: XCTestCase {
    private var group: UserDefaults!
    private var before: [String: Any] = [:]
    private var field: FixtureTextTarget!

    override func setUp() async throws {
        group = try XCTUnwrap(UserDefaults(suiteName: KeyboardBridge.appGroup))
        before = group.persistentDomain(forName: KeyboardBridge.appGroup) ?? [:]
        group.setPersistentDomain([:], forName: KeyboardBridge.appGroup)
        LanguageSettings().keyboardLanguages = [.english]
    }

    override func tearDown() async throws {
        group.setPersistentDomain(before, forName: KeyboardBridge.appGroup)
        KeyboardFlicks.isEnabled = true
        HexKeyPlacement.current = FullKeyboardSettings().hexKeyPlacement
    }

    // MARK: Tastatur

    func testAutocorrectCorrectsOnSpace() {
        let keyboard = openKeyboard()
        XCTAssertEqual(type("teh ", on: keyboard), "the ")
        FullKeyboardSettings().autocorrect = false
        XCTAssertEqual(type("teh ", on: keyboard), "teh ")
    }

    func testSuggestSwearWordsOffersThem() {
        let keyboard = openKeyboard()
        func offers() -> Bool {
            _ = type("fuckin", on: keyboard)
            return keyboard.engine.suggestions.contains { $0.kind != .keepLiteral && $0.replacement.lowercased().hasPrefix("fuck") }
        }
        XCTAssertFalse(offers())
        FullKeyboardSettings().suggestSwearWords = true
        XCTAssertTrue(offers())
    }

    /// The row is on the letters page, types, and the keyboard asks for its height.
    func testNumberRowTypesDigitsFromTheLettersPage() throws {
        let keyboard = openKeyboard()
        let height = keyboard.preferredHeight
        var asked = 0
        keyboard.onPreferredHeightChange = { asked += 1 }
        XCTAssertNil(keyboard.engine.layout.key(.character("7")))
        FullKeyboardSettings().numberRow = true
        XCTAssertEqual(type("a7", on: keyboard), "a7")
        XCTAssertEqual(keyboard.engine.layout.layer, .letters)
        XCTAssertGreaterThan(keyboard.preferredHeight, height)
        XCTAssertEqual(asked, 1)
    }

    func testTellKeyMovesToTheLeft() {
        let keyboard = openKeyboard()
        XCTAssertGreaterThan(keyboard.hexKey.frame.midX, keyboard.bounds.midX)
        FullKeyboardSettings().hexKeyOnLeft = true
        sync(keyboard)
        XCTAssertLessThan(keyboard.hexKey.frame.midX, keyboard.bounds.midX)
    }

    func testHapticStrengthReachesTheKeys() {
        let keyboard = openKeyboard()
        var felt: [String] = []
        for strength in KeyHapticStrength.allCases {
            FullKeyboardSettings().hapticStrength = strength
            sync(keyboard)
            XCTAssertEqual(keyboard.hapticStrength, strength)
            felt.append("\(FullKeyboardView.keyTickStyle(keyboard.hapticStrength).rawValue) \(FullKeyboardView.keyTickIntensity(keyboard.hapticStrength))")
        }
        XCTAssertEqual(Set(felt).count, 3, "three different taps")
    }

    func testClearEmojiHistoryForgetsWhatThePanelOffersFirst() {
        EmojiUsageStore().record("🦔")
        XCTAssertEqual(EmojiUsageStore().ranked().map(\.emoji), ["🦔"])
        EmojiUsageStore().clear()
        XCTAssertEqual(EmojiUsageStore().ranked().map(\.emoji), [])
    }

    // MARK: Von dir geändert

    /// Two neighbours hit instead of the letters: only the taps' places tell the word.
    func testSpatialAutocorrectReadsTheTaps() {
        let keyboard = openKeyboard()
        XCTAssertEqual(type("rhimk ", on: keyboard), "think ")
        ChangedSetting.spatialAutocorrect.set(false)
        XCTAssertEqual(type("rhimk ", on: keyboard), "rhimk ")
    }

    func testAutoCapitalizationStartsASentence() {
        let keyboard = openKeyboard(capitals: .sentences)
        XCTAssertEqual(type("so", on: keyboard), "So")
        ChangedSetting.autoCapitalization.set(false)
        XCTAssertEqual(type("so", on: keyboard), "so")
    }

    func testSwipeTypingWritesAWord() {
        let keyboard = openKeyboard()
        XCTAssertEqual(swipe("hello", on: keyboard), "hello")
        ChangedSetting.swipeTyping.set(false)
        XCTAssertEqual(swipe("hello", on: keyboard), "o", "a drag slides to the key it ends on")
    }

    func testKeyPopupsShowOverThePressedKey() throws {
        func popsUp() throws -> Bool {
            let keyboard = openKeyboard()
            let at = try center(.character("g"), on: keyboard)
            keyboard.plane.began(id: 1, sample: at)
            defer { keyboard.plane.cancelAllTouches() }
            return keyboard.callout.balloon != nil
        }
        XCTAssertTrue(try popsUp())
        ChangedSetting.keyPopups.set(false)
        XCTAssertFalse(try popsUp())
    }

    /// A docked iPad's keys, the only ones that flick.
    func testKeyFlicksTypeTheCharacterOverTheLetter() throws {
        func pulledDown() throws -> String {
            let keyboard = openKeyboard()
            keyboard.engine.pad = .current(screenSize: CGSize(width: 820, height: 1180), keyboardWidth: 820)
            keyboard.engine.width = 820
            let key = try XCTUnwrap(keyboard.engine.layout.key(.character("q")))
            let start = CGPoint(x: key.frame.midX, y: key.frame.midY)
            keyboard.engine.touchBegan(id: 1, at: start)
            for pull in [10.0, 20, 28] { keyboard.engine.touchMoved(id: 1, to: CGPoint(x: start.x, y: start.y + pull)) }
            keyboard.engine.touchEnded(id: 1, at: CGPoint(x: start.x, y: start.y + 28))
            return field.text
        }
        XCTAssertEqual(try pulledDown(), "1")
        ChangedSetting.keyFlicks.set(false)
        XCTAssertNotEqual(try pulledDown(), "1")
    }

    func testEmojiKeyAndSuggestionsEachFollowTheirSwitch() {
        let keyboard = openKeyboard()
        func offersEmoji() -> Bool {
            _ = type("pizza ", on: keyboard)
            return keyboard.withStripEmoji(keyboard.engine.suggestions, quiet: false).contains { $0.kind == .emoji }
        }
        XCTAssertNotNil(keyboard.engine.layout.key(.emoji))
        XCTAssertTrue(offersEmoji())

        ChangedSetting.emojiKey.set(false)
        sync(keyboard)
        XCTAssertNil(keyboard.engine.layout.key(.emoji))
        XCTAssertTrue(offersEmoji(), "the suggestions have their own switch")

        ChangedSetting.emojiSuggestions.set(false)
        XCTAssertFalse(offersEmoji())
    }

    /// The text switches, in what Tell inserts for one spoken sentence each.
    func testDictationTextSwitchesChangeTheInsertedText() async {
        CustomVocabularySettings().terms = ["Fiorella"]
        // Casual (Locker) starts every sentence and line in lower case.
        for (setting, language, spoken, standard, changed) in [
            (ChangedSetting.cleanup, "de-DE", "wir treffen uns ähm morgen", "wir treffen uns morgen", "wir treffen uns ähm morgen"),
            (.lowercase, "de-DE", "Wir treffen uns im Studio", "wir treffen uns im Studio", "wir treffen uns im studio"),
            (.lists, "de-DE", "Milch neue Zeile Brot", "milch\nbrot", "milch neue Zeile Brot"),
            (.lists, "en-US", "First milk. Second bread.", "1. Milk\n2. Bread", "first milk. second bread"),
            (.punctuation, "de-DE", "Das klappt Fragezeichen", "das klappt?", "das klappt Fragezeichen"),
            (.numbers, "de-DE", "Das sind zwanzig Prozent", "das sind 20 %", "das sind zwanzig Prozent"),
            (.numbers, "en-US", "We need twenty five chairs", "we need 25 chairs", "we need twenty five chairs"),
            (.words, "de-DE", "Ich treffe fiorella morgen", "ich treffe Fiorella morgen", "ich treffe fiorella morgen"),
        ] {
            let before = await inserted(spoken, language: language)
            XCTAssertEqual(before, standard, "\(setting) \(language)")
            setting.set(!setting.standard)
            let after = await inserted(spoken, language: language)
            XCTAssertEqual(after, changed, "\(setting) \(language) switched")
            setting.set(setting.standard)
        }
        // Casual drops a short message's period anyway.
        let sentence = "Wir treffen uns morgen im Studio."
        let withPeriod = await inserted(sentence, style: .polished)
        XCTAssertEqual(withPeriod, sentence)
        ChangedSetting.period.set(false)
        let without = await inserted(sentence, style: .polished)
        XCTAssertEqual(without, String(sentence.dropLast()))
    }

    // MARK: Sprachen

    func testKeyboardLanguageAndLayoutReachTheKeys() {
        let keyboard = openKeyboard()
        XCTAssertNil(keyboard.engine.layout.key(.character("ü")))
        LanguageSettings().keyboardLanguages = [.german]
        sync(keyboard)
        XCTAssertNotNil(keyboard.engine.layout.key(.character("ü")))

        func top() -> String { keyboard.engine.layout.keys.filter { $0.row == 0 }.compactMap(\.character).joined() }
        LanguageSettings().setLetterLayout(.qwerty, for: .german)
        sync(keyboard)
        let qwerty = top()
        LanguageSettings().setLetterLayout(.qwertz, for: .german)
        sync(keyboard)
        XCTAssertTrue(qwerty.hasPrefix("qwerty"), qwerty)
        XCTAssertTrue(top().hasPrefix("qwertz"), top())
    }

    func testDictationFollowsTheKeyboardLanguage() {
        let settings = LanguageSettings()
        settings.keyboardLanguages = [.german, .english]
        settings.currentKeyboardLanguage = .english
        func dictatesIn() -> String? { settings.keyboardDictationLanguage(preferred: ["de-DE"], region: "DE", osMajorVersion: 27) }
        settings.dictationFollowsKeyboard = false
        XCTAssertNil(dictatesIn(), "Automatic decides")
        settings.dictationFollowsKeyboard = true
        XCTAssertEqual(dictatesIn()?.prefix(2), "en")
        settings.currentKeyboardLanguage = .german
        XCTAssertEqual(dictatesIn()?.prefix(2), "de")
    }

    // MARK: Polling & settings sync

    func testFullKeyboardSettingsSyncIsThrottled() {
        var gate = KeyboardSettingsSyncGate()
        let start: TimeInterval = 100
        XCTAssertTrue(gate.syncIfDue(now: start), "first sync")
        XCTAssertFalse(gate.syncIfDue(now: start + 0.25), "no settings sync during a level tick")
        XCTAssertFalse(gate.syncIfDue(now: start + 2.9))
        XCTAssertTrue(gate.syncIfDue(now: start + 3.0), "sync resumes after the interval")
        XCTAssertFalse(gate.syncIfDue(now: start + 3.25))
        XCTAssertTrue(gate.syncIfDue(now: start + 3.5, settingsChanged: true), "a defaults change syncs at once")
        gate.markSynced(at: start + 3.5)
        XCTAssertFalse(gate.syncIfDue(now: start + 4.0))
        gate.reset()
        XCTAssertTrue(gate.syncIfDue(now: start + 4.0), "a new surface syncs on its next bridge tick")
    }

    func testLevelTickAndBridgePollAreSeparateCadences() {
        XCTAssertEqual(KeyboardPolling.levelInterval, 1.0 / 30, accuracy: 0.0001)
        XCTAssertEqual(KeyboardPolling.activeBridgeInterval, 0.25, accuracy: 0.0001)
        XCTAssertEqual(KeyboardPolling.idleBridgeInterval, 5)
        XCTAssertLessThan(KeyboardPolling.idleBridgeInterval, KeyboardPresence.heartbeatWindow)
        XCTAssertGreaterThanOrEqual(KeyboardPolling.settingsSyncInterval, 2.0)
        XCTAssertLessThanOrEqual(KeyboardPolling.settingsSyncInterval, 5.0)
    }

    // MARK: Helpers

    private func openKeyboard(capitals: UITextAutocapitalizationType = .none) -> FullKeyboardView {
        field = FixtureTextTarget(text: "")
        field.autocapitalizationType = capitals
        let keyboard = FullKeyboardView(model: KeyboardViewModel(), target: field)
        keyboard.frame = CGRect(x: 0, y: 0, width: 402, height: keyboard.preferredHeight)
        sync(keyboard)
        return keyboard
    }

    /// What the keyboard does when it comes on screen after a change in Tell.
    private func sync(_ keyboard: FullKeyboardView) {
        keyboard.prepareForField()
        keyboard.frame.size.height = keyboard.preferredHeight
        keyboard.layoutIfNeeded()
    }

    private func clear(_ keyboard: FullKeyboardView) {
        field.adjustTextPosition(byCharacterOffset: field.text.count)
        while field.hasText { field.deleteBackward() }
        sync(keyboard)
    }

    private func center(_ kind: KeyKind, on keyboard: FullKeyboardView) throws -> TypingLogTouchSample {
        let key = try XCTUnwrap(keyboard.engine.layout.key(kind), "\(kind)")
        return TypingLogTouchSample(point: CGPoint(x: key.frame.midX, y: key.frame.midY), timestamp: 0)
    }

    private func type(_ text: String, on keyboard: FullKeyboardView) -> String {
        clear(keyboard)
        for letter in text {
            guard let at = try? center(letter == " " ? .space : .character(String(letter)), on: keyboard) else { return "no key \(letter)" }
            keyboard.plane.began(id: 1, sample: at)
            keyboard.plane.ended(id: 1, sample: at)
        }
        return field.text
    }

    private func swipe(_ word: String, on keyboard: FullKeyboardView) -> String {
        clear(keyboard)
        let path = SwipePath.through(word, keys: keyboard.engine.swipeKeys).map { TypingLogTouchSample(point: $0, timestamp: 0) }
        keyboard.plane.began(id: 1, sample: path[0])
        path.dropFirst().forEach { keyboard.plane.moved(id: 1, sample: $0) }
        keyboard.plane.ended(id: 1, sample: path[path.count - 1])
        return field.text
    }

    private func inserted(_ spoken: String, language: String = "de-DE", style: DictationStyle = .casual) async -> String {
        let pipeline = DictationPipeline(preferences: .current(style: style), language: language)
        return await pipeline.run(spoken).formatted
    }
}
