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

    func testLearnedFixesReachTheAppAndCanBeSwitchedOffOrDeleted() {
        let journal = TypingJournal(directory: directory, settings: settings)
        journal.recordDictation(fixResult())
        XCTAssertTrue(TypingJournal.storedDictationCorrections(settings: settings, directory: directory).isEmpty)
        journal.recordDictation(fixResult())
        journal.recordDictation(DictationEditResult(outcome: .kept, wordCount: 3))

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

        TypingJournal.delete(in: directory, settings: settings)
        XCTAssertTrue(TypingJournal.load(from: directory.appendingPathComponent(TypingJournal.fileName)).isEmpty)
        XCTAssertTrue(journal.dictationCorrections().isEmpty, "a journal still in memory forgets too")
        journal.save()
        XCTAssertTrue(TypingJournal.load(from: directory.appendingPathComponent(TypingJournal.fileName)).isEmpty,
                      "and never writes the old data back")
    }

    func testAJournalPicksUpWhatAnotherProcessWrote() {
        let keyboard = TypingJournal(directory: directory, settings: settings)
        let app = TypingJournal(directory: directory, settings: settings)
        keyboard.recordDictation(fixResult())
        keyboard.recordDictation(fixResult())
        app.record(.retyped, typed: "teh", final: "the")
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

/// A host that reports only the end of the text before the cursor, as UIKit does for a long
/// field (often the last 150–400 characters, and at line breaks).
@MainActor
private final class TruncatedContextField: FixtureTextTarget {
    let limit: Int

    init(limit: Int, text: String = "") {
        self.limit = limit
        super.init(text: text)
    }

    override var documentContextBeforeInput: String? {
        guard let before = super.documentContextBeforeInput else { return nil }
        return before.count > limit ? String(before.suffix(limit)) : before
    }
}

/// A host whose context can briefly be unreadable while a keyboard transition runs.
@MainActor
private final class RecoveringContextField: FixtureTextTarget {
    var readable = true

    override var documentContextBeforeInput: String? {
        readable ? super.documentContextBeforeInput : nil
    }
}

/// Show what I say and Type as I speak: the live words as the recogniser sends them, and the
/// field kept exactly as it would be without them.
@MainActor
final class LiveDictationTests: XCTestCase {
    func testLongDictationWithTruncatedContextKeepsFollowingAndTakesBackEverything() throws {
        let field = TruncatedContextField(limit: 200)
        let typing = try XCTUnwrap(LiveFieldTyping(target: field))
        let first = String(repeating: "Alpha beta gamma delta. ", count: 24)
        XCTAssertGreaterThan(first.count, 500)
        typing.show(first)
        XCTAssertEqual(field.text, first)
        XCTAssertFalse(typing.stopped)
        let revised = String(first.prefix(250)) + String(repeating: "Omega sigma tau. ", count: 20)
        typing.show(revised)
        XCTAssertFalse(typing.stopped, "a host showing only the tail must not stop the live words")
        XCTAssertEqual(field.text, revised)
        XCTAssertTrue(typing.takeBack(), "the whole long dictation is taken back, not left to be doubled")
        XCTAssertEqual(field.text, "")
    }

    func testHandOverAfterLongDictationReplacesLiveWordsExactlyOnce() throws {
        let field = TruncatedContextField(limit: 200)
        let live = LiveDictationText()
        let typing = KeyboardLiveTyping(target: field)
        typing.attach(live)
        live.begin(showsPreview: false, typesIntoField: true)
        let spoken = String(repeating: "Alpha beta gamma delta. ", count: 24)
        live.update(LiveTranscript(settled: spoken, tentative: ""))
        XCTAssertGreaterThan(field.text.count, 500)
        let context = try XCTUnwrap(typing.handOver())
        XCTAssertEqual(field.text, "", "the live words are all taken back")
        let final = "The final dictation goes in once."
        let insertion = TranscriptFormatter.insertionText(
            for: final, beforeContext: context.before, afterContext: context.after
        )
        field.insertText(insertion)
        XCTAssertEqual(field.text, final)
        live.end()
        XCTAssertEqual(field.text, final, "ending the live text after hand-over changes nothing")
    }

    func testLiveTextEndingBeforeHandOverStillLeavesOnlyTheFinalText() throws {
        let field = TruncatedContextField(limit: 200)
        let live = LiveDictationText()
        let typing = KeyboardLiveTyping(target: field)
        typing.attach(live)
        live.begin(showsPreview: false, typesIntoField: true)
        live.update(LiveTranscript(settled: String(repeating: "Alpha beta gamma delta. ", count: 24), tentative: ""))
        XCTAssertGreaterThan(field.text.count, 500)
        live.end()
        XCTAssertEqual(field.text, "", "cancel takes back the live words even from a truncated host")
        XCTAssertNil(typing.handOver(), "no live words remain to hand over")
        let insertion = TranscriptFormatter.insertionText(
            for: "Final once.", beforeContext: field.documentContextBeforeInput, afterContext: field.documentContextAfterInput
        )
        field.insertText(insertion)
        XCTAssertEqual(field.text, "Final once.")
    }

    func testLeftoverWordsFromAHiddenKeyboardAreTakenBackWhenHostReportsOnlyTheTail() throws {
        let field = TruncatedContextField(limit: 200)
        let typed = " " + String(repeating: "words left by the hidden keyboard. ", count: 15)
        XCTAssertGreaterThan(typed.count, 500)
        field.insertText("Note: " + typed)
        let resumed = try XCTUnwrap(LiveFieldTyping(resuming: typed, in: field))
        XCTAssertTrue(resumed.takeBack())
        XCTAssertEqual(field.text, "Note: ")
    }

    func testHandOverRetriesWordsWhenTheContextWasBrieflyUnreadable() throws {
        let field = RecoveringContextField(text: "")
        let live = LiveDictationText()
        let typing = KeyboardLiveTyping(target: field)
        typing.attach(live)
        live.begin(showsPreview: false, typesIntoField: true)
        live.update(LiveTranscript(settled: "See you at ten.", tentative: ""))
        XCTAssertEqual(field.text, "See you at ten.")
        field.readable = false
        live.end()
        XCTAssertEqual(field.text, "See you at ten.", "unreadable context can't be taken back yet")
        field.readable = true
        let context = try XCTUnwrap(typing.handOver(), "the words are still taken back once readable")
        XCTAssertEqual(field.text, "")
        let insertion = TranscriptFormatter.insertionText(
            for: "See you at ten.", beforeContext: context.before, afterContext: context.after
        )
        field.insertText(insertion)
        XCTAssertEqual(field.text, "See you at ten.", "the final text goes in once, not twice")
    }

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

    func testAFieldTheAppEmptiedWithTheWordsInItWasSent() throws {
        let field = FixtureTextTarget(text: "")
        var typing = try XCTUnwrap(LiveFieldTyping(target: field))
        for message in ["See you at ten", "Bring the slides", "And the notes"] {
            typing.show(message)
            XCTAssertEqual(field.text, message)
            XCTAssertFalse(typing.wasSent)
            while field.hasText { field.deleteBackward() }
            XCTAssertTrue(typing.wasSent, "the app emptied the field: a send")
            typing.show(message + " please")
            XCTAssertEqual(field.text, "", "the sent dictation types nothing more")
            typing = try XCTUnwrap(LiveFieldTyping(target: field), "the fresh dictation")
            XCTAssertEqual(typing.base, "")
        }
        typing.show("Thanks")
        XCTAssertEqual(field.text, "Thanks", "typed from its first word")
        XCTAssertTrue(typing.takeBack())
        XCTAssertEqual(field.text, "", "✓'s text goes into the empty field, the sent words nowhere")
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
        XCTAssertFalse(settings.typesIntoField)
        settings.showsPreview = true
        XCTAssertTrue(LiveDictationSettings(defaults: defaults).showsPreview)
        settings.showsPreview = false
        XCTAssertFalse(settings.wantsLiveWords)
        // Live typing into the host field is permanently off; setting it writes false.
        settings.typesIntoField = true
        XCTAssertFalse(settings.typesIntoField)
        XCTAssertFalse(LiveDictationSettings(defaults: defaults).wantsLiveWords)
        // An old build's stored "into field" preference migrates to the safe keyboard preview.
        defaults.set(true, forKey: LiveDictationSettings.typingKey)
        XCTAssertFalse(settings.typesIntoField)
        XCTAssertTrue(settings.legacyTypesIntoField)
        XCTAssertTrue(LiveDictationSettings(defaults: defaults).wantsLiveWords)
        XCTAssertEqual(settings.liveWords(translating: false, fieldTakesTyping: true).typesIntoField, false)
    }

    func testTypesTheWordsRevisesOnlyTheTailAndHandsTheFieldBack() throws {
        let field = FixtureTextTarget(text: "Running 10 min late,")
        let typing = try XCTUnwrap(LiveFieldTyping(target: field))
        typing.show("I am running")
        XCTAssertEqual(field.text, "Running 10 min late, I am running", "a space before the words, as a dictation gets")
        typing.show("I am running about 730.")
        typing.show("I am running about 7.30. Can")
        XCTAssertEqual(field.text, "Running 10 min late, I am running about 7.30. Can")
        XCTAssertEqual(typing.typed, " I am running about 7.30. Can")
        XCTAssertTrue(typing.takeBack())
        XCTAssertEqual(field.text, "Running 10 min late,", "the dictation's own text goes in as without Type as I speak")
        XCTAssertEqual(typing.base, "Running 10 min late,")
    }

    func testStopsAndLeavesTheFieldOnceItNoLongerEndsWithTheWords() throws {
        let field = FixtureTextTarget(text: "")
        let typing = try XCTUnwrap(LiveFieldTyping(target: field))
        typing.show("See you at")
        field.insertText("!")
        typing.show("See you at ten")
        XCTAssertTrue(typing.stopped)
        XCTAssertEqual(field.text, "See you at!")
        XCTAssertFalse(typing.takeBack(), "never deletes what someone else typed")
        XCTAssertEqual(field.text, "See you at!")

        let moved = FixtureTextTarget(text: "Hi ")
        let second = try XCTUnwrap(LiveFieldTyping(target: moved))
        second.show("there")
        moved.adjustTextPosition(byCharacterOffset: -2)
        XCTAssertFalse(second.takeBack(), "the cursor moved: the words stay")
        XCTAssertEqual(moved.text, "Hi there")
    }

    func testWordsLeftByAHiddenKeyboardAreReplacedOnlyWhereTheFieldStillEndsWithThem() throws {
        let field = FixtureTextTarget(text: "Note: Hey, I'm running")
        let resumed = try XCTUnwrap(LiveFieldTyping(resuming: " Hey, I'm running", in: field))
        XCTAssertEqual(resumed.base, "Note:")
        XCTAssertTrue(resumed.takeBack())
        XCTAssertEqual(field.text, "Note:", "the held text then goes in as if they were never typed")

        XCTAssertNil(LiveFieldTyping(resuming: " Hey, I'm running", in: FixtureTextTarget(text: "Hey, I'm running late")))
        let quoted = FixtureTextTarget(text: "I\u{2019}m late")
        XCTAssertNotNil(LiveFieldTyping(resuming: "I'm late", in: quoted), "a host's smart apostrophe is still the word typed")
    }

    func testAHostThatReportsNothingIsNeverRevised() throws {
        let field = LaggingField(text: "Hello")
        field.lag = .nothing
        XCTAssertNil(LiveFieldTyping(target: field), "a field with text whose app reports none can't be checked")

        let empty = LaggingField(text: "")
        empty.lag = .nothing
        let typing = try XCTUnwrap(LiveFieldTyping(target: empty))
        typing.show("One")
        typing.show("One two")
        XCTAssertTrue(typing.stopped)
        XCTAssertEqual(empty.text, "One", "stops instead of deleting what it can't see")
    }

    func testNeverTypesInPrivateFieldsOrOverASelection() {
        XCTAssertFalse(LiveFieldTyping.mayType(secure: true, content: nil, selected: nil))
        XCTAssertFalse(LiveFieldTyping.mayType(secure: nil, content: .password, selected: nil))
        XCTAssertFalse(LiveFieldTyping.mayType(secure: nil, content: .oneTimeCode, selected: nil))
        XCTAssertFalse(LiveFieldTyping.mayType(secure: nil, content: nil, selected: "late"))
        XCTAssertTrue(LiveFieldTyping.mayType(secure: false, content: .emailAddress, selected: ""))
    }

    /// Build 35: live words never type into the host field; an old "into field" preference
    /// migrates to the keyboard preview, including in restricted fields.
    func testIntoFieldNeverTypesIntoTheFieldAndMigratesToKeyboardPreview() throws {
        let suite = "LiveWordsFallbackTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LiveDictationSettings(defaults: defaults)
        func words(preview: Bool, legacyTyping: Bool, translating: Bool = false, field: Bool = true) -> [Bool] {
            settings.showsPreview = preview
            defaults.set(legacyTyping, forKey: LiveDictationSettings.typingKey)
            let words = settings.liveWords(translating: translating, fieldTakesTyping: field)
            return [words.showsPreview, words.typesIntoField]
        }
        XCTAssertEqual(words(preview: false, legacyTyping: true), [true, false], "old Into field now shows safely in the keyboard preview")
        XCTAssertEqual(words(preview: false, legacyTyping: true, translating: true), [true, false], "translation shows in the keyboard preview, never in the field")
        XCTAssertEqual(words(preview: false, legacyTyping: true, field: false), [true, false], "a restricted field still never receives live words")
        XCTAssertFalse(settings.typesIntoField, "live typing is permanently off even if an old default is true")
        XCTAssertEqual(words(preview: true, legacyTyping: false, translating: true), [true, false], "Explicit preview")
        XCTAssertEqual(words(preview: false, legacyTyping: false, translating: true, field: false), [false, false], "Off")
        XCTAssertEqual(words(preview: true, legacyTyping: true), [true, false], "both of 1.0.4's switches: preview only, never into field")
        XCTAssertEqual(words(preview: true, legacyTyping: true, translating: true), [true, false])

        XCTAssertTrue(LiveFieldTyping.types(in: FixtureTextTarget(text: "Running late")))
        let password = FixtureTextTarget(text: "")
        password.isSecureTextEntry = true
        XCTAssertFalse(LiveFieldTyping.types(in: password))
        let code = FixtureTextTarget(text: "")
        code.textContentType = .oneTimeCode
        XCTAssertFalse(LiveFieldTyping.types(in: code))
        let selection = FixtureTextTarget(text: "Running late")
        selection.selectedText = "late"
        XCTAssertFalse(LiveFieldTyping.types(in: selection))
        let silent = LaggingField(text: "Hello")
        silent.lag = .nothing
        XCTAssertFalse(LiveFieldTyping.types(in: silent), "a host that reports no text")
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
