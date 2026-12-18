import CoreGraphics
import Translation
import UIKit
import XCTest
@testable import Tell

final class HexKeyGestureTests: XCTestCase {
    func testTapDictates() {
        var gesture = HexKeyGesture()
        gesture.touchDown(at: .zero)
        XCTAssertEqual(gesture.touchMoved(to: CGPoint(x: 3, y: 2)), .ignored, "a jitter is still a tap")
        XCTAssertEqual(gesture.touchUp(), .tap)
        XCTAssertEqual(gesture.holdElapsed(), .ignored, "a timer left over from the tap")
        XCTAssertEqual(gesture.state, .idle)
    }

    func testMoveBeforeHoldOpensMenu() {
        var gesture = HexKeyGesture()
        gesture.touchDown(at: CGPoint(x: 20, y: 20))
        XCTAssertEqual(gesture.touchMoved(to: CGPoint(x: 20, y: 9)), .openMenu)
        XCTAssertEqual(gesture.holdElapsed(), .ignored, "the menu won, no dictation")
        XCTAssertEqual(gesture.touchMoved(to: CGPoint(x: 0, y: -40)), .dragMenu)
        XCTAssertEqual(gesture.touchUp(), .releaseMenu)
        XCTAssertEqual(gesture.state, .idle)
    }

    func testHoldKeepsCaptureUntilReleaseAndCannotBecomeMenu() {
        var gesture = HexKeyGesture()
        gesture.touchDown(at: .zero)
        XCTAssertEqual(gesture.holdElapsed(), .hold)
        XCTAssertEqual(gesture.touchMoved(to: CGPoint(x: 0, y: 80)), .ignored)
        XCTAssertEqual(gesture.touchUp(), .release)
        XCTAssertEqual(gesture.touchUp(), .ignored)
    }

    func testCancelAfterHoldFinishesDictating() {
        var gesture = HexKeyGesture()
        gesture.touchDown(at: .zero)
        XCTAssertEqual(gesture.holdElapsed(), .hold)
        XCTAssertEqual(gesture.cancel(), .release, "a cancelled confirmed hold finishes dictating")
        XCTAssertEqual(gesture.cancel(), .ignored)
    }
}

/// Translate what I say where you dictate: the Translate to <language> switch and its targets
/// in the full keyboard's Hex key menu and the dictation bar, and what happens when Apple's
/// translation can't run.
@MainActor
final class TranslationPasteSwitchTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "hex.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// No language pack, or a pair Apple can't translate: the transcript goes in as spoken, and
    /// the failure says why and how to fix it, Chinese to English and English to Chinese alike.
    /// It's kept for Settings until a dictation translates.
    func testAMissingPackPastesAsSpokenAndSaysHowToFixIt() async {
        let settings = DictationTranslationSettings(defaults: defaults)
        settings.isEnabled = true
        settings.targetLanguage = "en"
        let stub = StubTranslator()
        stub.status = .supported
        let chinese = Locale.Language(identifier: "zh-CN")
        let outcome = await DictationTranslator.translate("我们明天见。", source: chinese, settings: settings, engine: stub.engine)
        XCTAssertNil(outcome.text)
        XCTAssertEqual(outcome.failure?.reason, .notDownloaded)
        XCTAssertEqual(outcome.failure?.fix, "Download Chinese in Tell's settings")
        XCTAssertEqual(TranslationFailure.note, "Couldn't translate, pasted as spoken")
        XCTAssertTrue(stub.inputs.isEmpty, "no session for a pack that isn't there")
        XCTAssertEqual(settings.lastFailure, outcome.failure)

        settings.targetLanguage = "zh-Hans"
        let english = await DictationTranslator.translate(
            "See you tomorrow.", source: Locale.Language(identifier: "en-US"), settings: settings, engine: stub.engine
        )
        XCTAssertEqual(english.failure?.fix, "Download Chinese in Tell's settings", "the language that isn't English")

        stub.status = .unsupported
        let unsupported = await DictationTranslator.translate("See you.", source: Locale.Language(identifier: "en-US"), settings: settings, engine: stub.engine)
        XCTAssertEqual(unsupported.failure?.fix, "Pick another language in Tell's settings")

        stub.status = .installed
        stub.replies = [.success("我们明天见。")]
        let translated = await DictationTranslator.translate(
            "See you tomorrow.", source: Locale.Language(identifier: "en-US"), settings: settings, engine: stub.engine
        )
        XCTAssertEqual(translated, .translated("我们明天见。"))
        XCTAssertNil(settings.lastFailure, "a translation clears it")
        let same = await DictationTranslator.translate(
            "See you.", source: Locale.Language(identifier: "zh-TW"), settings: settings, engine: stub.engine
        )
        XCTAssertEqual(same, .skipped, "already in the target's language")
    }

    /// A failed translation is tried once more in a new session (`TranslationEngine.apple` makes
    /// one per call), so a session whose service went away (the keyboard or Hex suspended) never
    /// sticks; a missing pack isn't retried, since another session can't download it. Over many
    /// dictations, one failure never stops the ones after it.
    func testAFailedTranslationIsRetriedInANewSessionAndNeverSticks() async {
        let settings = DictationTranslationSettings(defaults: defaults)
        settings.isEnabled = true
        settings.targetLanguage = "en"
        let chinese = Locale.Language(identifier: "zh-CN")
        let stub = StubTranslator()
        stub.replies = [.failure(TranslationError.internalError), .success("See you tomorrow.")]
        var outcome = await DictationTranslator.translate("我们明天见。", source: chinese, settings: settings, engine: stub.engine)
        XCTAssertEqual(outcome, .translated("See you tomorrow."))
        XCTAssertEqual(stub.inputs.count, 2)

        stub.inputs = []
        stub.replies = [.failure(TranslationError.internalError), .failure(TranslationError.internalError)]
        outcome = await DictationTranslator.translate("我们明天见。", source: chinese, settings: settings, engine: stub.engine)
        XCTAssertEqual(outcome.failure?.reason, .failed)
        XCTAssertEqual(outcome.failure?.fix, "Download Chinese again in Tell's settings")
        XCTAssertNotNil(outcome.failure?.detail, "Apple's error code, for diagnosis")
        XCTAssertEqual(stub.inputs.count, 2)

        if #available(iOS 26.0, *) {
            stub.inputs = []
            stub.replies = [.failure(TranslationError.notInstalled)]
            outcome = await DictationTranslator.translate("我们明天见。", source: chinese, settings: settings, engine: stub.engine)
            XCTAssertEqual(outcome.failure?.reason, .notDownloaded)
            XCTAssertEqual(stub.inputs.count, 1, "not retried")
        }

        stub.inputs = []
        var translated = 0
        for round in 0..<30 {
            stub.replies = round % 7 == 3 ? [.failure(TranslationError.internalError), .failure(TranslationError.internalError)] : []
            let result = await DictationTranslator.translate("第\(round)句。", source: chinese, settings: settings, engine: stub.engine)
            if result.text != nil { translated += 1 }
            XCTAssertEqual(result.failure == nil, round % 7 != 3, "round \(round)")
        }
        XCTAssertEqual(translated, 26)
        XCTAssertTrue(settings.isEnabled, "nothing turned it off")
        XCTAssertNil(settings.lastFailure)
    }

    /// The pipeline every path runs: a translation is formatted in the target language, and a
    /// failure inserts the spoken text formatted as spoken, carrying why for the keyboard.
    func testThePipelineTranslatesBothWaysAndPastesAsSpokenOnFailure() async {
        let settings = DictationTranslationSettings()
        let wasEnabled = settings.isEnabled, wasTarget = settings.targetLanguage, wasFailure = settings.lastFailure
        defer {
            settings.isEnabled = wasEnabled
            settings.targetLanguage = wasTarget
            settings.lastFailure = wasFailure
        }
        settings.isEnabled = true
        settings.targetLanguage = "en"
        let stub = StubTranslator()
        stub.replies = [.success("we'll meet at three tomorrow afternoon")]
        var pipeline = DictationPipeline(style: .polished, language: "zh-CN")
        pipeline.translationEngine = stub.engine
        var stages = await pipeline.run("我们明天下午三点见面")
        XCTAssertEqual(stub.inputs, ["我们明天下午三点见面"])
        XCTAssertEqual(stages.translated, "we'll meet at three tomorrow afternoon")
        XCTAssertEqual(stages.formatted, "We'll meet at three tomorrow afternoon.")
        XCTAssertNil(stages.translationFailure)

        settings.targetLanguage = "zh-Hans"
        stub.replies = [.success("明天见")]
        pipeline = DictationPipeline(style: .polished, language: "en-US")
        pipeline.translationEngine = stub.engine
        stages = await pipeline.run("see you tomorrow")
        XCTAssertEqual(stages.translated, "明天见")

        stub.status = .supported
        stages = await pipeline.run("see you tomorrow")
        XCTAssertNil(stages.translated)
        XCTAssertEqual(stages.formatted, "See you tomorrow.", "as spoken")
        XCTAssertEqual(stages.translationFailure?.reason, .notDownloaded)
        XCTAssertEqual(stages.translationFailure?.target, "zh")
    }

    /// Undo dictation still takes the dictation back after the cursor moves within it, before it
    /// or after it, and the cursor stays in the text you moved it to. Where it can't tell the
    /// dictation from other text it goes, and deletes nothing.
    @MainActor
    func testUndoDictationAfterTheCursorMoves() throws {
        func keyboard(_ field: FixtureTextTarget) -> FullKeyboardView {
            let view = FullKeyboardView(model: KeyboardViewModel(), target: field)
            view.frame = CGRect(x: 0, y: 0, width: 402, height: 262)
            view.layoutIfNeeded()
            return view
        }
        func undo(_ view: FullKeyboardView) -> UIButton? {
            visibleControls(in: view).first { $0.accessibilityLabel == "Undo dictation" }
        }
        func dictate(_ text: String, into field: FixtureTextTarget, at cursor: Int, moveBy offset: Int) -> FullKeyboardView {
            let view = keyboard(field)
            field.adjustTextPosition(byCharacterOffset: cursor - field.cursorIndex)
            let before = field.documentContextBeforeInput ?? "", after = field.documentContextAfterInput ?? ""
            field.insertText(text)
            view.didInsertDictation(text, before: before, after: after)
            field.adjustTextPosition(byCharacterOffset: offset)
            view.textDidChange()
            return view
        }

        for (offset, text, cursor) in [(-6, "Hi. Bye.", 3), (-16, "Hi. Bye.", 1), (5, "Hi. Bye.", 8)] {
            let field = FixtureTextTarget(text: "Hi. Bye.")
            let view = dictate(" Meet at noon.", into: field, at: 3, moveBy: offset)
            try XCTUnwrap(undo(view), "moved by \(offset)").sendActions(for: .touchUpInside)
            XCTAssertEqual(field.text, text, "moved by \(offset)")
            XCTAssertEqual(field.cursorIndex, cursor, "moved by \(offset)")
            XCTAssertNil(undo(view))
        }

        // The same words twice: no telling which went in last.
        let twice = FixtureTextTarget(text: "Yes. Yes.")
        var view = dictate(" Yes.", into: twice, at: 9, moveBy: -6)
        XCTAssertNil(undo(view), "gone as the cursor moved")
        XCTAssertEqual(twice.text, "Yes. Yes. Yes.")

        // Changed outside the keys: it can't be found whole any more.
        let edited = FixtureTextTarget(text: "Hi.")
        view = dictate(" Meet at noon.", into: edited, at: 3, moveBy: 0)
        XCTAssertNotNil(undo(view))
        edited.deleteBackward()
        edited.deleteBackward()
        view.textDidChange()
        XCTAssertNil(undo(view))
        XCTAssertEqual(edited.text, "Hi. Meet at noo")

        // Moves are UTF-16 units; a selection, or other text where it went in, finds nothing.
        let undoable = DictationUndo(text: " Ok 👍🏽", before: "Hi", after: "")
        XCTAssertEqual(undoable.plan(before: "H", after: "i Ok 👍🏽", selected: nil), DictationUndo.Plan(toEnd: 9, delete: 5, back: -1))
        XCTAssertEqual(undoable.plan(before: "Hi Ok 👍🏽 and", after: "", selected: nil), DictationUndo.Plan(toEnd: -4, delete: 5, back: 4))
        XCTAssertNil(undoable.plan(before: "H", after: "i Ok 👍🏽", selected: "i"))
        XCTAssertNil(undoable.plan(before: "Bye Ok", after: " 👍🏽", selected: nil))

        // A text view shows only the cursor's sentence, without the space before it (iOS 27.0
        // simulator): the space goes too. Not when the sentence is cut short or follows other text.
        let sentence = DictationUndo(text: " See you at ten.", before: "Hi Sam.", after: "")
        XCTAssertEqual(sentence.plan(before: "See you ", after: "at ten.", selected: nil), DictationUndo.Plan(toEnd: 7, delete: 16, back: 0))
        XCTAssertNil(sentence.plan(before: "you ", after: "at ten.", selected: nil))
        XCTAssertNil(sentence.plan(before: "Ok. See you ", after: "at ten.", selected: nil))
    }

    func testUndoDictationNeverDeletesFromAShortSuffix() throws {
        func keyboard(_ field: FixtureTextTarget) -> FullKeyboardView {
            let view = FullKeyboardView(model: KeyboardViewModel(), target: field)
            view.frame = CGRect(x: 0, y: 0, width: 402, height: 262)
            view.layoutIfNeeded()
            return view
        }
        func undo(_ view: FullKeyboardView) -> UIButton? {
            visibleControls(in: view).first { $0.accessibilityLabel == "Undo dictation" }
        }

        // The cursor sits after only "Ja.", a short suffix of the dictation, and the dictation is
        // no longer in the field: Undo must not delete the foreign "Ja." before the cursor.
        let field = FixtureTextTarget(text: "Ja. Morgen.")
        let view = keyboard(field)
        field.adjustTextPosition(byCharacterOffset: 3 - field.cursorIndex)
        view.didInsertDictation("Sag einfach Ja.", before: "Ja.", after: "")
        view.textDidChange()
        XCTAssertNil(undo(view), "a short suffix is not proof of the whole dictation")
        XCTAssertEqual(field.text, "Ja. Morgen.")
        XCTAssertEqual(field.cursorIndex, 3)

        // With the full dictation still after the cursor, Undo removes only that dictation.
        let field2 = FixtureTextTarget(text: "Ja. Morgen. ")
        let view2 = keyboard(field2)
        let before = field2.documentContextBeforeInput ?? ""
        let after = field2.documentContextAfterInput ?? ""
        field2.insertText("Sag einfach Ja.")
        view2.didInsertDictation("Sag einfach Ja.", before: before, after: after)
        field2.adjustTextPosition(byCharacterOffset: 3 - field2.cursorIndex)
        view2.textDidChange()
        try XCTUnwrap(undo(view2)).sendActions(for: .touchUpInside)
        XCTAssertEqual(field2.text, "Ja. Morgen. ")
        XCTAssertEqual(field2.cursorIndex, 3)
    }

    private func visibleControls(in view: UIView) -> [UIButton] {
        view.subviews.filter { !$0.isHidden && $0.alpha > 0 }.flatMap { ($0 as? UIButton).map { [$0] } ?? [] + visibleControls(in: $0) }
    }

    private func visibleLabels(in view: UIView) -> [String] {
        view.subviews.filter { !$0.isHidden && $0.alpha > 0 }.flatMap { ($0 as? UILabel)?.text.map { [$0] } ?? [] + visibleLabels(in: $0) }
    }

    private func controls(in view: UIView) -> [UIControl] {
        view.subviews.flatMap { ($0 as? UIControl).map { [$0] } ?? [] + controls(in: $0) }
    }

    private func labels(in view: UIView) -> [String] {
        controls(in: view).compactMap(\.accessibilityLabel)
    }
}

/// Apple's translator stood in for: `status` for every pair, and `replies` answered in turn (a
/// translation, or an error thrown), echoing the text once they run out.
@MainActor
final class StubTranslator {
    var status: LanguageAvailability.Status = .installed
    var replies: [Result<String, any Error>] = []
    /// What each translation was asked to translate.
    var inputs: [String] = []

    var engine: TranslationEngine {
        TranslationEngine(
            status: { [unowned self] _, _ in self.status },
            translate: { [unowned self] text, _, _ in
                self.inputs.append(text)
                return try (self.replies.isEmpty ? .success(text) : self.replies.removeFirst()).get()
            }
        )
    }
}

/// Build 36: the one-tap correction bar after a dictation.
@MainActor
final class DictationCorrectionBarTests: XCTestCase {
    private var appGroup: AppGroupPin?

    override func setUp() async throws {
        appGroup = try AppGroupPin()
    }

    override func tearDown() async throws {
        appGroup?.restore()
        appGroup = nil
    }

    private func isCorrectionBar(_ view: FullKeyboardView) -> Bool {
        if case .correction = view.stripView.content { return true }
        return false
    }

    private func keyboard(_ field: FixtureTextTarget) -> FullKeyboardView {
        let view = FullKeyboardView(model: KeyboardViewModel(), target: field)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: 262)
        view.layoutIfNeeded()
        return view
    }

    private func dictate(
        _ text: String,
        into field: FixtureTextTarget,
        at cursor: Int? = nil,
        alternatives: [DictationAlternative]
    ) -> FullKeyboardView {
        let view = keyboard(field)
        if let cursor { field.adjustTextPosition(byCharacterOffset: cursor - field.cursorIndex) }
        let before = field.documentContextBeforeInput ?? ""
        let after = field.documentContextAfterInput ?? ""
        field.insertText(text)
        view.didInsertDictation(text, before: before, after: after, alternatives: alternatives)
        return view
    }

    func testOneTapReplacesExactDictationWordLearnsItAndKeepsUndo() throws {
        let field = FixtureTextTarget()
        let inserted = "Ich gehe ins Studio."
        let view = dictate(
            inserted, into: field,
            alternatives: [DictationAlternative(original: "Studio", replacement: "Studium")]
        )
        XCTAssertEqual(view.stripView.debugStripVisibility.slotWords, ["Studium"])
        XCTAssertNotNil(view.stripView.shownUndoTitle)

        view.stripView.onSelectAlternative?(DictationAlternative(original: "Studio", replacement: "Studium"))
        XCTAssertEqual(field.text, "Ich gehe ins Studium.")
        XCTAssertEqual(field.cursorIndex, field.text.count)
        XCTAssertFalse(isCorrectionBar(view), "chosen alternative leaves the bar")
        XCTAssertTrue(CustomVocabularySettings().terms.contains("Studium"), "choice is learned immediately")
        XCTAssertNotNil(view.stripView.shownUndoTitle, "Undo still works for the corrected dictation")

        // Undo takes back the whole corrected dictation, not just the replaced word.
        view.stripView.onUndoDictation?()
        XCTAssertEqual(field.text, "")
    }

    func testOneTapReplacesOnlyTheAffectedWordMidDictation() throws {
        let field = FixtureTextTarget(text: "Hi. ")
        let inserted = "Das kostet 15,50 € heute."
        let view = dictate(
            inserted, into: field,
            alternatives: [DictationAlternative(original: "15,50 €", replacement: "15,50 Euro")]
        )
        XCTAssertEqual(view.stripView.debugStripVisibility.slotWords, ["15,50 Euro"])
        let replacement = try XCTUnwrap(view.stripView.onSelectAlternative)
        replacement(DictationAlternative(original: "15,50 €", replacement: "15,50 Euro"))
        XCTAssertEqual(field.text, "Hi. Das kostet 15,50 Euro heute.")
        XCTAssertEqual(field.cursorIndex, field.text.count)
    }

    func testMovedCursorHidesTheCorrectionBarAndATapDeletesNothing() {
        let field = FixtureTextTarget()
        let inserted = "Ich gehe ins Studio."
        let view = dictate(
            inserted, into: field,
            alternatives: [DictationAlternative(original: "Studio", replacement: "Studium")]
        )
        field.adjustTextPosition(byCharacterOffset: -4)
        view.textDidChange()
        XCTAssertFalse(isCorrectionBar(view), "cursor move hides the correction bar")
        XCTAssertNil(view.stripView.shownUndoTitle, "the whole correction bar is gone")

        let staleTap = view.stripView.onSelectAlternative
        staleTap?(DictationAlternative(original: "Studio", replacement: "Studium"))
        XCTAssertEqual(field.text, inserted, "nothing is deleted or replaced after the cursor moved")
        XCTAssertEqual(field.cursorIndex, inserted.count - 4)
    }

    func testAShortSuffixIsNeverProofAndDeletesNothing() {
        let field = FixtureTextTarget(text: "Ja. Morgen.")
        field.adjustTextPosition(byCharacterOffset: 3 - field.cursorIndex)
        let view = keyboard(field)
        view.didInsertDictation(
            "Sag einfach Ja.", before: "Ja.", after: "",
            alternatives: [DictationAlternative(original: "Ja", replacement: "Jawohl")]
        )
        view.stripView.onSelectAlternative?(DictationAlternative(original: "Ja", replacement: "Jawohl"))
        XCTAssertEqual(field.text, "Ja. Morgen.")
        XCTAssertEqual(field.cursorIndex, 3)
    }

    func testDismissCrossClearsTheCorrectionBarWithoutTouchingTheField() {
        let field = FixtureTextTarget()
        let inserted = "Ich gehe ins Studio."
        let view = dictate(
            inserted, into: field,
            alternatives: [DictationAlternative(original: "Studio", replacement: "Studium")]
        )
        view.stripView.onDismissAlternatives?()
        XCTAssertEqual(field.text, inserted)
        XCTAssertFalse(isCorrectionBar(view))
        XCTAssertNil(view.stripView.shownUndoTitle)
    }

    func testPendingLiveAlternativesReachTheStripForTheInsertedText() {
        let field = FixtureTextTarget()
        let inserted = "Ich gehe ins Studio."
        let view = keyboard(field)
        let bridge = KeyboardBridge()
        bridge.pendingDictationAlternatives = KeyboardPendingAlternatives(
            alternatives: [DictationAlternative(original: "studio", replacement: "studium")]
        )
        let before = field.documentContextBeforeInput ?? ""
        let after = field.documentContextAfterInput ?? ""
        field.insertText(inserted)
        view.didInsertDictation(inserted, before: before, after: after)
        XCTAssertEqual(view.stripView.debugStripVisibility.slotWords, ["Studium"])
        XCTAssertNil(bridge.pendingDictationAlternatives, "consumed once")
    }
}
