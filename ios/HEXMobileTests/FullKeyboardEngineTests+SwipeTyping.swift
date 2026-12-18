import UIKit
import XCTest
@testable import Tell

extension FullKeyboardEngineTests {
    /// TestFlight (build 56): "Swipe keyboard doesn't handle next word capitalization
    /// correctly. Also forgets to add a space sometimes. For example try swiping 'this is a
    /// test'. Example: This Isa test." In a field that capitalises sentences, swiping "this"
    /// and "is", then tapping "a" (or sliding on it a little, or a little too far and back),
    /// then swiping "test" types "This is a test"; after a full stop the next swipe starts the
    /// sentence with a capital.
    func testThisIsATestSwipedWithASingleLetterBetween() throws {
        for step in ["tap", "small slide", "slide out and back"] {
            let (field, plane) = try swipeKeyboard()
            field.autocapitalizationType = .sentences
            plane.engine.refreshAutoCapitalization()
            swipe("this", on: plane)
            swipe("is", on: plane)
            let key = try XCTUnwrap(plane.engine.layout.key(.character("a")))
            let a = CGPoint(x: key.frame.midX, y: key.frame.midY)
            switch step {
            case "tap":
                tap(.character("a"), on: plane)
            case "small slide":
                swipe(points: [a, CGPoint(x: a.x + 4, y: a.y), CGPoint(x: a.x + 8, y: a.y + 2)], on: plane)
            default:
                // Past the swipe threshold (a key's pitch), so it is read as a swipe.
                let far = plane.engine.layout.swipePitch * 1.3
                let out = stride(from: 0, through: far, by: 3).map { CGPoint(x: a.x + $0, y: a.y) }
                swipe(points: out + out.reversed().dropFirst(), on: plane)
            }
            swipe("test", on: plane)
            XCTAssertEqual(field.text, "This is a test", step)
        }

        let (field, plane) = try swipeKeyboard()
        field.autocapitalizationType = .sentences
        plane.engine.refreshAutoCapitalization()
        for word in ["this", "is"] { swipe(word, on: plane) }
        tap(.character("a"), on: plane)
        swipe("test", on: plane)
        tap(.layerSwitch(.numbers), on: plane)
        tap(.character("."), on: plane)
        tap(.layerSwitch(.letters), on: plane)
        swipe("it", on: plane)
        swipe("works", on: plane)
        XCTAssertEqual(field.text, "This is a test. It works")

        // A word a swipe back to its first key can mean ("lol" on l) still reads as itself.
        XCTAssertTrue(SwipeTyping.word("lol", startsAndEndsWith: "l"))
        XCTAssertFalse(SwipeTyping.word("as", startsAndEndsWith: "a"))
    }

    /// A host whose proxy lags `insertText` sends `textDidChange` while still
    /// reporting the text from before it, nothing, or an empty string: word boundaries and
    /// casing read what Hex typed, so the space and the lowercase stay right.
    func testALaggingHostKeepsThePendingSpaceAndAddsNoStrayCapital() throws {
        for lag in LaggingField.Lag.allCases {
            let field = LaggingField()
            field.lag = lag
            let (_, plane) = try swipeKeyboard(target: field)
            field.autocapitalizationType = .sentences
            plane.engine.refreshAutoCapitalization()
            swipe("this", on: plane)
            plane.engine.textDidChange()
            swipe("is", on: plane)
            plane.engine.textDidChange()
            tap(.character("a"), on: plane)
            swipe("test", on: plane)
            XCTAssertEqual(field.text, "This is a test", "\(lag)")
        }
    }

    /// Text changed elsewhere, or a cursor move, is not Hex's echo: it still takes the
    /// swipe's pending space, and casing reads where the cursor now is.
    func testAChangeFromElsewhereOrACursorMoveDropsThePendingSpace() throws {
        for change in ["host edit", "cursor move"] {
            let (field, plane) = try swipeKeyboard()
            field.autocapitalizationType = .sentences
            plane.engine.refreshAutoCapitalization()
            swipe("hello", on: plane)
            XCTAssertEqual(field.text, "Hello")
            if change == "host edit" {
                field.insertText("x")
            } else {
                field.adjustTextPosition(byCharacterOffset: -field.cursorIndex)
            }
            plane.engine.textDidChange()
            XCTAssertEqual(plane.engine.isUppercase, change == "cursor move", "a cursor at the field's start")
            tap(.character("w"), on: plane)
            XCTAssertEqual(field.text, change == "host edit" ? "Helloxw" : "WHello", change)
        }
    }

    /// An autocorrection on space, with a host that still reports the text from before it: the
    /// next swipe reads the corrected text, so it adds no second space.
    func testAnAutocorrectionOnSpaceBehindAHostThenASwipeAddsNoSecondSpace() throws {
        let field = StaleField()
        let (_, plane) = try swipeKeyboard(target: field)
        for letter in "teh" { tap(.character(String(letter)), on: plane) }
        tap(.space, on: plane)
        XCTAssertEqual(field.text, "the ", "autocorrected on space")
        field.stale = "teh"
        plane.engine.textDidChange()
        swipe("world", on: plane)
        XCTAssertEqual(field.text, "the world", "no second space")
    }

    /// A field cleared from somewhere else (a send) takes the swipe's pending space with it:
    /// the next tap starts an empty field, capital and all.
    func testAFieldClearedAfterASwipeTakesThePendingSpaceWithIt() throws {
        let (field, plane) = try swipeKeyboard()
        field.autocapitalizationType = .sentences
        plane.engine.refreshAutoCapitalization()
        swipe("hello", on: plane)
        XCTAssertEqual(field.text, "Hello")
        while !field.text.isEmpty { field.deleteBackward() }
        plane.engine.textDidChange()
        XCTAssertTrue(plane.engine.isUppercase, "an empty field starts a sentence")
        tap(.character("a"), on: plane)
        XCTAssertEqual(field.text, "A", "no space and a capital")
    }

    /// A delete right after a pick, with a host still reporting the word before it: the held
    /// space goes, not a letter.
    func testADeleteAfterAPickBehindAHostTakesTheHeldSpaceNotALetter() throws {
        let field = StaleField(text: "teh world")
        let (_, plane) = try swipeKeyboard(target: field)
        field.adjustTextPosition(byCharacterOffset: -6)
        plane.engine.textDidChange()
        let pick = try XCTUnwrap(plane.engine.suggestions.first { $0.replacement == "the" })
        plane.engine.acceptSuggestion(pick)
        XCTAssertEqual(field.text, "the world")
        field.stale = ""
        tap(.delete, on: plane)
        XCTAssertEqual(field.text, "the world", "the held space goes, not a letter")
    }

    /// Another of the swipe's readings picked from the strip, with a host still reporting the
    /// old word: the new word keeps its pending space.
    func testAPickedSwipeReadingBehindAHostKeepsItsPendingSpace() throws {
        let field = StaleField()
        let (_, plane) = try swipeKeyboard(target: field)
        let key = try XCTUnwrap(plane.engine.layout.key(.character("h")))
        plane.engine.touchBegan(id: 91, at: CGPoint(x: key.frame.midX, y: key.frame.midY))
        plane.engine.beginSwipe(touchID: 91)
        plane.engine.endSwipe(typing: ["hello", "hullo"], points: 12, decodeTime: 0.001)
        XCTAssertEqual(field.text, "hello")
        field.stale = "hello"
        let reading = try XCTUnwrap(plane.engine.suggestions.first { $0.replacement == "hullo" })
        plane.engine.acceptSuggestion(reading)
        XCTAssertEqual(field.text, "hullo")
        plane.engine.textDidChange()
        tap(.character("a"), on: plane)
        XCTAssertEqual(field.text, "hullo a")
    }

    /// Auto-capitalization off: no sentence-start capital on a swiped word, as on Apple's
    /// keyboard with it off; shift still gives one.
    func testAutoCapitalizationOffLeavesASwipedWordLowercase() throws {
        let (sentence, keys) = try swipeKeyboard("Great.")
        sentence.autocapitalizationType = .sentences
        keys.engine.autoCapitalizes = false
        swipe("thanks", on: keys)
        XCTAssertEqual(sentence.text, "Great. thanks", "the space the swipe adds starts no sentence")
        tap(.shift, on: keys)
        swipe("hello", on: keys)
        XCTAssertEqual(sentence.text, "Great. thanks Hello", "shift still capitalises")
    }

    /// A quick two-key roll over adjacent letters is not a swipe: it types the letter it began
    /// on rather than a rare reading, while a common two-key word still swipes.
    func testAShortMicroRollTypesItsStartingLetter() throws {
        for (from, to) in [("j", "k"), ("r", "e")] {
            let (field, plane) = try swipeKeyboard()
            let first = plane.engine.layout.key(.character(from))!
            let second = plane.engine.layout.key(.character(to))!
            let start = CGPoint(x: first.frame.midX, y: first.frame.midY)
            let direction: CGFloat = second.frame.midX >= first.frame.midX ? 1 : -1
            let end = CGPoint(x: second.frame.midX + direction * 2, y: second.frame.midY)
            let steps = 12
            let points = (0...steps).map { index -> CGPoint in
                let t = CGFloat(index) / CGFloat(steps)
                return CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            }
            swipe(points: points, on: plane)
            XCTAssertEqual(field.text, from, "a micro-roll is the key it landed on")
        }
    }
}

/// A host whose proxy keeps reporting `stale` until it is cleared, as one that has not caught
/// up to the keys' last insert yet.
@MainActor
private final class StaleField: FixtureTextTarget {
    var stale: String?

    override var documentContextBeforeInput: String? {
        stale ?? super.documentContextBeforeInput
    }
}
