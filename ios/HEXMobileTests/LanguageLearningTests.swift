import UIKit
import XCTest
@testable import Tell

/// What the keys and dictation learn is one shared list and learning, tagged with the language
/// it was typed or dictated in.
@MainActor
final class LanguageLearningTests: XCTestCase {
    private var directory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var settings: TypingJournalSettings!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("language-learning-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "LanguageLearningTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        settings = TypingJournalSettings(defaults: defaults)
        settings.isEnabled = true
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func fix(_ heard: String, _ meant: String) -> DictationEditResult {
        DictationEditResult(
            outcome: .edited,
            pairs: [DictationEditPair(kind: .substituted, heard: heard, inserted: heard, meant: meant)],
            wordCount: 5,
            changedWordCount: 1
        )
    }

    func testWordPairsAndKeepsSurviveRelaunchButNeverErasure() async throws {
        let first = LearnedWordsStore(defaults: defaults)
        first.recordExplicitKeep("xy")
        first.recordUsage("Abend", after: "Heute")
        XCTAssertFalse(first.contains("xy"))
        let reopened = LearnedWordsStore(defaults: defaults)
        reopened.recordExplicitKeep("xy")
        reopened.recordUsage("abend", after: "heute")
        XCTAssertTrue(reopened.contains("xy"))
        XCTAssertEqual(reopened.usage.frequency("abend"), 2)
        XCTAssertEqual(reopened.usage.followers(after: "heute"), ["abend": 2])
        let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: reopened)
        ac.suppressAndKeep("stale")
        _ = await TypingJournal.delete(in: directory, settings: settings)
        reopened.recordUsage("neu", after: nil)
        ac.refreshLearnedWordsIfErased(force: true)
        XCTAssertTrue(ac.suppressedInSession.isEmpty)
        XCTAssertTrue(first.words.isEmpty)
        XCTAssertEqual(first.usage.frequency("abend"), 0)
        first.recordExplicitKeep("xy")
        let erased = LearnedWordsStore(defaults: defaults)
        XCTAssertTrue(erased.words.isEmpty)
        XCTAssertEqual(erased.usage.frequency("neu"), 1)
        XCTAssertTrue(erased.usage.followers(after: "heute").isEmpty)
    }

    func testBoundedBucketsKeepFrequentPairsUnderPressure() {
        let store = LearnedWordsStore(defaults: defaults)
        for _ in 0..<4 { store.recordUsage("morgen", after: "guten") }
        for a in "abcdefghij" {
            for b in "abcdefghij" { store.recordUsage("wort" + String([a, b]), after: "guten") }
        }
        store.recordUsage(String(repeating: "x", count: 41), after: "guten")
        store.recordUsage("x123", after: "guten")
        let reloaded = LearnedWordsStore(defaults: defaults)
        let row = reloaded.usage.followers(after: "guten")
        XCTAssertEqual(row.count, PersonalLanguage.pairsPerBucket)
        XCTAssertEqual(row["morgen"], 4)
        XCTAssertNil(row["x123"])
        let keys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(PersonalLanguage.prefix) }
        XCTAssertLessThanOrEqual(keys.count, PersonalLanguage.bucketCount)
        for key in keys {
            XCTAssertLessThanOrEqual(defaults.data(forKey: key)?.count ?? Int.max, PersonalLanguage.bytesPerBucket)
        }
    }

    func testNewWordsAndPairsHaveTimeToRepeatInFullBuckets() {
        let store = LearnedWordsStore(defaults: defaults)
        // Equal adjacent letters contribute zero to the bucket hash.
        for a in "bcdefg" {
            for b in "abcdefgh" {
                let word = "wort" + String([a, a, b, b])
                for _ in 0..<2 { store.recordUsage(word, after: "vor") }
            }
        }
        store.recordUsage("wortaaaa", after: "vor")
        let reopened = LearnedWordsStore(defaults: defaults)
        reopened.recordUsage("wortzzzz", after: "vor")
        reopened.recordUsage("wortyyyy", after: "vor")
        reopened.recordUsage("wortaaaa", after: "vor")
        XCTAssertEqual(reopened.usage.frequency("wortaaaa"), 2)
        XCTAssertEqual(reopened.usage.followers(after: "vor")["wortaaaa"], 2)
    }

    func testPrivacyGatesAlsoBlockExplicitKeepsAndAnAlreadyOpenJournal() {
        let store = LearnedWordsStore(defaults: defaults)
        let target = FixtureTextTarget()
        let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: store)
        let engine = FullKeyboardEngine(target: target, autocorrect: ac)
        let journal = TypingJournal(directory: directory, settings: settings)
        engine.journal = journal
        engine.configureForField()
        func blocked(_ word: String) {
            XCTAssertNil(engine.learning)
            for _ in 0...1 { ac.suppressAndKeep(word) }
            XCTAssertTrue(ac.suppressedInSession.contains(word))
            XCTAssertFalse(store.contains(word))
        }
        target.isSecureTextEntry = true
        blocked("sicher")
        target.isSecureTextEntry = false
        target.textContentType = .password
        blocked("passwort")
        target.textContentType = nil
        settings.incognito = true
        blocked("privat")
        journal.record(.retyped, typed: "stumm", final: "stimme")
        journal.recordDictation(fix("rot", "blau"))
        store.recordUsage("privat", after: "bleibt")
        settings.incognito = false
        settings.isEnabled = false
        blocked("aus")
        store.recordUsage("aus", after: nil)
        settings.isEnabled = true
        XCTAssertNotNil(engine.learning)
        XCTAssertTrue(journal.current.isEmpty)
        XCTAssertEqual(store.usage.frequency("aus"), 0)
        XCTAssertTrue(store.usage.followers(after: "bleibt").isEmpty)
        XCTAssertTrue(defaults.dictionaryRepresentation().keys.filter(LearnedWordsStore.isScopedKey).isEmpty)
    }

    func testPersonalLetterMassNeedsARepeatAndIsScopedToItsContext() throws {
        let store = LearnedWordsStore(defaults: defaults)
        let target = FixtureTextTarget(text: "heute a")
        let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: store)
        let engine = FullKeyboardEngine(target: target, autocorrect: ac)
        engine.journal = TypingJournal(directory: nil, settings: settings)
        engine.configureForField()
        let model = try XCTUnwrap(TypingDecoderModel.bundled("de"))
        let index = Int(try XCTUnwrap(model.codes["b"]))
        let base = try XCTUnwrap(engine.continuationMass(model))
        store.recordUsage("abend", after: "heute")
        XCTAssertEqual(engine.continuationMass(model), base)
        store.recordUsage("abend", after: "heute")
        XCTAssertGreaterThan(try XCTUnwrap(engine.continuationMass(model))[index], base[index])
        target.isSecureTextEntry = true
        XCTAssertEqual(engine.continuationMass(model), base)
        target.isSecureTextEntry = false
        target.insertText(" morgen a")
        XCTAssertEqual(engine.continuationMass(model), base)
    }

    func testTypingFixesAndRejectionsAreTaggedAndShared() {
        let journal = TypingJournal(directory: directory, settings: settings)

        journal.record(.retyped, typed: "wrod", final: "word", language: "en")
        journal.record(.retyped, typed: "wrod", final: "word", language: "en")
        journal.record(.retyped, typed: "bonjor", final: "bonjour", language: "fr")
        journal.record(.retyped, typed: "bonjor", final: "bonjour", language: "fr")
        journal.record(.retyped, typed: "tihs", final: "this")
        journal.record(.retyped, typed: "tihs", final: "this")
        journal.record(.undone, typed: "form", final: "from", language: "en")
        journal.record(.keptTyped, typed: "form", final: "from", language: "en")
        journal.record(.undone, typed: "chatte", final: "chat", language: "fr")
        journal.record(.keptTyped, typed: "chatte", final: "chat", language: "fr")
        journal.record(.undone, typed: "adn", final: "and")
        journal.record(.keptTyped, typed: "adn", final: "and")
        TypingJournal.waitForWrites()

        let stored = TypingJournal.load(from: directory.appendingPathComponent(TypingJournal.fileName))
        XCTAssertEqual(stored.corrections.first?.language, "en")
        XCTAssertEqual(
            stored.corrections.map(\.language).compactMap { $0 },
            ["en", "en", "fr", "fr", "en", "en", "fr", "fr"]
        )

        let blended = journal.typingLearning
        XCTAssertEqual(blended.typos.keys.sorted(), ["bonjor", "tihs", "wrod"])
        XCTAssertEqual(blended.rejected, ["and", "chat", "from"])
    }

    func testDictationFixesAreTaggedAndApplyInEveryLanguage() {
        let journal = TypingJournal(directory: directory, settings: settings)

        journal.recordDictation(fix("cloud", "Claude"), language: "en-US")
        journal.recordDictation(fix("cloud", "Claude"), language: "en-US")
        journal.recordDictation(fix("merci", "Merci!"), language: "fr-FR")
        journal.recordDictation(fix("merci", "Merci!"), language: "fr-FR")
        journal.recordDictation(fix("tihs", "this"))
        journal.recordDictation(fix("tihs", "this"))
        TypingJournal.waitForWrites()

        let stored = TypingJournal.load(from: directory.appendingPathComponent(TypingJournal.fileName))
        XCTAssertEqual(stored.dictationFixes.map(\.language), ["en", "fr", nil], "a region counts as its language")
        XCTAssertEqual(Set(journal.dictationCorrections().map(\.heard)), ["cloud", "merci", "tihs"])
        XCTAssertEqual(
            Set(TypingJournal.storedDictationCorrections(settings: settings, directory: directory).map(\.heard)),
            ["cloud", "merci", "tihs"]
        )
    }

    func testDeleteErasesEveryLanguagesWords() async {
        let shared = LearnedWordsStore(defaults: defaults)
        shared.learn("teh")
        // Lists of their own an earlier build kept for a language.
        for key in ["keyboard.learnedWords.en", "keyboard.learnedWords.fr"] {
            defaults.set(Data(#"["bonjour"]"#.utf8), forKey: key)
        }

        _ = await TypingJournal.delete(in: directory, settings: settings)

        XCTAssertTrue(shared.words.isEmpty)
        XCTAssertTrue(
            defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("keyboard.learnedWords") }.isEmpty,
            "the shared list and every language's are erased"
        )
    }

    func testLearnedWordsContainsIsInMemoryUntilRefreshed() {
        var clock: TimeInterval = 1_000
        let store = LearnedWordsStore(defaults: defaults, now: { clock })
        store.learn("teh")
        clock = 1_050
        settings.erasedAt = 1_040

        XCTAssertTrue(store.contains("teh"), "contains must stay a pure in-memory set lookup")
        XCTAssertTrue(store.containsExact("teh"))

        store.refreshIfErased()
        XCTAssertFalse(store.contains("teh"), "an explicit refresh drops the erased list")
        XCTAssertFalse(store.containsExact("teh"))
    }

    func testLearnedWordsRefreshIsThrottledWithInjectedClock() {
        var clock: TimeInterval = 1_000
        let store = LearnedWordsStore(defaults: defaults, now: { clock })
        store.learn("the")
        clock = 1_001
        settings.erasedAt = 1_000.5

        store.refreshIfErased()
        XCTAssertTrue(store.contains("the"), "no App Group read before the check interval elapsed")

        clock = 1_002.1
        store.refreshIfErased()
        XCTAssertFalse(store.contains("the"), "after the interval the erased list is dropped")
    }

    func testSharedGroupDefaultsIsOneHandle() {
        XCTAssertNotNil(FullKeyboardSettings.sharedGroupDefaults)
        XCTAssertTrue(FullKeyboardSettings.sharedGroupDefaults === FullKeyboardSettings.sharedGroupDefaults)
    }

    func testAJournalWrittenBeforeLanguagesStillLoads() throws {
        let url = directory.appendingPathComponent(TypingJournal.fileName)
        try Data(#"{"keys":{},"corrections":[{"kind":"picked","typed":"teh","final":"the","at":1}],"dictationFixes":[{"kind":"substituted","heard":"cloud","inserted":"cloud","meant":"Claude","count":2,"contradictions":0,"lastAt":1}]}"#.utf8)
            .write(to: url)

        let snapshot = TypingJournal.load(from: url)
        XCTAssertEqual(snapshot.corrections.count, 1)
        XCTAssertNil(snapshot.corrections.first?.language)
        XCTAssertNil(snapshot.dictationFixes.first?.language)

        XCTAssertEqual(
            TypingJournal.storedDictationCorrections(settings: settings, directory: directory),
            [DictationCorrection(heard: "cloud", meant: "Claude")]
        )
        XCTAssertEqual(TypingJournal(directory: directory, settings: settings).typingLearning.typos, [:])
    }
}
