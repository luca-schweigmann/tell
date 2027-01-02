import UIKit
import XCTest
@testable import Tell

/// Listing, changing and deleting single typing fixes on the real journal file, while a second
/// journal (the open keyboard) keeps its own copy in memory and goes on writing.
@MainActor
final class TypingCorrectionsMBTTests: XCTestCase {
    private var directory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var settings: TypingJournalSettings!
    private var url: URL { directory.appendingPathComponent(TypingJournal.fileName) }
    /// The file, once every write queued so far is in it.
    private var stored: TypingJournalSnapshot {
        TypingJournal.waitForWrites()
        return TypingJournal.load(from: url)
    }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("corrections-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "TypingCorrectionsMBTTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        settings = TypingJournalSettings(defaults: defaults)
        settings.isEnabled = true
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func journal() -> TypingJournal { TypingJournal(directory: directory, settings: settings) }

    private func fix(_ typed: String, _ final: String) throws -> TypingLearnedFix {
        try XCTUnwrap(stored.learnedTypingFixes.first { $0.typed == typed && $0.final == final }, "\(typed) → \(final)")
    }

    /// As the page does it: the word entered for `fix`, or nil to delete it.
    private func change(_ fix: TypingLearnedFix, to input: String?, line: UInt = #line) async -> TypingFixChange {
        let target = input.flatMap(fix.target(from:))
        XCTAssertEqual(target == nil, input == nil, "\(input ?? "") can be entered", line: line)
        return await TypingJournal.change(fix, to: target, in: directory)
    }

    private func erase() async {
        let erased = await TypingJournal.delete(in: directory, settings: settings)
        XCTAssertTrue(erased)
    }

    /// `XCTAssertEqual` for a value that was awaited.
    private func assertEqual<Value: Equatable>(_ value: Value, _ expected: Value, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(value, expected, message, line: line)
    }

    /// The open keyboard, typing for real into a text field.
    private func keys(_ journal: TypingJournal, field: FixtureTextTarget = FixtureTextTarget()) -> FullKeyboardEngine {
        field.autocapitalizationType = UITextAutocapitalizationType.none
        let keys = FullKeyboardEngine(
            target: field,
            autocorrect: AutocorrectEngine(checker: KnownWords([]), learnedWords: LearnedWordsStore(defaults: defaults))
        )
        keys.width = 393
        keys.configureForField()
        keys.journal = journal
        return keys
    }

    /// What `word` and a space leave in the field.
    private func typed(_ word: String, on keys: FullKeyboardEngine) -> String {
        let before = keys.target.documentContextBeforeInput ?? ""
        for kind in word.map({ KeyKind.character(String($0)) }) + [.space] {
            let frame = keys.layout.key(kind)!.frame
            keys.touchBegan(id: 1, at: CGPoint(x: frame.midX, y: frame.midY))
            keys.touchEnded(id: 1, at: CGPoint(x: frame.midX, y: frame.midY))
        }
        return String((keys.target.documentContextBeforeInput ?? "").dropFirst(before.count))
    }

    /// Takes the correction just made back, as the strip's left slot does after delete.
    private func undo(on keys: FullKeyboardEngine) throws {
        keys.deleteBackward()
        keys.acceptSuggestion(try XCTUnwrap(keys.suggestions.first { $0.kind == .revert }))
        _ = typed("ok", on: keys)
    }

    private func dictated() -> DictationEditResult {
        DictationEditResult(
            outcome: .edited,
            pairs: [DictationEditPair(kind: .substituted, heard: "cloud", inserted: "cloud", meant: "Claude")],
            wordCount: 5, changedWordCount: 1
        )
    }

    // MARK: Single paths

    func testEveryFixIsListedFoundAndDeletedNotOnlyTheFirstFive() async throws {
        let keyboard = journal()
        let typos = ["teh", "thw", "wrod", "recieve", "adress", "wich", "freind", "untill", "becuase", "definately", "ovre", "nihct"]
        for typo in typos { keyboard.record(.picked, typed: typo, final: "Wort" + typo.dropFirst()) }
        let fixes = stored.learnedTypingFixes
        XCTAssertEqual(Set(fixes.map(\.typed)), Set(typos))
        XCTAssertEqual(TypingCorrectionsView.matching("", in: fixes), fixes)
        XCTAssertEqual(TypingCorrectionsView.matching(" DEFIN ", in: fixes).map(\.typed), ["definately"], "by what you typed")
        XCTAssertEqual(TypingCorrectionsView.matching("wortihct", in: fixes).map(\.typed), ["nihct"], "and by the word it goes to")
        XCTAssertTrue(TypingCorrectionsView.matching("xyz", in: fixes).isEmpty)
        for (index, fix) in fixes.enumerated() {
            assertEqual(await change(fix, to: nil), .saved)
            XCTAssertEqual(stored.learnedTypingFixes, Array(fixes.dropFirst(index + 1)))
        }
    }

    /// An open keyboard applies the new word, then forgets the fix, without being reopened.
    func testAnOpenKeyboardFollowsAChangeAndADeletion() async throws {
        let keyboard = journal()
        for _ in 0..<2 { keyboard.record(.retyped, typed: "teh", final: "the") }
        XCTAssertEqual(keyboard.typingLearning.typos, ["teh": "the"])
        assertEqual(await change(try fix("teh", "the"), to: " Telefon "), .saved)
        XCTAssertEqual(keyboard.typingLearning.typos, ["teh": "Telefon"], "your word counts though it is no slip of the typo")
        assertEqual(await change(try fix("teh", "Telefon"), to: nil), .saved)
        XCTAssertEqual(keyboard.typingLearning.typos, [:])
        keyboard.record(.retyped, typed: "wrod", final: "word")
        keyboard.save()
        XCTAssertEqual(stored.learnedTypingFixes.map(\.typed), ["wrod"], "the keyboard's next writes don't bring it back")
    }

    func testChangingToAWordAnotherFixGoesToMergesThem() async throws {
        let keyboard = journal()
        for _ in 0..<2 { keyboard.record(.picked, typed: "teh", final: "the") }
        keyboard.record(.picked, typed: "teh", final: "ten")
        XCTAssertEqual(keyboard.typingLearning.typos, [:], "two words for one typo: neither is applied")
        assertEqual(await change(try fix("teh", "ten"), to: "The"), .saved)
        XCTAssertEqual(stored.learnedTypingFixes.map(\.count), [3])
        XCTAssertEqual(stored.learnedTypingFixes.map(\.final), ["The"])
        XCTAssertEqual(keyboard.typingLearning.typos, ["teh": "The"], "spelled as entered")
    }

    func testOnlyOneWordOtherThanTheTypoCanBeEntered() throws {
        journal().record(.picked, typed: "teh", final: "the")
        let fix = try fix("teh", "the")
        for input in ["", "   ", "'", "’’", "two words", "teh", "TEH", "the1", "the.", "a\nb"] {
            XCTAssertNil(fix.target(from: input), input)
        }
        XCTAssertEqual(fix.target(from: " Tehran "), "Tehran", "what the typo begins")
        XCTAssertEqual(fix.target(from: "I’m"), "I'm", "with the apostrophe the keys look up")
    }

    func testAFixThatIsGoneStaysGone() async throws {
        let keyboard = journal()
        keyboard.record(.picked, typed: "teh", final: "the")
        let fix = try fix("teh", "the")
        assertEqual(await change(fix, to: nil), .saved)
        let deleted = try Data(contentsOf: url)
        assertEqual(await change(fix, to: "ten"), .missing, "deleted meanwhile")
        assertEqual(await change(fix, to: nil), .missing)
        XCTAssertEqual(try Data(contentsOf: url), deleted)
        await erase()
        assertEqual(await change(fix, to: "ten"), .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "nothing comes back after Delete what Tell learned")
    }

    func testEraseSaysWhenTheFileCannotBeReached() async {
        journal().record(.picked, typed: "teh", final: "the")
        assertEqual(await TypingJournal.delete(in: nil, settings: settings), false)
        XCTAssertGreaterThan(settings.erasedAt, 0, "an open keyboard forgets all the same")
    }

    func testAJournalThatCannotBeReadIsReportedAndKept() async throws {
        journal().record(.picked, typed: "teh", final: "the")
        let fix = try fix("teh", "the")
        let warm = journal()
        let healthy = try Data(contentsOf: url)
        let broken = Data("{broken".utf8)
        try broken.write(to: url)
        assertEqual(await change(fix, to: "ten"), .failed)
        assertEqual(await change(fix, to: nil), .failed)
        XCTAssertNil(TypingJournal.read(from: url))
        for keyboard in [warm, journal()] {
            keyboard.record(.picked, typed: "ovre", final: "over")
            TypingJournal.waitForWrites()
            XCTAssertEqual(try Data(contentsOf: url), broken)
        }
        try healthy.write(to: url, options: .atomic)
        warm.record(.picked, typed: "wrod", final: "word")
        XCTAssertEqual(stored.corrections.map(\.final), ["the", "word"])

        try broken.write(to: url)
        await erase()
        XCTAssertEqual(TypingJournal.read(from: url), TypingJournalSnapshot(), "and it can be deleted")
        assertEqual(await TypingJournal.change(fix, to: nil, in: nil), .failed)
    }

    func testDismissalDrainsPendingChangesWithoutRewritingTheJournal() throws {
        let keyboard = journal()
        keyboard.save()
        TypingJournal.waitForWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        keyboard.record(.picked, typed: "teh", final: "the")
        keyboard.save()
        XCTAssertEqual(stored.corrections.count, 1)
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        keyboard.save()
        TypingJournal.waitForWrites()
        let after = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(after[.modificationDate] as? Date, date)
    }

    // MARK: What you entered applies

    /// Made once, or only ever by autocorrect: the word you enter still applies to the next
    /// word, in a keyboard that is open. The count stays what it was.
    func testAnEnteredWordAppliesFromTheNextWordOn() async throws {
        for kind in [TypingJournalCorrection.Kind.picked, .retyped, .autocorrected] {
            await erase()
            let keyboard = journal(), open = keys(keyboard)
            keyboard.record(kind, typed: "thw", final: "the")
            XCTAssertEqual(keyboard.typingLearning.typos, [:], "\(kind): once teaches nothing by itself")
            assertEqual(await change(try fix("thw", "the"), to: "Telefon"), .saved)
            XCTAssertEqual(typed("thw", on: open), "Telefon ", "\(kind)")
            XCTAssertEqual(stored.corrections.first?.kind, kind)
            XCTAssertEqual(stored.learnedTypingFixes.first?.count, 2, "the one from before, and the one just made")
        }
    }

    func testMergingWithAnAutocorrectedWordApplies() async throws {
        let keyboard = journal(), open = keys(keyboard)
        keyboard.record(.autocorrected, typed: "thw", final: "thaw")
        keyboard.record(.picked, typed: "thw", final: "the")
        assertEqual(await change(try fix("thw", "the"), to: "thaw"), .saved)
        XCTAssertEqual(stored.learnedTypingFixes.map(\.count), [2], "one entry, counting both")
        XCTAssertEqual(typed("thw", on: open), "thaw ")
    }

    /// Turned down twice, so blocked for good and in this session: entering a word lifts that.
    /// Turning the new one down counts again, once for this session and twice for good.
    func testAnEnteredWordLiftsEarlierRefusalsAndLaterOnesCount() async throws {
        let keyboard = journal()
        var open = keys(keyboard)
        XCTAssertEqual(typed("teh", on: open), "the ")
        try undo(on: open)
        open.autocorrect.suppressAndKeep("teh")
        keyboard.record(.undone, typed: "the", final: "teh")
        XCTAssertEqual(keyboard.typingLearning.rejected, ["teh"])
        XCTAssertTrue(LearnedWordsStore(defaults: defaults).contains("teh"))
        XCTAssertEqual(typed("teh", on: open), "teh ")

        assertEqual(await change(try fix("teh", "the"), to: "Telefon"), .saved)
        XCTAssertEqual(typed("teh", on: open), "Telefon ")
        XCTAssertFalse(LearnedWordsStore(defaults: defaults).contains("teh"))

        try undo(on: open)
        XCTAssertEqual(typed("teh", on: open), "teh ", "one refusal holds for the session")
        open = keys(keyboard)
        XCTAssertEqual(typed("teh", on: open), "Telefon ", "and not longer")
        try undo(on: open)
        XCTAssertEqual(keyboard.typingLearning.rejected, ["teh"])
        let reader = journal()
        TypingJournal.waitForWrites()
        XCTAssertEqual(reader.typingLearning.rejected, ["teh"], "an open journal picks up the completed writes")
        XCTAssertEqual(typed("teh", on: keys(journal())), "teh ", "two hold for good")

        assertEqual(await change(try fix("teh", "Telefon"), to: "ten"), .saved)
        XCTAssertEqual(typed("teh", on: open), "ten ", "until you enter a word again")
    }

    /// Keeps made after the word was entered survive a keyboard that opens later.
    func testAKeyboardOpenedLaterLeavesLaterKeepsAlone() {
        let words = LearnedWordsStore(defaults: defaults)
        words.learn("teh")
        words.learn("wrod")
        _ = words.release(["teh": 10])
        XCTAssertEqual(words.words, ["wrod"])
        words.learn("teh")
        _ = words.release(["teh": 10])
        let later = LearnedWordsStore(defaults: defaults)
        _ = later.release(["teh": 10])
        XCTAssertEqual(later.words, ["wrod", "teh"])
        _ = later.release(["teh": 11])
        XCTAssertEqual(later.words, ["wrod"])
    }

    func testLastExplicitChoiceWinsEvenForAnOlderReversePair() async throws {
        let keyboard = journal()
        keyboard.record(.picked, typed: "ten", final: "tan")
        keyboard.record(.picked, typed: "teh", final: "the")
        assertEqual(await change(try fix("teh", "the"), to: "ten"), .saved)
        assertEqual(await change(try fix("ten", "tan"), to: "teh"), .saved)
        XCTAssertEqual(keyboard.typingLearning.typos, ["ten": "teh"])
    }

    /// Over other words and the other way round from before, and until you enter another one.
    func testAnEnteredWordHoldsWhateverElseYouFixTheTypoTo() async throws {
        let keyboard = journal()
        for _ in 0..<2 { keyboard.record(.picked, typed: "thw", final: "thaw") }
        keyboard.record(.picked, typed: "the", final: "thw")
        assertEqual(await change(try fix("thw", "thaw"), to: "the"), .saved)
        XCTAssertEqual(keyboard.typingLearning.typos, ["thw": "the"])
        for _ in 0..<2 { keyboard.record(.retyped, typed: "thw", final: "thaw") }
        XCTAssertEqual(keyboard.typingLearning.typos, ["thw": "the"])
        for _ in 0..<TypingJournalSnapshot.correctionLimit { keyboard.record(.autocorrected, typed: "ovre", final: "over") }
        XCTAssertEqual(stored.corrections.count, TypingJournalSnapshot.correctionLimit)
        XCTAssertEqual(journal().typingLearning.typos, ["thw": "the"], "the oldest others make room")
    }

    /// German restores "koennen" to "können" by itself; the word you entered goes first.
    func testAnEnteredWordGoesBeforeUmlauts() async throws {
        let engine = AutocorrectEngine(checker: KnownWords(["können", "kennung"]), learnedWords: LearnedWordsStore(defaults: defaults))
        engine.setLanguage(.german)
        func onSpace() -> String? {
            engine.replacementOnSpace(beforeInput: "koennen", field: .text, autocorrectionType: .default)?.replacement
        }
        XCTAssertEqual(onSpace(), "können")
        let keyboard = journal()
        keyboard.record(.autocorrected, typed: "koennen", final: "können", language: "de")
        assertEqual(await change(try fix("koennen", "können"), to: "Kennung"), .saved)
        engine.applyLearning(keyboard.typingLearning)
        XCTAssertEqual(onSpace(), "Kennung")
    }

    /// A real word, a password-like field and Learn how I type off keep their protection.
    func testRealWordsAndFieldsThatDontLearnStayAsTyped() async throws {
        let keyboard = journal()
        keyboard.record(.picked, typed: "form", final: "from")
        assertEqual(await change(try fix("form", "from"), to: "Firma"), .saved)
        let checker = AutocorrectEngine(checker: KnownWords(["form"]), learnedWords: LearnedWordsStore(defaults: defaults))
        checker.applyLearning(keyboard.typingLearning)
        XCTAssertEqual(checker.learning.typos["form"], "Firma")
        XCTAssertNil(checker.replacementOnSpace(beforeInput: "form", field: .text, autocorrectionType: .default))
        XCTAssertTrue(
            checker.suggestions(beforeInput: "form", field: .text, autocorrectionType: .default).contains { $0.replacement == "Firma" },
            "only offered"
        )

        keyboard.record(.picked, typed: "thw", final: "the")
        assertEqual(await change(try fix("thw", "the"), to: "Telefon"), .saved)
        let fixed = FixtureTextTarget()
        fixed.autocorrectionType = .no
        XCTAssertEqual(typed("thw", on: keys(keyboard, field: fixed)), "thw ")
        let off = keys(keyboard)
        off.journal = nil
        XCTAssertNotEqual(typed("thw", on: off), "Telefon ")
    }

    // MARK: Apostrophes and what isn't listed

    func testBothApostrophesAreOne() async throws {
        let keyboard = journal()
        keyboard.record(.picked, typed: "wont’", final: "won’t")
        keyboard.record(.picked, typed: "Wont'", final: "won't")
        XCTAssertEqual(stored.learnedTypingFixes.map(\.count), [2])
        XCTAssertEqual(keyboard.typingLearning.typos, ["wont'": "won't"])
        let listed = try XCTUnwrap(stored.learnedTypingFixes.first)
        XCTAssertEqual(TypingCorrectionsView.matching("won’t", in: [listed]), [listed])
        assertEqual(await change(listed, to: "I’m"), .saved)
        XCTAssertEqual(keyboard.typingLearning.typos, ["wont'": "I'm"])
    }

    /// Completions, other spellings of one word and what isn't a word teach nothing.
    func testOnlyOneWordForAnotherIsListed() {
        let keyboard = journal()
        for (typed, final) in [("hel", "hello"), ("don’t", "don't"), ("Teh", "teh"), ("ad2", "Adresse"), ("''", "the"), ("teh", "’")] {
            keyboard.record(.picked, typed: typed, final: final)
        }
        XCTAssertEqual(stored.corrections.count, 6)
        XCTAssertEqual(stored.learnedTypingFixes, [])
    }

    /// "tu" → "zu" is a slip on German's keys and a change of mind on English's: only the
    /// listed one is changed or deleted.
    func testOnlyListedCorrectionsAreChangedOrDeleted() async throws {
        let keyboard = journal()
        keyboard.record(.retyped, typed: "tu", final: "zu", language: "de")
        keyboard.record(.retyped, typed: "tu", final: "zu", language: "en")
        keyboard.record(.undone, typed: "zu", final: "tu", language: "de")
        XCTAssertEqual(stored.learnedTypingFixes.map(\.count), [1])
        assertEqual(await change(try fix("tu", "zu"), to: "du"), .saved)
        XCTAssertEqual(stored.corrections.map(\.final), ["du", "zu"], "turning it down is taken back")
        assertEqual(await change(try fix("tu", "du"), to: nil), .saved)
        XCTAssertEqual(stored.corrections.map(\.final), ["zu"])
        assertEqual(await change(TypingLearnedFix(id: .init(typed: "tu", final: "zu"), final: "zu", count: 1), to: nil), .missing)
    }

    // MARK: Another process

    // MARK: The file

    /// Keyboard and app write at the same time, each with its own copy in memory.
    func testTwoJournalsAndAChangeLoseNothing() async throws {
        let keyboard = journal(), app = journal()
        keyboard.record(.picked, typed: "teh", final: "the")
        let fix = try fix("teh", "the")
        for _ in 0..<50 {
            keyboard.record(.picked, typed: "thw", final: "the")
            app.recordDictation(dictated())
        }
        let changed = Task { await change(fix, to: "ten") }
        await Task.yield() // the change is queued between the writes
        for _ in 0..<50 {
            keyboard.record(.picked, typed: "wrod", final: "word")
            app.recordDictation(dictated())
        }
        assertEqual(await changed.value, .saved)
        XCTAssertEqual(stored.learnedTypingFixes.map { "\($0.typed) → \($0.final) ×\($0.count)" }, ["thw → the ×50", "wrod → word ×50", "teh → ten ×1"])
        XCTAssertEqual(stored.dictationOutcomes.count, 100)
        XCTAssertEqual(keyboard.typingLearning, app.typingLearning)
    }

    func testAJournalFromBeforeThisVersionLoads() async throws {
        let old = #"{"keys":{},"corrections":[{"kind":"picked","typed":"teh","final":"the","at":1}],"dictationFixes":[],"dictationOutcomes":[]}"#
        try Data(old.utf8).write(to: url)
        assertEqual(await change(try fix("teh", "the"), to: "ten"), .saved)
        XCTAssertEqual(journal().typingLearning.typos, ["teh": "ten"])
    }

    // MARK: Model

    private struct Record {
        var kind: TypingJournalCorrection.Kind
        var typed: String
        var final: String
        /// Its word was entered.
        var chosen = false
        var listed: Bool { kind != .undone && kind != .keptTyped }
        func goes(_ typed: String, _ final: String) -> Bool {
            listed && self.typed.lowercased() == typed && self.final.lowercased() == final.lowercased()
        }
    }

    private struct Model {
        var records: [Record] = []
        var dictations = 0

        /// "typed → final ×count", as listed.
        var list: Set<String> {
            Set(records.filter(\.listed).map { one in
                let same = records.filter { $0.goes(one.typed.lowercased(), one.final) }
                return "\(one.typed.lowercased()) → \(Self.spelling(same)) ×\(same.count)"
            })
        }

        /// What the keys apply: the word entered for a typo, or the only one it was fixed to, at
        /// least twice; nothing once the typo was kept twice.
        var typos: [String: String] {
            var out: [String: String] = [:]
            for typed in Set(records.filter(\.listed).map { $0.typed.lowercased() }) {
                guard records.filter({ !$0.listed && $0.final == typed }).count < 2 else { continue }
                let mine = records.filter { $0.listed && $0.typed.lowercased() == typed }
                let entered = mine.filter(\.chosen)
                let fixes = entered.isEmpty ? mine.filter { $0.kind != .autocorrected } : entered
                if Set(fixes.map { $0.final.lowercased() }).count == 1, fixes.count >= 2 || !entered.isEmpty {
                    out[typed] = Self.spelling(fixes)
                }
            }
            return out
        }

        private static func spelling(_ same: [Record]) -> String {
            same.first(where: \.chosen)?.final ?? same.first { $0.final == $0.final.lowercased() }?.final ?? same[0].final
        }
    }

    private enum Action: String, CaseIterable {
        case type, typeAgain, refuse, dictate, edit, delete, invalid, reload, reopenKeyboard, toggleLearning, eraseAll
    }

    /// Random sequences from a fixed seed. After every step the file, the open keyboard and the
    /// model agree; dictation data and both kinds of switches are never touched.
    func testEditingDeletingAndReloadingMBT() async throws {
        let slips = [("teh", "the"), ("Teh", "The"), ("teh", "ten"), ("thw", "the"), ("thw", "thaw"), ("wrod", "word")]
        for (typed, final) in slips { XCTAssertTrue(TypingLearning.isSlip(typed: typed, final: final), "\(typed) → \(final)") }
        let targets = ["the", "The", "ten", "thaw", "word", "Telefon", "I'm"]
        let off: Set<String> = ["cloud → claude"]

        for index in 0..<200 {
            let seed = XorShift64.seed(base: 0x5445_4C4C_4649_5845, index: index) // "TELLFIXE"
            var rng = XorShift64(seed: seed)
            var trace = MBTTrace(suite: "TypingCorrections", seed: seed)
            await erase()
            settings.isEnabled = true
            settings.disabledDictationFixes = off
            var model = Model()
            var learns = true
            var keyboard = journal()
            /// What the page shows: as old as its last reload, so its rows can be outdated.
            var page: [TypingLearnedFix] = []
            var last = slips[0]
            let autocorrect = AutocorrectEngine(checker: KnownWords([]), learnedWords: LearnedWordsStore(defaults: nil))

            for _ in 0..<30 {
                let action = rng.pick(Action.allCases)
                trace.record(action.rawValue)
                switch action {
                case .type, .typeAgain:
                    guard learns else { break } // the keys hold no journal then
                    if action == .type { last = rng.pick(slips) }
                    let kind = rng.pick([TypingJournalCorrection.Kind.retyped, .picked, .autocorrected])
                    trace.record("\(kind) \(last)")
                    keyboard.record(kind, typed: last.0, final: last.1)
                    model.records.append(Record(kind: kind, typed: last.0, final: last.1))
                case .refuse:
                    guard learns else { break }
                    keyboard.record(.undone, typed: "the", final: "teh")
                    model.records.append(Record(kind: .undone, typed: "the", final: "teh"))
                case .dictate:
                    guard learns else { break }
                    keyboard.recordDictation(dictated())
                    model.dictations += 1
                case .edit:
                    guard !page.isEmpty else { break }
                    let fix = rng.pick(page), target = rng.pick(targets)
                    trace.record("\(fix.typed) → \(fix.final) to \(target)")
                    let known = model.records.contains { $0.goes(fix.typed, fix.final) }
                    assertEqual(await change(fix, to: target), known ? .saved : .missing, trace.failure("edit"))
                    if known {
                        model.records.removeAll { !$0.listed && $0.final == fix.typed }
                        for i in model.records.indices where model.records[i].typed.lowercased() == fix.typed {
                            model.records[i].final = target
                            model.records[i].chosen = true
                        }
                    }
                    page = stored.learnedTypingFixes
                case .delete:
                    guard !page.isEmpty else { break }
                    let fix = rng.pick(page)
                    trace.record("\(fix.typed) → \(fix.final)")
                    let known = model.records.contains { $0.goes(fix.typed, fix.final) }
                    assertEqual(await change(fix, to: nil), known ? .saved : .missing, trace.failure("delete"))
                    model.records.removeAll { $0.goes(fix.typed, fix.final) }
                    page = stored.learnedTypingFixes
                case .invalid:
                    guard !page.isEmpty else { break }
                    let fix = rng.pick(page)
                    XCTAssertNil(fix.target(from: rng.pick(["", "two words", "'", "’’", fix.typed])), trace.failure("invalid"))
                case .reload:
                    page = stored.learnedTypingFixes
                case .reopenKeyboard:
                    keyboard.save()
                    keyboard = journal()
                case .toggleLearning:
                    learns.toggle()
                    settings.isEnabled = learns
                case .eraseAll:
                    guard rng.chance(25) else { break }
                    await erase()
                    settings.disabledDictationFixes = off
                    model = Model()
                }

                let disk = stored
                let listed = disk.learnedTypingFixes
                XCTAssertEqual(Set(listed.map { "\($0.typed) → \($0.final) ×\($0.count)" }), model.list, trace.failure("the list is the model's"))
                XCTAssertEqual(Set(listed.map(\.id)).count, listed.count, trace.failure("each fix once"))
                XCTAssertEqual(
                    disk.corrections.map { "\($0.kind) \($0.typed) \($0.final) \($0.chosenAt != nil)" },
                    model.records.map { "\($0.kind) \($0.typed) \($0.final) \($0.chosen)" }, trace.failure("no other correction changed")
                )
                XCTAssertEqual(keyboard.typingLearning.typos, model.typos, trace.failure("the open keyboard applies the model's"))
                autocorrect.applyLearning(keyboard.typingLearning)
                for (typo, word) in model.typos {
                    XCTAssertEqual(
                        autocorrect.replacementOnSpace(beforeInput: typo, field: .text, autocorrectionType: .default)?.replacement.lowercased(),
                        word.lowercased(), trace.failure("autocorrect puts it in")
                    )
                }
                XCTAssertEqual(disk.dictationOutcomes.count, model.dictations, trace.failure("dictations stay"))
                XCTAssertEqual(disk.dictationFixes.first?.count ?? 0, model.dictations, trace.failure("dictation fixes stay"))
                XCTAssertEqual(settings.disabledDictationFixes, off, trace.failure("switched-off fixes stay"))
                XCTAssertEqual(settings.isEnabled, learns, trace.failure("the learning switch stays"))
                if model.records.count != disk.corrections.count { return }
            }
        }
    }
}

/// A dictionary of just `words`.
@MainActor
private final class KnownWords: TextChecking {
    private let words: Set<String>
    init(_ words: Set<String>) { self.words = words }
    func isWordValid(_ word: String) -> Bool { words.contains(word.lowercased()) }
    func guesses(for word: String) -> [String] { [] }
    func completions(for prefix: String) -> [String] { [] }
}
