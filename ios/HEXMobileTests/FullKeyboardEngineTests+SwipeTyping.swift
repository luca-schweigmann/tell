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

    #if DEBUG
    func testDelayedProxyRefreshesSuggestionsOnlyWhenItCatchesUp() throws {
        let field = StaleField()
        let (_, plane) = try swipeKeyboard(target: field)
        field.stale = ""
        tap(.character("t"), on: plane)
        let stale = plane.engine.suggestionPasses
        field.stale = nil
        plane.engine.textDidChange()
        XCTAssertEqual(plane.engine.suggestionPasses, stale + 1)
        plane.engine.textDidChange()
        XCTAssertEqual(plane.engine.suggestionPasses, stale + 1)
        field.documentIdentifier = UUID()
        plane.engine.textDidChange()
        XCTAssertEqual(plane.engine.suggestionPasses, stale + 2)
    }
    #endif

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

    /// Mid-word, a tiny downward thumb wobble (10 pt) off row 2 into the space-bar gap stays the
    /// letter tapped; a deliberate slide (20+ pt) onto the space bar still retargets to space.
    func testMidWordRowTwoShortSlideStaysLetterWhileDeliberateSlideTypesSpace() throws {
        let (field, plane) = try swipeKeyboard()
        tap(.character("c"), on: plane, id: 1)
        tap(.character("a"), on: plane, id: 2)
        XCTAssertTrue(plane.engine.isMidTappedWord)

        let b = try XCTUnwrap(plane.engine.layout.key(.character("b")))
        let start = CGPoint(x: b.frame.midX, y: b.frame.maxY - 3)
        let wobble = CGPoint(x: start.x, y: start.y + 10)
        XCTAssertEqual(plane.engine.layout.hitTest(wobble)?.kind, .space)
        plane.began(id: 3, sample: sample(start))
        plane.moved(id: 3, sample: sample(wobble))
        XCTAssertEqual(plane.engine.touches[3]?.key.kind, .character("b"), "10 pt mid-word wobble must stay 'b'")
        plane.ended(id: 3, sample: sample(wobble))
        XCTAssertEqual(field.text, "cab")

        let space = try XCTUnwrap(plane.engine.layout.key(.space))
        let deliberate = CGPoint(x: start.x, y: space.frame.minY + 10)
        plane.began(id: 4, sample: sample(start))
        plane.moved(id: 4, sample: sample(deliberate))
        XCTAssertEqual(plane.engine.touches[4]?.key.kind, .space, "deliberate downward slide still types space")
        plane.ended(id: 4, sample: sample(deliberate))
        XCTAssertEqual(field.text, "cab ")
    }

    /// Mid-word, a 1.5x-pitch drag does not promote into a swipe at all, and a quick 1.75x-pitch
    /// two-key rollover still rescues back to its starting letter instead of injecting a word.
    func testMidWordSwipeRolloverThresholdAndMicroRollRescue() throws {
        let (field, plane) = try swipeKeyboard()
        tap(.character("r"), on: plane, id: 1)
        tap(.character("e"), on: plane, id: 2)

        let a = try XCTUnwrap(plane.engine.layout.key(.character("a")))
        let pitch = plane.engine.layout.swipePitch
        let start = CGPoint(x: a.frame.midX, y: a.frame.midY)
        let midRoll = CGPoint(x: start.x + pitch * 1.5, y: start.y)
        plane.began(id: 3, sample: TypingLogTouchSample(point: start, timestamp: 1.0))
        plane.moved(id: 3, sample: TypingLogTouchSample(point: midRoll, timestamp: 1.04))
        XCTAssertFalse(plane.swipe?.isSwiping == true, "1.5x pitch mid-word must stay below 1.65x promotion threshold")
        plane.ended(id: 3, sample: TypingLogTouchSample(point: midRoll, timestamp: 1.06))
        XCTAssertEqual(field.text, "rea")

        // Push just past 1.65x (1.75x) across two keys in 90 ms: micro-roll rescues back to 'i'.
        let iKey = try XCTUnwrap(plane.engine.layout.key(.character("i")))
        let oKey = try XCTUnwrap(plane.engine.layout.key(.character("o")))
        let iStart = CGPoint(x: iKey.hitFrame.minX + 2, y: iKey.frame.midY)
        let iEnd = CGPoint(x: iStart.x + pitch * 1.75, y: oKey.frame.midY)
        XCTAssertEqual(plane.engine.layout.hitTest(iEnd)?.kind, .character("o"))
        plane.began(id: 4, sample: TypingLogTouchSample(point: iStart, timestamp: 2.0))
        plane.moved(id: 4, sample: TypingLogTouchSample(point: CGPoint(x: iStart.x + pitch * 0.9, y: iStart.y), timestamp: 2.04))
        plane.moved(id: 4, sample: TypingLogTouchSample(point: iEnd, timestamp: 2.08))
        XCTAssertTrue(plane.swipe?.isSwiping == true, "1.75x pitch crosses 1.65x promotion threshold")
        plane.ended(id: 4, sample: TypingLogTouchSample(point: iEnd, timestamp: 2.09))
        XCTAssertEqual(field.text, "reai", "fast 2-key mid-word roll past 1.65x must rescue to starting letter")
    }

    /// Lowercase mid-sentence English swipes penalise rare strongly capitalised proper nouns
    /// (e.g. 'lakers', en.names share 95) so close common words ('lots') win instead of hijacking.
    func testLowercaseMidSentenceSwipePrefersCommonWordOverStrongProperNoun() throws {
        let (field, plane) = try swipeKeyboard("we have")
        field.autocapitalizationType = .sentences
        plane.engine.refreshAutoCapitalization()
        XCTAssertFalse(plane.engine.isUppercase)
        XCTAssertFalse(plane.engine.swipeStartsSentence)
        let swipe = try XCTUnwrap(plane.swipe)
        let close = [
            SwipeDecoder.Candidate(text: "lakers", cost: 10.0),
            SwipeDecoder.Candidate(text: "lots", cost: 11.5),
        ]
        XCTAssertEqual(swipe.ranked(close), ["lots", "lakers"])

        // When the user explicitly shifts, the proper noun keeps its unpenalised rank.
        tap(.shift, on: plane, id: 10)
        XCTAssertTrue(plane.engine.isUppercase)
        XCTAssertEqual(swipe.ranked(close), ["lakers", "lots"])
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
