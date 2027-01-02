import UIKit
import XCTest
@testable import Tell

/// The held period: ? and ! beside . and … in the accent picker.
extension FullKeyboardEngineTests {
    private static let marks = [".", "?", "!", "…"]

    private func cell(_ option: String, in keys: FullKeyboardEngine) throws -> CGPoint {
        let menu = try XCTUnwrap(keys.activeAccentMenu)
        let frame = menu.cellFrames[try XCTUnwrap(menu.options.firstIndex(of: option))]
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    /// Holds the period, slides to `mark` and lets go.
    private func pick(_ mark: String) throws {
        if engine.layout.layer == .letters { tap(.layerSwitch(.numbers)) }
        down(1, .character("."))
        XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 1))
        let at = try cell(mark, in: engine)
        engine.touchMoved(id: 1, to: at)
        engine.touchEnded(id: 1, at: at)
        now += 0.5
    }

    func testAHeldPeriodOffersQuestionAndExclamationMarks() throws {
        for language in KeyboardLanguage.allCases {
            for page in [KeyboardLayer.numbers, .symbols] {
                smartField(language: language)
                tap(.layerSwitch(.numbers))
                if page == .symbols { tap(.layerSwitch(.symbols)) }
                down(1, .character("."))
                XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 1))
                let menu = try XCTUnwrap(engine.activeAccentMenu)
                XCTAssertEqual(menu.options, Self.marks, "\(language) \(page)")
                XCTAssertEqual(menu.selectedOption, ".", "letting go where you held types the period")
                XCTAssertGreaterThanOrEqual(menu.bubbleFrame.minX, AccentMenu.sideInset - 0.01)
                XCTAssertLessThanOrEqual(menu.bubbleFrame.maxX, engine.width - AccentMenu.sideInset + 0.01)
                up(1, .character("."))
                XCTAssertEqual(target.text, ".")
            }
        }
    }

    /// The other keys' options, and the period's own in address and web search fields, stay.
    func testAHeldPeriodLeavesTheOtherHoldsAlone() {
        for language in KeyboardLanguage.allCases {
            func options(_ key: String, _ field: KeyboardFieldKind = .text) -> [String]? {
                AccentCatalog.options(for: key, uppercase: false, language: language, field: field)
            }
            XCTAssertEqual(options("?"), ["?", "¿"])
            XCTAssertEqual(options("!"), ["!", "¡"])
            XCTAssertNil(options(","))
            for field in [KeyboardFieldKind.url, .email, .webSearch] {
                XCTAssertEqual(options(".", field), AccentCatalog.domainSuffixes(for: language), "\(language) \(field)")
            }
            for field in [KeyboardFieldKind.numberPad, .decimalPad] {
                XCTAssertEqual(options(".", field), [".", "…"], "an iPad's number field: no ? or !, \(language) \(field)")
            }
        }
    }

    /// Picked from the period, a mark ends the word before it as its own key does.
    func testAPickedMarkCorrectsTheWordBeforeItLikeItsOwnKey() throws {
        for mark in [".", "?", "!"] {
            smartField()
            type("see teh")
            try pick(mark)
            XCTAssertEqual(target.text, "see the" + mark)
            type(" ok")
            XCTAssertEqual(target.text, "see the\(mark) ok", "the space went back to the letters")
        }
        // The same from the marks' own keys.
        for mark in ["?", "!"] {
            smartField()
            type("see teh")
            tap(.layerSwitch(.numbers))
            down(1, .character(mark))
            XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 1))
            up(1, .character(mark))
            XCTAssertEqual(target.text, "see the" + mark)
        }
        smartField()
        type("see teh")
        try pick("…")
        XCTAssertEqual(target.text, "see teh…", "… corrects nothing, as before")
    }

    /// The key plane's own hold timer opens the picker; a quick tap never does.
    func testTheKeyPlaneOpensThePeriodsPickerAfterTheHold() throws {
        for language in KeyboardLanguage.allCases {
            let (field, plane) = try swipeKeyboard(language: language)
            tap(.layerSwitch(.numbers), on: plane)
            tap(.character("."), on: plane)
            RunLoop.main.run(until: Date().addingTimeInterval(FullKeyboardEngine.accentHoldDelay + 0.1))
            XCTAssertNil(plane.engine.activeAccentMenu, "the tap's timer is gone")
            XCTAssertEqual(field.text, ".")

            let key = try XCTUnwrap(plane.engine.layout.key(.character(".")))
            plane.began(id: 9, sample: TypingLogTouchSample(point: CGPoint(x: key.frame.midX, y: key.frame.midY), timestamp: 0))
            XCTAssertNil(plane.engine.activeAccentMenu)
            let deadline = Date().addingTimeInterval(5)
            while plane.engine.activeAccentMenu == nil, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            let at = TypingLogTouchSample(point: try cell("!", in: plane.engine), timestamp: 1)
            plane.moved(id: 9, sample: at)
            plane.ended(id: 9, sample: at)
            XCTAssertEqual(field.text, ".!")
        }
    }

    private enum PeriodAction: CaseIterable {
        case tapPeriod, pick, wander, dropBelow, systemCancel, cancelAll, slideBeforeHold, rollover, tapDigit
    }

    /// Random gestures on the period, in both languages: the field holds exactly what the model
    /// says, every finished gesture leaves no picker and no touch behind, and the page stays.
    func testPeriodGesturesMBT() throws {
        for index in 0..<200 {
            let seed = XorShift64.seed(base: 0x5445_4C4C_5055_4E4B, index: index) // "TELLPUNK"
            var rng = XorShift64(seed: seed)
            var trace = MBTTrace(suite: "PeriodHold", seed: seed)
            let language = KeyboardLanguage.allCases[index % KeyboardLanguage.allCases.count]
            smartField(language: language)
            tap(.layerSwitch(.numbers))
            var expected = ""
            for _ in 0..<30 {
                let action = rng.pick(PeriodAction.allCases)
                let mark = rng.pick(Self.marks)
                trace.record("\(action)(\(mark))")
                let start = point(.character("."))
                func hold() throws {
                    engine.touchBegan(id: 1, at: start)
                    XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 1), trace.failure("the hold opens the picker"))
                }
                switch action {
                case .tapPeriod:
                    tap(.character("."))
                    expected += "."
                case .pick:
                    try pick(mark)
                    expected += mark
                case .wander:
                    try hold()
                    for _ in 0..<3 { engine.touchMoved(id: 1, to: try cell(rng.pick(Self.marks), in: engine)) }
                    let at = try cell(mark, in: engine)
                    engine.touchMoved(id: 1, to: at)
                    XCTAssertEqual(target.text, expected, trace.failure("nothing is typed before letting go"))
                    engine.touchEnded(id: 1, at: at)
                    expected += mark
                case .dropBelow:
                    try hold()
                    engine.touchMoved(id: 1, to: try cell(mark, in: engine))
                    engine.touchEnded(id: 1, at: CGPoint(x: start.x, y: start.y + FullKeyboardEngine.accentCancelDrop + 1))
                case .systemCancel:
                    try hold()
                    engine.touchMoved(id: 1, to: try cell(mark, in: engine))
                    engine.touchCancelled(id: 1)
                case .cancelAll:
                    try hold()
                    engine.cancelAllTouches()
                case .slideBeforeHold:
                    engine.touchBegan(id: 1, at: start)
                    let away = CGPoint(x: start.x + FullKeyboardEngine.accentSlop + 1, y: start.y)
                    engine.touchMoved(id: 1, to: away)
                    XCTAssertFalse(engine.openAccentMenuIfEligible(forTouch: 1), trace.failure("a slide is no hold"))
                    engine.touchEnded(id: 1, at: away)
                    expected += "."
                case .rollover:
                    try hold()
                    let at = try cell(mark, in: engine)
                    engine.touchMoved(id: 1, to: at)
                    down(2, .character("1"))
                    engine.touchEnded(id: 1, at: at)
                    up(2, .character("1"))
                    expected += mark + "1"
                case .tapDigit:
                    tap(.character("1"))
                    expected += "1"
                }
                now += 0.5
                XCTAssertEqual(target.text, expected, trace.failure("the field holds what was typed"))
                XCTAssertNil(engine.activeAccentMenu, trace.failure("no picker is left open"))
                XCTAssertTrue(engine.touches.isEmpty, trace.failure("no touch is left behind"))
                XCTAssertEqual(engine.layout.layer, .numbers, trace.failure("the page stays"))
                if target.text != expected { return }
            }
        }
    }
}
