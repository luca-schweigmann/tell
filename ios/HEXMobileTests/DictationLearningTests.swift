import UIKit
import XCTest
@testable import Tell

/// Learn how I type, dictation side: locating the dictation, diffing it, classifying the
/// outcome, the learning threshold, and applying fixes with word boundaries.
final class DictationEditInferenceTests: XCTestCase {
    private func span(_ text: String, start: Bool = true, end: Bool = true) -> DictationSpan {
        DictationSpan(text: text, startIsCertain: start, endIsCertain: end)
    }

    // MARK: Span location

    func testLocatesTheDictationBetweenItsAnchorsAfterAnEdit() throws {
        let insertion = DictationInsertion(inserted: " see you at cloud nine.", before: "Hi Sam,", after: " Thanks")
        let found = try XCTUnwrap(DictationSpanLocator.locate(
            insertion, before: "Hi Sam, see you at Claude nine.", after: " Thanks"
        ))
        XCTAssertEqual(found.text, " see you at Claude nine.")
        XCTAssertTrue(found.startIsCertain)
        XCTAssertTrue(found.endIsCertain)

        // The cursor moved into the dictation: the text around it is the same.
        let moved = try XCTUnwrap(DictationSpanLocator.locate(
            insertion, before: "Hi Sam, see you at Cla", after: "ude nine. Thanks"
        ))
        XCTAssertEqual(moved.text, " see you at Claude nine.")
    }

    func testMissingContextOrAnotherFieldIsUnavailable() {
        let insertion = DictationInsertion(inserted: "See you soon.", before: "Hi Sam, ", after: nil)
        XCTAssertNil(DictationSpanLocator.locate(insertion, before: nil, after: nil))
        XCTAssertNil(DictationSpanLocator.locate(insertion, before: "Search the web", after: ""))
    }

    func testRepeatedAnchorsPickTheGapClosestToTheDictation() throws {
        let insertion = DictationInsertion(inserted: "two", before: "ok ", after: " ok")
        let found = try XCTUnwrap(DictationSpanLocator.locate(insertion, before: "ok seventeen ok two", after: " ok"))
        XCTAssertEqual(found.text, "two")
    }

    func testReplacingTheLastWordAndTypingOnLearnsOnlyTheFix() throws {
        let result = try XCTUnwrap(DictationEditClassifier.classify(
            heard: nil, inserted: "meet at cloud", final: span("meet at Claude and then lunch")
        ))
        XCTAssertEqual(result.outcome, .edited)
        XCTAssertEqual(result.pairs.map(\.meant), ["Claude"])
    }

    func testChangingMoreThanHalfIsARewriteWithoutPairs() throws {
        let result = try XCTUnwrap(DictationEditClassifier.classify(
            heard: nil, inserted: "I will be there at noon", final: span("Sorry I can't make it today")
        ))
        XCTAssertEqual(result.outcome, .rewritten)
        XCTAssertTrue(result.pairs.isEmpty)
    }

    func testAContextCutShortIsNotADeletionOrAFix() throws {
        let truncated = try XCTUnwrap(DictationEditClassifier.classify(
            heard: nil, inserted: "hello world how are you", final: span("world how are you", start: false)
        ))
        XCTAssertEqual(truncated.outcome, .kept)
        let midWord = try XCTUnwrap(DictationEditClassifier.classify(
            heard: nil, inserted: "hello world how are you", final: span("llo world how are you", start: false)
        ))
        XCTAssertEqual(midWord.outcome, .kept)
        let end = try XCTUnwrap(DictationEditClassifier.classify(
            heard: nil, inserted: "hello world how are you", final: span("hello world how a", end: false)
        ))
        XCTAssertEqual(end.outcome, .kept)
    }

    // MARK: Applying fixes

    func testFixesApplyToWholeWordsOnlyAndFollowCase() {
        let fixes = [DictationCorrection(heard: "cloud", meant: "Claude"), DictationCorrection(heard: "their", meant: "there")]
        XCTAssertEqual(
            DictationCorrections.apply(fixes, to: "cloud is great. Cloud rocks, cloudy day, cloud-based, CLOUD"),
            "Claude is great. Claude rocks, cloudy day, cloud-based, CLAUDE"
        )
        XCTAssertEqual(
            DictationCorrections.apply(fixes, to: "Their car and their dog, THEIR cat"),
            "There car and there dog, THERE cat"
        )
        XCTAssertEqual(DictationCorrections.apply(fixes, to: "cloud's answer"), "Claude's answer")
    }

    func testFixesNeverTouchAddressesPathsOrTags() {
        let fixes = [DictationCorrection(heard: "cloud", meant: "Claude")]
        let text = "cloud.com /cloud/ @cloud #cloud cloud_name"
        XCTAssertEqual(DictationCorrections.apply(fixes, to: text), text)
        XCTAssertEqual(DictationCorrections.apply(fixes, to: "I love cloud."), "I love Claude.")
    }

    /// German: a name fixed by hand twice is learned with its capital, applied as a whole word
    /// (never inside a compound, a genitive or a hyphenated name), umlauts and ß stay letters
    /// of their own, and taking the fix back once stops it for good.
    func testAGermanNameIsLearnedAppliedAsAWholeWordAndTakenBack() throws {
        let edit = try XCTUnwrap(DictationEditClassifier.classify(
            heard: "termin mit herrn berchmann am montag",
            inserted: "Termin mit Herrn Berchmann am Montag.",
            final: span("Termin mit Herrn Bergmann am Montag.")
        ))
        XCTAssertEqual(edit.outcome, .edited)
        XCTAssertEqual(edit.pairs.map(\.meant), ["Bergmann"])
        var records = TypingJournalDictationFix.merging(edit, into: [], at: 1)
        XCTAssertTrue(DictationLearningRule.learned(from: records).isEmpty, "one sighting is not enough")
        records = TypingJournalDictationFix.merging(edit, into: records, at: 2)
        let learned = DictationLearningRule.learned(from: records).map(\.correction)
        XCTAssertEqual(learned, [DictationCorrection(heard: "berchmann", meant: "Bergmann")])

        XCTAssertEqual(DictationCorrections.apply(learned, to: "Grüße an berchmann."), "Grüße an Bergmann.")
        let around = "Berchmanns Hund, die Berchmann-Gruppe und berchmann.de"
        XCTAssertEqual(DictationCorrections.apply(learned, to: around), around)

        let letters = [DictationCorrection(heard: "bar", meant: "Bär"), DictationCorrection(heard: "strasse", meant: "straße")]
        XCTAssertEqual(DictationCorrections.apply(letters, to: "Die Bar, der Bär, Barbara"), "Die Bär, der Bär, Barbara")
        XCTAssertEqual(DictationCorrections.apply(letters, to: "Strasse nass, STRASSE gesperrt"), "Straße nass, STRASSE gesperrt")

        // Tell applied it and you typed the old spelling back: never applied again.
        let undone = DictationEditPair(kind: .substituted, heard: "berchmann", inserted: "Bergmann", meant: "Berchmann")
        records = TypingJournalDictationFix.merging(
            DictationEditResult(outcome: .edited, pairs: [undone], wordCount: 6), into: records, at: 3
        )
        XCTAssertTrue(DictationLearningRule.learned(from: records).isEmpty)
    }

    // MARK: Threshold rule

    private func record(
        _ heard: String, _ meant: String, count: Int = 1, contradictions: Int = 0,
        kind: DictationEditPair.Kind = .substituted
    ) -> TypingJournalDictationFix {
        TypingJournalDictationFix(
            kind: kind, heard: heard, inserted: heard, meant: meant, count: count,
            contradictions: contradictions, before: nil, after: nil, lastAt: 0
        )
    }

    func testAFixIsLearnedOnlyAfterTwoSightingsAndNoContradiction() {
        XCTAssertTrue(DictationLearningRule.learned(from: [record("cloud", "Claude")]).isEmpty)
        let twice = DictationLearningRule.learned(from: [record("cloud", "Claude"), record("Cloud", "Claude", kind: .redictated)])
        XCTAssertEqual(twice.map(\.correction), [DictationCorrection(heard: "cloud", meant: "Claude")])
        XCTAssertEqual(twice.first?.count, 2)
        XCTAssertTrue(DictationLearningRule.learned(from: [record("cloud", "Claude", count: 5, contradictions: 1)]).isEmpty)
        XCTAssertTrue(DictationLearningRule.learned(from: [record("cloud", "Claude", count: 3), record("cloud", "crowd")]).isEmpty,
                      "heard words fixed two ways are ambiguous")
        XCTAssertTrue(DictationLearningRule.learned(from: [record("like", "", count: 4, kind: .fillerRemoved)]).isEmpty)
    }

    func testMergingCountsPairsAndContradictsFixesYouKeptOrTookBack() {
        let fix = DictationEditPair(kind: .substituted, heard: "cloud", inserted: "cloud", meant: "Claude", before: "at", after: "nine")
        let edit = DictationEditResult(outcome: .edited, pairs: [fix], wordCount: 5, changedWordCount: 1)
        var records = TypingJournalDictationFix.merging(edit, into: [], at: 1)
        records = TypingJournalDictationFix.merging(edit, into: records, at: 2)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.count, 2)
        XCTAssertEqual(DictationLearningRule.learned(from: records).count, 1)

        // Hex applied it and you changed it back: never applied again.
        let undoneFix = DictationEditPair(kind: .substituted, heard: "cloud", inserted: "Claude", meant: "cloud")
        let reverted = TypingJournalDictationFix.merging(
            DictationEditResult(outcome: .edited, pairs: [undoneFix], wordCount: 4), into: records, at: 3
        )
        XCTAssertEqual(reverted.first?.contradictions, 1)
        XCTAssertTrue(DictationLearningRule.learned(from: reverted).isEmpty)

        // You corrected a dictation and left "cloud" alone in it.
        let kept = TypingJournalDictationFix.merging(
            DictationEditResult(outcome: .edited, wordCount: 6, keptHeard: [["the", "cloud", "is", "grey"]]),
            into: records, at: 4
        )
        XCTAssertEqual(kept.first?.contradictions, 1)
    }
}

@MainActor
final class DictationEditTrackerTests: XCTestCase {
    private var now: TimeInterval = 1_000
    private var results: [DictationEditResult] = []
    private var tracker: DictationEditTracker!

    override func setUp() async throws {
        results = []
        tracker = DictationEditTracker(now: { [unowned self] in self.now })
        tracker.onResult = { [unowned self] in self.results.append($0) }
    }

    private func context(_ before: String?, _ after: String? = "") -> DictationEditTracker.Context {
        DictationEditTracker.Context(before: before, after: after, hasText: !((before ?? "") + (after ?? "")).isEmpty)
    }

    func testOnlyConfirmedDictationsAddFrequencyWithoutSequences() throws {
        let name = "DictationWords-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = LearnedWordsStore(defaults: defaults)
        tracker.onKeptDictation = { store.recordDictation($0) }
        let text = "Heute Meeting, Meeting. test@example.com"
        for _ in 0..<2 {
            tracker.willInsert(heard: text, inserted: text, context: context(""))
            tracker.finish(context(text))
        }
        tracker.willInsert(heard: text, inserted: text, context: context(""))
        tracker.didUndo()
        tracker.finish(nil)
        tracker.willInsert(heard: nil, inserted: text, context: context(""))
        tracker.finish(context(text))
        let reopened = LearnedWordsStore(defaults: defaults)
        XCTAssertEqual(reopened.usage.frequency("meeting"), 2)
        XCTAssertEqual(reopened.usage.frequency("example"), 0)
        XCTAssertTrue(reopened.usage.followers(after: "heute").isEmpty)
    }

    func testDeletingAndDictatingAgainIsARedictation() {
        tracker.willInsert(heard: "meet at cloud nine", inserted: "Meet at cloud nine.", context: context(""))
        tracker.observe(context("Meet at cloud nine."), fromKeys: true)
        tracker.observe(context(""), fromKeys: true) // Hex's delete key emptied it
        now += 5
        tracker.willInsert(heard: "meet at claude nine", inserted: "Meet at Claude nine.", context: context(""))
        XCTAssertEqual(results.map(\.outcome), [.redictated])
        XCTAssertEqual(results.first?.pairs.map(\.meant), ["Claude"])
    }

    func testNothingIsReportedWhenTheDictationWasNeverSeen() {
        tracker.willInsert(heard: nil, inserted: "Meet at noon.", context: context(nil, nil))
        tracker.observe(context(nil, nil), fromKeys: false)
        now += 61
        tracker.tick { context(nil, nil) }
        tracker.finish(nil)
        XCTAssertTrue(results.isEmpty)
        XCTAssertFalse(tracker.isTracking)
    }
}

/// The journal side: storing dictation results, the learned fixes the app reads, switched-off
/// fixes, Delete, and what the keys learn from typing corrections.
@MainActor
final class TypingJournalLearningTests: XCTestCase {
    private var directory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var settings: TypingJournalSettings!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "TypingJournalLearningTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        settings = TypingJournalSettings(defaults: defaults)
        settings.isEnabled = true
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func fixResult() -> DictationEditResult {
        DictationEditResult(
            outcome: .edited,
            pairs: [DictationEditPair(kind: .substituted, heard: "cloud", inserted: "cloud", meant: "Claude")],
            wordCount: 5,
            changedWordCount: 1
        )
    }

    func testLearnedFixesReachTheAppAndCanBeSwitchedOffOrDeleted() async {
        let journal = TypingJournal(directory: directory, settings: settings)
        journal.recordDictation(fixResult())
        TypingJournal.waitForWrites()
        XCTAssertTrue(TypingJournal.storedDictationCorrections(settings: settings, directory: directory).isEmpty)
        journal.recordDictation(fixResult())
        journal.recordDictation(DictationEditResult(outcome: .kept, wordCount: 3))
        TypingJournal.waitForWrites()

        let expected = [DictationCorrection(heard: "cloud", meant: "Claude")]
        XCTAssertEqual(TypingJournal.storedDictationCorrections(settings: settings, directory: directory), expected)
        XCTAssertEqual(journal.dictationCorrections(), expected)
        let stored = TypingJournal.load(from: directory.appendingPathComponent(TypingJournal.fileName))
        XCTAssertEqual(stored.count(of: .edited), 2)
        XCTAssertEqual(stored.count(of: .kept), 1)

        let id = stored.learnedDictationFixes[0].id
        settings.disabledDictationFixes = [id]
        XCTAssertTrue(TypingJournal.storedDictationCorrections(settings: settings, directory: directory).isEmpty)
        settings.disabledDictationFixes = []

        settings.isEnabled = false
        XCTAssertTrue(TypingJournal.storedDictationCorrections(settings: settings, directory: directory).isEmpty, "off applies nothing")
        settings.isEnabled = true

        _ = await TypingJournal.delete(in: directory, settings: settings)
        XCTAssertTrue(TypingJournal.load(from: directory.appendingPathComponent(TypingJournal.fileName)).isEmpty)
        XCTAssertTrue(journal.dictationCorrections().isEmpty, "a journal still in memory forgets too")
        journal.save()
        TypingJournal.waitForWrites()
        XCTAssertTrue(TypingJournal.load(from: directory.appendingPathComponent(TypingJournal.fileName)).isEmpty,
                      "and never writes the old data back")
    }

    func testAJournalPicksUpWhatAnotherProcessWrote() {
        let keyboard = TypingJournal(directory: directory, settings: settings)
        let app = TypingJournal(directory: directory, settings: settings)
        keyboard.recordDictation(fixResult())
        keyboard.recordDictation(fixResult())
        app.record(.retyped, typed: "teh", final: "the")
        TypingJournal.waitForWrites()
        let stored = TypingJournal.load(from: directory.appendingPathComponent(TypingJournal.fileName))
        XCTAssertEqual(stored.dictationFixes.first?.count, 2, "the app's write keeps the keyboard's dictation fixes")
        XCTAssertEqual(stored.corrections.count, 1)
    }

    func testAJournalWrittenBeforeDictationLearningStillLoads() throws {
        let url = directory.appendingPathComponent(TypingJournal.fileName)
        try Data(#"{"keys":{"a":{"count":3,"dx":0.3,"dy":0}},"corrections":[{"kind":"picked","typed":"teh","final":"the","at":1}]}"#.utf8)
            .write(to: url)
        let snapshot = TypingJournal.load(from: url)
        XCTAssertEqual(snapshot.tapCount, 3)
        XCTAssertEqual(snapshot.corrections.count, 1)
        XCTAssertTrue(snapshot.dictationFixes.isEmpty)
    }

    func testTypingLearningNeedsTwoMatchingFixesAndTwoRejections() {
        func correction(_ kind: TypingJournalCorrection.Kind, _ typed: String, _ final: String) -> TypingJournalCorrection {
            TypingJournalCorrection(kind: kind, typed: typed, final: final, at: 0)
        }
        let learning = TypingLearning.derive(from: [
            correction(.retyped, "thw", "the"), correction(.picked, "Thw", "The"),
            correction(.retyped, "hel", "hello"), correction(.retyped, "hel", "hello"),
            correction(.retyped, "wrod", "word"),
            correction(.retyped, "form", "from"), correction(.retyped, "form", "from"), correction(.retyped, "form", "fork"),
            correction(.undone, "kid", "kit"), correction(.keptTyped, "kid", "kit"),
            correction(.undone, "Bob", "bpb"),
        ])
        XCTAssertEqual(learning.typos, ["thw": "the"], "completions, single fixes, and two-way typos aren't learned")
        XCTAssertEqual(learning.rejected, ["kit"])
    }

    /// TestFlight (build 142): Learn how I type listed "Sunda → Saturday" beside real fixes, a
    /// word erased for another. A word erased and retyped teaches only when it was a slip of the
    /// new one: a change of mind isn't recorded, and one a journal already holds isn't counted,
    /// listed or learned.
    func testAWordErasedForAnotherWordTeachesNothing() {
        let slips = [("Ciry", "City"), ("Diaxuss", "Discuss"), ("Im", "I'm"), ("i", "I"), ("teh", "the"),
                     ("thw", "the"), ("hexx", "hex"), ("bonjor", "bonjour"), ("ity", "city")]
        for (typed, final) in slips {
            XCTAssertTrue(TypingLearning.isSlip(typed: typed, final: final), "\(typed) → \(final)")
        }
        let changes = [("Sunda", "Saturday"), ("is", "this"), ("reqe", "request"), ("agent", "subagent"),
                       ("bat", "cat"), ("take", "talk"), ("a", "do")]
        for (typed, final) in changes {
            XCTAssertFalse(TypingLearning.isSlip(typed: typed, final: final), "\(typed) → \(final)")
        }
        XCTAssertTrue(TypingLearning.isSlip(typed: "tu", final: "zu", language: "de"), "t beside z on German's keys")
        XCTAssertFalse(TypingLearning.isSlip(typed: "tu", final: "zu"), "not on English's")

        let journal = TypingJournal(directory: directory, settings: settings)
        for (erased, word) in [("Sunda", "Saturday"), ("Ciry", "City")] {
            journal.willErase(word: erased)
            journal.didFinish(word: word)
        }
        XCTAssertEqual(journal.current.corrections.map { "\($0.typed) → \($0.final)" }, ["Ciry → City"])

        func correction(_ kind: TypingJournalCorrection.Kind, _ typed: String, _ final: String) -> TypingJournalCorrection {
            TypingJournalCorrection(kind: kind, typed: typed, final: final, at: 0)
        }
        let older = [correction(.retyped, "Sunda", "Saturday"), correction(.retyped, "Sunda", "Saturday"),
                     correction(.retyped, "Ciry", "City"), correction(.retyped, "Ciry", "City")]
        XCTAssertEqual(TypingLearning.derive(from: older).typos, ["ciry": "City"], "never applied")
        XCTAssertEqual(older.filter(\.teaches).count, 2, "never counted or listed")
        XCTAssertTrue(correction(.autocorrected, "Sunda", "Saturday").teaches, "only what you erased and retyped")
    }
}

/// Live preview: the live words as the recogniser sends them.
@MainActor
final class LiveDictationTests: XCTestCase {
    func testVolatileResultsReplaceTheTailAndFinalOnesSettle() {
        var words = LiveTranscriptAccumulator()
        words.apply("Hey", isFinal: false)
        XCTAssertEqual(words.apply("Hey, I am running", isFinal: false), LiveTranscript(settled: "", tentative: "Hey, I am running"))
        XCTAssertEqual(words.apply("Hey, I am running late.", isFinal: true), LiveTranscript(settled: "Hey, I am running late.", tentative: ""))
        let next = words.apply(" Can you", isFinal: false)
        XCTAssertEqual(next.tentative, "Can you")
        XCTAssertEqual(next.text, "Hey, I am running late. Can you", "one space between the settled words and the tail")
        words.apply(" Can you grab a table?", isFinal: true)
        XCTAssertEqual(words.transcript.settled, "Hey, I am running late. Can you grab a table?")
        XCTAssertTrue(words.transcript.tentative.isEmpty)
    }

    /// After a send the keyboard forgets Undo for the text that left the field, and Undo after
    /// the next dictation takes back only that one.
    @MainActor
    func testUndoAfterASendReachesOnlyTheNewDictation() throws {
        let field = FixtureTextTarget(text: "")
        let view = FullKeyboardView(model: KeyboardViewModel(), target: field)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: 262)
        view.layoutIfNeeded()
        func undo() -> UIButton? { visibleButton(in: view, labelled: "Undo dictation") }
        field.insertText("Earlier words.")
        view.didInsertDictation("Earlier words.", before: "", after: "")
        XCTAssertNotNil(undo())
        while field.hasText { field.deleteBackward() }
        view.hideUndo()
        XCTAssertNil(undo(), "nothing to undo: the text left with the send")
        field.insertText("Next words.")
        view.didInsertDictation("Next words.", before: "", after: "")
        try XCTUnwrap(undo()).sendActions(for: .touchUpInside)
        XCTAssertEqual(field.text, "")
    }

    private func visibleButton(in view: UIView, labelled label: String) -> UIButton? {
        for sub in view.subviews where !sub.isHidden && sub.alpha > 0 {
            if let button = sub as? UIButton, button.accessibilityLabel == label { return button }
            if let found = visibleButton(in: sub, labelled: label) { return found }
        }
        return nil
    }

    func testFreshInstallKeepsTheKeysUntilPreviewIsChosen() throws {
        let suite = "app.usetell.tests.live-dictation"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LiveDictationSettings(defaults: defaults)
        XCTAssertFalse(settings.showsPreview)
        settings.showsPreview = true
        XCTAssertTrue(LiveDictationSettings(defaults: defaults).showsPreview)
        settings.showsPreview = false
        XCTAssertFalse(settings.showsPreview)
        // An old build's stored "into field" preference migrates to the safe keyboard preview.
        defaults.set(true, forKey: LiveDictationSettings.typingKey)
        XCTAssertTrue(LiveDictationSettings(defaults: defaults).showsPreview)
        settings.showsPreview = false
        XCTAssertFalse(settings.showsPreview, "switching it off also forgets the old choice")
    }
}

/// Apple `.alternativeTranscriptions`: concise word/number differences, no case/space
/// duplicates, personal dictionary wins automatically, at most two chips stay.
final class DictationAlternativesTests: XCTestCase {
    func testExtractsRealWordAndNumberDifferences() {
        XCTAssertEqual(
            DictationAlternatives.extract(
                primary: "Ich gehe ins Studio.",
                alternatives: ["Ich gehe ins Studium."]
            ),
            [DictationAlternative(original: "Studio", replacement: "Studium")]
        )
        XCTAssertEqual(
            DictationAlternatives.extract(
                primary: "Das kostet 15,50 € heute.",
                alternatives: ["Das kostet 15,50 Euro heute."]
            ),
            [DictationAlternative(original: "15,50 €", replacement: "15,50 Euro")]
        )
        XCTAssertEqual(
            DictationAlternatives.extract(
                primary: "Grüße an Mauritz.",
                alternatives: ["Grüße an Moritz."]
            ),
            [DictationAlternative(original: "Mauritz", replacement: "Moritz")]
        )
    }

    func testIgnoresCaseWhitespaceAndPunctuationDuplicates() {
        XCTAssertEqual(
            DictationAlternatives.extract(
                primary: "Ich gehe ins Studio.",
                alternatives: [
                    "Ich gehe ins studio.",
                    "Ich gehe ins  Studio .",
                    "ICH GEHE INS STUDIO.",
                    "Ich gehe ins Studio",
                ]
            ),
            []
        )
        XCTAssertEqual(
            DictationAlternatives.extract(
                primary: "Das kostet 15,50 € heute.",
                alternatives: ["Das kostet 15,50€ heute."]
            ),
            []
        )
    }

    func testCapsAtTwoConciseAlternatives() {
        let alternatives = DictationAlternatives.extract(
            primary: "Moritz kommt am Montag mit 15,50 €.",
            alternatives: [
                "Mauritz kommt am Montag mit 15,50 €.",
                "Moritz kommt am Dienstag mit 15,50 €.",
                "Moritz kommt am Montag mit 15,50 Euro.",
            ]
        )
        XCTAssertEqual(alternatives.count, 2)
        XCTAssertEqual(alternatives.map(\.replacement), ["Mauritz", "Dienstag"])
    }

    func testPersonalDictionaryWinsAutomaticallyAndKeepsOtherRealAlternatives() {
        let resolution = DictationAlternatives.resolve(
            primary: "Der Termin mit Mauritz am Montag.",
            alternatives: [
                "Der Termin mit Moritz am Montag.",
                "Der Termin mit Mauritz am Dienstag.",
            ],
            dictionary: ["Moritz"]
        )
        XCTAssertEqual(resolution.text, "Der Termin mit Moritz am Montag.")
        XCTAssertEqual(
            resolution.alternatives,
            [DictationAlternative(original: "Montag", replacement: "Dienstag")],
            "the chosen dictionary winner is applied and not offered again"
        )
        XCTAssertEqual(
            DictationAlternatives.resolve(
                primary: "Der Termin mit Mauritz.",
                alternatives: ["Der Termin mit Moritz."],
                dictionary: ["Mauritz"]
            ).text,
            "Der Termin mit Mauritz.",
            "candidate #1 already matches the personal dictionary"
        )
    }

    func testPrepareDropsWordingThatNoLongerOccursUniquelyAndAdaptsCapitals() {
        XCTAssertEqual(
            DictationAlternatives.prepare(
                [DictationAlternative(original: "studio", replacement: "studium")],
                for: "Ich gehe ins Studio."
            ),
            [DictationAlternative(original: "Studio", replacement: "Studium")]
        )
        XCTAssertEqual(
            DictationAlternatives.prepare(
                [DictationAlternative(original: "Studio", replacement: "Studium")],
                for: "Studio und Studio."
            ),
            [],
            "a word repeated in the dictation is never guessed"
        )
        XCTAssertEqual(
            DictationAlternatives.prepare(
                [DictationAlternative(original: "Studio", replacement: "Studium")],
                for: "Ich gehe ins Studium."
            ),
            []
        )
    }
}
