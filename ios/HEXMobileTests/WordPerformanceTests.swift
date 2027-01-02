import Observation
import UIKit
import XCTest
@testable import Tell

@MainActor
final class WordPerformanceTests: DeviceStoreTestCase {
    func testWordRowsFollowEditsEvenAfterRepeatedReads() throws {
        let store = try makeCompanion(in: makeTempDir())
        store.glossary = TellGlossary(terms: ["Äpfel", "Zug"], aliases: ["apfel": "Äpfel"])
        let rows = store.words
        let changed = expectation(description: "An observed read of the same rows still tracks glossary edits")
        withObservationTracking {
            XCTAssertEqual(store.words, rows)
        } onChange: {
            changed.fulfill()
        }
        store.glossary.aliases["obst"] = "Äpfel"
        wait(for: [changed], timeout: 1)
        XCTAssertEqual(store.words, TellWordEntry.list(store.glossary))
        store.glossary.removeTerm("Äpfel")
        XCTAssertEqual(store.words, [TellWordEntry(written: "Zug", heard: [])])
        store.glossary = TellGlossary()
        XCTAssertTrue(store.words.isEmpty)
    }

    func testVocabularyOrderAndReplacementInBothLanguages() throws {
        let engine = try makeEngine()
        engine.loadLexiconEntries([("System", "System")])
        engine.setVocabulary(["Open Source", "SOURCE Code", "Straße", "Café"])
        engine.setPartner(.german, available: ["en_US", "de_DE"], checker: AutocorrectEngineTests.StubChecker())
        let partner = try XCTUnwrap(engine.partner)
        for language in [engine, partner] {
            XCTAssertEqual(language.vocabularyTerm(for: "source"), "Source")
            XCTAssertTrue(language.isVocabularySpelling("SOURCE"))
            XCTAssertFalse(language.isVocabularySpelling("source"))
            XCTAssertNil(language.vocabularyTerm(for: "system"))
            XCTAssertEqual(language.vocabularyTerm(for: "STRASSE"), "Straße")
            XCTAssertEqual(language.vocabularyTerm(for: "Cafe\u{301}"), "Café")
        }
        engine.setVocabulary(["New York"])
        engine.loadLexiconEntries([("First", "First"), ("Last", "Last")])
        for language in [engine, partner] {
            XCTAssertEqual(language.vocabularyTerm(for: "york"), "York")
            XCTAssertNil(language.vocabularyTerm(for: "source"))
            XCTAssertFalse(language.isVocabularySpelling("Code"))
            XCTAssertTrue(language.ownWords.contains("Last"))
        }
        engine.setVocabulary([])
        XCTAssertNil(partner.vocabularyTerm(for: "York"))
    }

    private func makeEngine() throws -> AutocorrectEngine {
        let engine = AutocorrectEngine(checker: AutocorrectEngineTests.StubChecker(),
                                       learnedWords: LearnedWordsStore(defaults: try makeDefaults()))
        engine.setLanguage(.english, available: ["en_US"])
        return engine
    }

    /// The Words tab checks emptiness twice, enumerates rows and checks emptiness in the footer.
    func testWordTabReads() throws {
        let store = try makeCompanion(in: makeTempDir())
        let terms = (0..<500).map { "Projekt \(($0 * 137) % 500)" }
        let glossary = TellGlossary(terms: terms, aliases: ["projekt null": "Projekt 0"])
        let expected = TellWordEntry.list(glossary)
        for _ in 0..<6 {
            store.glossary = glossary
            let start = ContinuousClock.now
            let empty = store.words.isEmpty
            let showHint = store.words.isEmpty
            let rows = Array(store.words.enumerated())
            let showFooter = !store.words.isEmpty
            print("WordTab \(start.duration(to: .now))")
            let warm = ContinuousClock.now
            let reread = Array(store.words.enumerated())
            print("WordReread \(warm.duration(to: .now))")
            XCTAssertEqual(reread.map(\.element), expected)
            XCTAssertFalse(empty || showHint || !showFooter)
            XCTAssertEqual(rows.map(\.element), expected)
        }
    }

    /// One suggestion pass per prefix and the final space, with the keyboard's 100-term limit.
    func testSuggestionsAndSpace() throws {
        let engine = try makeEngine()
        engine.setVocabulary((0..<99).map { "Projekt \($0)" } + ["GitHub"])
        let prefixes = ["g", "gi", "git", "gith", "githu", "github"]
        for _ in 0..<6 {
            let start = ContinuousClock.now
            let suggestions = prefixes.map {
                engine.suggestions(beforeInput: $0, field: .text, autocorrectionType: .default).map(\.replacement)
            }
            let fix = engine.replacementOnSpace(beforeInput: "github", field: .text, autocorrectionType: .default)
            print("WordSuggestions \(start.duration(to: .now))")
            XCTAssertEqual(suggestions.compactMap(\.first), prefixes)
            XCTAssertEqual(suggestions[1].dropFirst().first, "go")
            XCTAssertEqual(suggestions[4].dropFirst().first, "GitHub")
            XCTAssertEqual(fix?.replacement, "GitHub")
        }
    }

    func testCoalescedSwipeToInsertedWord() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        for _ in 0..<6 {
            let target = FixtureTextTarget()
            let engine = FullKeyboardEngine(target: target, autocorrect: try makeEngine())
            engine.width = 390
            engine.configureForField()
            let swipe = SwipeTyping(engine: engine, model: model)
            let points = SwipePath.through("tired", keys: engine.swipeKeys, step: 3)
            let r = try XCTUnwrap(engine.swipeKeys.centres["r"])
            let first = try XCTUnwrap(points.first)
            let last = try XCTUnwrap(points.last)
            engine.touchBegan(id: 1, at: first)
            swipe.began(id: 1, at: first, time: 0)
            let start = ContinuousClock.now
            var time = 0.0
            for i in 1..<(points.count - 1) {
                // The pause distinguishes the r from a straight pass over it in "tied".
                time += hypot(points[i].x - r.x, points[i].y - r.y) < 1 ? 0.16 : 1.0 / 240
                if i.isMultiple(of: 4) {
                    _ = swipe.moved(id: 1, to: points[i], time: time)
                } else {
                    swipe.recordCoalesced(id: 1, point: points[i], time: time)
                }
            }
            let sampled = ContinuousClock.now
            swipe.ended(id: 1, at: last, time: time + 1.0 / 240)
            print("WordSwipe \(points.count) points \(start.duration(to: sampled)) total \(start.duration(to: .now))")
            XCTAssertEqual(target.text.lowercased(), "tired")
        }
    }
}
