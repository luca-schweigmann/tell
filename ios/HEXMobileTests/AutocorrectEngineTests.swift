import UIKit
import XCTest
@testable import Tell

@MainActor
final class AutocorrectEngineTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var target: FixtureTextTarget!
    private var engine: FullKeyboardEngine!
    private var now: TimeInterval = 200
    /// The layouts and dictionaries below are Apple's iOS 27 keyboard; CI's newest simulator
    /// runtime is iOS 26.5, so the version these tests describe is pinned.
    private var runningSystemMajorVersion = 0

    override func setUp() async throws {
        runningSystemMajorVersion = KeyboardLanguage.systemMajorVersion
        KeyboardLanguage.systemMajorVersion = 27
        suiteName = "AutocorrectEngineTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        target = FixtureTextTarget()
        target.autocapitalizationType = UITextAutocapitalizationType.none
        let store = LearnedWordsStore(defaults: defaults)
        let autocorrect = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: store)
        engine = FullKeyboardEngine(target: target, autocorrect: autocorrect)
        engine.width = 393
        engine.clock = { [unowned self] in self.now }
        engine.configureForField()
    }

    override func tearDown() async throws {
        KeyboardLanguage.systemMajorVersion = runningSystemMajorVersion
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func tap(_ kind: KeyKind) {
        let key = engine.layout.key(kind)!
        let center = CGPoint(x: key.frame.midX, y: key.frame.midY)
        engine.touchBegan(id: 1, at: center)
        engine.touchEnded(id: 1, at: center)
        now += 0.45
    }

    private func typeWord(_ word: String) {
        for ch in word {
            if ch.isUppercase {
                tap(.shift)
                tap(.character(ch.lowercased()))
            } else if ch == " " {
                tap(.space)
            } else {
                tap(.character(String(ch)))
            }
        }
    }

    func testFiftyWordAndContextCases() {
        engine.autocorrect.loadLexiconEntries([
            ("omw", "On my way!"),
            ("addr", "123 Market St"),
            ("Kit", "Kit"),
        ])

        // 1–25: Contractions, transpositions, shortcuts, and casing that MUST auto-replace on space.
        let replacements: [(String, String)] = [
            ("i", "I"),
            ("im", "I'm"),
            ("ive", "I've"),
            ("dont", "don't"),
            ("Dont", "Don't"),
            ("DONT", "DON'T"),
            ("cant", "can't"),
            ("wont", "won't"),
            ("didnt", "didn't"),
            ("doesnt", "doesn't"),
            ("isnt", "isn't"),
            ("youre", "you're"),
            ("theyre", "they're"),
            ("thats", "that's"),
            ("oclock", "o'clock"),
            ("teh", "the"),
            ("Teh", "The"),
            ("TEH", "THE"),
            ("taht", "that"),
            ("adn", "and"),
            ("wiht", "with"),
            ("recieve", "receive"),
            ("keybaord", "keyboard"),
            ("iphnoe", "iPhone"),
            ("omw", "On my way!"),
        ]
        for (typed, expected) in replacements {
            let actual = engine.autocorrect.replacementOnSpace(
                beforeInput: typed,
                field: .text,
                autocorrectionType: .default
            )
            XCTAssertEqual(actual?.replacement, expected, "expected \(typed) -> \(expected)")
        }

        // 26–52: Valid English words, ambiguous words, acronyms, PascalCase, shorthand, and non-prose contexts that MUST stay untouched.
        let untouched: [(String, KeyboardFieldKind, UITextAutocorrectionType)] = [
            ("the", .text, .default),
            ("from", .text, .default),
            ("form", .text, .default),
            ("their", .text, .default),
            ("there", .text, .default),
            ("were", .text, .default),
            ("well", .text, .default),
            ("ill", .text, .default),
            ("its", .text, .default),
            ("lets", .text, .default),
            ("running", .text, .default),
            ("late", .text, .default),
            ("tonight", .text, .default),
            ("thx", .text, .default),
            ("pls", .text, .default),
            ("tmrw", .text, .default),
            ("tbh", .text, .default),
            ("idk", .text, .default),
            ("lmao", .text, .default),
            ("ios", .text, .default),
            ("hex", .text, .default),
            ("API", .text, .default),
            ("NYC", .text, .default),
            ("HexKey", .text, .default),
            ("@teh", .text, .default),
            ("https://anoma.ly/teh", .text, .default),
            ("teh", .email, .default),
            ("teh", .url, .default),
            ("teh", .text, .no),
        ]
        for (context, field, mode) in untouched {
            let actual = engine.autocorrect.replacementOnSpace(
                beforeInput: context,
                field: field,
                autocorrectionType: mode
            )
            XCTAssertNil(actual, "expected \(context) (\(field)) to stay untouched, got \(String(describing: actual))")
        }
    }

    /// Settings › Keyboard › Auto-capitalization off, as Apple's keyboard with it off (iOS 27.2
    /// simulator: "i" stays "i", "im" becomes "i'm", "mondya" "monday"): a fix adds no capital
    /// you didn't type, but keeps those you typed and your own spellings'.
    func testAutoCapitalizationOffAddsNoCapitalsToFixes() {
        engine.autoCapitalizes = false
        engine.autocorrect.loadLexiconEntries([("omw", "On my way!"), ("Kit", "Kit")])
        let replacements: [(String, String?)] = [
            ("i", nil),
            ("im", "i'm"),
            ("Im", "I'm"),
            ("ive", "i've"),
            ("dont", "don't"),
            ("Teh", "The"),
            ("mondya", "monday"),
            ("omw", "On my way!"),
        ]
        for (typed, expected) in replacements {
            let actual = engine.autocorrect.replacementOnSpace(beforeInput: typed, field: .text, autocorrectionType: .default)
            XCTAssertEqual(actual?.replacement, expected, "expected \(typed) -> \(String(describing: expected))")
        }
        target.autocapitalizationType = .sentences
        engine.configureForField()
        typeWord("i think im here ")
        XCTAssertEqual(target.text, "i think i'm here ")
    }

    /// TestFlight (build 56): "Custom dictionary for uncommon programmer slang." Hex's
    /// vocabulary list (Settings › Keyboard › Vocabulary, the one dictation spells) reaches the
    /// keys: its words are never autocorrected away, are spelled your way, are completed in
    /// the strip, and a bilingual partner shares them.
    func testVocabularyWordsAreKeptSpelledYourWayAndCompleted() {
        let engine = stubbed {
            $0.valid = ["deduce", "the"]
            $0.guessTable = ["dedupe": ["deduce"]]
            $0.completionTable = ["ded": ["deduce"]]
        }
        engine.setLanguage(.english, available: ["en_US", "fr_FR"])
        XCTAssertEqual(fix(engine, "dedupe"), "deduce", "not yet in the vocabulary")
        engine.setVocabulary(["dedupe", "GitHub", "Claude Code"])
        XCTAssertNil(fix(engine, "dedupe"))
        XCTAssertNil(fix(engine, "Dedupe"))
        XCTAssertEqual(fix(engine, "github"), "GitHub")
        XCTAssertNil(fix(engine, "GitHub"))
        XCTAssertNil(fix(engine, "GITHUB"))
        XCTAssertEqual(fix(engine, "claude"), "Claude", "a word of a phrase")
        func strip(_ typed: String) -> [String] {
            engine.suggestions(beforeInput: typed, field: .text, autocorrectionType: .default).map(\.replacement)
        }
        XCTAssertEqual(strip("dedupe"), ["dedupe"], "no guess for your word")
        XCTAssertEqual(strip("ded").dropFirst().first, "dedupe", "completed before the dictionary's words")
        XCTAssertEqual(strip("Cla").dropFirst().first, "Claude Code")
        XCTAssertTrue(engine.ownWords.contains("dedupe"), "Swipe typing reads it")
        let german = StubChecker()
        german.valid = ["dedizieren"]
        engine.setPartner(.german, available: ["en_US", "de_DE"], checker: german)
        XCTAssertEqual(engine.partner?.vocabulary, ["dedupe", "GitHub", "Claude Code"])
        XCTAssertNil(fix(engine, "dedupe"), "kept beside a partner")
        XCTAssertEqual(fix(engine, "github"), "GitHub")
    }

    /// Types `text` at the keys' centres into a new field, with the typing model's word pairs,
    /// and returns the field's text.
    private func typedWithContext(
        _ text: String, learning: TypingLearning? = nil, then: ((FullKeyboardEngine) -> Void)? = nil
    ) throws -> String {
        let field = FixtureTextTarget()
        field.autocapitalizationType = UITextAutocapitalizationType.none
        let keys = FullKeyboardEngine(
            target: field,
            autocorrect: AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: defaults))
        )
        keys.width = 393
        keys.clock = { [unowned self] in self.now }
        keys.letterOdds = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        keys.configureForField()
        if let learning { keys.autocorrect.applyLearning(learning) }
        let saved = engine
        engine = keys
        defer { engine = saved }
        typeWord(text)
        then?(keys)
        return field.text
    }

    /// X (Erick): "the id in this didn't autocorrect to I'd". A word the same letters spell
    /// with an apostrophe follows the words around it, as on Apple's keyboard: the word
    /// before decides when it is clear ("yes id" -> "yes I'd", "the id" stays), else the next
    /// word ("well see" -> "we'll see", "well done" stays).
    func testContractionsWithoutTheApostropheFollowTheWordsAroundThem() throws {
        let cases: [(String, String)] = [
            ("id like to go ", "I'd like to go "),
            ("yes id love to ", "yes I'd love to "),
            ("i think id help ", "I think I'd help "),
            ("the id in this ", "the id in this "),
            ("my id is here ", "my id is here "),
            ("ill be there ", "I'll be there "),
            ("shell be here ", "she'll be here "),
            ("the shell is ", "the shell is "),
            ("wed love to ", "we'd love to "),
            ("lets go ", "let's go "),
            ("well see ", "we'll see "),
            ("well done ", "well done "),
            ("as well as ", "as well as "),
            ("till hell freezes over ", "till hell freezes over "),
            ("hell be here ", "he'll be here "),
            ("were going home ", "we're going home "),
            ("they were going home ", "they were going home "),
            ("were you there ", "were you there "),
        ]
        for (typed, expected) in cases {
            XCTAssertEqual(try typedWithContext(typed), expected, typed)
        }
        // Without the typing model nothing changes ("ill" stays a word).
        typeWord("ill be there ")
        XCTAssertEqual(target.text, "ill be there ")
    }

    /// X (Justin): "It doesn't seem to understand grammar. Its vs it's for instance." The words
    /// around its/it's, your/you're, there/their/they're and then/than choose between them when
    /// they're clear, at the word's own space or the next word's.
    func testSoundAlikeWordsFollowTheWordsAroundThem() throws {
        let cases: [(String, String)] = [
            ("its a nice day ", "it's a nice day "),
            ("i think its broken ", "I think it's broken "),
            ("the dog wagged its tail ", "the dog wagged its tail "),
            ("winter is on its way ", "winter is on its way "),
            ("your welcome ", "you're welcome "),
            ("i like your car ", "I like your car "),
            ("there going home ", "they're going home "),
            ("their is a dog ", "there is a dog "),
            ("they lost there keys ", "they lost their keys "),
            ("more then that ", "more than that "),
            ("and than we left ", "and then we left "),
            ("youre mother loves you ", "your mother loves you "),
        ]
        for (typed, expected) in cases {
            XCTAssertEqual(try typedWithContext(typed), expected, typed)
        }
        let own = try typedWithContext("you") { _ in
            self.tap(.layerSwitch(.numbers))
            self.tap(.character("'"))
            self.typeWord("re mother ")
        }
        XCTAssertEqual(own, "you're mother ", "an apostrophe you typed yourself stays")
    }

    /// Dax: Typing insights listed "its → it's 20×", yet "its" never became "it's": a learned
    /// fix waited for a word iOS doesn't know, and the words around "its" decided alone. Your
    /// own fixes now lean the choice; a clear possessive still stays.
    func testYourOwnApostropheFixesLeanItsTowardIts() throws {
        let fixes = (0..<20).map { TypingJournalCorrection(kind: .retyped, typed: "its", final: "it's", at: Double($0)) }
        let learned = TypingLearning.derive(from: fixes)
        XCTAssertEqual(learned.apostropheLeans["its"] ?? 0, log(21), accuracy: 0.001)
        let cases: [(String, String)] = [
            ("its fine ", "it's fine "),
            ("what its learned ", "what it's learned "),
            ("for its when ", "for it's when "),
            ("the dog wagged its tail ", "the dog wagged its tail "),
            ("winter is on its way ", "winter is on its way "),
        ]
        for (typed, expected) in cases {
            XCTAssertEqual(try typedWithContext(typed, learning: learned), expected, typed)
        }
        XCTAssertEqual(try typedWithContext("for its when "), "for its when ", "without your history the words around it decide alone")

        // An undo leans back without blocking "its" for good.
        let undone = TypingLearning.derive(from: fixes + [TypingJournalCorrection(kind: .undone, typed: "it's", final: "its", at: 30)])
        XCTAssertFalse(undone.rejected.contains("its"))
        XCTAssertEqual(undone.apostropheLeans["its"] ?? 0, log(21.0 / 2), accuracy: 0.001)
        XCTAssertEqual(try typedWithContext("its fine ", learning: undone), "it's fine ")
        XCTAssertEqual(learned.apostropheLean(from: "it's", to: "its"), 0, "an it's autocorrect made isn't leaned twice")
        XCTAssertEqual(learned.apostropheLean(from: "its", to: "it's"), log(21), accuracy: 0.001)
    }

    /// The next word's space revised the word before. As on Apple's keyboard (black box, iOS
    /// 27.2: "well see " became "We’ll see ", and after delete its bubble offered "Well see"),
    /// delete takes only the space and the strip offers both words as typed; tapping it puts
    /// them back, and the words you kept stay.
    func testDeleteAfterARevisionOffersBothWordsBack() throws {
        let revert = KeyboardSuggestion(displayText: "well see", replacement: "well see", kind: .revert)
        let text = try typedWithContext("well see ") { keys in
            XCTAssertEqual(keys.target.documentContextBeforeInput, "we'll see ")
            XCTAssertEqual(keys.suggestions.first, revert)
            keys.deleteBackward()
            XCTAssertEqual(keys.target.documentContextBeforeInput, "well see ")
            XCTAssertTrue(keys.suggestions.contains { $0.kind == .secondary && $0.replacement == "we'll see" })
        }
        XCTAssertEqual(text, "well see ")
    }

    func testSpaceDeleteSpaceKeepLoopAndLearnedWordsPersistence() {
        typeWord("teh")
        XCTAssertEqual(engine.suggestions.count >= 2, true)
        XCTAssertEqual(engine.suggestions[0].kind, .keepLiteral)
        XCTAssertEqual(engine.suggestions[1].replacement, "the")
        XCTAssertTrue(engine.suggestions[1].willAutoReplace)

        // 1. Space applies cautious autocorrect (`teh` -> `the `).
        tap(.space)
        XCTAssertEqual(target.text, "the ")

        // 2. Delete takes only the space; the strip's left slot offers `teh` back.
        tap(.delete)
        XCTAssertEqual(target.text, "the")
        XCTAssertEqual(engine.suggestions.first, KeyboardSuggestion(displayText: "teh", replacement: "teh", kind: .revert))

        // 3. Tapping it puts back `teh` (no space) and suppresses it for this session: space keeps it.
        engine.acceptSuggestion(engine.suggestions[0])
        XCTAssertEqual(target.text, "teh")
        tap(.space)
        XCTAssertEqual(target.text, "teh ")

        // 4. Keeping `"teh"` a second time via Slot 0 persists it in App Group `learnedWords`.
        typeWord("teh")
        engine.acceptSuggestion(engine.suggestions[0])
        XCTAssertEqual(target.text, "teh teh ")
        XCTAssertTrue(LearnedWordsStore(defaults: defaults).contains("teh"))
    }

    /// TestFlight (X, Brandon): "clicking backspace after a corrected word reverts that word
    /// back to its uncorrected version." Apple's keyboard (black box, iOS 27.2, a text view):
    /// delete after "becuase " takes only the space and shows "Becuase" with an undo arrow;
    /// space then keeps "Because ", a letter continues the word ("Receives"), a second delete
    /// takes a letter ("Weir"); a comma is taken like a space ("And," -> "And"); the offer
    /// comes back when deleting brings the cursor back to the word ("With cat" -> "With").
    func testDeleteAfterAnAutocorrectionTakesOnlyItsSpaceAsOnApplesKeyboard() {
        func fresh() {
            target = FixtureTextTarget()
            target.autocapitalizationType = UITextAutocapitalizationType.none
            engine = FullKeyboardEngine(target: target, autocorrect: AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: defaults)))
            engine.width = 393
            engine.clock = { [unowned self] in self.now }
            engine.configureForField()
        }
        let revert = { (typed: String) in KeyboardSuggestion(displayText: typed, replacement: typed, kind: .revert) }
        fresh()
        typeWord("taht ")
        XCTAssertEqual(target.text, "that ")
        XCTAssertFalse(engine.suggestions.contains { $0.kind == .revert }, "not while the space is there")
        tap(.delete)
        XCTAssertEqual(target.text, "that")
        XCTAssertEqual(engine.suggestions.first, revert("taht"))
        tap(.space)
        XCTAssertEqual(target.text, "that ", "space keeps the fix")

        fresh()
        typeWord("recieve ")
        tap(.delete)
        typeWord("s")
        XCTAssertEqual(target.text, "receives")
        XCTAssertNotEqual(engine.suggestions.first?.kind, .revert)
        tap(.delete)
        XCTAssertEqual(engine.suggestions.first, revert("recieve"), "back at the word's end")
        tap(.delete)
        XCTAssertEqual(target.text, "receiv")
        XCTAssertNotEqual(engine.suggestions.first?.kind, .revert)

        fresh()
        typeWord("adn")
        tap(.layerSwitch(.numbers))
        tap(.character(","))
        XCTAssertEqual(target.text, "and,")
        tap(.delete)
        XCTAssertEqual(target.text, "and")
        engine.acceptSuggestion(revert("adn"))
        XCTAssertEqual(target.text, "adn", "the revert puts back neither the comma nor a space")

        fresh()
        typeWord("wiht cat")
        for _ in 0..<4 { tap(.delete) }
        XCTAssertEqual(target.text, "with")
        XCTAssertEqual(engine.suggestions.first, revert("wiht"), "deleting back to it brings the offer back")
    }

    // MARK: - Split and punctuated guesses

    /// A deterministic dictionary: `UITextChecker`'s answers vary between iOS versions.
    final class StubChecker: TextChecking {
        var valid: Set<String> = []
        /// Words the dictionary knows only with their capitals, as German nouns are ("Haus",
        /// never "haus"): `valid` lowercases, so it cannot say this.
        var capitalised: Set<String> = []
        var acceptsEverything = false
        var guessTable: [String: [String]] = [:]
        var completionTable: [String: [String]] = [:]
        func isWordValid(_ word: String) -> Bool {
            acceptsEverything || valid.contains(word.lowercased()) || capitalised.contains(word)
        }
        func guesses(for word: String) -> [String] { guessTable[word.lowercased()] ?? [] }
        func completions(for prefix: String) -> [String] { completionTable[prefix.lowercased()] ?? [] }
    }

    private func stubbed(_ configure: (StubChecker) -> Void) -> AutocorrectEngine {
        let checker = StubChecker()
        configure(checker)
        return AutocorrectEngine(checker: checker, learnedWords: LearnedWordsStore(defaults: defaults))
    }

    private func fix(_ engine: AutocorrectEngine, _ typed: String) -> String? {
        engine.replacementOnSpace(beforeInput: typed, field: .text, autocorrectionType: .default)?.replacement
    }

    func testASplitNeedsTwoWordsYourLettersAndTheSpacedForm() {
        let engine = stubbed {
            $0.valid = ["ab", "cd", "e", "mail", "xy"]
            $0.guessTable = [
                // Only the hyphenated form: the checker doesn't offer the two words.
                "abcd": ["ab-cd"],
                // "zq" isn't a word.
                "xyzq": ["xy-zq", "xy zq"],
                // One letter that isn't "a" or "I" (UITextChecker accepts every letter).
                "bmail": ["b-mail", "b mail"],
                // Not a missed space: the letters changed.
                "emial": ["e-mail", "e mail"],
            ]
        }
        for typed in ["abcd", "xyzq", "bmail", "emial"] {
            XCTAssertNil(fix(engine, typed), "\(typed) stays as typed")
        }
    }

    func testAGuessNeverAddsPunctuationYouDidntType() {
        let engine = stubbed {
            $0.valid = ["ok"]
            $0.guessTable = ["tbq": ["t.b.q", "tb-q", "tbq."], "wnot": ["w.not", "won't"]]
        }
        XCTAssertNil(fix(engine, "tbq"))
        XCTAssertEqual(fix(engine, "wnot"), "won't", "a contraction's apostrophe is part of the word")
        let slots = engine.suggestions(beforeInput: "tbq", field: .text, autocorrectionType: .default)
        XCTAssertFalse(slots.contains { $0.replacement.contains(".") || $0.replacement.contains("-") })
    }

    // MARK: - Bilingual autocorrect

    private func fix(_ engine: AutocorrectEngine, before: String) -> String? {
        engine.replacementOnSpace(beforeInput: before, field: .text, autocorrectionType: .default)?.replacement
    }

    /// A second language beside English (stub dictionaries; French-like words): a word of either is
    /// never "corrected" into the other, a typo only one can fix gets its fix, and when both
    /// can, the language of the words before wins, else the keyboard's own.
    func testBilingualAutocorrectNeverCorrectsOneLanguageIntoTheOther() {
        let available = ["de_DE", "en_US"]
        let english = StubChecker()
        english.valid = ["the", "see", "you", "meeting", "at", "noon"]
        english.guessTable = ["mercu": ["mercy"], "est": ["east", "set"], "meetign": ["meeting"], "chst": ["chat"]]
        english.completionTable = ["mer": ["merry", "mercy"]]
        let french = stubbed {
            $0.valid = ["je", "pense", "que", "dont", "est", "le", "chat", "merci"]
            $0.guessTable = ["mercu": ["merci"], "the": ["thé"], "chst": ["chat"], "dont": ["don't"]]
            $0.completionTable = ["mer": ["merci", "mercredi"]]
        }
        french.setLanguage(.german, available: available)
        french.setPartner(.english, available: available, checker: english)
        XCTAssertEqual(french.partner?.language, .english)

        XCTAssertNil(fix(french, before: "the"), "an English word stays on the French keyboard")
        XCTAssertNil(fix(french, before: "dont"), "French \"dont\" never becomes \"don't\"")
        XCTAssertEqual(fix(french, before: "teh"), "the", "an English typo is fixed while French types")
        XCTAssertEqual(fix(french, before: "meetign"), "meeting")
        XCTAssertEqual(fix(french, before: "chst"), "chat")
        XCTAssertEqual(fix(french, before: "mercu"), "merci", "both can fix it: the keyboard's own language")
        XCTAssertEqual(fix(french, before: "je pense que mercu"), "merci")
        XCTAssertEqual(fix(french, before: "see you mercu"), "mercy", "the words before are English")
        XCTAssertEqual(Array(strip(french, "mercu").dropFirst()), ["merci", "mercy"], "both languages' fixes in the strip")
        XCTAssertEqual(Array(strip(french, "mer").dropFirst()), ["merci", "merry"], "and both languages' completions")

        // English typing with French beside it: French words stay, "i" is still "I".
        let englishFirst = stubbed { $0.valid = english.valid; $0.guessTable = english.guessTable }
        englishFirst.setLanguage(.english, available: available)
        let frenchChecker = StubChecker()
        frenchChecker.valid = ["dont", "est", "merci"]
        englishFirst.setPartner(.german, available: available, checker: frenchChecker)
        XCTAssertNil(fix(englishFirst, before: "est"))
        XCTAssertNil(fix(englishFirst, before: "dont"), "French \"dont\" stays")
        XCTAssertEqual(fix(englishFirst, before: "i"), "I")

        // No partner without a dictionary for it, or for the keyboard's own language.
        french.setPartner(.german, available: available)
        XCTAssertNil(french.partner)
    }

    func testRepeatedRejectionsHideOnlyTheDeclinedSuggestion() {
        let german = stubbed { $0.completionTable["plan"] = ["Planung", "Planer"] }
        german.setLanguage(.german, available: ["de_DE"])
        let undo = TypingJournalCorrection(kind: .undone, typed: "Planer", final: "plan", at: 1)
        german.applyLearning(.derive(from: [undo]))
        XCTAssertTrue(strip(german, "plan").contains { $0.lowercased() == "planer" })
        german.applyLearning(.derive(from: [undo, undo]))
        XCTAssertFalse(strip(german, "plan").contains { $0.lowercased() == "planer" })
        XCTAssertTrue(strip(german, "plan").contains { $0.lowercased() == "planung" })
    }

    func testGermanProtectionWithoutAWorkingPartnerOrSpatialSearch() throws {
        let available = ["de_DE", "en_US"]
        let german = stubbed {
            $0.capitalised = ["Finkwald"]
            $0.guessTable = ["finkwald": ["Funkwald"], "branch": ["Branche"]]
        }
        german.setLanguage(.german, available: available)
        let partner = StubChecker()
        partner.acceptsEverything = true
        german.setPartner(.english, available: available, checker: partner)
        german.contextModel = try XCTUnwrap(TypingDecoderModel.bundled("de"))
        XCTAssertNil(german.workingPartner)
        XCTAssertTrue(german.protectedGermanWord("finkwald"))
        XCTAssertTrue(german.protectedGermanWord("branch"))
        XCTAssertTrue(german.protectedGermanWord("deployen"))
        XCTAssertNil(fix(german, "unser branch"))
        XCTAssertTrue(strip(german, "unser branc").contains { $0.lowercased() == "branch" })
        let de = try XCTUnwrap(german.contextModel)
        XCTAssertTrue(de.isGermanCompound("arbeitsplanung"))
        XCTAssertTrue(de.isGermanCompound("schichtplanung"))
        XCTAssertTrue(de.isGermanCompound("sperrbildschirm"))
        XCTAssertTrue(de.isGermanCompound("tastatureinstellungen"))
        for slip in ["xqzplanung", "undauch", "wennich", "immernoch", "keineahnung", "gesehenn", "vieleicht"] {
            XCTAssertFalse(de.isGermanCompound(slip), slip)
        }
    }

    func testAnEnteredWordNeverReplacesAProtectedGermanWord() throws {
        let german = stubbed { $0.capitalised = ["Finkwald"] }
        german.setLanguage(.german, available: ["de_DE"])
        german.contextModel = try XCTUnwrap(TypingDecoderModel.bundled("de"))
        let entered = ["finkwald": "Funkwald", "schichtplanung": "Planung", "nihct": "nicht"]
        german.applyLearning(.derive(from: entered.map {
            TypingJournalCorrection(kind: .picked, typed: $0.key, final: $0.value, at: 1, language: "de", chosenAt: 2)
        }))
        XCTAssertEqual(german.learning.typos, entered)
        XCTAssertNotEqual(fix(german, before: "finkwald"), "Funkwald", "a noun the dictionary only knows capitalised")
        XCTAssertNotEqual(fix(german, before: "schichtplanung"), "Planung", "a compound the language model knows")
        for _ in 0..<3 { german.learnedWords.recordUsage("nihct", after: nil) }
        XCTAssertEqual(fix(german, before: "nihct"), "nicht", "a typo, however often you left it in")

        // Same protection when English is primary and German is the secondary language.
        let dePartner = StubChecker()
        dePartner.capitalised = ["Finkwald"]
        let english = stubbed { _ in }
        english.setLanguage(.english, available: ["en_US", "de_DE"])
        english.setPartner(.german, available: ["en_US", "de_DE"], checker: dePartner)
        english.partner?.contextModel = try XCTUnwrap(TypingDecoderModel.bundled("de"))
        english.applyLearning(.derive(from: entered.map {
            TypingJournalCorrection(kind: .picked, typed: $0.key, final: $0.value, at: 1, language: "en", chosenAt: 2)
        }))
        XCTAssertNotEqual(fix(english, before: "finkwald"), "Funkwald", "secondary German noun stays protected")
        XCTAssertNotEqual(fix(english, before: "schichtplanung"), "Planung", "secondary German compound stays protected")
        XCTAssertEqual(fix(english, before: "nihct"), "nicht", "real typo still uses explicit correction")
    }

    func testGermanCorrectionWaitsForTheNextWordAndUsesOnlyTypedContextForLearning() throws {
        engine.language = .german
        let model = try XCTUnwrap(TypingDecoderModel.bundled("de"))
        engine.letterOdds = model
        engine.autocorrect.decoder = TypingDecoder(model: model)
        engine.journal = TypingJournal(directory: nil, settings: TypingJournalSettings(defaults: defaults))
        target.insertText("heute ")
        engine.configureForField()
        typeWord("ihr seit ")
        XCTAssertEqual(target.text, "heute ihr seit ")
        XCTAssertTrue(engine.autocorrect.learnedWords.usage.followers(after: "heute").isEmpty)
        typeWord("hier ")
        XCTAssertEqual(target.text, "heute ihr seid hier ")
    }

    func testCorrectGermanContextsKeepTheirSpelling() throws {
        let german = stubbed { _ in }
        german.setLanguage(.german, available: ["de_DE"])
        german.contextModel = try XCTUnwrap(TypingDecoderModel.bundled("de"))
        for (left, word, right) in [("ihr", "seid", "hier"), ("schon", "seit", "jahren"), ("nehme", "das", "buch"),
                                   ("hoffe", "dass", "wir"), ("sehe", "den", "mann"), ("für", "wen", "ist"),
                                   ("und", "wenn", "ich"), ("immer", "wieder", "und"), ("ganz", "wider", "erwarten")] {
            XCTAssertNil(german.contextChoice(for: word, previous: left, next: right), left + " " + word + " " + right)
        }
        german.suppressAndKeep("seit")
        XCTAssertNil(german.contextChoice(for: "seit", previous: "ihr", next: "hier"))
    }

    /// A partner whose dictionary takes any letters for a word (the iOS 27.2 simulator's pl_PL
    /// has no word data) is left out: English beside it still fixes "teh", where it kept every
    /// typo as "a Polish word"; a partner whose dictionary works still keeps its words.
    func testAPartnerDictionaryThatTakesEveryWordIsIgnored() {
        let available = ["en_US", "de_DE"]
        let english = stubbed {
            $0.valid = ["the", "and", "just"]
            $0.guessTable = ["tge": ["the"], "jest": ["just"]]
        }
        english.setLanguage(.english, available: available)
        let empty = StubChecker()
        empty.acceptsEverything = true
        english.setPartner(.german, available: available, checker: empty)
        XCTAssertEqual(english.partner?.language, .german)
        XCTAssertEqual(fix(english, before: "teh"), "the")
        XCTAssertEqual(fix(english, before: "tge"), "the")
        XCTAssertTrue(strip(english, "tge").contains("the"))
        XCTAssertEqual(fix(english, before: "jest"), "just", "no working Polish dictionary to keep it")

        english.setPartner(nil, available: available)
        let polish = StubChecker()
        polish.valid = ["jest", "tak"]
        english.setPartner(.german, available: available, checker: polish)
        XCTAssertNil(fix(english, before: "jest"), "a Polish word stays beside a working Polish dictionary")
        XCTAssertEqual(fix(english, before: "teh"), "the")
    }

    /// TestFlight build 56 (English and Portuguese): Apple's keyboard puts "nao sei" right once
    /// "sei" says it was Portuguese. A word only one language knows as typed ("voce" is an
    /// English word) takes the other's accents once the next word leans that one; never a
    /// guess that changes its letters, nor when the words before lean the other way.
    func testTheNextWordGivesTheWordBeforeItsLanguagesAccents() {
        let available = ["en_US", "de_DE"]
        let english = stubbed { $0.valid = ["voce", "ate", "so", "we", "i", "lunch", "logo"] }
        english.setLanguage(.english, available: available)
        let portuguese = StubChecker()
        portuguese.valid = ["você", "esta", "até", "amanhã", "só", "logo", "eu"]
        portuguese.guessTable = ["voce": ["voe", "você"], "ate": ["até", "ata"], "so": ["só", "sol"], "we": ["wi"]]
        english.setPartner(.german, available: available, checker: portuguese)

        func revised(_ word: String, before: String? = nil, next: String) -> String? {
            english.revision(of: word, before: before ?? word, next: next, field: .text, autocorrectionType: .default)
        }
        XCTAssertEqual(revised("voce", next: "esta"), "você")
        XCTAssertEqual(english.lastRevisionLanguage, .german, "the fix is Portuguese's")
        XCTAssertEqual(revised("Voce", next: "esta"), "Você")
        XCTAssertEqual(revised("ate", next: "amanhã"), "até")
        XCTAssertNil(revised("ate", next: "lunch"), "an English word after it")
        XCTAssertNil(revised("ate", next: "logo"), "a word both know tells nothing")
        XCTAssertNil(revised("so", before: "we ate lunch so", next: "esta"), "English words before it")
        XCTAssertNil(revised("we", next: "esta"), "only a respelling with accents")
        XCTAssertNil(revised("lunch", next: "esta"), "no guess of Portuguese's")
    }

    /// German ä, ö and ü typed as ae, oe and ue become the umlaut on space where only
    /// the umlaut form is a word ("koennen" -> "können"), never a word one letter off that
    /// Apple's dictionary lists too ("kennen"), and even where its guesses lack the umlaut form
    /// ("fuer" lists no "für"). Words the dictionary knows as typed ("neue", "Feuer") stay. The
    /// stub answers as an iPhone's de_DE dictionary did when these were measured upstream.
    func testGermanUmlautsTypedAsDigraphsBecomeTheUmlaut() throws {
        XCTAssertEqual(AutocorrectEngine.singleEditKeyboardCost(from: "koennen", to: "können", language: .german)!, 0.15, accuracy: 0.001)
        XCTAssertEqual(AutocorrectEngine.singleEditKeyboardCost(from: "fuesse", to: "füsse", language: .german)!, 0.15, accuracy: 0.001)
        XCTAssertEqual(AutocorrectEngine.singleEditKeyboardCost(from: "aerger", to: "ärger", language: .german)!, 0.15, accuracy: 0.001)
        XCTAssertEqual(AutocorrectEngine.singleEditKeyboardCost(from: "groessaere", to: "grössäre", language: .german)!, 0.20, accuracy: 0.001)
        XCTAssertNil(AutocorrectEngine.singleEditKeyboardCost(from: "koennen", to: "können", language: .english), "two edits elsewhere")
        XCTAssertLessThan(
            AutocorrectEngine.singleEditKeyboardCost(from: "koennen", to: "können", language: .german)!,
            AutocorrectEngine.singleEditKeyboardCost(from: "koennen", to: "kennen", language: .german)!
        )
        XCTAssertEqual(AutocorrectEngine.umlautRespellings(of: "koennen"), ["können"])
        XCTAssertEqual(AutocorrectEngine.umlautRespellings(of: "fuesse"), ["füsse"])
        XCTAssertEqual(AutocorrectEngine.umlautRespellings(of: "aeue").first, "äue", "fewest umlauts first")
        XCTAssertEqual(AutocorrectEngine.umlautRespellings(of: "aeue").last, "äü")
        XCTAssertEqual(AutocorrectEngine.umlautRespellings(of: "haus"), [])

        let german = stubbed {
            $0.valid = ["können", "kennen", "könnte", "möchte", "mochte", "schön", "schone", "hören",
                        "öffnen", "offnen", "für", "fier", "über", "müssen", "messen", "würde", "wurde",
                        "fühlen", "fehlen", "hätte", "hatte", "während", "wäre", "natürlich", "ich",
                        "neue", "feuer", "steuer", "aktuell", "dauer", "poet", "mauer", "genaue", "zuerst"]
            $0.capitalised = ["Tür", "Tier", "Käse", "Kaede", "Ärger", "Ware", "Heber", "Horen", "Abenteuer"]
            // Apple's guesses as measured: the umlaut form first, a one-edit word further down,
            // or no umlaut form at all ("fuer").
            $0.guessTable = [
                "koennen": ["können", "kennen"], "koennte": ["könnte", "kennte"], "moechte": ["möchte", "mochte"],
                "schoen": ["schone", "schön"], "hoeren": ["hören", "Horen"], "oeffnen": ["öffnen", "offnen"],
                "fuer": ["fier"], "ueber": ["über", "Heber"], "muessen": ["müssen", "messen"],
                "wuerde": ["würde", "wurde"], "fuehlen": ["Fühlen", "fehlen"], "tuer": ["Nuer", "Tue", "Tür"],
                "aerger": ["Ärger", "arger"], "waehrend": ["während", "wehrend"], "haette": ["hätte", "hatte"],
                "waere": ["wäre", "Ware"], "kaese": ["Kaede", "Käse"], "aktuel": ["aktuell"],
            ]
        }
        german.setLanguage(.german, available: ["de"])
        XCTAssertNil(german.decoder, "the dictionary path, without Labs › German spatial autocorrect")
        let expected = [
            "koennen": "können", "koennte": "könnte", "moechte": "möchte", "schoen": "schön",
            "hoeren": "hören", "oeffnen": "öffnen", "fuer": "für", "ueber": "über", "muessen": "müssen",
            "wuerde": "würde", "fuehlen": "fühlen", "Tuer": "Tür", "Aerger": "Ärger", "waehrend": "während",
            "haette": "hätte", "waere": "wäre", "Kaese": "Käse", "kaese": "Käse",
        ]
        for (typed, word) in expected {
            XCTAssertEqual(german.replacementOnSpace(beforeInput: "ich " + typed, field: .text, autocorrectionType: .default)?.replacement, word, typed)
        }
        for word in ["neue", "Feuer", "Steuer", "aktuell", "Dauer", "Poet", "Mauer", "genaue", "zuerst", "Abenteuer"] {
            XCTAssertNil(fix(german, word), "\(word) is a word as typed")
        }
        XCTAssertNil(german.umlautDigraphFix(for: "abenteuer"), "\"abentüer\" is no word")
        XCTAssertEqual(fix(german, "aktuel"), "aktuell", "no umlaut form: the one-edit guess as before")
        XCTAssertNil(fix(german, "FUER"), "all caps stay as typed")

        // Labs › German spatial autocorrect read "wuerde" on its typed keys as "wurde".
        let layout = KeyboardLayout(width: 393, language: .german)
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: layout))
        german.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled("de")))
        german.decoderKeys = keys
        for (typed, word) in ["wuerde": "würde", "waere": "wäre", "koennen": "können"] {
            german.decoderTaps = typed.map { keys.centres[$0]! }
            XCTAssertEqual(german.replacementOnSpace(beforeInput: "ich " + typed, field: .text, autocorrectionType: .default)?.replacement, word, "spatial \(typed)")
        }
    }

    /// English words with ae, oe or ue are never read as German umlauts: not on an English
    /// keyboard, and not on a German one with English beside it, which still fixes the German.
    func testUmlautDigraphsLeaveEnglishWordsAlone() {
        let available = ["de_DE", "en_US"]
        let words = ["does", "shoes", "blue", "true", "value", "poem"]
        let english = stubbed {
            $0.valid = Set(words)
            $0.guessTable = ["fuer": ["fur"], "koennen": ["können"]]
        }
        english.setLanguage(.english, available: available)
        for word in words { XCTAssertNil(fix(english, word), word) }
        XCTAssertNil(english.umlautDigraphFix(for: "koennen"), "German only")

        let german = stubbed { $0.valid = ["für", "können", "dös", "blü"] }
        german.setLanguage(.german, available: available)
        let partner = StubChecker()
        partner.valid = Set(words)
        german.setPartner(.english, available: available, checker: partner)
        for word in words { XCTAssertNil(fix(german, word), "\(word) is English") }
        XCTAssertEqual(fix(german, "fuer"), "für")
        XCTAssertEqual(fix(german, "koennen"), "können")
    }

    // MARK: - Completions

    private func strip(_ engine: AutocorrectEngine, _ typed: String) -> [String] {
        engine.suggestions(beforeInput: typed, field: .text, autocorrectionType: .default).map(\.replacement)
    }

    // MARK: - Spatial autocorrect (the bundled models)

    private func useDecoder(_ language: KeyboardLanguage = .english) throws {
        if language != engine.language { engine.language = language }
        let model = try XCTUnwrap(TypingDecoderModel.bundled(language.rawValue), "the \(language) model is bundled")
        engine.autocorrect.decoder = TypingDecoder(model: model)
    }

    private func tap(at point: CGPoint) {
        engine.touchBegan(id: 1, at: point)
        engine.touchEnded(id: 1, at: point)
        now += 0.2
    }

    /// Types `word` at the keys' centres, except an "o" written as "^" lands low, just inside
    /// the k key (where these logs' o taps go astray), then a space.
    private func typeTaps(_ word: String) {
        for ch in word {
            if ch == "^" {
                let o = engine.layout.key(.character("o"))!.frame
                let k = engine.layout.key(.character("k"))!.frame
                let point = CGPoint(x: o.midX - 8, y: k.minY + 4)
                XCTAssertEqual(engine.layout.hitTest(point)?.kind, .character("k"))
                tap(at: point)
            } else {
                let key = engine.layout.key(.character(String(ch)))!.frame
                tap(at: CGPoint(x: key.midX, y: key.midY))
            }
        }
        tap(.space)
    }

    func testSpatialAutocorrectReadsTapsWithTheWordBefore() throws {
        try useDecoder()
        for word in ["we", "need", "t^"] { typeTaps(word) }
        XCTAssertEqual(target.text, "we need to ", "a two-letter slip after \"need\"")
        for word in ["and", "seeh^w"] { typeTaps(word) }
        XCTAssertEqual(target.text, "we need to and see how ", "a missed space with a slip inside")
    }

    func testACommonBigramDoesNotSwallowADistinctWellAimedTap() throws {
        engine.width = 402
        try useDecoder()
        engine.letterOdds = engine.autocorrect.decoder?.model
        target.insertText("I promised ")
        // These three taps read "tom". "Promised to" is common, but the m was neither a
        // repeat nor a touch between the neighbouring keys.
        for (letter, dx, dy) in [("t", -7.2, 6.6), ("o", 14.5, 12.5), ("m", -10.0, 3.9)] {
            let key = try XCTUnwrap(engine.layout.key(.character(letter)))
            tap(at: CGPoint(x: key.frame.midX + dx, y: key.frame.midY + dy))
        }
        tap(.space)
        XCTAssertEqual(target.text.lowercased(), "i promised tom ")
    }

    /// Auto-capitalization off: a name typed in lowercase stays lowercase, and a slip in one
    /// of your own names still gets its capital.
    func testSpatialAutocorrectKeepsNamesLowercaseWithAutoCapitalizationOff() throws {
        try useDecoder()
        engine.autoCapitalizes = false
        engine.autocorrect.loadLexiconEntries([("Zorbix", "Zorbix")])
        for word in ["see", "mary", "on", "monday", "with", "zorbiz"] { typeTaps(word) }
        XCTAssertEqual(target.text, "see mary on monday with Zorbix ")
    }

    /// German spells every noun with a capital, and its model is lowercase throughout: a noun
    /// the decoder corrects to takes its capital, and so does one typed right, as the list
    /// beside the model (`de.capitals`) decides. Apple's German dictionary takes "haus",
    /// "auto" and "zeit" lowercase, so it cannot be the one to tell.
    func testGermanSpatialAutocorrectCapitalisesTheNounItCorrects() throws {
        let layout = KeyboardLayout(width: 393, language: .german)
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: layout))
        let checker = StubChecker()
        checker.valid = ["ist", "das", "die", "zu", "haus", "auto", "zeit", "leben",
                         "ich", "frage", "wollt", "ihr", "essen", "heute", "kauf",
                         "lass", "mich", "in"]
        checker.capitalised = ["Stadt", "Abend"]
        let autocorrect = AutocorrectEngine(checker: checker, learnedWords: LearnedWordsStore(defaults: defaults))
        autocorrect.setLanguage(.german, available: ["de"])
        autocorrect.germanCapitals = GermanCapitals(percentages: [
            "haus": 99, "auto": 99, "zeit": 98, "leben": 60, "frage": 94, "essen": 61, "abend": 94,
            "kauf": 94, "ruhe": 94,
        ])
        autocorrect.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled("de")))
        autocorrect.decoderKeys = keys
        func fix(_ before: String, taps: String) -> String? {
            autocorrect.decoderTaps = taps.map { keys.centres[$0]! }
            return autocorrect.replacementOnSpace(beforeInput: before, field: .text, autocorrectionType: .default)?.replacement
        }
        // A tap on a where s was meant, and on s where a was meant: both read "haus".
        XCTAssertEqual(fix("das haua", taps: "haua"), "Haus")
        XCTAssertEqual(fix("das hsus", taps: "hsus"), "Haus")
        // Typed right, the noun still takes its capital after the article.
        XCTAssertEqual(fix("das haus", taps: "haus"), "Haus")
        // Written with a capital only half the time: a noun after an article or determiner,
        // and the verb elsewhere ("zu leben").
        XCTAssertEqual(fix("das leben", taps: "leben"), "Leben")
        XCTAssertNil(fix("zu leben", taps: "leben"))
        // A 50-94% word with no determiner before it keeps the dictionary's rule: a verb form
        // stays lowercase ("ich frage", "wollt ihr essen"), and a word the dictionary knows
        // only capitalised still takes its capital ("heute abend" -> "heute Abend").
        XCTAssertNil(fix("ich frage", taps: "frage"))
        XCTAssertNil(fix("wollt ihr essen", taps: "essen"))
        XCTAssertNil(fix("ich kauf", taps: "kauf"))
        XCTAssertEqual(fix("heute abend", taps: "abend"), "Abend")
        // "in" takes a noun, unlike the pronoun "ihr".
        XCTAssertEqual(fix("lass mich in ruhe", taps: "ruhe"), "Ruhe")
        // A word the list doesn't know keeps the dictionary's rule too.
        XCTAssertEqual(fix("die stadt", taps: "stadt"), "Stadt")
        // Auto-capitalization off adds no capital you did not type.
        autocorrect.addsCapitals = false
        XCTAssertNil(fix("das haus", taps: "haus"))
        XCTAssertEqual(fix("das haua", taps: "haua"), "haus")
    }

    /// X: "it refuses to capitalize I's in sentences". "i", "im", "ill", "ive" and "id" took
    /// their capital on space, but "i'm", "i'll", "i've" and "i'd" typed with the apostrophe
    /// stayed lowercase, with smart quotes too (their ’ ends a token). Auto-capitalization off
    /// adds no capital, as for "i".
    func testPronounContractionsTypedWithTheirApostropheTakeTheirCapital() {
        func type(_ text: String) {
            for ch in text {
                if ch == "'" {
                    tap(.layerSwitch(.numbers))
                    tap(.character("'"))
                    if engine.layout.layer != .letters { tap(.layerSwitch(.letters)) }
                } else {
                    typeWord(String(ch))
                }
            }
        }
        type("so i'm in and i'd go ")
        target.smartQuotesType = .default
        type("i'll say i've ")
        engine.autoCapitalizes = false
        type("i'm ")
        XCTAssertEqual(target.text, "so I'm in and I'd go I\u{2019}ll say I\u{2019}ve i\u{2019}m ")
    }

    /// "th", then the e aimed high 80 ms later, landing on the strip's lower half under its
    /// left slot. Record typing logs showed that picked what was typed and a space ("th  "),
    /// and kept "th" from being corrected for the rest of the session. The keys take the
    /// tap now, on row 1's top edge, and Spatial autocorrect keeps the "the" it spells.
    private func tapCentre(_ letter: Character) {
        let key = engine.layout.key(.character(String(letter)))!.frame
        tap(at: CGPoint(x: key.midX, y: key.midY))
    }

    /// X (Erick, Justin): "Auto correct does not separate two words like apple does." A space
    /// tapped as the b, n, v or c above the space bar is read as one wherever on the key it
    /// lands (the system keyboard turns "ofbthe" into "of the" at the key's centre too), and
    /// a missed space splits the words, with English "i" a capital.
    func testASpaceTappedAsALetterAboveTheSpaceBarOrMissedSplitsTheWords() throws {
        try useDecoder()
        typeTaps("is")
        typeTaps("this")
        for letter in ["b", "n", "v", "c"] {
            for dy: CGFloat in [0, -8, 10] {
                for ch in "of" { tapCentre(ch) }
                let key = engine.layout.key(.character(letter))!.frame
                let point = CGPoint(x: key.midX, y: key.midY + dy)
                XCTAssertEqual(engine.layout.hitTest(point)?.kind, .character(letter))
                tap(at: point)
                typeTaps("the")
                XCTAssertTrue(target.text.hasSuffix(" of the "), "\(letter) \(dy): \(target.text)")
            }
        }
        typeTaps("iwant")
        XCTAssertTrue(target.text.hasSuffix(" I want "), target.text)
        typeTaps("lookat")
        XCTAssertTrue(target.text.hasSuffix(" look at "), target.text)
        // A closing mark from the 123 page reads the word's taps as space does.
        for ch in "ofthe" { tapCentre(ch) }
        tap(.layerSwitch(.numbers))
        tap(.character("."))
        XCTAssertTrue(target.text.hasSuffix(" of the."), target.text)
        tap(.space)
        // A word with a bottom-row letter stays one word.
        for word in ["number", "cabin", "seven", "become"] { typeTaps(word) }
        XCTAssertTrue(target.text.hasSuffix(" number cabin seven become "), target.text)
    }

    /// X (Justin): "Space bar accidental taps or lack of taps don't seem to be factored in." A
    /// space tapped at the space bar's top edge, under a letter the word needed, joins the
    /// words at the next word's space, as the system keyboard does ("deli ate" -> "delicate");
    /// one tapped well inside the bar never does, and the strip's revert puts back both words.
    func testASpaceTappedAtTheSpaceBarsEdgeForALetterJoinsTheWords() throws {
        try useDecoder()
        engine.letterOdds = engine.autocorrect.decoder?.model
        let space = engine.layout.key(.space)!
        func edgeSpace(under letter: Character) {
            let key = engine.layout.key(.character(String(letter)))!.frame
            let point = CGPoint(x: key.midX, y: space.hitFrame.minY + 1)
            XCTAssertEqual(engine.layout.hitTest(point)?.kind, .space)
            tap(at: point)
        }
        typeTaps("the")
        for ch in "deli" { tapCentre(ch) }
        edgeSpace(under: "c")
        typeTaps("ate")
        XCTAssertEqual(target.text, "the delicate ")
        tap(.delete)
        XCTAssertEqual(target.text, "the delicate", "delete takes only the space")
        XCTAssertEqual(engine.suggestions.first?.kind, .revert)
        engine.acceptSuggestion(engine.suggestions[0])
        XCTAssertEqual(target.text, "the deli ate", "the revert puts back both words")

        tap(.space)
        typeTaps("so")
        for ch in "ha" { tapCentre(ch) }
        edgeSpace(under: "n")
        typeTaps("ded")
        XCTAssertTrue(target.text.hasSuffix(" so handed "), target.text)

        for ch in "deli" { tapCentre(ch) }
        tap(.space)
        typeTaps("ate")
        XCTAssertTrue(target.text.hasSuffix(" deli ate "), "a space inside the bar: \(target.text)")

        // Two words space would fix on their own stay two ("i dkdnt" is "I didn't", never one word).
        tapCentre("i")
        edgeSpace(under: "b")
        typeTaps("didnt")
        XCTAssertTrue(target.text.hasSuffix(" I didn't "), target.text)
    }

    /// A missed space with a slip in the second word, when the whole run is no word and no
    /// dictionary's: the fallback reads the rest alone ("specialchsracter" -> "special
    /// character").
    func testAMissedSpaceWithASlipInTheSecondWordStillSplits() throws {
        try useDecoder()
        for (typed, fixed) in [
            ("specialchsracter", "special character "),
            ("goodmotning", "good morning "),
            ("nextwerk", "next week "),
            ("lookingforwsrd", "looking forward "),
            ("emailaddtess", "email address "),
        ] {
            typeTaps(typed)
            XCTAssertEqual(target.text, fixed, typed)
            while target.hasText { target.deleteBackward() }
            engine.configureForField()
        }
    }

    /// A run the dictionary knows is never split by the fallback, even when its words alone
    /// cost less than the valid literal would: "in the morning" costs 20.5 without its
    /// spaces, under the 22.5 a valid unknown word costs, so only the guard keeps
    /// "inthemorning" as typed.
    func testTheFallbackNeverSplitsAWordTheDictionaryAccepts() throws {
        let checker = StubChecker()
        checker.valid = ["inthemorning"]
        target = FixtureTextTarget()
        target.autocapitalizationType = UITextAutocapitalizationType.none
        engine = FullKeyboardEngine(
            target: target,
            autocorrect: AutocorrectEngine(checker: checker, learnedWords: LearnedWordsStore(defaults: defaults))
        )
        engine.width = 393
        engine.clock = { [unowned self] in self.now }
        engine.configureForField()
        try useDecoder()
        typeTaps("inthemorning")
        XCTAssertEqual(target.text, "inthemorning ")
    }

    /// A one-word typo is not read as a word and a rare one ("tommorow" as "tom morrow"):
    /// without the missed spaces the two words are less likely than the run, so the fallback
    /// declines. The keyboard's deterministic fix still puts "tomorrow" in.
    func testTheFallbackDoesNotSplitAOneWordTypo() throws {
        try useDecoder()
        let decoder = try XCTUnwrap(engine.autocorrect.decoder)
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: engine.layout))
        let taps = try "tommorow".map { try XCTUnwrap(keys.centres[$0]) }
        let decision = try XCTUnwrap(
            decoder.decide(taps: taps, typed: "tommorow", previous: nil, literalIsValid: false, keys: keys)
        )
        XCTAssertNil(decision.replacement)
        XCTAssertFalse(decision.readings.contains { $0.text == "tom morrow" })
        typeTaps("tommorow")
        XCTAssertFalse(target.text.contains("tom morrow"))
        XCTAssertEqual(target.text, "tomorrow ")
    }

    /// A reading that only missed the margin still says what the taps read: the fallback
    /// ("the her on") may not overrule the likelier "the heron" just because it failed by
    /// less than the margin.
    func testTheFallbackDoesNotOverruleALikelierReading() throws {
        try useDecoder()
        let decoder = try XCTUnwrap(engine.autocorrect.decoder)
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: engine.layout))
        let taps = try "theheron".map { try XCTUnwrap(keys.centres[$0]) }
        let decision = try XCTUnwrap(
            decoder.decide(taps: taps, typed: "theheron", previous: nil, literalIsValid: false, keys: keys)
        )
        XCTAssertNil(decision.replacement)
        XCTAssertEqual(decision.readings.first?.text, "the heron")
        XCTAssertFalse(decision.readings.contains { $0.text == "the her on" })
    }

    func testSpatialAutocorrectReadsAnETappedHighOnTheStripAsThe() throws {
        try useDecoder()
        typeTaps("on")
        for letter in ["t", "h"] {
            let key = engine.layout.key(.character(letter))!.frame
            engine.touchBegan(id: 1, at: CGPoint(x: key.midX, y: key.midY))
            engine.touchEnded(id: 1, at: CGPoint(x: key.midX, y: key.midY))
            now += 0.1
        }
        let e = engine.layout.key(.character("e"))!.frame
        let aimedHigh = CGPoint(x: e.midX, y: engine.layout.stripFrame.maxY - 6)
        XCTAssertTrue(engine.takesStripTouch(at: aimedHigh))
        tap(at: aimedHigh)
        tap(.space)
        XCTAssertEqual(target.text, "on the ")
    }

    func testAnExpressionIsBlockedOnlyAfterItsFirstWord() {
        let autocorrect = stubbed {
            $0.valid = ["blow", "a", "jo", "job", "joke"]
            $0.completionTable = ["jo": ["job", "joke"]]
        }
        XCTAssertEqual(Array(strip(autocorrect, "blow jo").dropFirst()), ["joke"])
        XCTAssertEqual(Array(strip(autocorrect, "a jo").dropFirst()), ["job", "joke"])
        autocorrect.allowsSwearing = true
        XCTAssertEqual(Array(strip(autocorrect, "blow jo").dropFirst()), ["job", "joke"])
    }

    func testSwearWordsAreNeverGuessedOrCompletedUnlessTurnedOn() {
        let autocorrect = stubbed {
            $0.valid = ["ship", "duck", "fuchsia"]
            $0.guessTable = ["shiy": ["shit", "ship"]]
            $0.completionTable = ["fuc": ["fuck", "fucking", "fuchsia"]]
        }
        XCTAssertEqual(fix(autocorrect, "shiy"), "ship", "shit is a closer key, but never offered")
        XCTAssertFalse(strip(autocorrect, "shiy").contains("shit"))
        XCTAssertEqual(Array(strip(autocorrect, "fuc").dropFirst()), ["fuchsia"])

        autocorrect.allowsSwearing = true
        XCTAssertEqual(fix(autocorrect, "shiy"), "shit")
        XCTAssertEqual(Array(strip(autocorrect, "fuc").dropFirst()), ["fuck", "fucking"])
    }

    func testSlursAreNeverOfferedEvenWithSwearWordsOn() {
        let autocorrect = stubbed {
            $0.guessTable = ["niggr": ["nigger", "nigga"], "fagot": ["faggot", "fagots"]]
            $0.completionTable = ["nig": ["nigger", "night", "nigh"]]
            $0.valid = ["night", "nigh", "fagots"]
        }
        autocorrect.allowsSwearing = true
        XCTAssertNil(fix(autocorrect, "niggr"))
        XCTAssertEqual(strip(autocorrect, "niggr"), ["niggr"])
        XCTAssertEqual(fix(autocorrect, "fagot"), "fagots")
        XCTAssertEqual(Array(strip(autocorrect, "nig").dropFirst()), ["night", "nigh"])
    }

    func testYourOwnContactsAndReplacementsAreStillOffered() {
        let autocorrect = stubbed { $0.completionTable = ["dic": ["dick", "dictionary"]] }
        autocorrect.loadLexiconEntries([("Dick", "Dick"), ("wtf", "what the fuck")])
        XCTAssertEqual(Array(strip(autocorrect, "Dic").dropFirst()), ["Dick", "Dictionary"])
        XCTAssertEqual(fix(autocorrect, "wtf"), "what the fuck")
    }

    /// What iOS's own dictionary does with near-misses of swear words and slurs (printed for
    /// the record), and that the strip and space never pass them on.
    func testTheSystemDictionarysOffensiveGuessesNeverReachTheStrip() {
        let checker = SystemTextChecker()
        let words = OffensiveWords.bundled("en")
        for typed in ["fuc", "fuvk", "fucm", "shi", "shiy", "shjt", "bitc", "bithc", "cun", "cunr", "dic", "dicj",
                      "nig", "nigg", "niggr", "niggee", "fagg", "faggit", "kik", "spi", "coo", "pus", "pussu", "ass", "asshol"] {
            let guesses = checker.guesses(for: typed)
            let completions = checker.completions(for: typed)
            let flagged = (guesses + completions).filter { words.kind(of: $0) != nil }
            print("UITextChecker \(typed): valid=\(checker.isWordValid(typed)) guesses=\(guesses.prefix(6)) completions=\(completions.prefix(6)) offensive=\(flagged)")
            for allow in [false, true] {
                engine.autocorrect.allowsSwearing = allow
                for item in strip(engine.autocorrect, typed).dropFirst() {
                    XCTAssertFalse(words.blocks(item, allowSwearing: allow), "\(typed) offered \(item), swear words \(allow)")
                }
                if let replacement = fix(engine.autocorrect, typed) {
                    XCTAssertFalse(words.blocks(replacement, allowSwearing: allow), "\(typed) corrected to \(replacement)")
                }
            }
        }
    }

    /// Types `word` at the keys' centres, no space, and returns the strip's words.
    private func stripAfterTaps(_ word: String, after before: [String] = []) -> [String] {
        for previous in before { typeTaps(previous) }
        for ch in word {
            let key = engine.layout.key(.character(String(ch)))!.frame
            tap(at: CGPoint(x: key.midX, y: key.midY))
        }
        return engine.suggestions.dropFirst().map(\.replacement)
    }

    func testSpatialAutocorrectNeverReadsTapsAsAnOffensiveWord() throws {
        try useDecoder()
        let words = OffensiveWords.bundled("en")
        engine.autocorrect.allowsSwearing = true
        XCTAssertTrue(stripAfterTaps("fucj", after: ["what", "the"]).contains("fuck"), "with swear words on, the model offers it")
        tap(.space)
        let probes = ["fucj", "fuxk", "shjt", "shiy", "bitcg", "cunr", "dicj", "pussu", "nigher", "niggee", "faggit", "kikw", "cocj"]
        for allow in [false, true] {
            engine.autocorrect.allowsSwearing = allow
            for probe in probes {
                let strip = stripAfterTaps(probe, after: ["what", "a"])
                for item in strip {
                    XCTAssertFalse(words.blocks(item, allowSwearing: allow), "\(probe) offered \(item), swear words \(allow)")
                }
                tap(.space)
                let typed = target.text.split(separator: " ").last.map(String.init) ?? ""
                XCTAssertFalse(words.blocks(typed, allowSwearing: allow), "\(probe) became \(typed), swear words \(allow)")
            }
        }
    }

    func testSpatialAutocorrectKeepsAnOffensiveWordTypedInFull() throws {
        try useDecoder()
        for word in ["what", "the", "fuck", "you", "bitch"] { typeTaps(word) }
        XCTAssertEqual(target.text, "what the fuck you bitch ")
    }

    /// Apple's keyboard with Auto-Correction off (black box, iOS 27.2) offers what you typed,
    /// your text replacements and completions ("th": The, This; "beau": Beautiful, Beauty;
    /// "im": Imagine), but no fix: nothing for "teh" or "dont", no "I'm" for "im".
    func testTurningAutocorrectSettingOffKeepsCompletionsWithoutFixes() {
        engine.autocorrect.isEnabled = false
        typeWord("dont")
        XCTAssertEqual(engine.suggestions.first?.replacement, "dont")
        XCTAssertFalse(engine.suggestions.contains { $0.replacement == "don't" }, "no contraction")
        tap(.space)
        XCTAssertEqual(target.text, "dont ")
        typeWord("teh")
        XCTAssertFalse(engine.suggestions.contains { $0.replacement == "the" }, "no spelling guess")
        tap(.space)
        typeWord("th")
        XCTAssertEqual(engine.suggestions.dropFirst().first?.replacement, "the", "completions stay")
        XCTAssertFalse(engine.suggestions.contains { $0.willAutoReplace })

        engine.autocorrect.isEnabled = true
        tap(.space)
        typeWord("teh")
        XCTAssertEqual(engine.suggestions.dropFirst().first?.replacement, "the", "on: the fix")
    }

    /// Chat shorthand Hex leaves alone ("brb", "idk") still takes your own text replacement,
    /// as Apple's keyboard applies every text replacement, with Autocorrect on or off.
    func testYourTextReplacementWinsOverShorthand() {
        engine.autocorrect.loadLexiconEntries([("brb", "be right back"), ("omg", "oh my god")])
        typeWord("brb")
        XCTAssertEqual(engine.suggestions.dropFirst().first?.replacement, "be right back")
        XCTAssertTrue(engine.suggestions.dropFirst().first?.willAutoReplace == true)
        typeWord(" idk ")
        XCTAssertEqual(target.text, "be right back idk ", "shorthand without a replacement stays")

        engine.autocorrect.isEnabled = false
        typeWord("omg")
        XCTAssertEqual(engine.suggestions.dropFirst().first?.replacement, "oh my god")
        tap(.space)
        XCTAssertEqual(target.text, "be right back idk oh my god ")
        tap(.delete)
        XCTAssertEqual(target.text, "be right back idk oh my god", "delete takes the space, never the replacement")
    }

    /// Types `text` on the keys, switching between the letters and 123 pages as needed.
    private func typeKeys(_ text: String) {
        for ch in text {
            if ch == " " { tap(.space); continue }
            if ch == "\n" { tap(.returnKey); continue }
            let kind = KeyKind.character(String(ch))
            if engine.layout.key(kind) == nil {
                tap(.layerSwitch(engine.layout.layer == .letters ? .numbers : .letters))
            }
            tap(kind)
        }
    }

    /// TestFlight (build 56, with a video): "Text replacement doesn't seem to work accurately.
    /// At the times where it does, tapping the backspace immediately undoes whatever
    /// replacement was done." His shortcut for his email address stayed as typed on space and
    /// on return, and a replacement backspace undid twice was turned off for good. Apple's
    /// keyboard (black box, iOS 27.2) puts a text replacement in on space, a closing mark or
    /// return; after a bracket or a comma; for a shortcut with a digit or a dot, or one that is
    /// a word; delete right after takes only the space; and keeping the shortcut, however
    /// often, never turns it off.
    func testTextReplacementsGoInAsOnApplesKeyboard() {
        engine.autocorrect.loadLexiconEntries([
            ("myem", "jason@example.com"), ("ad2", "second address"), ("s.o", "significant other"),
            ("home", "at my house"),
        ])
        typeKeys("hi myem")
        XCTAssertEqual(engine.suggestions.first?.displayText, "“myem”")
        XCTAssertEqual(engine.suggestions.dropFirst().first?.replacement, "jason@example.com")
        XCTAssertTrue(engine.suggestions.dropFirst().first?.willAutoReplace == true)
        tap(.space)
        XCTAssertEqual(target.text, "hi jason@example.com ")
        tap(.delete)
        XCTAssertEqual(target.text, "hi jason@example.com", "delete takes the space, not the replacement")
        tap(.delete)
        XCTAssertEqual(target.text, "hi jason@example.co")

        for (typed, strip, expected) in [
            ("ad2", "second address", "second address"), ("s.o", "significant other", "significant other"),
            ("home", "at my house", "at my house"), ("ok (myem", "jason@example.com", "ok (jason@example.com"),
            ("hi,myem", "jason@example.com", "hi,jason@example.com"), ("xmyem", nil, "xmyem"),
        ] {
            while target.hasText { target.deleteBackward() }
            engine.configureForField()
            typeKeys(typed)
            if let strip {
                XCTAssertEqual(engine.suggestions.dropFirst().first?.replacement, strip, "the strip shows it: \(typed)")
            }
            typeKeys(" ")
            XCTAssertEqual(target.text, expected + " ", typed)
        }

        for (ending, expected) in [(".", "jason@example.com."), ("\n", "jason@example.com\n")] {
            while target.hasText { target.deleteBackward() }
            engine.configureForField()
            typeKeys("myem" + ending)
            XCTAssertEqual(target.text, expected, "a closing mark and return put it in too")
        }

        // Keeping the shortcut, twice, and a word Hex learned: it still goes in.
        for _ in 0..<2 {
            typeKeys(" myem")
            engine.acceptSuggestion(engine.suggestions[0])
        }
        XCTAssertTrue(target.text.hasSuffix(" myem myem "))
        engine.autocorrect.learnedWords.learn("myem")
        typeKeys("myem ")
        XCTAssertTrue(target.text.hasSuffix(" myem myem jason@example.com "), target.text)

        // Picked from the strip, a shortcut with a digit goes in whole.
        typeKeys("ad2")
        engine.acceptSuggestion(engine.suggestions[1])
        XCTAssertTrue(target.text.hasSuffix(" jason@example.com second address "), target.text)

        // In either of two languages.
        engine.autocorrect.setLanguage(.german, available: ["de_DE", "en_US"])
        engine.autocorrect.setPartner(.english, available: ["de_DE", "en_US"])
        typeKeys("myem ")
        XCTAssertTrue(target.text.hasSuffix(" second address jason@example.com "), target.text)
    }

    /// A text replacement's case, as Apple's keyboard writes it (black box, iOS 27.2): a
    /// leading capital, typed or auto-capitalised ("Brb"), capitalises its first letter; a
    /// shortcut in lowercase or all caps ("BRB") gets it as stored; stored capitals stay.
    func testTextReplacementsTakeTheShortcutsLeadingCapital() {
        engine.autocorrect.loadLexiconEntries([("brb", "be right back"), ("omw", "On my way!"), ("mip", "My iPhone")])
        typeWord("Brb")
        XCTAssertEqual(engine.suggestions.dropFirst().first?.replacement, "Be right back")
        for (typed, expected) in [("Brb", "Be right back"), ("brb", "be right back"), ("BRB", "be right back"),
                                  ("omw", "On my way!"), ("OMW", "On my way!"), ("mip", "My iPhone"),
                                  ("Mip", "My iPhone"), ("MIP", "My iPhone")] {
            while target.hasText { target.deleteBackward() }
            engine.configureForField()
            typeWord("ok " + typed + " ")
            XCTAssertEqual(target.text, "ok \(expected) ", typed)
        }

        // Auto-capitalised at a sentence start, with Autocorrect on and off.
        target.autocapitalizationType = .sentences
        for autocorrect in [true, false] {
            engine.autocorrect.isEnabled = autocorrect
            while target.hasText { target.deleteBackward() }
            engine.configureForField()
            typeWord("brb ")
            XCTAssertEqual(target.text, "Be right back ", "autocorrect \(autocorrect)")
        }
    }
}

extension AutocorrectEngineTests {
    /// Return finishes the word before it as space does: a typo and a missing-apostrophe
    /// contraction are corrected before the new line goes in.
    func testReturnFinishesTheWordBeforeTheNewLine() {
        typeWord("im")
        tap(.returnKey)
        XCTAssertEqual(target.text, "I'm\n")

        typeWord("teh")
        tap(.returnKey)
        XCTAssertEqual(target.text, "I'm\nthe\n")
    }

    /// Tapping Send sends exactly what is on screen: the word before it is never changed at
    /// the last moment, unlike a normal return.
    func testReturnOnSendNeverChangesTheWordBeforeIt() {
        target.returnKeyType = .send
        engine.configureForField()
        typeWord("im")
        tap(.returnKey)
        XCTAssertEqual(target.text, "im\n")
        typeWord("teh")
        tap(.returnKey)
        XCTAssertEqual(target.text, "im\nteh\n")
    }
}
