import UIKit
import XCTest
@testable import Tell

extension FullKeyboardEngineTests {
    func testASpaceAfterTheCursorMovedIsTyped() {
        type("prett")
        engine.acceptSuggestion(suggestion("pretty"))
        target.adjustTextPosition(byCharacterOffset: -7)
        engine.textDidChange()
        tap(.space)
        XCTAssertEqual(target.text, " pretty ")

        let field = FixtureTextTarget()
        field.autocapitalizationType = UITextAutocapitalizationType.none
        let keys = FullKeyboardEngine(target: field, autocorrect: AutocorrectEngine(learnedWords: LearnedWordsStore(defaults: defaults)))
        keys.width = 393
        keys.configureForField()
        let p = keys.layout.key(.character("p"))!.frame
        keys.touchBegan(id: 1, at: CGPoint(x: p.midX, y: p.midY))
        keys.touchEnded(id: 1, at: CGPoint(x: p.midX, y: p.midY))
        keys.acceptSuggestion(suggestion("pretty"))
        keys.textDidChange()
        let space = keys.layout.key(.space)!.frame
        keys.touchBegan(id: 2, at: CGPoint(x: space.midX, y: space.midY))
        keys.touchEnded(id: 2, at: CGPoint(x: space.midX, y: space.midY))
        XCTAssertEqual(field.text, "pretty ", "a host that reports the keys' own edit leaves it swallowed")
    }

    func testAnAutocorrectionMidSentenceHoldsItsSpaceAndDeleteStillOffersTheRevert() {
        type("see  ok")
        target.adjustTextPosition(byCharacterOffset: -3)
        engine.textDidChange()
        type("teh ")
        XCTAssertEqual(target.text, "see the ok")
        XCTAssertNotEqual(engine.suggestions.first?.kind, .revert, "not before delete, as after a typed space")
        tap(.delete)
        XCTAssertEqual(target.text, "see the ok", "delete takes the held space")
        XCTAssertEqual(engine.suggestions.first?.kind, .revert)
        engine.acceptSuggestion(engine.suggestions[0])
        XCTAssertEqual(target.text, "see teh ok", "the strip puts back what was typed")
        tap(.space)
        XCTAssertEqual(target.text, "see teh ok", "space keeps it, with no second space")
    }

    /// X and TestFlight: "when you type the word of an emoji it suggests and replaces that word
    /// (smile → 😊), similar to iOS". The strip's emoji tapped while the word is typed takes the
    /// word's place, with a space as any suggestion; after the space it goes after the word, as
    /// before. Delete then takes the space and the strip offers the word back, as after an
    /// autocorrection. Learn how I type learns nothing from it.
    func testAnEmojiTappedForTheWordBeingTypedTakesItsPlaceAndDeleteOffersTheWordBack() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = TypingJournalSettings(defaults: defaults)
        settings.isEnabled = true
        let journal = TypingJournal(directory: directory, settings: settings)
        engine.journal = journal
        let smile = KeyboardSuggestion(displayText: "😊", replacement: "😊", kind: .emoji)
        let pizza = KeyboardSuggestion(displayText: "🍕", replacement: "🍕", kind: .emoji)

        type("we smile")
        engine.acceptSuggestion(smile)
        XCTAssertEqual(target.text, "we 😊 ", "in the word's place, with its space")
        XCTAssertNotEqual(engine.suggestions.first?.kind, .revert, "not before delete, as after an autocorrection")
        tap(.delete)
        XCTAssertEqual(target.text, "we 😊", "delete takes the space")
        XCTAssertEqual(engine.suggestions.first, suggestion("smile", .revert), "and the strip offers the word back")
        engine.acceptSuggestion(engine.suggestions[0])
        XCTAssertEqual(target.text, "we smile")

        type(" pizza ")
        engine.acceptSuggestion(pizza)
        XCTAssertEqual(target.text, "we smile pizza 🍕 ", "after the space, after the word")
        XCTAssertTrue(journal.current.corrections.isEmpty, "no typing fix: \(journal.current.corrections)")
    }

    func testADictationMidSentenceAddsNoSecondSpace() {
        XCTAssertEqual(TranscriptFormatter.insertionText(for: "black", beforeContext: "the quick ", afterContext: " fox"), "black")
        XCTAssertEqual(TranscriptFormatter.insertionText(for: "black", beforeContext: "the quick", afterContext: " fox"), " black")
        XCTAssertEqual(TranscriptFormatter.insertionText(for: "black", beforeContext: "the quick ", afterContext: ". Then"), "black")
    }

    // MARK: - Haptics in every layout
}
