import UIKit
import XCTest
@testable import Tell

@MainActor
final class AutocorrectPrecisionTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var savedMajorVersion = 0

    override func setUp() async throws {
        savedMajorVersion = KeyboardLanguage.systemMajorVersion
        KeyboardLanguage.systemMajorVersion = 27
        suiteName = "AutocorrectPrecisionTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        KeyboardLanguage.systemMajorVersion = savedMajorVersion
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testErasingAnAutocorrectionWithBackspaceAndRetypingKeepsYourWord() throws {
        let target = FixtureTextTarget()
        target.autocapitalizationType = UITextAutocapitalizationType.none
        let store = LearnedWordsStore(defaults: defaults)
        let autocorrect = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: store)
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        autocorrect.decoder = TypingDecoder(model: model)
        let engine = FullKeyboardEngine(target: target, autocorrect: autocorrect)
        engine.width = 402
        var now: TimeInterval = 500
        engine.clock = { now }
        engine.configureForField()

        func tap(_ kind: KeyKind) {
            let f = engine.layout.key(kind)!.frame
            let p = CGPoint(x: f.midX, y: f.midY)
            engine.touchBegan(id: 1, at: p)
            engine.touchEnded(id: 1, at: p)
            now += 0.1
        }
        func typeWord(_ s: String) {
            for ch in s { tap(ch == " " ? .space : .character(String(ch))) }
        }

        // 1. Typing "backpressure " initially splits into "back pressure ".
        typeWord("open ")
        typeWord("backpressure ")
        XCTAssertEqual(target.text, "open back pressure ")

        let journalDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hex-retype-journal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: journalDir) }
        let journalSettings = TypingJournalSettings(defaults: defaults)
        journalSettings.isEnabled = true
        let journal = TypingJournal(directory: journalDir, settings: journalSettings)
        engine.journal = journal

        // 2. Deleting all of "back pressure " with Backspace and retyping "backpressure" (even
        //    fixing a one-letter slip mid-retype) shows no auto-replace highlight and keeps it.
        while target.text != "open " { tap(.delete) }
        typeWord("backpresd")
        tap(.delete)
        typeWord("sure")
        XCTAssertFalse(engine.suggestions.contains(where: \.willAutoReplace), "strip must not claim Space will re-apply the dismantled fix")
        tap(.space)
        XCTAssertEqual(target.text, "open backpressure ")
        XCTAssertEqual(journal.current.corrections.filter { $0.kind == .undone && $0.final == "backpressure" }.count, 1)

        // 3. Typing it again later in the same session stays suppressed too.
        typeWord("and backpressure ")
        XCTAssertEqual(target.text, "open backpressure and backpressure ")
    }

    func testBackspaceRetypeUndoHandlesTwoWordRevisionsLongEmojiPrefixesAndNeverLeaksAcrossSendsOrFields() throws {
        let target = FixtureTextTarget()
        target.autocapitalizationType = UITextAutocapitalizationType.none
        target.smartQuotesType = .yes
        let store = LearnedWordsStore(defaults: defaults)
        let autocorrect = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: store)
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        autocorrect.contextModel = model
        autocorrect.decoder = TypingDecoder(model: model)
        let engine = FullKeyboardEngine(target: target, autocorrect: autocorrect)
        engine.width = 402
        var now: TimeInterval = 800
        engine.clock = { now }
        engine.configureForField()

        func tap(_ kind: KeyKind) {
            let f = engine.layout.key(kind)!.frame
            let p = CGPoint(x: f.midX, y: f.midY)
            engine.touchBegan(id: 1, at: p)
            engine.touchEnded(id: 1, at: p)
            now += 0.1
        }
        func typeWord(_ s: String) {
            for ch in s { tap(ch == " " ? .space : .character(String(ch))) }
        }

        // 1. Two-word context revision ("well see " -> "we’ll see ") erased to empty and retyped stays "well see ".
        typeWord("well see ")
        XCTAssertEqual(SmartPunctuation.plain(target.text), "we'll see ")
        while target.hasText { tap(.delete) }
        typeWord("well see ")
        XCTAssertEqual(SmartPunctuation.plain(target.text), "well see ")

        // 2. Long (>64 char) prefix with emoji + punctuation ending ("backpressure,").
        while target.hasText { target.deleteBackward() }
        let longPrefix = "🔥 " + String(repeating: "notes and open ", count: 5)
        target.insertText(longPrefix)
        engine.configureForField()
        typeWord("backpressure ")
        XCTAssertEqual(target.text, longPrefix + "back pressure ")
        while target.text != longPrefix { tap(.delete) }
        typeWord("backpressure")
        tap(.layerSwitch(.numbers))
        tap(.character(","))
        XCTAssertEqual(target.text, longPrefix + "backpressure,")

        // 3. Erasing an initial correction at index 0, typing something else, and clearing the
        //    field on Send (textDidChange) must NOT leak dismantled state into the next message.
        while target.hasText { target.deleteBackward() }
        engine.configureForField()
        typeWord("teh ")
        XCTAssertEqual(target.text, "the ")
        while target.hasText { tap(.delete) }
        typeWord("ok")
        while target.hasText { target.deleteBackward() }
        engine.textDidChange()
        typeWord("teh ")
        XCTAssertEqual(target.text, "the ", "dismantled correction must not leak after host clears field")

        // 4. Switching fields right after erasing a correction must not leak either.
        while target.hasText { tap(.delete) }
        typeWord("taht ")
        XCTAssertEqual(target.text, "that ")
        while target.hasText { tap(.delete) }
        engine.configureForField()
        typeWord("taht ")
        XCTAssertEqual(target.text, "that ", "dismantled correction must not leak across fields")
    }

    func testFourToSixLetterPrefixesOfferContextualModelCompletions() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let completions = model.completions(of: "recom", after: "would", allowing: { _ in true })
        XCTAssertTrue(completions.contains("recommend"), "got \(completions)")
    }

    /// A closing mark before the first space counts too: "(so etwa)␣␣" typed no period while
    /// only a letter or digit did.
    func testDoubleSpaceAfterAClosingMarkTypesAPeriod() {
        for before in ["(so etwa) ", "[so etwa] ", "\u{201C}like this\u{201D} ", "\u{201E}so etwa\u{201C} ",
                       "\"so etwa\" ", "'so etwa' "] {
            XCTAssertTrue(DoubleSpacePeriod.shouldReplace(before: before, lastSpaceAt: 10, now: 10.2), before)
        }
        for before in ["(so etwa, ", "so etwa. ", "so etwa) . ", "( "] {
            XCTAssertFalse(DoubleSpacePeriod.shouldReplace(before: before, lastSpaceAt: 10, now: 10.2), before)
        }
        XCTAssertFalse(DoubleSpacePeriod.shouldReplace(before: "(so etwa) ", lastSpaceAt: 10, now: 10.4), "too slow")
    }

    /// Two taps on shift within 0.35 s lock caps, from auto-capitalization's shift too; a slower
    /// second tap is a press of its own.
    func testShiftLocksOnADoubleTapWithinItsWindow() {
        func afterTaps(at second: TimeInterval, automatic: Bool = false) -> ShiftStateMachine {
            var shift = ShiftStateMachine()
            shift.refreshAutoCapitalization(automatic)
            shift.shiftDown(now: 0)
            shift.shiftUp()
            shift.shiftDown(now: second)
            shift.shiftUp()
            return shift
        }
        XCTAssertEqual(afterTaps(at: 0.34).state, .locked)
        XCTAssertEqual(afterTaps(at: 0.36).state, .off)
        XCTAssertEqual(afterTaps(at: 0.34, automatic: true).state, .locked)
        let slow = afterTaps(at: 0.36, automatic: true)
        XCTAssertEqual(slow.state, .on)
        XCTAssertTrue(slow.isUserShift)
    }

    func testDoubleSpacePeriodNeverFiresInURLOrEmailFields() {
        XCTAssertTrue(DoubleSpacePeriod.shouldReplace(before: "hello ", lastSpaceAt: 10, now: 10.2, field: .text))
        XCTAssertTrue(DoubleSpacePeriod.shouldReplace(before: "hello ", lastSpaceAt: 10, now: 10.2, field: .webSearch))
        XCTAssertFalse(DoubleSpacePeriod.shouldReplace(before: "https://example.com ", lastSpaceAt: 10, now: 10.2, field: .url))
        XCTAssertFalse(DoubleSpacePeriod.shouldReplace(before: "user@example.com ", lastSpaceAt: 10, now: 10.2, field: .email))
    }

    func testLearnedDictationFixesProtectAndCaseSingleWordsWhileTyping() throws {
        let journalDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hex-precision-journal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: journalDir) }

        let journalSettings = TypingJournalSettings(defaults: defaults)
        journalSettings.isEnabled = true
        let journal = TypingJournal(directory: journalDir, settings: journalSettings)
        let pair = DictationEditPair(kind: .substituted, heard: "cloud", inserted: "cloud", meant: "Claude")
        let outcome = DictationEditResult(outcome: .edited, pairs: [pair], wordCount: 2, changedWordCount: 1)
        journal.recordDictation(outcome, language: "en")
        journal.recordDictation(outcome, language: "en")

        let target = FixtureTextTarget()
        target.autocapitalizationType = UITextAutocapitalizationType.none
        let autocorrect = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: defaults))
        let engine = FullKeyboardEngine(target: target, autocorrect: autocorrect)
        engine.journal = journal
        engine.width = 393
        var now: TimeInterval = 100
        engine.clock = { now }
        engine.configureForField()

        for ch in "ask claude " {
            let f = engine.layout.key(ch == " " ? .space : .character(String(ch)))!.frame
            engine.touchBegan(id: 1, at: CGPoint(x: f.midX, y: f.midY))
            engine.touchEnded(id: 1, at: CGPoint(x: f.midX, y: f.midY))
            now += 0.1
        }
        XCTAssertEqual(target.text, "ask Claude ")
    }

    func testValidTailAndInflectedWordsResistEdgeKeycapFalsePositives() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let decoder = TypingDecoder(model: model)
        let layout = KeyboardLayout(width: 402, language: .english)
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: layout))
        let checker = SystemTextChecker()
        checker.warmUp()

        // Tapping "tallow" with a slight drift on 't' (still well inside 't's keycap) must stay nil replacement.
        for word in ["tallow", "falcons", "orchards", "glaciers"] where checker.isWordValid(word) {
            var taps: [CGPoint] = []
            for (idx, ch) in word.enumerated() {
                let f = layout.key(.character(String(ch)))!.frame
                taps.append(CGPoint(x: f.midX + (idx == 0 ? 11.0 : 0), y: f.midY + (idx == 0 ? 4.0 : 0)))
            }
            let decision = decoder.decide(taps: taps, typed: word, previous: "the", literalIsValid: true, keys: keys)
            XCTAssertNil(decision?.replacement, "\(word) was wrongly rewritten to \(String(describing: decision?.replacement))")
        }
    }

    // MARK: - Long runs without a space

    /// Counts what `UITextChecker` would be asked on the main thread.
    private final class CountingChecker: TextChecking {
        var valid: Set<String> = []
        var guessTable: [String: [String]] = [:]
        var completionTable: [String: [String]] = [:]
        private(set) var validityCalls = 0
        private(set) var searches = 0
        func isWordValid(_ word: String) -> Bool {
            validityCalls += 1
            return valid.contains(word.lowercased())
        }
        func guesses(for word: String) -> [String] {
            searches += 1
            return guessTable[word.lowercased()] ?? []
        }
        func completions(for prefix: String) -> [String] {
            searches += 1
            return completionTable[prefix.lowercased()] ?? []
        }
    }

    /// 200 letters as a long token has them: no dictionary's, made up here.
    private var longRun: String {
        let letters = Array("theworldisnotaplacefortokenslikethisone")
        return String((0..<200).map { letters[($0 * 7 + $0 / 13) % letters.count] })
    }

    /// iPhone 13, iOS 27.2.1: typing on without a space held the main thread up to 1.3 s a key
    /// from about the 178th letter. The checker is no longer asked about such a run at all, on
    /// a letter or on space, alone or beside a second language.
    func testALongRunWithoutASpaceNeverAsksTheSystemChecker() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: KeyboardLayout(width: 390, language: .english)))
        let checker = CountingChecker(), partnerChecker = CountingChecker()
        let autocorrect = AutocorrectEngine(checker: checker, learnedWords: LearnedWordsStore(defaults: defaults))
        autocorrect.setLanguage(.english, available: ["en_US", "de_DE"])
        autocorrect.decoderKeys = keys
        let run = longRun
        for hasDecoder in [true, false] {
            autocorrect.decoder = hasDecoder ? TypingDecoder(model: model) : nil
            for partner in [nil, KeyboardLanguage.german] {
                autocorrect.setPartner(partner, available: ["en_US", "de_DE"], checker: partnerChecker)
                _ = autocorrect.suggestions(beforeInput: "hello", field: .text, autocorrectionType: .default)
                let before = [checker.validityCalls, checker.searches, partnerChecker.validityCalls, partnerChecker.searches]
                for count in (AutocorrectEngine.longestCorrectedWord + 1)...run.count {
                    let typed = String(run.prefix(count))
                    autocorrect.decoderTaps = typed.map { keys.centres[$0]! }
                    let strip = autocorrect.suggestions(beforeInput: typed, field: .text, autocorrectionType: .default, predictionModel: model)
                    XCTAssertEqual(strip.map(\.replacement), [typed], "only what was typed")
                }
                XCTAssertNil(autocorrect.replacementOnSpace(beforeInput: run, field: .text, autocorrectionType: .default))
                XCTAssertEqual([checker.validityCalls, checker.searches, partnerChecker.validityCalls, partnerChecker.searches], before)
            }
        }
    }

    /// The limit leaves words alone: a typo is still guessed at and a prefix completed up to it.
    func testWordsUpToTheLimitAreStillCorrectedAndCompleted() {
        let checker = CountingChecker()
        let autocorrect = AutocorrectEngine(checker: checker, learnedWords: LearnedWordsStore(defaults: defaults))
        let longest = String(repeating: "abcdefgh", count: 6)
        XCTAssertEqual(longest.count, AutocorrectEngine.longestCorrectedWord)
        let slip = String(longest.dropLast()) + "g"
        checker.valid = ["hello", longest]
        checker.guessTable = ["helli": ["hello"], slip: [longest]]
        checker.completionTable = ["hell": ["hello"]]
        func onSpace(_ typed: String) -> String? {
            autocorrect.replacementOnSpace(beforeInput: typed, field: .text, autocorrectionType: .default)?.replacement
        }
        XCTAssertEqual(onSpace("helli"), "hello")
        XCTAssertEqual(onSpace(slip), longest)
        XCTAssertTrue(autocorrect.suggestions(beforeInput: "hell", field: .text, autocorrectionType: .default).contains { $0.replacement == "hello" })
    }

    /// The decoder alone: 200 taps are read in milliseconds, and a run past two of the model's
    /// longest words has no reading. Words and missed spaces read as before.
    func testTheDecoderReadsALongRunQuicklyAndStillSplitsWords() throws {
        let decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled("en")))
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: KeyboardLayout(width: 390, language: .english)))
        func decide(_ typed: String) -> TypingDecoder.Decision? {
            decoder.decide(taps: typed.map { keys.centres[$0]! }, typed: typed, previous: nil, literalIsValid: false, keys: keys)
        }
        XCTAssertEqual(decide("seehow")?.replacement, "see how")
        XCTAssertEqual(decide("specialchsracter")?.replacement, "special character")
        XCTAssertEqual(decide("seeyoutomorrow")?.replacement, "see you tomorrow")
        XCTAssertEqual(decide("internationalorganizations")?.replacement, "international organizations")

        let run = longRun
        var decision: TypingDecoder.Decision?
        let times = (0..<5).map { _ in
            let start = CACurrentMediaTime()
            decision = decide(run)
            return CACurrentMediaTime() - start
        }
        XCTAssertNotNil(decision)
        XCTAssertNil(decision?.replacement)
        XCTAssertEqual(decision?.readings, [])
        // An unoptimized build took 154 ms for this before and 4 ms since (Linux x86, best of five).
        XCTAssertLessThan(times.min() ?? 1, 0.03)
    }
}
