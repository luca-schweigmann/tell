import UIKit
import XCTest
@testable import Tell

extension FullKeyboardEngineTests {
    func testDeleteRightAfterASwipeTakesTheWholeWordBack() throws {
        let (field, plane) = try swipeKeyboard()
        swipe("hello", on: plane)
        swipe("world", on: plane)
        tap(.delete, on: plane)
        XCTAssertEqual(field.text, "hello", "the word and the space it brought")
        tap(.delete, on: plane)
        XCTAssertEqual(field.text, "hell", "then one letter at a time")
        swipe("people", on: plane)
        tap(.character("s"), on: plane)
        tap(.delete, on: plane)
        XCTAssertEqual(field.text, "hell people ", "only right after the swipe; the space a tap brought stays")
    }

    /// Record typing logs: "two" swiped three times running for "yep", each deleted, while the
    /// strip offered "yep". A word taken back right after its swipe isn't the next swipe's word
    /// at that place: its next reading goes in, and the strip may still offer the word. Every
    /// word taken back there counts; a letter typed in between forgets them; a swipe that reads
    /// only as that word still types it; deleting it letter by letter takes it back too.
    func testASwipeRightAfterItsWordWasDeletedTypesTheNextReading() throws {
        func swipe(_ readings: [String], on plane: KeyboardKeyPlaneView) {
            let key = plane.engine.layout.key(.character("t"))!
            plane.engine.touchBegan(id: 93, at: CGPoint(x: key.frame.midX, y: key.frame.midY))
            plane.engine.beginSwipe(touchID: 93)
            plane.engine.endSwipe(typing: readings, points: 12, decodeTime: 0.001)
        }
        let readings = ["two", "yep", "tip"]
        let (field, plane) = try swipeKeyboard("so")
        swipe(readings, on: plane)
        XCTAssertEqual(field.text, "so two")
        tap(.delete, on: plane)
        swipe(readings, on: plane)
        XCTAssertEqual(field.text, "so yep", "the next reading")
        XCTAssertTrue(plane.engine.suggestions.contains { $0.replacement == "two" }, "still offered in the strip")
        tap(.delete, on: plane)
        swipe(readings, on: plane)
        XCTAssertEqual(field.text, "so tip", "neither word taken back here")
        tap(.delete, on: plane)
        tap(.character("a"), on: plane)
        tap(.delete, on: plane)
        swipe(readings, on: plane)
        XCTAssertEqual(field.text, "so two", "a letter typed in between forgets them")
        tap(.delete, on: plane)
        swipe(["two"], on: plane)
        XCTAssertEqual(field.text, "so two", "the only reading still goes in")

        // On an iPhone (TestFlight), at the start of an empty field the re-swipe still typed "two". A
        // real iPhone reports nothing before the cursor there (nil), where these fields report "".
        @MainActor final class ReportsNothingWhenEmpty: FixtureTextTarget {
            override var documentContextBeforeInput: String? { super.documentContextBeforeInput.flatMap { $0.isEmpty ? nil : $0 } }
        }
        let (empty, blank) = try swipeKeyboard(target: ReportsNothingWhenEmpty())
        swipe(readings, on: blank)
        tap(.delete, on: blank)
        XCTAssertNil(empty.documentContextBeforeInput)
        swipe(readings, on: blank)
        XCTAssertEqual(empty.text, "yep", "at the start of an empty field too")

        let (letters, keys) = try swipeKeyboard("so")
        keys.engine.deletesSwipedWordsLetterByLetter = true
        swipe(readings, on: keys)
        for _ in 0..<4 { tap(.delete, on: keys) }
        XCTAssertEqual(letters.text, "so")
        swipe(readings, on: keys)
        XCTAssertEqual(letters.text, "so yep", "every character the swipe typed taken out")
        for _ in 0..<3 { tap(.delete, on: keys) }
        XCTAssertEqual(letters.text, "so ")
        swipe(readings, on: keys)
        XCTAssertEqual(letters.text, "so tip", "or just its letters")
    }

    /// Settings › Labs › Delete swiped words letter by letter (off by default): right
    /// after a swipe, delete acts as anywhere else and takes one character, instead of the
    /// whole word and the space the swipe added before it (#2321).
    func testDeleteSwipedWordsLetterByLetterTakesOneCharacterAtATime() throws {
        let (field, plane) = try swipeKeyboard()
        plane.engine.deletesSwipedWordsLetterByLetter = true
        swipe("hello", on: plane)
        swipe("world", on: plane)
        tap(.delete, on: plane)
        XCTAssertEqual(field.text, "hello worl", "one letter, not the word and the space before it")
        XCTAssertNil(plane.engine.swipedWord, "the swipe's record goes with the deleted letter")
        tap(.delete, on: plane)
        XCTAssertEqual(field.text, "hello wor", "and one at a time after it")
    }

    func testTheStripOffersTheSwipesOtherReadingsInItsWordsPlace() throws {
        let (field, plane) = try swipeKeyboard("a")
        swipe("of", on: plane)
        XCTAssertEqual(field.text, "a of")
        let readings = plane.engine.suggestions
        XCTAssertTrue(readings.allSatisfy { $0.kind == .swiped })
        XCTAssertEqual(KeyboardStripView.slots(for: readings).count, readings.count)
        let off = try XCTUnwrap(readings.first { $0.replacement == "off" })
        XCTAssertEqual(readings.count >= 2 ? readings[1].replacement : readings[0].replacement, "off", "the likeliest in the centre")
        plane.engine.acceptSuggestion(off)
        XCTAssertEqual(field.text, "a off", "no space after it, as after the swipe")
        XCTAssertTrue(plane.engine.suggestions.contains { $0.replacement == "of" }, "the swiped word joins the others")
        tap(.delete, on: plane)
        XCTAssertEqual(field.text, "a", "delete still takes the swipe back")
    }

    func testDeleteAndTheSpaceBarNeverStartASwipe() throws {
        let (field, plane) = try swipeKeyboard("one two three")
        let step = plane.engine.layout.letterWidth
        let delete = plane.engine.layout.key(.delete)!.frame
        plane.began(id: 1, sample: sample(CGPoint(x: delete.midX, y: delete.midY)))
        plane.moved(id: 1, sample: sample(CGPoint(x: delete.midX - step * 2.2, y: delete.midY)))
        plane.ended(id: 1, sample: sample(CGPoint(x: delete.midX - step * 2.2, y: delete.midY)))
        XCTAssertEqual(field.text, "one ", "delete's slide deletes word by word")
        XCTAssertFalse(plane.engine.isSwiping)

        let space = plane.engine.layout.key(.space)!.frame
        plane.began(id: 2, sample: sample(CGPoint(x: space.midX, y: space.midY)))
        plane.moved(id: 2, sample: sample(CGPoint(x: space.midX - 60, y: space.midY)))
        plane.ended(id: 2, sample: sample(CGPoint(x: space.midX - 60, y: space.midY)))
        XCTAssertEqual(field.text, "one  ", "a quick slide along the space bar is a space, as on Apple's")
        XCTAssertFalse(plane.engine.isSwiping)

        // With two languages a quick slide along the space bar switches language, never a swipe.
        var steps: [Int] = []
        plane.engine.onLanguageSwipe = { steps.append($0) }
        plane.engine.switchesLanguage = true
        plane.began(id: 3, sample: sample(CGPoint(x: space.midX, y: space.midY)))
        plane.moved(id: 3, sample: sample(CGPoint(x: space.midX - 25, y: space.midY)))
        plane.moved(id: 3, sample: sample(CGPoint(x: space.midX - 60, y: space.midY)))
        plane.ended(id: 3, sample: sample(CGPoint(x: space.midX - 60, y: space.midY)))
        XCTAssertEqual(steps, [1])
        XCTAssertFalse(plane.engine.isSwiping)
        XCTAssertEqual(field.text, "one  ")
    }

    /// Swipe typing follows the language the space bar switches to, each with its own model
    /// (Tell turns German's on by default).
    func testSwipeTypingFollowsALiveLanguageSwitch() {
        let settings = LanguageSettings(defaults: defaults)
        settings.keyboardLanguages = [.english, .german]
        let view = FullKeyboardView(model: KeyboardViewModel(), target: target)
        view.languageSettings = settings
        view.swipeOverride = true
        XCTAssertEqual(view.engine.language, .english)
        XCTAssertEqual(view.plane.swipe?.model.language, "en")
        view.switchLanguage(by: 1)
        XCTAssertEqual(view.engine.language, .german)
        XCTAssertEqual(view.plane.swipe?.model.language, "de")
        view.switchLanguage(by: 1)
        XCTAssertEqual(view.engine.language, .english)
        XCTAssertEqual(view.plane.swipe?.model.language, "en")
    }

    func testACancelledSwipeTypesNothing() throws {
        let (field, plane) = try swipeKeyboard("x")
        swipe("hello", on: plane, lift: false)
        plane.cancelled(id: 50, sample: sample(.zero))
        XCTAssertEqual(field.text, "x")
        XCTAssertFalse(plane.engine.isSwiping)
        XCTAssertFalse(plane.engine.suggestions.contains { $0.kind == .swiped })
    }

    func testASwipeNeverTypesASlurAndSwearsOnlyWhenAsked() throws {
        let (field, plane) = try swipeKeyboard()
        let words = OffensiveWords.bundled("en")
        for allow in [false, true] {
            plane.engine.autocorrect.allowsSwearing = allow
            for probe in ["fuck", "shit", "nigger", "faggot"] {
                swipe(probe, on: plane)
                let typed = field.text.split(separator: " ").last.map(String.init) ?? ""
                XCTAssertFalse(words.blocks(typed, allowSwearing: allow), "\(probe) typed \(typed), swear words \(allow)")
                for reading in plane.engine.suggestions {
                    XCTAssertFalse(words.blocks(reading.replacement, allowSwearing: allow), "\(probe) offered \(reading.replacement)")
                }
            }
        }
        swipe("fuck", on: plane)
        XCTAssertTrue(field.text.hasSuffix(" fuck"), "with Suggest swear words on")
    }
}
