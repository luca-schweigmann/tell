import UIKit
import XCTest
@testable import Tell

@MainActor
final class FullKeyboardEngineTests: XCTestCase {
    var target: FixtureTextTarget!

    var engine: FullKeyboardEngine!

    var now: TimeInterval = 100

    var suiteName: String!

    var defaults: UserDefaults!

    /// The layouts are Apple's iOS 27 keyboard; CI's newest simulator runtime is iOS 26.5, so the
    /// version these tests describe is pinned (the before-27 Ukrainian test sets 26 itself).
    var runningSystemMajorVersion = 0

    private var appGroup: AppGroupPin?

    override func setUp() async throws {
        appGroup = try AppGroupPin()
        runningSystemMajorVersion = KeyboardLanguage.systemMajorVersion
        KeyboardLanguage.systemMajorVersion = 27
        suiteName = "FullKeyboardEngineTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        target = FixtureTextTarget()
        target.autocapitalizationType = UITextAutocapitalizationType.none
        let ac = AutocorrectEngine(learnedWords: LearnedWordsStore(defaults: defaults))
        engine = FullKeyboardEngine(target: target, autocorrect: ac)
        engine.width = 393
        engine.clock = { [unowned self] in self.now }
        engine.configureForField()
    }

    override func tearDown() async throws {
        KeyboardLanguage.systemMajorVersion = runningSystemMajorVersion
        defaults.removePersistentDomain(forName: suiteName)
        appGroup?.restore()
        appGroup = nil
    }

    func point(_ kind: KeyKind) -> CGPoint {
        let key = engine.layout.key(kind)!
        return CGPoint(x: key.frame.midX, y: key.frame.midY)
    }

    func down(_ id: Int, _ kind: KeyKind) { engine.touchBegan(id: id, at: point(kind)) }

    func up(_ id: Int, _ kind: KeyKind) { engine.touchEnded(id: id, at: point(kind)) }

    func tap(_ kind: KeyKind) {
        let at = point(kind)
        engine.touchBegan(id: 1, at: at)
        engine.touchEnded(id: 1, at: at)
    }

    func type(_ text: String) {
        for ch in text {
            tap(ch == " " ? .space : .character(String(ch)))
            now += 0.5
        }
    }

    func tapAt(_ point: CGPoint, id: Int = 1) {
        engine.touchBegan(id: id, at: point)
        engine.touchEnded(id: id, at: point)
        now += 0.5
    }

    func suggestion(_ text: String, _ kind: KeyboardSuggestion.Kind = .secondary) -> KeyboardSuggestion {
        KeyboardSuggestion(displayText: kind == .keepLiteral ? "“\(text)”" : text, replacement: text, kind: kind)
    }

    /// "brown" in "the quick brown fox" selected and typed over: the cursor sits between the
    /// space before it and the space after it.
    func typeOverBrown() {
        type("the quick  fox")
        target.adjustTextPosition(byCharacterOffset: -4)
        engine.textDidChange()
    }

    func swipeEngine(_ text: String) -> (FixtureTextTarget, FullKeyboardEngine) {
        let field = FixtureTextTarget(text: text)
        field.autocapitalizationType = UITextAutocapitalizationType.none
        let keys = FullKeyboardEngine(
            target: field,
            autocorrect: AutocorrectEngine(learnedWords: LearnedWordsStore(defaults: defaults))
        )
        keys.width = 393
        keys.configureForField()
        return (field, keys)
    }

    func deleteSample(_ keys: FullKeyboardEngine, dx: CGFloat = 0) -> TypingLogTouchSample {
        let key = keys.layout.key(.delete)!
        return TypingLogTouchSample(point: CGPoint(x: key.frame.midX + dx, y: key.frame.midY), timestamp: 0)
    }

    /// Types a mark from the 123 page; the next space goes back to the letters.
    func punctuate(_ mark: String) {
        if engine.layout.layer == .letters { tap(.layerSwitch(.numbers)) }
        tap(.character(mark))
        now += 0.5
    }

    /// Types `text` key by key: letters on the letters page, digits and marks from the 123 page.
    func keys(_ text: String) {
        for ch in text {
            if ch == " " {
                tap(.space)
            } else if ch.isLetter {
                if engine.layout.layer != .letters { tap(.layerSwitch(.letters)) }
                tap(.character(String(ch)))
            } else {
                if engine.layout.layer == .letters { tap(.layerSwitch(.numbers)) }
                tap(.character(String(ch)))
            }
            now += 0.5
        }
    }

    func smartField(quotes: UITextSmartQuotesType? = .default, dashes: UITextSmartDashesType? = .default, language: KeyboardLanguage = .english) {
        target = FixtureTextTarget()
        target.autocapitalizationType = UITextAutocapitalizationType.none
        target.smartQuotesType = quotes
        target.smartDashesType = dashes
        engine = FullKeyboardEngine(target: target, autocorrect: AutocorrectEngine(learnedWords: LearnedWordsStore(defaults: defaults)))
        engine.width = 393
        engine.clock = { [unowned self] in self.now }
        engine.language = language
        engine.configureForField()
    }

    /// A 390 pt keyboard with Swipe typing on: its key plane, typing into a field holding
    /// `text` (or the given one, for a host that does something particular).
    func swipeKeyboard(
        _ text: String = "", language: KeyboardLanguage = .english, target: FixtureTextTarget? = nil,
        checker: TextChecking? = nil
    ) throws -> (FixtureTextTarget, KeyboardKeyPlaneView) {
        let field = target ?? FixtureTextTarget(text: text)
        field.autocapitalizationType = UITextAutocapitalizationType.none
        let keys = FullKeyboardEngine(
            target: field,
            autocorrect: AutocorrectEngine(checker: checker, learnedWords: LearnedWordsStore(defaults: defaults))
        )
        keys.width = 390
        keys.language = language
        keys.configureForField()
        let plane = KeyboardKeyPlaneView(engine: keys)
        plane.swipe = SwipeTyping(engine: keys, model: try XCTUnwrap(TypingDecoderModel.bundled(language.rawValue)))
        return (field, plane)
    }

    func sample(_ point: CGPoint) -> TypingLogTouchSample {
        TypingLogTouchSample(point: point, timestamp: 0)
    }

    /// Swipes `word` through its keys' centres; `lift` false leaves the finger down.
    func swipe(_ word: String, on plane: KeyboardKeyPlaneView, id: Int = 50, lift: Bool = true) {
        swipe(points: SwipePath.through(word, keys: plane.engine.swipeKeys), on: plane, id: id, lift: lift)
    }

    func swipe(points: [CGPoint], on plane: KeyboardKeyPlaneView, id: Int = 50, lift: Bool = true) {
        plane.began(id: id, sample: sample(points[0]))
        for point in points.dropFirst() {
            plane.moved(id: id, sample: sample(point))
        }
        if lift { plane.ended(id: id, sample: sample(points[points.count - 1])) }
    }

    func tap(_ kind: KeyKind, on plane: KeyboardKeyPlaneView, id: Int = 60) {
        let key = plane.engine.layout.key(kind)!
        let centre = CGPoint(x: key.frame.midX, y: key.frame.midY)
        plane.began(id: id, sample: sample(centre))
        plane.ended(id: id, sample: sample(centre))
    }

    func testRolloverWhenTheSecondKeyLiftsFirst() {
        down(1, .character("t"))
        down(2, .character("h"))
        up(2, .character("h"))
        up(1, .character("t"))
        XCTAssertEqual(target.text, "th")
    }

    /// Space in a rollover keeps its place: a letter held as space goes down goes in first, and
    /// space goes in when the next letter goes down, even if that letter lifts first. It used
    /// to wait for its own lift, so "a b" typed fast came out "ab ".
    func testRolloverWithTheSpaceBarKeepsOrder() {
        down(1, .character("a"))
        down(2, .space)
        up(1, .character("a"))
        down(3, .character("b"))
        up(3, .character("b"))
        up(2, .space)
        XCTAssertEqual(target.text, "a b")

        down(4, .space)
        down(5, .character("c"))
        engine.holdSpace(forTouch: 4)
        XCTAssertFalse(engine.isTrackpadActive, "a space already typed doesn't become the trackpad")
        up(4, .space)
        up(5, .character("c"))
        XCTAssertEqual(target.text, "a b c")
    }

    func testShiftChordAndOneShot() {
        down(1, .shift)
        down(2, .character("a"))
        up(2, .character("a"))
        down(3, .character("b"))
        up(3, .character("b"))
        up(1, .shift)
        tap(.character("c"))
        XCTAssertEqual(target.text, "ABc")

        tap(.shift)
        tap(.character("d"))
        tap(.character("e"))
        XCTAssertEqual(target.text, "ABcDe")
    }

    func testLiftingBackOnTheNumbersKeyOrOffTheKeysTypesNothing() {
        down(1, .layerSwitch(.numbers))
        engine.touchMoved(id: 1, to: point(.character("5")))
        let abc = point(.layerSwitch(.letters))
        engine.touchMoved(id: 1, to: abc)
        XCTAssertNil(engine.previewKey)
        engine.touchEnded(id: 1, at: abc)
        XCTAssertEqual(target.text, "")
        XCTAssertEqual(engine.layout.layer, .letters, "a slide taken back goes back to the letters")

        down(2, .layerSwitch(.numbers))
        engine.touchMoved(id: 2, to: point(.character("5")))
        let above = CGPoint(x: point(.character("5")).x, y: engine.layout.touchAreaFrame.minY - 40)
        engine.touchMoved(id: 2, to: above)
        engine.touchEnded(id: 2, at: above)
        XCTAssertEqual(target.text, "")
        XCTAssertEqual(engine.layout.layer, .numbers, "off the keys the numbers stay, as on Apple's keyboard")

        tap(.layerSwitch(.letters))
        tap(.layerSwitch(.numbers))
        XCTAssertEqual(engine.layout.layer, .numbers, "a tap of 123 still stays on the numbers")
        XCTAssertEqual(target.text, "")
    }

    /// A finger that drifts up to 12.5 pt past its key's target keeps its letter; a real slide
    /// further on types the neighbour.
    func testADriftAcrossAKeysBorderKeepsItsLetterUntilTheCushionEnds() throws {
        for (past, expected) in [(CGFloat(8), "f"), (CGFloat(12), "f"), (CGFloat(14), "g")] {
            let before = target.text
            let key = try XCTUnwrap(engine.layout.key(.character("f")))
            let end = CGPoint(x: key.hitFrame.maxX + past, y: key.frame.midY)
            XCTAssertEqual(engine.layout.hitTest(end)?.kind, .character("g"))
            down(1, .character("f"))
            engine.touchMoved(id: 1, to: end)
            engine.touchEnded(id: 1, at: end)
            XCTAssertEqual(target.text, before + expected, "\(past) pt past the border")
        }
    }

    func testAcceleratingDeleteRampAndWordDelete() {
        type("hello world")
        down(1, .delete)
        XCTAssertEqual(target.text, "hello worl")
        // Initial repeat deletes 1 char.
        engine.repeatDelete(heldFor: FullKeyboardEngine.repeatDelay)
        XCTAssertEqual(target.text, "hello wor")
        // Accelerated repeat deletes 2 chars per tick.
        engine.repeatDelete(heldFor: FullKeyboardEngine.fastRepeatAfter)
        XCTAssertEqual(target.text, "hello w")
        // After 1.4 s, removes whole words backward.
        engine.repeatDelete(heldFor: FullKeyboardEngine.wordDeleteAfter)
        XCTAssertEqual(target.text, "hello ")
        engine.repeatDelete(heldFor: FullKeyboardEngine.wordDeleteAfter)
        XCTAssertEqual(target.text, "")
        up(1, .delete)
    }

    func testLongPressAccentPickerSelectsAndUppercaseWorks() {
        tap(.shift)
        down(1, .character("e"))
        XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 1))
        let menu = try! XCTUnwrap(engine.activeAccentMenu)
        XCTAssertNil(engine.previewKey, "single-key balloon hides while accent picker is open")
        // Apple's order, capitals while shift is on, opening on the key's own letter.
        XCTAssertEqual(menu.options, ["Ë", "É", "E", "È", "Ê", "Ě", "Ẽ", "Ē", "Ė", "Ę"])
        XCTAssertEqual(menu.selectedOption, "E")
        let cell = menu.cellFrames[menu.options.firstIndex(of: "É")!]
        engine.touchMoved(id: 1, to: CGPoint(x: cell.midX, y: cell.midY))
        engine.touchEnded(id: 1, at: CGPoint(x: cell.midX, y: cell.midY))
        XCTAssertNil(engine.activeAccentMenu)
        XCTAssertEqual(target.text, "É")
        XCTAssertEqual(engine.shift.state, .off)
    }
}

#if DEBUG
extension FullKeyboardEngineTests {
    func testRepeatedDictionaryRequestsReuseOnlyTheCurrentLanguage() {
        let checker = SystemTextChecker()
        for (index, code) in ["en_US", "de_DE", "en_US"].enumerated() {
            checker.useLanguage(code)
            let guesses = checker.guesses(for: "keyboadr")
            let completions = checker.completions(for: "keyboar")
            XCTAssertEqual(checker.guesses(for: "keyboadr"), guesses)
            XCTAssertEqual(checker.completions(for: "keyboar"), completions)
            XCTAssertEqual(checker.candidateQueries, (index + 1) * 2)
        }
    }

    func testFirstKeyboardLayoutBudget() {
        LanguageSettings().keyboardLanguages = [.german, .english]
        FullKeyboardSettings().numberRow = true
        let model = KeyboardViewModel()
        model.needsGlobeKey = true
        var samples: [Double] = []
        var layouts = 0
        var suggestions = 0
        for _ in 0..<25 {
            autoreleasepool {
                let start = CACurrentMediaTime()
                let view = FullKeyboardView(model: model, target: target)
                view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
                view.layoutIfNeeded()
                samples.append((CACurrentMediaTime() - start) * 1_000)
                layouts = max(layouts, view.engine.layoutBuilds)
                suggestions = max(suggestions, view.engine.suggestionPasses)
                XCTAssertEqual(view.engine.layout.language, .german)
                XCTAssertTrue(view.engine.layout.hasNumberRow)
                XCTAssertNotNil(view.engine.layout.key(.globe))
                XCTAssertEqual(view.engine.layout.width, 402)
                XCTAssertFalse(view.hasAllocatedRecordingPanel)
                let count = view.engine.layoutBuilds
                view.setNeedsLayout()
                view.layoutIfNeeded()
                XCTAssertEqual(view.engine.layoutBuilds, count)
            }
        }
        let median = samples.sorted()[samples.count / 2]
        print("Keyboard init + layout (25 mounts): median \(median) ms, first \(samples[0]) ms, builds \(layouts), suggestions \(suggestions)")
        XCTAssertLessThanOrEqual(layouts, 2, "One configuration and one UIKit geometry pass")
        XCTAssertEqual(suggestions, 1)
        XCTAssertLessThan(median, 1000.0 / 60)
    }

    func testExtensionDefersTypingModelsUntilVisible() {
        let controller = UIInputViewController()
        let model = KeyboardViewModel()
        model.inputViewController = controller
        LanguageSettings().keyboardLanguages = [.english]
        FullKeyboardSettings().swipeTyping = true
        let view = FullKeyboardView(model: model, target: target)
        XCTAssertNil(view.plane.swipe)
        XCTAssertEqual(view.engine.suggestionPasses, 0)
        view.keyboardDidAppear()
        XCTAssertNotNil(view.plane.swipe)
        XCTAssertEqual(view.engine.suggestionPasses, 1)
        view.keyboardDidAppear()
        XCTAssertEqual(view.engine.suggestionPasses, 1)
        withExtendedLifetime(controller) {}
    }

    func testStripRefreshesOnceForTapAndEcho() async {
        let host = TextViewTarget()
        let view = FullKeyboardView(model: KeyboardViewModel(), target: host)
        view.keyboardDidAppear()
        let initial = view.stripRefreshes
        tap(.character("t"), on: view.plane)
        view.textDidChange()
        XCTAssertEqual(host.field.text, "t")
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(view.stripRefreshes, initial + 1)
    }

    func testTypingAndHostEchoInTextView() throws {
        LanguageSettings().keyboardLanguages = [.german]
        let host = TextViewTarget()
        let view = FullKeyboardView(model: KeyboardViewModel(), target: host)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
        view.layoutIfNeeded()
        let start = view.engine.suggestionPasses
        let word = "hallo"
        for letter in word {
            tap(.character(String(letter)), on: view.plane)
            view.textDidChange()
        }
        XCTAssertEqual(host.field.text, word)
        let count = view.engine.suggestionPasses
        print("Keyboard suggestion passes for \(word.count) taps + echoes: \(count - start)")
        XCTAssertEqual(count - start, word.count)
        view.textDidChange()
        XCTAssertEqual(view.engine.suggestionPasses, count)
        host.field.autocorrectionType = .no
        view.textDidChange()
        XCTAssertEqual(view.engine.suggestionPasses, count + 1)
        host.field.selectedRange = NSRange(location: 1, length: 3)
        view.textDidChange()
        XCTAssertEqual(view.engine.suggestionPasses, count + 2)
        tap(.character("i"), on: view.plane)
        XCTAssertEqual(host.field.text, "hio")
    }
}

/// Feed the key plane into UIKit's own selection and editing implementation.
@MainActor
private final class TextViewTarget: KeyboardTextTarget {
    let field = UITextView()
    init() { field.autocapitalizationType = .none }
    var documentContextBeforeInput: String? { (field.text as NSString).substring(to: field.selectedRange.location) }
    var documentContextAfterInput: String? { (field.text as NSString).substring(from: NSMaxRange(field.selectedRange)) }
    var selectedText: String? { (field.text as NSString).substring(with: field.selectedRange) }
    var hasText: Bool { field.hasText }
    var autocorrectionType: UITextAutocorrectionType? { field.autocorrectionType }
    var autocapitalizationType: UITextAutocapitalizationType? { field.autocapitalizationType }
    var keyboardType: UIKeyboardType? { field.keyboardType }
    var returnKeyType: UIReturnKeyType? { field.returnKeyType }
    var keyboardAppearance: UIKeyboardAppearance? { field.keyboardAppearance }
    var smartQuotesType: UITextSmartQuotesType? { field.smartQuotesType }
    var smartDashesType: UITextSmartDashesType? { field.smartDashesType }
    func insertText(_ text: String) { field.insertText(text) }
    func deleteBackward() { field.deleteBackward() }
}
#endif
