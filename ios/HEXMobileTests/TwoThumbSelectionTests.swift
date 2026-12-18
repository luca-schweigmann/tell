import UIKit
import XCTest
@testable import Tell

/// Settings › Labs › Two-thumb selection: while the space bar is the trackpad, a second
/// finger picks a range the strip shows, and Delete, Cut, Copy, Dictate or Cancel act on it.
/// Off, a second finger is ignored as it always was.
@MainActor
final class TwoThumbSelectionTests: XCTestCase {
    private var target: FixtureTextTarget!
    private var engine: FullKeyboardEngine!
    private var now: TimeInterval = 100
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "TwoThumbSelectionTests-\(UUID().uuidString)"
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
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - Helpers

    private var space: CGPoint {
        let key = engine.layout.key(.space)!
        return CGPoint(x: key.frame.midX, y: key.frame.midY)
    }

    private var letterA: CGPoint {
        let key = engine.layout.key(.character("a"))!
        return CGPoint(x: key.frame.midX, y: key.frame.midY)
    }

    private func point(_ kind: KeyKind) -> CGPoint {
        let key = engine.layout.key(kind)!
        return CGPoint(x: key.frame.midX, y: key.frame.midY)
    }

    /// The characters a thumb passes over, measured as the trackpad measures them.
    private func width(of characters: String) -> CGFloat {
        characters.reduce(0) { $0 + FullKeyboardEngine.trackpadWidth($1) }
    }

    /// Holds the space bar into the trackpad, then lands second to start the selection.
    private func beginSelection(second: CGPoint) {
        engine.trackpadSelectionState.enabled = true
        engine.touchBegan(id: 1, at: space)
        engine.holdSpace(forTouch: 1)
        XCTAssertTrue(engine.isTrackpadActive)
        engine.touchBegan(id: 2, at: second)
        XCTAssertTrue(engine.isSelectionActive)
    }

    private func liftBoth() {
        engine.touchEnded(id: 2, at: .zero)
        engine.touchEnded(id: 1, at: space)
    }

    /// Moves the thumb on id over characters (backwards, toward the text's start, for the
    /// end before it), earning no gain (one sample, no time passed), so the distance is
    /// exactly those characters' widths.
    private func move(_ id: Int, over characters: String, from start: CGPoint, backwards: Bool = false) -> CGPoint {
        let dx = backwards ? -width(of: characters) : width(of: characters)
        let next = CGPoint(x: start.x + dx, y: start.y)
        engine.touchMoved(id: id, to: next)
        return next
    }

    /// The field already holds text when the keyboard opens on it, as when you come back to it.
    private func type(_ text: String) {
        target.insertText(text)
        engine.textDidChange()
    }

    /// Delete takes exactly the range, an emoji included, one host character at a time.
    func testDeleteRemovesTheRangeIncludingAnEmoji() {
        type("ab👍🏽cd")
        beginSelection(second: letterA)
        _ = move(2, over: "👍🏽cd", from: letterA, backwards: true)
        liftBoth()
        XCTAssertEqual(engine.selectionPresentation?.selected, "👍🏽cd")
        engine.performTrackpadSelectionAction(.delete) { _ in }
        XCTAssertEqual(target.text, "ab")
        XCTAssertFalse(engine.isSelectionActive)
    }

    /// Cut copies the range and takes it out.
    func testCutCopiesAndDeletesTheRange() {
        type("hello world")
        var copied: String?
        beginSelection(second: letterA)
        _ = move(2, over: "ld", from: letterA, backwards: true)
        liftBoth()
        engine.performTrackpadSelectionAction(.cut) { copied = $0 }
        XCTAssertEqual(copied, "ld")
        XCTAssertEqual(target.text, "hello wor")
    }

    /// The host editing the text during a selection dismisses it: the offsets no longer hold.
    func testAHostEditDismissesTheSelection() {
        type("hello world")
        beginSelection(second: letterA)
        _ = move(2, over: "ld", from: letterA, backwards: true)
        target.insertText("x")
        engine.selectionTextChanged()
        XCTAssertFalse(engine.isSelectionActive)
        XCTAssertNil(engine.selectionPresentation)
        XCTAssertEqual(target.text, "hello worldx")
    }

    /// Dictate leaves the range in place until its words arrive, then they replace it.
    func testDictateLeavesTheRangeUntilItsWordsArrive() {
        type("hello world")
        beginSelection(second: letterA)
        _ = move(2, over: "ld", from: letterA, backwards: true)
        liftBoth()
        XCTAssertTrue(engine.performTrackpadSelectionAction(.dictate, copy: { _ in }))
        XCTAssertEqual(target.text, "hello world", "nothing is taken out up front")
        XCTAssertEqual(target.cursorIndex, 11)
        XCTAssertTrue(engine.hasPendingSelectionDictation)
        XCTAssertTrue(engine.applyPendingSelectionDictation())
        XCTAssertEqual(target.text, "hello wor")
        XCTAssertEqual(target.cursorIndex, 9)
        target.insertText("there")
        XCTAssertEqual(target.text, "hello worthere")
        XCTAssertFalse(engine.hasPendingSelectionDictation)
    }

    /// A cancelled or empty dictation leaves the range and cursor exactly as they were; a
    /// later dictation inserts normally.
    func testACancelledDictateLeavesTheTextAlone() {
        type("hello world")
        beginSelection(second: letterA)
        _ = move(2, over: "ld", from: letterA, backwards: true)
        liftBoth()
        XCTAssertTrue(engine.performTrackpadSelectionAction(.dictate, copy: { _ in }))
        engine.clearPendingSelectionDictation()
        XCTAssertEqual(target.text, "hello world")
        XCTAssertEqual(target.cursorIndex, 11)
        XCTAssertFalse(engine.applyPendingSelectionDictation())
        XCTAssertEqual(target.text, "hello world")
        target.insertText("there")
        XCTAssertEqual(target.text, "hello worldthere")
    }

    /// Changed text keeps the range and inserts the result at the cursor.
    func testChangedTextInsertsTheDictationAtTheCursor() {
        type("hello world")
        beginSelection(second: letterA)
        _ = move(2, over: "ld", from: letterA, backwards: true)
        liftBoth()
        XCTAssertTrue(engine.performTrackpadSelectionAction(.dictate, copy: { _ in }))
        target.insertText("x")
        engine.selectionTextChanged()
        XCTAssertFalse(engine.hasPendingSelectionDictation)
        XCTAssertFalse(engine.applyPendingSelectionDictation())
        XCTAssertEqual(target.text, "hello worldx")
        target.insertText("there")
        XCTAssertEqual(target.text, "hello worldxthere")
    }

    /// Another field never gets the range replaced.
    func testAnotherFieldInsertsTheDictationAtTheCursor() {
        type("hello world")
        beginSelection(second: letterA)
        _ = move(2, over: "ld", from: letterA, backwards: true)
        liftBoth()
        XCTAssertTrue(engine.performTrackpadSelectionAction(.dictate, copy: { _ in }))
        target.documentIdentifier = UUID()
        XCTAssertFalse(engine.applyPendingSelectionDictation())
        XCTAssertEqual(target.text, "hello world")
        target.insertText("there")
        XCTAssertEqual(target.text, "hello worldthere")
        XCTAssertFalse(engine.hasPendingSelectionDictation)
    }

    /// A field change clears the pending replacement.
    func testAFieldChangeClearsThePendingDictate() {
        type("hello world")
        beginSelection(second: letterA)
        _ = move(2, over: "ld", from: letterA, backwards: true)
        liftBoth()
        XCTAssertTrue(engine.performTrackpadSelectionAction(.dictate, copy: { _ in }))
        target.documentIdentifier = UUID()
        engine.configureForField()
        XCTAssertFalse(engine.hasPendingSelectionDictation)
    }

    /// A host edit while the actions show makes the range stale: an action dismisses them and
    /// changes nothing.
    func testAGuardDismissesTheActionsWhenTheTextNoLongerMatches() {
        type("hello world")
        beginSelection(second: letterA)
        _ = move(2, over: "ld", from: letterA, backwards: true)
        liftBoth()
        target.insertText("x")
        engine.performTrackpadSelectionAction(.delete) { _ in }
        XCTAssertFalse(engine.isSelectionActive)
        XCTAssertEqual(target.text, "hello worldx")
        XCTAssertEqual(target.cursorIndex, 12)
    }
}

/// A field whose cursor counts UTF-16 units, as `UITextDocumentProxy` moves it, and whose
/// `deleteBackward` takes one Character (a grapheme), as a host's does.
@MainActor
private final class UTF16TextTarget: KeyboardTextTarget {
    private(set) var text: String
    private(set) var cursor: Int
    var documentIdentifier: UUID?
    /// How much around the cursor the host shares, in UTF-16 units; nil shares it all.
    var beforeWindow: Int?
    var afterWindow: Int?
    var autocapitalizationType: UITextAutocapitalizationType? = UITextAutocapitalizationType.none
    var autocorrectionType: UITextAutocorrectionType? = .default
    var keyboardType: UIKeyboardType? = .default
    var returnKeyType: UIReturnKeyType? = .default
    var keyboardAppearance: UIKeyboardAppearance? = .default
    var smartQuotesType: UITextSmartQuotesType?
    var smartDashesType: UITextSmartDashesType?

    init(text: String, cursor: Int? = nil, document: UUID? = nil) {
        self.text = text
        self.cursor = cursor ?? text.utf16.count
        documentIdentifier = document
    }

    private func index(_ offset: Int) -> String.Index {
        let clamped = max(0, min(text.utf16.count, offset))
        let utf16 = text.utf16.index(text.utf16.startIndex, offsetBy: clamped)
        return String.Index(utf16, within: text) ?? text.endIndex
    }

    var documentContextBeforeInput: String? {
        let all = String(text[..<index(cursor)])
        guard let beforeWindow else { return all }
        return String(all.suffix(beforeWindow))
    }
    var documentContextAfterInput: String? {
        let all = String(text[index(cursor)...])
        guard let afterWindow else { return all }
        return String(all.prefix(afterWindow))
    }
    var hasText: Bool { !text.isEmpty }

    func insertText(_ inserted: String) {
        text.insert(contentsOf: inserted, at: index(cursor))
        cursor += inserted.utf16.count
    }

    func deleteBackward() {
        let end = index(cursor)
        guard end > text.startIndex else { return }
        let start = text.index(before: end)
        cursor -= text[start..<end].utf16.count
        text.removeSubrange(start..<end)
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        cursor = max(0, min(text.utf16.count, cursor + offset))
    }
}

/// The same selection on a field whose cursor and text positions count UTF-16 units, as
/// `UITextDocumentProxy.adjustTextPosition` does: an emoji is several of them.
@MainActor
final class TwoThumbSelectionUTF16Tests: XCTestCase {
    private var target: UTF16TextTarget!
    private var engine: FullKeyboardEngine!
    private var now: TimeInterval = 100
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "TwoThumbSelectionUTF16Tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        target = UTF16TextTarget(text: "a👍🏽bc")
        engine = FullKeyboardEngine(target: target, autocorrect: AutocorrectEngine(learnedWords: LearnedWordsStore(defaults: defaults)))
        engine.width = 393
        engine.clock = { [unowned self] in self.now }
        engine.configureForField()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private var space: CGPoint {
        let key = engine.layout.key(.space)!
        return CGPoint(x: key.frame.midX, y: key.frame.midY)
    }

    private var letterA: CGPoint {
        let key = engine.layout.key(.character("a"))!
        return CGPoint(x: key.frame.midX, y: key.frame.midY)
    }

    private func width(of characters: String) -> CGFloat {
        characters.reduce(0) { $0 + FullKeyboardEngine.trackpadWidth($1) }
    }

    private func beginSelection(second: CGPoint) {
        engine.trackpadSelectionState.enabled = true
        engine.touchBegan(id: 1, at: space)
        engine.holdSpace(forTouch: 1)
        engine.touchBegan(id: 2, at: second)
        XCTAssertTrue(engine.isSelectionActive)
    }

    private func liftBoth() {
        engine.touchEnded(id: 2, at: .zero)
        engine.touchEnded(id: 1, at: space)
    }

    private func move(_ id: Int, over characters: String, from start: CGPoint, backwards: Bool = false) -> CGPoint {
        let dx = backwards ? -width(of: characters) : width(of: characters)
        let next = CGPoint(x: start.x + dx, y: start.y)
        engine.touchMoved(id: id, to: next)
        return next
    }

    /// The words replace the emoji when they arrive, rather than taking it out up front.
    func testDictateReplacesAnEmojiRangeOnResult() {
        beginSelection(second: letterA)
        _ = move(1, over: "bc", from: space, backwards: true)
        _ = move(2, over: "👍🏽bc", from: letterA, backwards: true)
        liftBoth()
        XCTAssertTrue(engine.performTrackpadSelectionAction(.dictate, copy: { _ in }))
        XCTAssertEqual(target.text, "a👍🏽bc", "nothing is taken out up front")
        XCTAssertTrue(engine.applyPendingSelectionDictation())
        XCTAssertEqual(target.text, "abc")
        XCTAssertEqual(target.cursor, 1)
        target.insertText("ok")
        XCTAssertEqual(target.text, "aokbc")
    }

    /// A session over two lines, with `sharedBefore` UTF-16 units around the cursor the host
    /// shares.
    private func multiLineSession(sharedBefore: Int) -> TrackpadSelectionSession {
        let text = "first line\nsecond line"
        let state = TrackpadCursor.State(before: text, after: "", wrapWidth: 300, lineHeight: 20, width: { _ in 8 })
        let session = TrackpadSelectionSession(state: state, sharedBefore: sharedBefore, sharedAfter: 0)
        session.add(touch: 1, role: .right, point: .zero, time: 0)
        session.add(touch: 2, role: .left, point: .zero, time: 0)
        return session
    }

    private func typewriterEngine(_ target: KeyboardTextTarget) -> FullKeyboardEngine {
        let engine = FullKeyboardEngine(target: target, autocorrect: AutocorrectEngine(learnedWords: LearnedWordsStore(defaults: defaults)))
        engine.width = 393
        engine.configureForField()
        return engine
    }

    private func selectSecondLine(_ session: TrackpadSelectionSession) {
        session.move(touch: 2, to: CGPoint(x: -11 * 8, y: 0), time: 0)
    }

    /// A range reaching past the line the host shares is refused without changing the text.
    func testARangeBeyondTheSharedLineIsRefused() {
        let text = "first line\nsecond line"
        let target = UTF16TextTarget(text: text)
        target.beforeWindow = 11
        let engine = typewriterEngine(target)
        let session = multiLineSession(sharedBefore: text.utf16.count)
        selectSecondLine(session)
        session.move(touch: 2, to: CGPoint(x: -11 * 8, y: -20), time: 0)
        XCTAssertEqual(session.range, 0..<22)
        _ = session.lift(touch: 2)
        _ = session.lift(touch: 1)
        engine.trackpadSelectionState.session = session
        XCTAssertFalse(engine.performTrackpadSelectionAction(.delete, copy: { _ in }))
        XCTAssertEqual(target.text, text)
        XCTAssertFalse(engine.isSelectionActive)
    }

    /// A session whose range is "econ" inside the second line, with only that line shared.
    private func windowedSession() -> TrackpadSelectionSession {
        let session = multiLineSession(sharedBefore: 11)
        // From the end (22): the right end back over "d line" to 16, the left over
        // "econd line" to 12: text[12..<16] is "econ".
        session.move(touch: 1, to: CGPoint(x: -6 * 8, y: 0), time: 0)
        session.move(touch: 2, to: CGPoint(x: -10 * 8, y: 0), time: 0)
        return session
    }

    /// The host sharing only the current line replaces the range when the words arrive.
    func testDictateReplacesInWindowedText() {
        let text = "first line\nsecond line"
        let target = UTF16TextTarget(text: text)
        target.beforeWindow = 11
        let engine = typewriterEngine(target)
        let session = windowedSession()
        XCTAssertEqual(session.range, 12..<16)
        _ = session.lift(touch: 2)
        _ = session.lift(touch: 1)
        engine.trackpadSelectionState.session = session
        XCTAssertTrue(engine.performTrackpadSelectionAction(.dictate, copy: { _ in }))
        XCTAssertEqual(target.text, text, "nothing is taken out up front")
        XCTAssertTrue(engine.applyPendingSelectionDictation())
        XCTAssertEqual(target.text, "first line\nsd line")
        XCTAssertEqual(target.cursor, 12)
        target.insertText("X")
        XCTAssertEqual(target.text, "first line\nsXd line")
    }

    /// Changed text in the shared line inserts the result at the cursor and keeps the range.
    func testWindowedDictateInsertsAtTheCursorWhenTextChanged() {
        let text = "first line\nsecond line"
        let target = UTF16TextTarget(text: text)
        target.beforeWindow = 11
        let engine = typewriterEngine(target)
        let session = windowedSession()
        _ = session.lift(touch: 2)
        _ = session.lift(touch: 1)
        engine.trackpadSelectionState.session = session
        XCTAssertTrue(engine.performTrackpadSelectionAction(.dictate, copy: { _ in }))
        target.insertText("x")
        XCTAssertFalse(engine.applyPendingSelectionDictation())
        XCTAssertEqual(target.text, "first line\nsecond linex")
        target.insertText("Y")
        XCTAssertEqual(target.text, "first line\nsecond linexY")
    }
}
