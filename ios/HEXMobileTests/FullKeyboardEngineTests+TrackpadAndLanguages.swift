import UIKit
import XCTest
@testable import Tell

extension FullKeyboardEngineTests {
    func testSpacebarTrackpadMovesCaretWithoutInsertingSpace() {
        type("helo")
        var steps = 0
        engine.onSelectionStep = { steps += 1 }
        let spaceStart = point(.space)
        engine.touchBegan(id: 1, at: spaceStart)
        // Held still, then dragged left by 16 pt (-2 chars: before "lo"). A slide before the
        // hold is a space tap, never the trackpad (testSlidingSpaceNeverStartsTheTrackpad).
        engine.holdSpace(forTouch: 1)
        XCTAssertTrue(engine.isTrackpadActive)
        engine.touchMoved(id: 1, to: CGPoint(x: spaceStart.x - 16, y: spaceStart.y))
        engine.touchEnded(id: 1, at: CGPoint(x: spaceStart.x - 16, y: spaceStart.y))
        XCTAssertFalse(engine.isTrackpadActive)
        XCTAssertEqual(target.cursorIndex, 2)
        XCTAssertEqual(steps, 1)
        tap(.character("l"))
        XCTAssertEqual(target.text, "hello")
    }

    /// The proxy moves the cursor in UTF-16 units: a 👍🏽 is four of them, so moving by
    /// characters stalled three steps inside one. Each character's own width counts too.
    func testTheTrackpadMovesOverAnEmojiInOneStep() {
        var state = TrackpadCursor.State(before: "ab👍🏽cd", after: "", wrapWidth: 300, lineHeight: 20, width: { $0 == "👍🏽" ? 20 : 10 })
        XCTAssertEqual(state.move(by: CGVector(dx: -25, dy: 0), at: 0), -2, "back over d and c")
        XCTAssertEqual(state.move(by: CGVector(dx: -10, dy: 0), at: 0), -4, "and the emoji at once")
    }

    /// With two or more languages a quick swipe along the space bar switches language (to the
    /// left the next, to the right the one before) and types nothing; a slip shorter than a
    /// swipe is still a space; a hold, then a slide, moves the cursor. With one language a
    /// quick slide is a space too, as on Apple's (TestFlight build 56: "missing the space
    /// key", where a tap that drifted 10 pt started the trackpad and typed nothing).
    func testASpaceBarSwipeSwitchesLanguageAndAHoldThenSlideMovesTheCursor() {
        var steps: [Int] = []
        engine.onLanguageSwipe = { steps.append($0) }
        engine.switchesLanguage = true
        type("hi")
        let start = point(.space)
        func slide(_ id: Int, by dx: CGFloat) {
            engine.touchBegan(id: id, at: start)
            now += 0.05
            engine.touchMoved(id: id, to: CGPoint(x: start.x + dx / 2, y: start.y))
            engine.touchMoved(id: id, to: CGPoint(x: start.x + dx, y: start.y))
            engine.touchEnded(id: id, at: CGPoint(x: start.x + dx, y: start.y))
            now += 0.5
        }

        slide(1, by: -40)
        XCTAssertEqual(steps, [1])
        slide(2, by: 32)
        XCTAssertEqual(steps, [1, -1])
        XCTAssertEqual(target.text, "hi", "a swipe types nothing")

        slide(3, by: 20)
        XCTAssertEqual(target.text, "hi ", "a short slip is a space")
        XCTAssertEqual(steps, [1, -1])

        // Held (the plane view's `trackpadHoldDelay` timer), then slid: the cursor moves.
        engine.touchBegan(id: 4, at: start)
        engine.holdSpace(forTouch: 4)
        XCTAssertTrue(engine.isTrackpadActive, "held first: the cursor slides")
        // Back over " i" and a little more, at the text's own scale.
        let back = FullKeyboardEngine.trackpadWidth(" ") + FullKeyboardEngine.trackpadWidth("i") + 1
        engine.touchMoved(id: 4, to: CGPoint(x: start.x - back, y: start.y))
        engine.touchEnded(id: 4, at: CGPoint(x: start.x - back, y: start.y))
        XCTAssertEqual(steps, [1, -1])
        XCTAssertEqual(target.cursorIndex, 1)

        // A short drift does not latch the trackpad. The lift sample can complete the swipe.
        engine.touchBegan(id: 6, at: start)
        engine.touchMoved(id: 6, to: CGPoint(x: start.x - 15, y: start.y))
        engine.holdSpace(forTouch: 6)
        XCTAssertFalse(engine.isTrackpadActive)
        engine.touchEnded(id: 6, at: CGPoint(x: start.x - 40, y: start.y))
        XCTAssertEqual(steps, [1, -1, 1])

        engine.switchesLanguage = false
        let spaces = target.text.filter { $0 == " " }.count
        for (id, dx) in [(5, CGFloat(12)), (7, -24), (8, 40)] {
            engine.touchBegan(id: id, at: start)
            now += 0.05
            engine.touchMoved(id: id, to: CGPoint(x: start.x + dx, y: start.y))
            XCTAssertFalse(engine.isTrackpadActive, "one language: a quick slide is still a tap")
            engine.touchEnded(id: id, at: CGPoint(x: start.x + dx, y: start.y))
            now += 1
        }
        XCTAssertEqual(target.text.filter { $0 == " " }.count, spaces + 3, "each typed a space")
        XCTAssertEqual(steps, [1, -1, 1])
    }

    /// The TestFlight request (build 56): English on QWERTZ. The keys, Spatial autocorrect's
    /// centres, a held key's accents and the touch decoder all read the QWERTZ keys.
    func testEnglishOnQWERTZTypesOnItsOwnKeys() throws {
        engine.width = 402
        engine.letterLayout = .qwertz
        let z = try XCTUnwrap(engine.layout.key(.character("z")))
        let y = try XCTUnwrap(engine.layout.key(.character("y")))
        XCTAssertEqual(z.row, 0)
        XCTAssertEqual(y.row, 2)
        type("zany yak ")
        XCTAssertEqual(target.text, "zany yak ")
        let keys = try XCTUnwrap(engine.autocorrect.decoderKeys)
        XCTAssertEqual(keys.centres["z"], CGPoint(x: z.frame.midX, y: z.frame.midY))
        XCTAssertEqual(keys.centres["y"], CGPoint(x: y.frame.midX, y: y.frame.midY))
        XCTAssertEqual(engine.swipeKeys, keys, "swipes read the same keys")
        XCTAssertEqual(engine.autocorrect.layoutLetters, .qwertz)

        engine.touchBegan(id: 7, at: CGPoint(x: y.frame.midX, y: y.frame.midY))
        XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 7))
        XCTAssertEqual(engine.activeAccentMenu?.selectedOption, "y", "the key's own, where Apple's callout puts it")
        XCTAssertEqual(Set(engine.activeAccentMenu?.options ?? []), ["y", "ý", "ŷ", "ÿ"], "English's holds")
        engine.touchCancelled(id: 7)

        engine.letterLayout = nil
        XCTAssertEqual(engine.layout.letters, .qwerty, "nil: English's own")
        XCTAssertEqual(engine.layout.key(.character("z"))?.row, 2)
    }

    func testPopupsCoverOnlyTheirOwnBarAreaAndAccentsStayModal() throws {
        let view = FullKeyboardView(model: KeyboardViewModel(), target: target)
        view.languageOverride = .german
        view.hexPlacementOverride = .stripTrailing
        view.engine.showsKeyPopups = true
        view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
        view.layoutIfNeeded()
        XCTAssertTrue(view.hexKey.inStrip)
        let popupIndex = try XCTUnwrap(view.subviews.firstIndex(of: view.callout))
        XCTAssertGreaterThan(popupIndex, try XCTUnwrap(view.subviews.firstIndex(of: view.stripView)))
        XCTAssertGreaterThan(popupIndex, try XCTUnwrap(view.subviews.firstIndex(of: view.hexKey)))

        func assertBar(modal: Bool = false, line: UInt = #line) {
            XCTAssertEqual(view.stripView.alpha, 1, line: line)
            XCTAssertEqual(view.hexKey.alpha, 1, line: line)
            XCTAssertEqual(view.stripView.isUserInteractionEnabled, !modal, line: line)
            XCTAssertEqual(view.hexKey.isUserInteractionEnabled, !modal, line: line)
        }
        func press(_ letter: String) throws -> CGPoint {
            let frame = try XCTUnwrap(view.engine.layout.key(.character(letter))).frame
            let point = CGPoint(x: frame.midX, y: frame.midY)
            view.engine.touchBegan(id: 1, at: point)
            assertBar()
            return point
        }
        func coveredPoint() throws -> CGPoint {
            let balloon = try XCTUnwrap(view.callout.balloon)
            let overlap = balloon.bubble.intersection(view.engine.layout.stripBarFrame)
            XCTAssertFalse(overlap.isNull)
            XCTAssertLessThan(view.callout.bounds.width * view.callout.bounds.height, view.bounds.width * view.bounds.height / 4,
                              "popup overlay is only the bubble plus shadow, not the whole keyboard")
            return view.callout.pointInSuperview(forCanvasPoint: CGPoint(x: overlap.midX, y: overlap.midY))
        }
        assertBar()
        let o = try press("o")
        XCTAssertTrue(view.isKeyPopupOverlappingStrip)
        let covered = try coveredPoint()
        XCTAssertTrue(view.hitTest(covered, with: nil) === view)
        XCTAssertFalse(view.takesBarHold(at: covered))
        XCTAssertTrue(view.hitTest(view.hexKey.center, with: nil) === view.hexKey)
        XCTAssertTrue(view.engine.openAccentMenuIfEligible(forTouch: 1))
        XCTAssertNotNil(view.accentCallout.menu)
        XCTAssertNil(view.callout.balloon)
        assertBar(modal: true)
        XCTAssertFalse(view.hitTest(view.hexKey.center, with: nil) === view.hexKey)
        view.engine.touchEnded(id: 1, at: o)
        XCTAssertNil(view.accentCallout.menu)
        assertBar()

        let ue = try press("ü")
        let overHex = try coveredPoint()
        XCTAssertTrue(view.hexKey.frame.contains(overHex))
        XCTAssertTrue(view.hitTest(overHex, with: nil) === view)
        view.engine.touchEnded(id: 1, at: ue)
        assertBar()
        XCTAssertTrue(view.hitTest(overHex, with: nil) === view, "also block the lingering bubble")
        view.endCalloutLinger()
        XCTAssertFalse(view.isKeyPopupOverlappingStrip)
        XCTAssertTrue(view.hitTest(overHex, with: nil) === view.hexKey)
        assertBar()

        _ = try press("c")
        XCTAssertFalse(view.isKeyPopupOverlappingStrip)
        XCTAssertTrue(view.engine.openAccentMenuIfEligible(forTouch: 1))
        assertBar(modal: true)
        view.engine.touchCancelled(id: 1)
        XCTAssertNil(view.accentCallout.menu)
        assertBar()
    }

    func testGermanNumbersLayerHasEuroOnPageOneAndCurrencyVariants() throws {
        let deNumbers = KeyboardLayout.characterRows(for: .numbers, language: .german)
        let deSymbols = KeyboardLayout.characterRows(for: .symbols, language: .german)
        XCTAssertTrue(deNumbers[1].contains("€"), "German 123 page puts € on level 1")
        XCTAssertFalse(deNumbers[1].contains("$"), "German 123 page moves $ off level 1")
        XCTAssertTrue(deSymbols[1].contains("$"), "German #+= page carries $")
        XCTAssertFalse(deSymbols[1].contains("€"), "German #+= page does not duplicate €")

        let enNumbers = KeyboardLayout.characterRows(for: .numbers, language: .english)
        let enSymbols = KeyboardLayout.characterRows(for: .symbols, language: .english)
        XCTAssertTrue(enNumbers[1].contains("$"), "English 123 page keeps $ on level 1")
        XCTAssertFalse(enNumbers[1].contains("€"))
        XCTAssertTrue(enSymbols[1].contains("€"))

        let dePadNumbers = KeyboardLayout.padRows(layer: .numbers, language: .german, letters: .qwertz)
        let dePadSymbols = KeyboardLayout.padRows(layer: .symbols, language: .german, letters: .qwertz)
        XCTAssertTrue(dePadNumbers.middle.contains("€"))
        XCTAssertFalse(dePadNumbers.middle.contains("$"))
        XCTAssertTrue(dePadSymbols.middle.contains("$"))

        XCTAssertEqual(
            AccentCatalog.options(for: "€", uppercase: false, language: .german),
            ["€", "$", "£", "¥", "CHF", "¢"]
        )
        let enDollarVariants = try XCTUnwrap(AccentCatalog.options(for: "$", uppercase: false, language: .english))
        XCTAssertTrue(enDollarVariants.contains("$"))
        XCTAssertTrue(enDollarVariants.contains("€"))

        engine.language = .german
        tap(.layerSwitch(.numbers))
        let euroKey = try XCTUnwrap(engine.layout.key(.character("€")))
        engine.touchBegan(id: 10, at: CGPoint(x: euroKey.frame.midX, y: euroKey.frame.midY))
        XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 10))
        let menu = try XCTUnwrap(engine.activeAccentMenu)
        XCTAssertEqual(menu.selectedOption, "€")
        XCTAssertEqual(Set(menu.options), ["€", "$", "£", "¥", "CHF", "¢"])
        engine.touchCancelled(id: 10)
    }

    func testPeriodLongPressOffersDomainSuffixesInURLAndEmailFields() throws {
        XCTAssertEqual(
            AccentCatalog.options(for: ".", uppercase: false, language: .german, field: .url),
            [".de", ".com", ".net", ".org", ".eu"]
        )
        XCTAssertEqual(
            AccentCatalog.options(for: ".", uppercase: false, language: .german, field: .email),
            [".de", ".com", ".net", ".org", ".eu"]
        )
        XCTAssertEqual(
            AccentCatalog.options(for: ".", uppercase: true, language: .german, field: .url),
            [".de", ".com", ".net", ".org", ".eu"],
            "domain suffixes stay lowercase even when shift is active"
        )
        XCTAssertEqual(
            AccentCatalog.options(for: ".", uppercase: false, language: .english, field: .url),
            [".com", ".org", ".net", ".de", ".io"]
        )
        XCTAssertEqual(
            AccentCatalog.options(for: ".", uppercase: false, language: .english, field: .email),
            [".com", ".org", ".net", ".de", ".io"]
        )
        XCTAssertEqual(
            AccentCatalog.options(for: ".", uppercase: false, language: .german, field: .text),
            [".", "?", "!", "…"],
            "normal text fields keep punctuation variants on ."
        )
        XCTAssertEqual(
            AccentCatalog.options(for: ".", uppercase: false, language: .english, field: .text),
            [".", "?", "!", "…"]
        )

        target.keyboardType = .URL
        engine.language = .german
        engine.configureForField()
        let urlDot = try XCTUnwrap(engine.layout.key(.character(".")))
        let urlDotCenter = CGPoint(x: urlDot.frame.midX, y: urlDot.frame.midY)
        engine.touchBegan(id: 20, at: urlDotCenter)
        XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 20))
        let deMenu = try XCTUnwrap(engine.activeAccentMenu)
        XCTAssertEqual(deMenu.selectedOption, ".de")
        XCTAssertTrue(deMenu.options.contains(".de"))
        XCTAssertTrue(deMenu.options.contains(".com"))
        engine.touchEnded(id: 20, at: urlDotCenter)
        XCTAssertEqual(target.text, ".de")

        while target.hasText { target.deleteBackward() }
        XCTAssertEqual(target.text, "")
        target.keyboardType = .emailAddress
        engine.language = .english
        engine.configureForField()
        let emailDot = try XCTUnwrap(engine.layout.key(.character(".")))
        let emailDotCenter = CGPoint(x: emailDot.frame.midX, y: emailDot.frame.midY)
        engine.touchBegan(id: 21, at: emailDotCenter)
        XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 21))
        let enMenu = try XCTUnwrap(engine.activeAccentMenu)
        XCTAssertEqual(enMenu.selectedOption, ".com")
        XCTAssertTrue(enMenu.options.contains(".com"))
        XCTAssertTrue(enMenu.options.contains(".de"))
        engine.touchEnded(id: 21, at: emailDotCenter)
        XCTAssertEqual(target.text, ".com")
    }

    func testAccentMenuKeepsOuterMarginsAndFitsLongRowsOnPhoneWidths() throws {
        for width in [CGFloat(390), CGFloat(402)] {
            let enLayout = KeyboardLayout(width: width, language: .english)
            let uKey = try XCTUnwrap(enLayout.key(.character("u")))
            let uArrangement = try XCTUnwrap(AccentCatalog.arrangement(for: "u", uppercase: false, language: .english))
            let uMenu = AccentMenu.build(for: uKey.frame, arrangement: uArrangement, in: width)
            XCTAssertGreaterThanOrEqual(uMenu.bubbleFrame.minX, AccentMenu.sideInset - 0.01, "width \(width)")
            XCTAssertLessThanOrEqual(uMenu.bubbleFrame.maxX, width - AccentMenu.sideInset + 0.01, "width \(width)")
            XCTAssertGreaterThanOrEqual(uMenu.bubbleFrame.minY, AccentMenu.topInset - 0.01, "width \(width)")
            for cell in uMenu.cellFrames {
                XCTAssertGreaterThanOrEqual(cell.minX, uMenu.bubbleFrame.minX + AccentMenu.padding - 0.01)
                XCTAssertLessThanOrEqual(cell.maxX, uMenu.bubbleFrame.maxX - AccentMenu.padding + 0.01)
            }

            let deURL = KeyboardLayout(width: width, field: .url, language: .german)
            let dotKey = try XCTUnwrap(deURL.key(.character(".")))
            let domainOptions = try XCTUnwrap(AccentCatalog.options(for: ".", uppercase: false, language: .german, field: .url))
            let domainMenu = AccentMenu.build(for: dotKey.frame, rawOptions: domainOptions, in: width)
            XCTAssertGreaterThanOrEqual(domainMenu.bubbleFrame.minX, AccentMenu.sideInset - 0.01)
            XCTAssertLessThanOrEqual(domainMenu.bubbleFrame.maxX, width - AccentMenu.sideInset + 0.01)
            XCTAssertGreaterThanOrEqual(domainMenu.cellFrames[0].width, 50, "domain suffixes have ample room on \(width) pt")

            let deNumbers = KeyboardLayout(width: width, layer: .numbers, language: .german)
            let euroKey = try XCTUnwrap(deNumbers.key(.character("€")))
            let euroOptions = try XCTUnwrap(AccentCatalog.options(for: "€", uppercase: false, language: .german))
            let euroMenu = AccentMenu.build(for: euroKey.frame, rawOptions: euroOptions, in: width)
            XCTAssertGreaterThanOrEqual(euroMenu.bubbleFrame.minX, AccentMenu.sideInset - 0.01)
            XCTAssertLessThanOrEqual(euroMenu.bubbleFrame.maxX, width - AccentMenu.sideInset + 0.01)
            XCTAssertGreaterThanOrEqual(euroMenu.cellFrames[0].width, 50, "CHF currency option has ample room on \(width) pt")
        }
    }

    /// Build 37: a short horizontal swipe (< 350 ms, clear horizontal path) toggles the
    /// dictation language between German and English without changing the keys' layout; a long
    /// hold still starts the cursor trackpad.
    func testSpaceBarSwipeLanguageRuleTogglesDictationBetweenGermanAndEnglish() {
        let start = CGPoint(x: 100, y: 100)
        XCTAssertEqual(SpaceLanguageSwipe.step(from: start, to: CGPoint(x: 60, y: 100), duration: 0.2), 1)
        XCTAssertEqual(SpaceLanguageSwipe.step(from: start, to: CGPoint(x: 140, y: 100), duration: 0.2), -1)
        XCTAssertNil(SpaceLanguageSwipe.step(from: start, to: CGPoint(x: 60, y: 100), duration: 0.35), "a long hold is the trackpad, not a swipe")
        XCTAssertNil(SpaceLanguageSwipe.step(from: start, to: CGPoint(x: 75, y: 100), duration: 0.2), "too short to be a deliberate swipe")
        XCTAssertNil(SpaceLanguageSwipe.step(from: start, to: CGPoint(x: 60, y: 130), duration: 0.2), "diagonal is not a language swipe")
        XCTAssertEqual(SpaceLanguageSwipe.nextLanguage(from: "de-DE", step: 1), "en-US")
        XCTAssertEqual(SpaceLanguageSwipe.nextLanguage(from: "en-US", step: -1), "de-DE")
        XCTAssertEqual(SpaceLanguageSwipe.badge(for: "de-DE"), "DE")
        XCTAssertEqual(SpaceLanguageSwipe.badge(for: "en-US"), "EN")

        let model = KeyboardViewModel()
        model.dictationLanguage = "de-DE"
        var selected: [String?] = []
        model.onLanguageSelected = { selected.append($0) }
        XCTAssertEqual(model.swipeDictationLanguage(by: 1), "en-US")
        XCTAssertEqual(selected, ["en-US"])
        XCTAssertEqual(model.dictationLanguage, "en-US")
        XCTAssertEqual(model.spaceLanguageHint, "EN")
        XCTAssertEqual(model.swipeDictationLanguage(by: 1), "de-DE")
        XCTAssertEqual(model.spaceLanguageHint, "DE")
    }

    func testQuickSpaceBarSwipeKeepsLayoutAndLongHoldIsStillTrackpad() {
        var steps: [Int] = []
        engine.onLanguageSwipe = { steps.append($0) }
        engine.switchesLanguage = false
        engine.spaceLanguageSwipeEnabled = true
        let start = point(.space)
        let beforeLayout = engine.layout.language

        engine.touchBegan(id: 1, at: start)
        now += 0.1
        engine.touchMoved(id: 1, to: CGPoint(x: start.x - 40, y: start.y))
        engine.touchEnded(id: 1, at: CGPoint(x: start.x - 40, y: start.y))
        XCTAssertEqual(steps, [1])
        XCTAssertEqual(engine.layout.language, beforeLayout, "dictation-only swipe leaves the layout untouched")
        XCTAssertEqual(target.text, "", "a swipe types no space")

        engine.touchBegan(id: 2, at: start)
        now += 0.45
        engine.touchMoved(id: 2, to: CGPoint(x: start.x - 40, y: start.y))
        engine.touchEnded(id: 2, at: CGPoint(x: start.x - 40, y: start.y))
        XCTAssertEqual(steps, [1], "a drag slower than 350 ms does not switch")
        XCTAssertEqual(target.text, " ")

        engine.touchBegan(id: 3, at: start)
        engine.holdSpace(forTouch: 3)
        XCTAssertTrue(engine.isTrackpadActive)
        engine.touchEnded(id: 3, at: start)
        XCTAssertFalse(engine.isTrackpadActive)
        XCTAssertEqual(steps, [1])
    }
}
