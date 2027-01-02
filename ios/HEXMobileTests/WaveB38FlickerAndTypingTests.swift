import Combine
import os
import UIKit
import XCTest
@testable import Tell

@MainActor
final class WaveB38FlickerAndTypingTests: XCTestCase {
    private var pin: AppGroupPin?
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        pin = try AppGroupPin()
        suite = "tell.b38.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults?.removePersistentDomain(forName: suite)
        pin?.restore()
        pin = nil
    }

    private func keyboard(
        _ field: FixtureTextTarget, languages: [KeyboardLanguage] = [.english], access: Bool = false
    ) -> FullKeyboardView {
        let model = KeyboardViewModel()
        model.hasFullAccess = access
        model.dictationLanguage = "de-DE"
        let settings = LanguageSettings(defaults: defaults)
        settings.keyboardLanguages = languages
        settings.currentKeyboardLanguage = languages.first
        let view = FullKeyboardView(model: model, target: field)
        view.languageSettings = settings
        view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
        view.layoutIfNeeded()
        view.playInputClick = {}
        view.engine.autocorrect.isEnabled = false
        return view
    }

    private func center(_ kind: KeyKind, _ view: FullKeyboardView) throws -> CGPoint {
        let frame = try XCTUnwrap(view.engine.layout.key(kind)).frame
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    private func slide(_ view: FullKeyboardView, dx: CGFloat, dy: CGFloat = 0, duration: TimeInterval = 0.1) throws {
        let start = try center(.space, view)
        let end = CGPoint(x: start.x + dx, y: start.y + dy)
        view.plane.began(id: 1, sample: .init(point: start, timestamp: 0))
        view.plane.moved(id: 1, sample: .init(point: end, timestamp: duration / 2))
        view.plane.ended(id: 1, sample: .init(point: end, timestamp: duration))
    }

    func testSwipeUsesUIKitTimesAndBothThresholds() throws {
        let field = FixtureTextTarget()
        let view = keyboard(field, access: true)
        var steps: [Int] = []
        view.engine.onLanguageSwipe = { steps.append($0) }
        for distance: CGFloat in [9, 15, 23, 24, 31] {
            try slide(view, dx: distance)
        }
        try slide(view, dx: 33, dy: 23)
        try slide(view, dx: -42, duration: 0.35)
        XCTAssertEqual(field.text, String(repeating: " ", count: 7))
        XCTAssertEqual(steps, [])
        try slide(view, dx: 32)
        try slide(view, dx: -33, dy: 22)
        XCTAssertEqual(steps, [-1, 1])
        XCTAssertEqual(field.text.count, 7)
    }

    func testRolloverAlwaysFinishesSpaceBeforeLetterEvenWhenSpaceLiftsLast() throws {
        for dx: CGFloat in [9, 15, 23, 24, 31, 40] {
            let field = FixtureTextTarget(text: "hi")
            let view = keyboard(field, access: true)
            let space = try center(.space, view)
            let drift = CGPoint(x: space.x + dx, y: space.y)
            let letter = try center(.character("a"), view)
            view.engine.touchBegan(id: 1, at: space)
            view.engine.touchMoved(id: 1, to: drift)
            view.engine.touchBegan(id: 2, at: letter)
            XCTAssertEqual(field.text, "hi ", "drift \(dx)")
            view.engine.touchEnded(id: 2, at: letter)
            view.engine.touchEnded(id: 1, at: drift)
            XCTAssertEqual(field.text, "hi a")
            XCTAssertEqual(view.model.dictationLanguage, "de-DE")
        }
    }

    func testReturningInsideHoldRadiusCanStillStartTrackpad() throws {
        let field = FixtureTextTarget(text: "hi")
        let view = keyboard(field, access: true)
        let space = try center(.space, view)
        view.engine.touchBegan(id: 1, at: space)
        view.engine.touchMoved(id: 1, to: CGPoint(x: space.x + 23, y: space.y))
        view.engine.holdSpace(forTouch: 1)
        XCTAssertFalse(view.engine.isTrackpadActive)
        view.engine.touchMoved(id: 1, to: space)
        view.engine.holdSpace(forTouch: 1)
        XCTAssertTrue(view.engine.isTrackpadActive)
        view.engine.touchEnded(id: 1, at: space)
        XCTAssertEqual(field.text, "hi")
        XCTAssertEqual(view.model.dictationLanguage, "de-DE")
    }

    func testLanguagePriorityWithAndWithoutFullAccess() throws {
        for access in [false, true] {
            let field = FixtureTextTarget()
            let view = keyboard(field, languages: [.english, .german], access: access)
            XCTAssertNil(view.engine.layout.key(.character("ü")))
            try slide(view, dx: -40)
            XCTAssertEqual(view.engine.language, .german)
            XCTAssertEqual(view.engine.autocorrect.language, .german)
            XCTAssertNotNil(view.engine.layout.key(.character("ü")))
            XCTAssertEqual(field.text, "")
            try slide(view, dx: 40)
            XCTAssertEqual(view.engine.language, .english)
            XCTAssertNil(view.engine.layout.key(.character("ü")))
        }
        let field = FixtureTextTarget()
        let single = keyboard(field, access: true)
        let layout = single.engine.layout
        try slide(single, dx: -40)
        XCTAssertEqual(single.model.dictationLanguage, "en-US")
        XCTAssertEqual(single.engine.layout, layout)
        XCTAssertEqual(field.text, "")
        let denied = keyboard(field)
        XCTAssertFalse(denied.engine.spaceLanguageSwipeEnabled)
        try slide(denied, dx: -40)
        XCTAssertEqual(field.text, " ")
        XCTAssertEqual(denied.model.dictationLanguage, "de-DE")
    }

    func testTapAndHoldKeepPreparedCaptureAndMenuOpensHistory() throws {
        let view = keyboard(FixtureTextTarget(), access: true)
        var events: [String] = []
        view.model.onHexKeyPress = { _ in events.append("prepare") }
        view.model.onHexKeyAbandon = { events.append("abandon") }
        view.model.onLocalDictateTap = { events.append("start") }
        view.model.onStopTap = { events.append("stop") }
        view.model.onShowRecentDictations = { events.append("history") }
        let key = view.hexKey
        key.beginPress(at: .zero, pressedAt: 1)
        key.holdElapsed()
        XCTAssertTrue(view.isHoldingToDictate)
        XCTAssertEqual(events, ["prepare", "start"])
        key.endPress(at: .zero)
        XCTAssertFalse(view.isHoldingToDictate)
        XCTAssertEqual(events, ["prepare", "start", "stop"])
        events.removeAll()
        key.beginPress(at: .zero, pressedAt: 2)
        key.endPress(at: .zero)
        XCTAssertEqual(events, ["prepare", "start"])
        events.removeAll()
        key.beginPress(at: .zero, pressedAt: 3)
        key.movePress(to: CGPoint(x: 0, y: 20))
        let menu = try XCTUnwrap(view.subviews.compactMap { $0 as? HexStyleMenuView }.first)
        menu.layoutIfNeeded()
        func findRecent(_ v: UIView) -> UIView? {
            if v.accessibilityIdentifier == "tell.menu.recent" { return v }
            for child in v.subviews {
                if let found = findRecent(child) { return found }
            }
            return nil
        }
        let recent = try XCTUnwrap(findRecent(menu))
        XCTAssertGreaterThanOrEqual(recent.bounds.height, 44)
        let point = recent.convert(CGPoint(x: recent.bounds.midX, y: recent.bounds.midY), to: menu)
        key.endPress(at: menu.convert(point, to: key))
        XCTAssertNil(menu.superview)
        XCTAssertEqual(events, ["prepare", "abandon", "history"])
    }

    func testBridgeDeliverySurvivesHistoryPasteAndKeyboardRecreation() {
        let bridge = KeyboardBridge(defaults: defaults)
        let document = UUID()
        let snap = KeyboardSnapshot(
            state: .ready, heartbeat: 100, expiresAt: 200, resultID: "A", resultExpiresAt: 130,
            transcript: "Hello", targetDocument: document
        )
        bridge.publish(snap)
        XCTAssertEqual(bridge.delivery(of: snap, in: document, at: 101), .insert)
        XCTAssertEqual(bridge.delivery(of: snap, in: UUID(), at: 101), .offer)
        bridge.recordDelivery(resultID: "A")
        bridge.recordDelivery(resultID: "recent-B")
        XCTAssertEqual(bridge.lastInsertedResultID, "A")
        bridge.recordDelivery(resultID: "C")
        let reopened = KeyboardBridge(defaults: defaults)
        let replay = reopened.keyboardSnapshot()
        XCTAssertEqual(replay.resultID, "A")
        XCTAssertTrue(reopened.hasDelivered("A"))
        XCTAssertFalse(reopened.hasDelivered("recent-B"))
        XCTAssertEqual(reopened.delivery(of: replay, in: document, at: 105), .ignore)
        XCTAssertEqual(reopened.delivery(of: replay, in: UUID(), at: 105), .ignore)
        XCTAssertEqual(reopened.delivery(of: replay, in: document, at: 131), .ignore)
        for i in 1...31 { reopened.recordDelivery(resultID: "next-\(i)") }
        XCTAssertFalse(reopened.hasDelivered("A"))
        XCTAssertTrue(reopened.hasDelivered("C"))
    }

    func testAbandonBeforeDelayedWarmStartNeverReattachesAndNextJobStillWorks() {
        let bridge = KeyboardBridge(defaults: defaults)
        bridge.abandonWarmJob("old")
        func publish(_ id: String) {
            bridge.publish(KeyboardSnapshot(state: .recording, heartbeat: 100, expiresAt: 200, jobID: id))
        }
        publish("old")
        let reopened = KeyboardBridge(defaults: defaults)
        let snapshot = reopened.keyboardSnapshot()
        XCTAssertNil(snapshot.reattachableWarmJobID(at: 101))
        XCTAssertFalse(snapshot.isWarmActiveForKeyboard(armedJobID: nil, activeJobID: nil, at: 101))
        publish("new")
        XCTAssertEqual(reopened.keyboardSnapshot().reattachableWarmJobID(at: 101), "new")
    }

    func testAutoShiftChangesImmediatelyAndSuggestionsDoNotDirtyKeys() throws {
        let view = keyboard(FixtureTextTarget())
        let engine = view.engine
        let a = try XCTUnwrap(engine.layout.key(.character("a")))
        XCTAssertTrue(engine.keycapsUppercase)
        XCTAssertEqual(engine.keycapLabel(for: a), "A")
        let point = try center(a.kind, view)
        engine.touchBegan(id: 1, at: point)
        engine.touchEnded(id: 1, at: point)
        XCTAssertEqual(engine.keycapLabel(for: a), "a")
        XCTAssertFalse(view.plane.refreshKeysIfNeeded())
        engine.refreshSuggestions()
        XCTAssertFalse(view.plane.refreshKeysIfNeeded())
        let numbersKey = try XCTUnwrap(engine.layout.key(.layerSwitch(.numbers)))
        let switchPoint = try center(numbersKey.kind, view)
        engine.touchBegan(id: 2, at: switchPoint)
        engine.touchEnded(id: 2, at: switchPoint)
        XCTAssertEqual(engine.layout.layer, .numbers)
        XCTAssertFalse(view.plane.refreshKeysIfNeeded(), "123 page switch settles immediately in one pass")
    }

    func testInterruptedRollSnapsAtBothScalesAndPreservesGraphemes() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let view = keyboard(FixtureTextTarget())
        window.addSubview(view)
        window.isHidden = false
        defer {
            StripMotion.reduceMotionOverrideForTesting = nil
            window.isHidden = true
            view.removeFromSuperview()
        }
        let strip = view.stripView
        strip.appearing = false
        for scale: CGFloat in [2, 3] {
            strip.traitOverrides.displayScale = scale
            StripMotion.reduceMotionOverrideForTesting = false
            for text in ["Tage", "Tages", "Tag", "Ta", "Tages", "Öfen", "Öl", "Äpfel"] {
                let word = KeyboardSuggestion(displayText: text, replacement: text, kind: .secondary)
                strip.update(suggestions: [word, word, word], showsUndo: false, statusText: nil)
                strip.layoutIfNeeded()
            }
            XCTAssertTrue(strip.debugHasActiveSlotRollAnimation)
            StripMotion.reduceMotionOverrideForTesting = true
            NotificationCenter.default.post(name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
            XCTAssertFalse(strip.debugHasActiveSlotRollAnimation)
            for index in 0..<3 {
                let glyphs = strip.debugSlotGlyphFrames(at: index)
                XCTAssertEqual(glyphs.map(\.text).joined(), "Äpfel")
                for glyph in glyphs {
                    for value in [glyph.frame.minX, glyph.frame.minY] {
                        XCTAssertEqual(value * scale, (value * scale).rounded(), accuracy: 0.001)
                    }
                }
            }
        }
    }

    func testClean120HzPageAndSlotRollsUseProMotionLayersAndRespectReduceMotion() throws {
        defer { StripMotion.reduceMotionOverrideForTesting = nil }
        StripMotion.reduceMotionOverrideForTesting = false

        // Verify the keyboard extension enables 120 Hz ProMotion in its Info.plist.
        if let pluginsURL = Bundle.main.builtInPlugInsURL {
            let keyboardPlist = pluginsURL
                .appendingPathComponent("TellKeyboard.appex/Info.plist")
            if let plist = NSDictionary(contentsOf: keyboardPlist) {
                XCTAssertEqual(plist["CADisableMinimumFrameDurationOnPhone"] as? Bool, true)
            }
        }

        // Attach keyboard to a live window so GPU layer animations activate cleanly.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let view = keyboard(FixtureTextTarget())
        window.addSubview(view)
        window.isHidden = false
        defer { window.isHidden = true; view.removeFromSuperview() }
        view.layoutIfNeeded()
        view.stripView.appearing = false

        // 1. Suggestion letter-rolling: GPU 120 Hz animation on change, zero animation on same word or Reduce Motion.
        func word(_ s: String) -> KeyboardSuggestion {
            KeyboardSuggestion(displayText: s, replacement: s, kind: .secondary)
        }
        view.stripView.update(suggestions: [word("schon"), word("hallo"), word("welt")], showsUndo: false, statusText: nil)
        view.stripView.layoutIfNeeded()
        view.stripView.update(suggestions: [word("schön"), word("hallo"), word("welt")], showsUndo: false, statusText: nil)
        XCTAssertTrue(view.stripView.debugHasActiveSlotRollAnimation)
        XCTAssertEqual(view.stripView.debugActiveSlotRollPreferredFPS, 120)

        // Switching away from suggestions clears hidden slots so no stale ghost word remains.
        view.stripView.update(suggestions: [], showsUndo: false, statusText: "Wird verarbeitet…")
        XCTAssertEqual(view.stripView.debugStripVisibility.slotWords, [])
        XCTAssertFalse(view.stripView.debugHasActiveSlotRollAnimation)

        // 2. 123 ↔ ABC page roll: GPU 120 Hz layer cross-roll without needing extra refresh passes.
        let numbersKey = try XCTUnwrap(view.engine.layout.key(.layerSwitch(.numbers)))
        let switchPoint = try center(numbersKey.kind, view)
        view.engine.touchBegan(id: 1, at: switchPoint)
        view.engine.touchEnded(id: 1, at: switchPoint)
        XCTAssertEqual(view.engine.layout.layer, .numbers)
        XCTAssertTrue(view.plane.debugHasActivePageRollAnimation)
        XCTAssertEqual(view.plane.debugActivePageRollPreferredFPS, 120)
        XCTAssertFalse(view.plane.refreshKeysIfNeeded(), "GPU roll requires zero extra CPU draw passes")

        // 3. Reduce Motion snaps both rolls immediately with zero layer animations.
        StripMotion.reduceMotionOverrideForTesting = true
        view.stripView.update(suggestions: [word("eins"), word("zwei"), word("drei")], showsUndo: false, statusText: nil)
        view.stripView.update(suggestions: [word("vier"), word("zwei"), word("drei")], showsUndo: false, statusText: nil)
        XCTAssertFalse(view.stripView.debugHasActiveSlotRollAnimation)

        let lettersKey = try XCTUnwrap(view.engine.layout.key(.layerSwitch(.letters)))
        let backPoint = try center(lettersKey.kind, view)
        view.engine.touchBegan(id: 2, at: backPoint)
        view.engine.touchEnded(id: 2, at: backPoint)
        XCTAssertEqual(view.engine.layout.layer, .letters)
        XCTAssertFalse(view.plane.debugHasActivePageRollAnimation)

        // 4. Kerning & pixel alignment: "Test" kerns 'e' tighter under 'T' and lands on exact device pixels.
        view.stripView.update(suggestions: [word("Test"), word("Tage"), word("We")], showsUndo: false, statusText: nil)
        view.stripView.layoutIfNeeded()
        let scale = max(1, view.stripView.traitCollection.displayScale)
        let testGlyphs = view.stripView.debugSlotGlyphFrames(at: 0)
        XCTAssertEqual(testGlyphs.map(\.text), ["T", "e", "s", "t"])
        for glyph in testGlyphs {
            XCTAssertEqual((glyph.frame.origin.x * scale).rounded(), glyph.frame.origin.x * scale, accuracy: 0.001, "glyph x must sit on exact device pixel")
            XCTAssertEqual((glyph.frame.origin.y * scale).rounded(), glyph.frame.origin.y * scale, accuracy: 0.001, "glyph y must sit on exact device pixel")
        }
        let font = UIFont.systemFont(ofSize: 17, weight: .regular)
        let unkernedTWidth = ("T" as NSString).size(withAttributes: [.font: font]).width
        let actualAdvanceTe = testGlyphs[1].frame.origin.x - testGlyphs[0].frame.origin.x
        XCTAssertLessThan(actualAdvanceTe, unkernedTWidth - 0.5, "kerning must pull 'e' under 'T' instead of colliding with 's'")

        // 5. Optional number row (`row == -2`) must render in its own label layer so digits 1–0 stay visible.
        let savedNumberRow = FullKeyboardSettings().numberRow
        defer { FullKeyboardSettings().numberRow = savedNumberRow }
        FullKeyboardSettings().numberRow = true
        view.prepareForField()
        view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
        view.layoutIfNeeded()
        _ = view.plane.refreshKeysIfNeeded()
        let characterRows = Set(view.engine.layout.keys.compactMap { key -> Int? in
            if case .character = key.kind { return key.row }
            return nil
        })
        XCTAssertTrue(characterRows.contains(KeyboardLayout.numberRowIndex), "number row must be active in layout")
        let expectedSlots = Set(characterRows.compactMap(KeyboardKeyPlaneView.labelLayerSlot(for:)))
        XCTAssertEqual(expectedSlots.count, characterRows.count, "every character row must map to a label layer slot")
        XCTAssertEqual(Set(view.plane.debugRenderedCharacterRowSlots), expectedSlots, "every character row including digits 1–0 must render")
    }

    func testDividerContinuityAndCorrectionHoldIsolation() throws {
        let strip = KeyboardStripView(frame: CGRect(x: 0, y: 0, width: 330, height: 44))
        func word(_ s: String) -> KeyboardSuggestion {
            KeyboardSuggestion(displayText: s, replacement: s, kind: .secondary)
        }
        let words = [word("one"), word("two"), word("three")]
        strip.update(suggestions: words, showsUndo: false, statusText: nil)
        strip.layoutIfNeeded()
        let divider = try XCTUnwrap(strip.layer.sublayers?.first { $0.frame.width == 1 && $0.opacity == 1 })
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.duration = 1
        divider.add(animation, forKey: "continuity")
        let changes = OSAllocatedUnfairLock(initialState: [Float]())
        let observation = divider.observe(\.opacity, options: [.new]) { _, change in
            if let value = change.newValue { changes.withLock { $0.append(value) } }
        }
        strip.update(suggestions: [words[0], word("second"), words[2]], showsUndo: false, statusText: nil)
        observation.invalidate()
        XCTAssertFalse(changes.withLock { $0.contains(0) })
        XCTAssertNotNil(divider.animation(forKey: "continuity"))
        XCTAssertEqual(strip.debugStripVisibility.dividers, [true, true, false])
        var held: [String] = []
        strip.onHoldSuggestion = { held.append($0.displayText) }
        strip.holdSuggestion(in: 1)
        XCTAssertEqual(held, ["second"])
        let choices = [DictationAlternative(original: "one", replacement: "won")]
        strip.update(suggestions: words, showsUndo: true, statusText: nil, alternatives: choices)
        strip.holdSuggestion(in: 1)
        strip.update(suggestions: [word("four")], showsUndo: true, statusText: nil, alternatives: choices)
        strip.holdSuggestion(in: 1)
        XCTAssertEqual(held, ["second"])
        XCTAssertEqual(strip.content, .correction(choices))
    }

    func testCorrectionWaitsForProxyAndOnlyMatchingResultMayConsumeIt() throws {
        let bridge = KeyboardBridge()
        let field = FixtureTextTarget()
        let view = keyboard(field, access: true)
        let choices = [DictationAlternative(original: "Studio", replacement: "Studium")]
        bridge.pendingDictationAlternatives = KeyboardPendingAlternatives(alternatives: choices, resultID: "A")
        XCTAssertTrue(bridge.takePendingDictationAlternatives(for: "Studio", resultID: "recent-B").isEmpty)
        XCTAssertEqual(bridge.pendingDictationAlternatives?.resultID, "A")
        view.didInsertDictation("Studio", resultID: "A")
        XCTAssertNil(bridge.pendingDictationAlternatives)
        XCTAssertNil(view.stripView.shownUndoTitle)
        view.textDidChange()
        XCTAssertNil(view.stripView.shownUndoTitle)
        field.insertText("Studio")
        view.textDidChange()
        XCTAssertEqual(view.stripView.content, .correction(choices))
        field.adjustTextPosition(byCharacterOffset: -1)
        view.textDidChange()
        XCTAssertNil(view.stripView.shownUndoTitle)
        let legacy = Data(#"{"alternatives":[],"createdAt":10}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(KeyboardPendingAlternatives.self, from: legacy).resultID)
    }

    func testHostEchoKeepsTapAndDoubleSpaceButForeignEditsResetThem() throws {
        let field = FixtureTextTarget()
        field.autocapitalizationType = UITextAutocapitalizationType.none
        let view = keyboard(field)
        let engine = view.engine
        engine.clock = { 10 }
        func tap(_ kind: KeyKind) throws {
            let at = try center(kind, view)
            engine.touchBegan(id: 1, at: at)
            engine.touchEnded(id: 1, at: at)
            view.textDidChange()
            view.textDidChange()
        }
        try tap(.character("h"))
        try tap(.character("i"))
        XCTAssertEqual(engine.tokenTaps.count, 2)
        try tap(.delete)
        XCTAssertEqual(engine.tokenTaps.count, 1)
        try tap(.character("i"))
        try tap(.space)
        XCTAssertEqual(engine.lastSpaceAt, 10)
        try tap(.space)
        XCTAssertEqual(field.text, "hi. ")
        try tap(.character("a"))
        field.insertText("paste")
        view.textDidChange()
        XCTAssertTrue(engine.tokenTaps.isEmpty)
        try tap(.space)
        field.adjustTextPosition(byCharacterOffset: -1)
        view.textDidChange()
        XCTAssertNil(engine.lastSpaceAt)
        try tap(.character("b"))
        field.documentIdentifier = UUID()
        view.textDidChange()
        XCTAssertTrue(engine.tokenTaps.isEmpty)
    }

    func testPresenceOnlyWritesOnFieldChangeOrAfterTwoSeconds() {
        var gate = KeyboardPresence.Publication()
        let doc = UUID()
        XCTAssertTrue(gate.shouldPublish(at: 1, document: doc, field: 0))
        for i in 1...19 {
            XCTAssertFalse(gate.shouldPublish(at: 1 + Double(i) / 10, document: doc, field: 0))
        }
        XCTAssertTrue(gate.shouldPublish(at: 3, document: doc, field: 0))
        XCTAssertTrue(gate.shouldPublish(at: 3.1, document: doc, field: 1))
        XCTAssertTrue(gate.shouldPublish(at: 3.2, document: UUID(), field: 1))
        XCTAssertTrue(gate.shouldPublish(at: 3.3, document: nil, field: 1))
        XCTAssertFalse(gate.shouldPublish(at: 3.4, document: nil, field: 1))
        XCTAssertTrue(gate.shouldPublish(at: 3.5, document: nil, field: 1, force: true))
    }

    func testBridgePublishesOnlyChangedProperties() {
        let model = KeyboardViewModel()
        var updates = 0
        let subscription = model.objectWillChange.sink { updates += 1 }
        defer { subscription.cancel() }
        for tick in 1...3 {
            model.applyBridgeState(
                hasFullAccess: true, snapshot: .offline, isModelInstalled: true,
                style: .polished, now: Double(tick), animated: false
            )
        }
        XCTAssertEqual(updates, 1)
    }
}
