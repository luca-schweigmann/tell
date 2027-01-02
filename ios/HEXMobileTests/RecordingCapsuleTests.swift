import SwiftUI
import UIKit
import XCTest
@testable import Tell

/// While Tell listens, the capsule above row one replaces only the suggestions: every key
/// stays usable, and stop and cancel stay reachable on both sides.
@MainActor
final class RecordingCapsuleTests: XCTestCase {
    private var systemVersion = 0

    override func setUp() async throws {
        systemVersion = KeyboardLanguage.systemMajorVersion
        KeyboardLanguage.systemMajorVersion = 27
    }

    override func tearDown() async throws {
        KeyboardLanguage.systemMajorVersion = systemVersion
    }

    #if targetEnvironment(simulator)
    func testHistoryAndRecordingInTheSameTab() async throws {
        let suite = "tell.verlauf.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let transcriber = ControlledTranscriber()
        let controller = DictationController(
            audio: FakeAudioManager(), keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: transcriber, transcriberFactory: { transcriber }, autoPrepareOnInit: false,
            recordings: .forTest()
        )
        let companion = TellCompanionStore()
        let samples = [
            "Ich bin schon am See. Komm einfach zum kleinen Steg hinter dem Bootshaus.",
            "Für die Tour am Samstag brauchen wir noch eine Karte, zwei Stirnlampen und die blaue Thermoskanne.",
            "Danke für die Bilder! Das zweite mit dem Nebel über dem Wasser gefällt mir am besten.",
            "Wann fährt die letzte Fähre von Meersburg nach Konstanz?",
            "Die Route am Ufer ist drei Kilometer länger, aber wir kommen direkt am Leuchtturm vorbei.",
            "Passt, dann sehen wir uns morgen um acht.",
            "Die Abzüge sind fertig. Ich bringe sie am Freitag mit ins Atelier."
        ]
        let entries = samples.enumerated().map { index, text in
            TellHistoryEntry(id: "test-\(index)", text: text,
                             createdAt: Date().addingTimeInterval(-Double(300 * index)), source: .keyboard,
                             language: "de-DE", durationSeconds: 6)
        }
        companion.loadSnapshotFixture(history: entries, meetings: [], glossary: TellGlossary(), snippets: TellSnippetBook())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        controller.applyFixturePhase(.ready)
        let tabs = TabView {
            Tab("Verlauf", systemImage: "clock") {
                TellVerlaufView(dictation: controller, companion: companion, setupMonitor: KeyboardSetupMonitor(),
                                keyboardSpeech: KeyboardSpeechPreparation(), onOpenSetup: {}, onOpenSettings: {})
            }
            Tab("Meetings", systemImage: "person.2") { EmptyView() }
            Tab("Wörter", systemImage: "character.book.closed") { EmptyView() }
            Tab(role: .search) { EmptyView() }
        }
        let host = UIHostingController(rootView: tabs)
        window.rootViewController = host
        window.makeKeyAndVisible()
        let se = CGSize(width: 375, height: 667)
        let maxPhone = CGSize(width: 440, height: 956)
        let cases: [(String, CGSize, UIContentSizeCategory)] = [
            ("", window.bounds.size, .large), ("gross-", window.bounds.size, .accessibilityLarge),
            ("se-", se, .large), ("se-gross-", se, .accessibilityLarge),
            ("max-", maxPhone, .large), ("max-gross-", maxPhone, .accessibilityLarge)
        ]
        for (label, size, type) in cases {
            window.frame = CGRect(origin: .zero, size: size)
            window.traitOverrides.preferredContentSizeCategory = type
            for dark in [false, true] {
                window.overrideUserInterfaceStyle = dark ? .dark : .light
                for active in [false, true] {
                    controller.applyFixturePhase(active ? .recording : .ready)
                    try await Task.sleep(for: .milliseconds(650))
                    window.layoutIfNeeded()
                    XCTAssertEqual(host.view.bounds.size, size)
                    XCTAssertEqual(host.traitCollection.preferredContentSizeCategory, type)
                    XCTAssertEqual(companion.historyGroups.flatMap(\.items).count, samples.count)
                    let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                        XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
                    }
                    let attachment = XCTAttachment(image: image)
                    attachment.name = "verlauf-\(label)\(dark ? "dunkel" : "hell")-\(active ? "aktiv" : "bereit")"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }
    #endif

    #if targetEnvironment(simulator)
    /// Layout evidence only. A real system switcher is outside the extension's bounds.
    func testPhoneAndHomeButtonTextFields() throws {
        final class NoteTarget: FixtureTextTarget {
            let field = UITextView()
            override func insertText(_ inserted: String) {
                super.insertText(inserted)
                field.text = text
            }
        }
        for home in [false, true] {
            let width: CGFloat = home ? 375 : 402
            let model = KeyboardViewModel()
            model.needsGlobeKey = home
            let note = NoteTarget(text: "Wir treffen uns am Samstag am See")
            let keyboard = FullKeyboardView(model: model, target: note)
            keyboard.engine.phoneSize = home ? .homeButton : .regular
            keyboard.emojiOverride = true
            keyboard.appearanceOverride = false
            keyboard.drawsBackdrop = true
            keyboard.languageOverride = .german
            keyboard.hexPlacementOverride = .stripTrailing
            let canvas = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 154 + keyboard.preferredHeight))
            canvas.backgroundColor = .white
            canvas.overrideUserInterfaceStyle = .light
            // The offscreen text view can retain the simulator's dark colors
            // before joining a window. This fixture always pairs it with light keys.
            note.field.overrideUserInterfaceStyle = .light
            note.field.backgroundColor = .clear
            note.field.textColor = .black
            note.field.frame = CGRect(x: 14, y: 12, width: width - 28, height: 128)
            note.field.font = .preferredFont(forTextStyle: .title3)
            note.field.text = note.text
            canvas.addSubview(note.field)
            keyboard.frame = CGRect(x: 0, y: 154, width: width, height: keyboard.preferredHeight)
            canvas.addSubview(keyboard)
            canvas.layoutIfNeeded()
            let space = try XCTUnwrap(keyboard.engine.layout.key(.space)).frame
            let point = CGPoint(x: space.midX, y: space.midY)
            keyboard.engine.touchBegan(id: 1, at: point)
            keyboard.engine.touchEnded(id: 1, at: point)
            XCTAssertEqual(note.field.text, "Wir treffen uns am Samstag am See ")
            XCTAssertEqual(keyboard.globeButton.isHidden, !home)
            let format = UIGraphicsImageRendererFormat()
            format.scale = home ? 2 : 3
            let image = UIGraphicsImageRenderer(bounds: canvas.bounds, format: format).image {
                canvas.layer.render(in: $0.cgContext)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = home ? "tastatur-feld-se-pruefmass" : "tastatur-feld-iphone"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
    #endif

    func testGermanKeyboardAtRestAndDuringCapture() async throws {
        let cases: [(String, CGFloat, KeyboardPhoneSize, UIContentSizeCategory)] = [
            ("", 402, .regular, .large),
            ("se-", 375, .homeButton, .large), ("max-", 440, .large, .large),
            ("se-gross-", 375, .homeButton, .accessibilityLarge),
            ("max-gross-", 440, .large, .accessibilityLarge)
        ]
        for (label, width, size, type) in cases {
            for dark in [false, true] {
                let model = KeyboardViewModel()
                model.needsGlobeKey = size == .homeButton
                let view = FullKeyboardView(model: model, target: FixtureTextTarget(text: ""))
                view.engine.phoneSize = size
                view.traitOverrides.preferredContentSizeCategory = type
                view.emojiOverride = true
                view.appearanceOverride = dark
                view.drawsBackdrop = true
                view.languageOverride = .german
                view.hexPlacementOverride = .stripTrailing
                view.frame = CGRect(x: 0, y: 0, width: width, height: view.preferredHeight)
                XCTAssertEqual(view.palette.isDark, dark)
                view.layoutIfNeeded()
                let idleKeys = view.engine.layout.keys
                for active in [false, true] {
                    if active {
                        let t = 10_000.0
                        model.configureFixture(snapshot: KeyboardSnapshot(state: .recording, heartbeat: t, expiresAt: t + 60,
                                                                          recordingStartedAt: t - 12, jobID: "test"), now: t)
                        try await waitUntil { view.recordingPanel != nil }
                    }
                    view.layoutIfNeeded()
                    XCTAssertEqual(view.engine.layout.keys, idleKeys)
                    XCTAssertEqual(view.globeButton.isHidden, size != .homeButton)
                    let row = idleKeys.filter { $0.row == 3 }.sorted { $0.frame.minX < $1.frame.minX }
                    let leading = try XCTUnwrap(row.first)
                    let emoji = try XCTUnwrap(view.engine.layout.key(.emoji))
                    XCTAssertEqual(leading.kind, .layerSwitch(.numbers))
                    XCTAssertEqual(emoji.frame.width, leading.frame.width, accuracy: 0.01)
                    // The inset protects a thumb aimed at 123. A globe, when required, has no gap.
                    XCTAssertEqual(leading.hitFrame.maxX, (leading.frame.maxX + emoji.frame.minX) / 2, accuracy: 0.01)
                    XCTAssertEqual(emoji.hitFrame.minX, emoji.frame.minX + 6, accuracy: 0.01)
                    let layout = view.engine.layout
                    XCTAssertEqual(layout.hitTest(CGPoint(x: leading.frame.maxX - 1, y: leading.frame.midY))?.kind, leading.kind)
                    XCTAssertNil(layout.hitTest(CGPoint(x: emoji.frame.minX + 1, y: emoji.frame.midY)))
                    XCTAssertEqual(layout.hitTest(CGPoint(x: emoji.frame.midX, y: emoji.frame.midY))?.kind, .emoji)
                    if let globe = layout.key(.globe) {
                        let space = try XCTUnwrap(layout.key(.space))
                        XCTAssertEqual(emoji.hitFrame.maxX, globe.hitFrame.minX, accuracy: 0.01)
                        XCTAssertEqual(globe.hitFrame.maxX, space.hitFrame.minX, accuracy: 0.01)
                    }
                    XCTAssertEqual(view.engine.layout.key(.globe) != nil, size == .homeButton)
                    for key in ["ü", "ö", "ä"] {
                        XCTAssertNotNil(view.engine.layout.key(.character(key)))
                    }
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 3
                    let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image {
                        view.layer.render(in: $0.cgContext)
                    }
                    let attachment = XCTAttachment(image: image)
                    attachment.name = "tastatur-\(label)\(dark ? "dunkel" : "hell")-\(active ? "aktiv" : "bereit")"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }

    /// After a dictation the keyboard may keep the microphone open (`KeyboardMicHold`): the strip
    /// says so with the seconds left, after the dictation's own Undo, and ✕ closes it. Typing
    /// does not end the 60 s hold anymore.
    func testOpenMicrophoneShowsItsTimeAndClosesOnlyOnCross() async throws {
        let cases: [(String, CGFloat, KeyboardPhoneSize)] = [("", 402, .regular), ("se-", 375, .homeButton)]
        for (label, width, size) in cases {
            for dark in [false, true] {
                let model = KeyboardViewModel()
                model.needsGlobeKey = size == .homeButton
                var ended: [String] = []
                model.onEndMicHold = { ended.append($0) }
                let field = FixtureTextTarget(text: "Bin gleich da")
                let view = FullKeyboardView(model: model, target: field)
                view.engine.phoneSize = size
                view.emojiOverride = true
                view.appearanceOverride = dark
                view.drawsBackdrop = true
                view.languageOverride = .german
                view.hexPlacementOverride = .stripTrailing
                view.frame = CGRect(x: 0, y: 0, width: width, height: view.preferredHeight)
                view.layoutIfNeeded()
                XCTAssertNil(view.micHoldNotice)
                let dictateTarget = view.hexKey.frame
                view.didInsertDictation("Bin gleich da", before: "", after: "")
                model.setMicHoldSecondsLeft(42)
                // The strip follows the model on the next run loop turn.
                try await Task.sleep(for: .milliseconds(150))
                view.layoutIfNeeded()
                XCTAssertEqual(view.hexKey.frame, dictateTarget, "The next tap must reach the same key")
                XCTAssertEqual(view.micHoldNotice?.title, String(localized: "Microphone open"))
                XCTAssertEqual(view.micHoldNotice?.detail, String(localized: "Closes in \(42) s"))
                XCTAssertEqual(view.micHoldNotice?.dismissible, true)
                XCTAssertEqual(view.micHoldNotice?.button, String(localized: "Undo"), "the dictation's Undo stays reachable")
                let format = UIGraphicsImageRendererFormat()
                format.scale = 3
                let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image {
                    view.layer.render(in: $0.cgContext)
                }
                let attachment = XCTAttachment(image: image)
                attachment.name = "mikro-offen-\(label)\(dark ? "dunkel" : "hell")"
                attachment.lifetime = .keepAlways
                add(attachment)
                view.stripView.onOpenNotice?()
                XCTAssertEqual(view.micHoldNotice?.button, "", "Undo used, the microphone stays open")
                XCTAssertEqual(ended, [])
                view.dismissStripNotice()
                XCTAssertEqual(ended, ["closed with ✕"])
                let key = try XCTUnwrap(view.engine.layout.key(.character("a"))).frame
                view.engine.touchBegan(id: 1, at: CGPoint(x: key.midX, y: key.midY))
                view.engine.touchEnded(id: 1, at: CGPoint(x: key.midX, y: key.midY))
                XCTAssertEqual(ended, ["closed with ✕"], "typing keeps the microphone hold open")
                model.setMicHoldSecondsLeft(nil)
                XCTAssertNil(view.micHoldNotice)
            }
        }
    }

    /// While the 60 s mic hold stays warm in the background, the strip yields immediately to
    /// dictation correction alternatives and to typing so suggestions are never blocked.
    func testMicHoldNoticeYieldsToTypingAndCorrectionAlternatives() async throws {
        let model = KeyboardViewModel()
        var ended: [String] = []
        model.onEndMicHold = { ended.append($0) }
        let field = FixtureTextTarget(text: "Hallo Studio")
        let view = FullKeyboardView(model: model, target: field)
        view.languageOverride = .german
        view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
        view.layoutIfNeeded()

        let choices = [DictationAlternative(original: "Studio", replacement: "Studium")]
        view.didInsertDictation("Studio", before: "Hallo ", after: "", alternatives: choices)
        model.setMicHoldSecondsLeft(42)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(view.micHoldNotice, "dictation correction chips must not be hidden by the mic countdown")
        XCTAssertEqual(view.stripView.content, .correction(choices))

        view.didInsertDictation("Hallo", before: "", after: "", alternatives: [])
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNotNil(view.micHoldNotice)

        let key = try XCTUnwrap(view.engine.layout.key(.character("h"))).frame
        view.engine.touchBegan(id: 1, at: CGPoint(x: key.midX, y: key.midY))
        view.engine.touchEnded(id: 1, at: CGPoint(x: key.midX, y: key.midY))
        XCTAssertNil(view.micHoldNotice, "typing yields the strip back to word suggestions")
        XCTAssertEqual(ended, [], "typing keeps the 60 s microphone hold open in the background")

        view.didInsertDictation("Weiter", before: "", after: "", alternatives: [])
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNotNil(view.micHoldNotice, "a fresh dictation restores the mic-open notice")
    }

    /// The trigger may move sides. In either case the same thumb target must finish,
    /// the other cancel, and typing during capture must still reach the host field.
    func testRecordingKeepsLettersAndTheSameFinishActionOnBothSides() async throws {
        for placement in [HexKeyPlacement.stripLeading, .stripTrailing] {
            let field = FixtureTextTarget(text: "")
            field.autocapitalizationType = UITextAutocapitalizationType.none
            let model = KeyboardViewModel()
            let view = FullKeyboardView(model: model, target: field)
            view.languageOverride = .german
            view.hexPlacementOverride = placement
            view.frame = CGRect(x: 0, y: 0, width: 375, height: view.preferredHeight)
            view.layoutIfNeeded()
            var stops = 0, cancels = 0
            model.onStopTap = { stops += 1 }
            model.onCancelTap = { cancels += 1 }
            let keys = view.engine.layout.keys.filter { $0.character != nil }
            let before = view.preferredHeight
            let t: TimeInterval = 10_000
            for phase in [KeyboardDictationState.starting, .recording, .transcribing, .offline] {
                model.configureFixture(snapshot: KeyboardSnapshot(state: phase, heartbeat: t, expiresAt: t + 60,
                                                                  recordingStartedAt: t - 1, jobID: "test"), now: t)
                try await waitUntil { (view.recordingPanel == nil) == (phase == .offline) }
                view.layoutIfNeeded()
                XCTAssertEqual(view.preferredHeight, before)
                XCTAssertEqual(view.engine.layout.keys.filter { $0.character != nil }, keys)
                for key in keys {
                    let center = CGPoint(x: key.frame.midX, y: key.frame.midY)
                    XCTAssertTrue(view.hitTest(center, with: nil) === view.plane, "unreachable letter in \(phase)")
                }
                guard phase != .offline else { continue }
                let panel = try XCTUnwrap(view.recordingPanel)
                let buttons = try self.buttons(in: panel)
                try await waitUntil { buttons.right.isEnabled == (phase == .recording) }
                XCTAssertLessThan(buttons.left.frame.maxX, buttons.right.frame.minX)
                if phase == .recording {
                    let a = try XCTUnwrap(view.engine.layout.key(.character("a")))
                    let sample = TypingLogTouchSample(point: CGPoint(x: a.frame.midX, y: a.frame.midY), timestamp: 0)
                    view.plane.began(id: 60, sample: sample)
                    view.plane.ended(id: 60, sample: sample)
                    XCTAssertEqual(field.text.lowercased(), "a")
                    XCTAssertEqual(stops + cancels, 0)
                    buttons.right.sendActions(for: .touchUpInside)
                    XCTAssertEqual([stops, cancels], [1, 0])
                } else if phase == .transcribing {
                    buttons.left.sendActions(for: .touchUpInside)
                    XCTAssertEqual(cancels, 1)
                }
            }
        }
    }

    /// The controls' actual hit targets must be reachable inside the system's rounded
    /// corners, including next to the edges, and the wave must not take row one's taps.
    func testControlsClearTheRoundedCornersAndLeaveRowOneAlone() async throws {
        let model = KeyboardViewModel()
        let view = FullKeyboardView(model: model, target: FixtureTextTarget(text: ""))
        let width: CGFloat = 402
        view.frame = CGRect(x: 0, y: 0, width: width, height: view.preferredHeight)
        view.layoutIfNeeded()
        let t: TimeInterval = 1_000
        model.applyBridgeState(
            hasFullAccess: true,
            snapshot: KeyboardSnapshot(state: .recording, heartbeat: t, expiresAt: t + 60, recordingStartedAt: t - 1, jobID: "j1"),
            isModelInstalled: true, style: .polished, now: t, clearPending: false, animated: false
        )
        try await waitUntil { view.recordingPanel != nil }
        view.layoutIfNeeded()
        let panel = try XCTUnwrap(view.recordingPanel)
        let controls = try buttons(in: panel)
        let rowOne = view.engine.layout.keys.filter { $0.row == 0 }
        let rowOneTop = try XCTUnwrap(rowOne.map(\.frame.minY).min())
        XCTAssertEqual(rowOneTop, 58, accuracy: 0.001)
        let radius: CGFloat = 30
        for button in [controls.left, controls.right] {
            let size = button.bounds.size
            let center = panel.convert(button.center, to: view)
            let frame = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
            XCTAssertTrue(panel.wellFrame.contains(button.frame))
            XCTAssertGreaterThanOrEqual(frame.minX, HexKeyRecordingPanel.cornerClearance - 0.5)
            XCTAssertLessThanOrEqual(frame.maxX, width - HexKeyRecordingPanel.cornerClearance + 0.5)
            XCTAssertLessThan(frame.maxY, rowOneTop)
            for dx: CGFloat in [-21.5, 21.5] {
                for dy: CGFloat in [-21.5, 21.5] {
                    let point = CGPoint(x: center.x + dx, y: center.y + dy)
                    XCTAssertTrue(view.hitTest(point, with: nil) === button, "44 pt target must route to the intended action")
                }
            }
            XCTAssertGreaterThanOrEqual(size.height + button.hitOutsets.top + button.hitOutsets.bottom, 44, "Apple HIG touch target")
            // The round button lies wholly inside both top corners' arcs.
            for cornerX in [radius, width - radius] {
                let d = hypot(center.x - cornerX, center.y - radius)
                if (cornerX < width / 2 && center.x < radius) || (cornerX > width / 2 && center.x > width - radius) {
                    XCTAssertLessThanOrEqual(d + size.width / 2, radius, "inside the \(cornerX < width / 2 ? "left" : "right") corner")
                }
            }
        }
        XCTAssertLessThan(panel.convert(panel.wellFrame, to: view).maxY, rowOneTop)
        for key in rowOne {
            let point = CGPoint(x: key.frame.midX, y: key.frame.minY)
            XCTAssertTrue(view.hitTest(point, with: nil) === view.plane, "the wave must not intercept row one")
        }
    }

    /// The smallest current iPhone still offers three suggestions, equally wide, beside the
    /// trigger on either side.
    func testThreeEqualSuggestionsFitBesideTheTriggerAt375Points() throws {
        for placement in [HexKeyPlacement.stripLeading, .stripTrailing] {
            let layout = KeyboardLayout(width: 375, hexPlacement: placement)
            let trigger = try XCTUnwrap(layout.key(.hex)).hitFrame
            let slots = layout.stripSlotFrames
            XCTAssertEqual(slots.count, 3)
            for (index, slot) in slots.enumerated() {
                XCTAssertEqual(slot.width, (375 - trigger.width) / 3, accuracy: 0.001)
                XCTAssertFalse(slot.insetBy(dx: 0.01, dy: 0).intersects(trigger), "slot \(index) under the trigger")
                if index > 0 { XCTAssertEqual(slot.minX, slots[index - 1].maxX, accuracy: 0.001) }
            }
        }
    }

    /// During recording the keyboard can collapse to the 52 pt mini bar (and expand back to
    /// its real layout height). The WebKit page stays attached to the root view; only height
    /// and the recording chrome change.
    func testRecordingCollapsesToMiniBarAndExpandsToRealHeight() async throws {
        let field = FixtureTextTarget(text: "")
        let model = KeyboardViewModel()
        let view = FullKeyboardView(model: model, target: field)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
        view.layoutIfNeeded()
        let fullHeight = view.preferredHeight
        var heightChanges = 0
        view.onPreferredHeightChange = { heightChanges += 1 }
        let t: TimeInterval = 10_000
        model.configureFixture(
            snapshot: KeyboardSnapshot(state: .recording, heartbeat: t, expiresAt: t + 60,
                                       recordingStartedAt: t - 1, jobID: "collapse"),
            now: t
        )
        try await waitUntil { view.recordingPanel != nil }
        view.layoutIfNeeded()
        XCTAssertFalse(view.isRecordingCollapsed)
        XCTAssertEqual(view.preferredHeight, fullHeight, accuracy: 0.001)
        XCTAssertFalse(view.recordingMinimizeButton.isHidden)
        XCTAssertEqual(view.recordingMinimizeButton.accessibilityLabel, "Tastatur einklappen")
        XCTAssertGreaterThanOrEqual(view.recordingMinimizeButton.bounds.height, 44, "Apple HIG touch target")

        view.recordingMinimizeButton.sendActions(for: .touchUpInside)
        XCTAssertTrue(view.isRecordingCollapsed)
        XCTAssertGreaterThanOrEqual(view.recordingCollapsedHeight, 52, "Dynamic Type keeps at least 52 pt")
        XCTAssertEqual(view.preferredHeight, view.recordingCollapsedHeight, accuracy: 0.001)
        XCTAssertEqual(heightChanges, 1)
        XCTAssertTrue(view.recordingPanel?.isHidden ?? false)
        XCTAssertNotNil(view.recordingMiniBar)

        view.frame.size.height = view.preferredHeight
        view.layoutIfNeeded()
        let bar = try XCTUnwrap(view.recordingMiniBar)
        XCTAssertEqual(bar.frame.height, view.preferredHeight, accuracy: 0.001)
        XCTAssertEqual(bar.expandButton.accessibilityLabel, "Tastatur ausklappen")
        XCTAssertEqual(bar.expandButton.bounds.height, 44, accuracy: 0.001)
        XCTAssertEqual(bar.cancelButton.bounds.height, 44, accuracy: 0.001)
        XCTAssertEqual(bar.doneButton.bounds.height, 44, accuracy: 0.001)

        bar.expandButton.sendActions(for: .touchUpInside)
        XCTAssertFalse(view.isRecordingCollapsed)
        XCTAssertEqual(view.preferredHeight, fullHeight, accuracy: 0.001)
        XCTAssertEqual(heightChanges, 2)
        XCTAssertFalse(view.recordingPanel?.isHidden ?? true)
        view.frame.size.height = view.preferredHeight
        view.layoutIfNeeded()

        // Done from the mini bar returns to the real height and finishes the dictation.
        view.recordingMinimizeButton.sendActions(for: .touchUpInside)
        XCTAssertTrue(view.isRecordingCollapsed)
        var stops = 0
        model.onStopTap = { stops += 1 }
        view.recordingMiniBar?.doneButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(view.isRecordingCollapsed)
        XCTAssertEqual(view.preferredHeight, fullHeight, accuracy: 0.001)

        // Larger Dynamic Type scales the compact bar above 52 pt.
        view.traitOverrides.preferredContentSizeCategory = .accessibilityLarge
        XCTAssertGreaterThanOrEqual(view.recordingCollapsedHeight, 52)
        XCTAssertGreaterThan(view.recordingCollapsedHeight, 52)
    }

    /// Build 39 drew the collapse button (`⌄`) over the „2“ of „0:12“. The running time, the
    /// collapse button and Done now sit side by side with a clear gap, on every phone width and
    /// on both trigger sides.
    func testTimerCollapseButtonAndDoneNeverOverlap() async throws {
        for width: CGFloat in [375, 402, 440] {
            for placement in [HexKeyPlacement.stripLeading, .stripTrailing] {
                let model = KeyboardViewModel()
                let view = FullKeyboardView(model: model, target: FixtureTextTarget(text: ""))
                view.languageOverride = .german
                view.hexPlacementOverride = placement
                view.frame = CGRect(x: 0, y: 0, width: width, height: view.preferredHeight)
                view.layoutIfNeeded()
                let t: TimeInterval = 10_000
                model.configureFixture(snapshot: KeyboardSnapshot(state: .recording, heartbeat: t, expiresAt: t + 60,
                                                                  recordingStartedAt: t - 12, jobID: "overlap"), now: t)
                try await waitUntil { view.recordingPanel != nil }
                view.layoutIfNeeded()
                let panel = try XCTUnwrap(view.recordingPanel)
                panel.layoutIfNeeded()
                let done = try buttons(in: panel).right
                let timer = panel.convert(panel.elapsedFrame, to: view)
                let collapseButton = view.recordingMinimizeButton
                let doneFrame = panel.convert(done.frame, to: view)
                let label = "\(width) pt, \(placement)"
                XCTAssertFalse(collapseButton.isHidden, label)
                XCTAssertGreaterThan(timer.width, 0, "the running time has room: \(label)")
                XCTAssertLessThanOrEqual(timer.maxX, collapseButton.frame.minX, "timer under ⌄: \(label)")
                XCTAssertLessThanOrEqual(collapseButton.frame.maxX, doneFrame.minX, "⌄ under Done: \(label)")
                XCTAssertFalse(timer.intersects(collapseButton.frame), label)
                XCTAssertFalse(collapseButton.frame.intersects(doneFrame), label)
                // „0:12“ (and a long take's „12:34“) fit their frame without being squeezed.
                let digits = UILabel()
                digits.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
                digits.text = "12:34"
                XCTAssertLessThanOrEqual(digits.intrinsicContentSize.width, timer.width, label)
                // The wave stays left of the time as well.
                let wave = panel.scope.convert(panel.scope.bounds, to: view)
                XCTAssertLessThanOrEqual(wave.maxX, timer.minX + 0.5, label)
                if width == 402 {
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 3
                    let strip = CGRect(x: 0, y: 0, width: width, height: panel.frame.maxY + 8)
                    let image = UIGraphicsImageRenderer(bounds: strip, format: format).image {
                        view.layer.render(in: $0.cgContext)
                    }
                    let attachment = XCTAttachment(image: image)
                    attachment.name = "aufnahmeleiste-ohne-overlap-\(placement == .stripLeading ? "links" : "rechts")"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }

    /// A keyboard in a real window, so its strip animates. `set` moves the model and the view in
    /// the same turn: whatever a test checks next, it checks while the animation still runs.
    @MainActor
    private final class LiveKeyboard {
        let window: UIWindow
        let model = KeyboardViewModel()
        let view: FullKeyboardView

        init(_ placement: HexKeyPlacement) throws {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
            window.rootViewController = UIViewController()
            window.makeKeyAndVisible()
            view = FullKeyboardView(model: model, target: FixtureTextTarget(text: ""))
            view.languageOverride = .german
            view.hexPlacementOverride = placement
            view.frame = CGRect(x: 0, y: 400, width: 402, height: view.preferredHeight)
            window.rootViewController?.view.addSubview(view)
            view.onPreferredHeightChange = { [weak view] in
                guard let view else { return }
                view.frame.size.height = view.preferredHeight
            }
            view.layoutIfNeeded()
        }

        func set(_ recording: Bool) {
            let t = Date().timeIntervalSince1970
            model.configureFixture(snapshot: KeyboardSnapshot(state: recording ? .recording : .offline, heartbeat: t, expiresAt: t + 60,
                                                              recordingStartedAt: recording ? t - 1 : nil, jobID: "exit"), now: t)
            if view.showsRecording != recording { view.setRecording(recording) }
        }

        /// What a finger at `point` (in the keyboard) lands on, asked of the window.
        func hit(_ point: CGPoint) -> UIView? {
            window.hitTest(view.convert(point, to: window), with: nil)
        }
    }

    /// The one rule for every moment, mid-animation or not: fingers and VoiceOver reach what the
    /// current state shows, and nothing of the other state.
    private func assertTouches(_ keyboard: LiveKeyboard, _ label: String, line: UInt = #line) throws {
        let view = keyboard.view
        view.layoutIfNeeded()
        XCTAssertEqual(view.stripView.accessibilityElementsHidden, view.showsRecording, label, line: line)
        XCTAssertEqual(view.hexKey.isAccessibilityElement, !view.showsRecording, label, line: line)
        XCTAssertEqual(view.stripView.isUserInteractionEnabled, !view.showsRecording, label, line: line)
        let onHexKey = keyboard.hit(view.hexKey.center)
        let onWords = try XCTUnwrap(keyboard.hit(CGPoint(x: view.stripView.frame.midX, y: view.stripView.frame.midY)), label, line: line)
        guard view.showsRecording else {
            XCTAssertTrue(onHexKey === view.hexKey, "Dictate is covered by \(String(describing: onHexKey)): \(label)", line: line)
            XCTAssertTrue(onWords.isDescendant(of: view.stripView), "the words are covered by \(onWords): \(label)", line: line)
            if let panel = view.recordingPanel {
                XCTAssertTrue(panel.accessibilityElementsHidden, label, line: line)
            }
            return
        }
        XCTAssertFalse(onHexKey === view.hexKey, label, line: line)
        XCTAssertFalse(onWords.isDescendant(of: view.stripView), label, line: line)
        if view.isRecordingCollapsed {
            let bar = try XCTUnwrap(view.recordingMiniBar, label, line: line)
            XCTAssertFalse(bar.accessibilityElementsHidden, label, line: line)
            for button in [bar.expandButton, bar.cancelButton, bar.doneButton] {
                XCTAssertTrue(keyboard.hit(bar.convert(button.center, to: view)) === button, label, line: line)
            }
            return
        }
        let panel = try XCTUnwrap(view.recordingPanel, label, line: line)
        XCTAssertFalse(panel.accessibilityElementsHidden, label, line: line)
        let controls = try buttons(in: panel)
        for button in [controls.left, controls.right] {
            XCTAssertTrue(keyboard.hit(panel.convert(button.center, to: view)) === button, label, line: line)
        }
        let minimize = view.recordingMinimizeButton
        XCTAssertTrue(keyboard.hit(minimize.center) === minimize, label, line: line)
    }

    /// A leaving panel must not swallow the next tap during its 0.32 s exit. Dictate
    /// and the words take touches in the very turn the recording ends, by Done, Cancel or from the
    /// mini bar, and a restart mid-way hands the same panel its controls back.
    func testLeavingPanelFreesDictateAndWordsAtOnce() async throws {
        defer { StripMotion.reduceMotionOverrideForTesting = nil }
        for placement in [HexKeyPlacement.stripLeading, .stripTrailing] {
            for reduced in [false, true] {
                StripMotion.reduceMotionOverrideForTesting = reduced
                for exit in ["done", "cancel", "mini bar"] {
                    let label = "\(placement), reduced \(reduced), \(exit)"
                    let keyboard = try LiveKeyboard(placement)
                    defer { keyboard.window.isHidden = true; keyboard.view.finishRecordingPresentation() }
                    let view = keyboard.view
                    keyboard.model.onStopTap = { [weak keyboard] in keyboard?.set(false) }
                    keyboard.model.onCancelTap = { [weak keyboard] in keyboard?.set(false) }
                    keyboard.set(true)
                    let panel = try XCTUnwrap(view.recordingPanel)
                    try assertTouches(keyboard, "starting, \(label)")
                    try await waitUntil { view.stripView.isHidden }
                    try assertTouches(keyboard, "recording, \(label)")

                    let controls = try buttons(in: panel)
                    switch exit {
                    case "done": controls.right.sendActions(for: .touchUpInside)
                    case "cancel": controls.left.sendActions(for: .touchUpInside)
                    default:
                        view.recordingMinimizeButton.sendActions(for: .touchUpInside)
                        try assertTouches(keyboard, "collapsed, \(label)")
                        try XCTUnwrap(view.recordingMiniBar).doneButton.sendActions(for: .touchUpInside)
                    }
                    XCTAssertFalse(view.showsRecording, label)
                    XCTAssertTrue(view.recordingPanel === panel, "still on its way out: \(label)")
                    try assertTouches(keyboard, "leaving, \(label)")

                    keyboard.set(true)
                    XCTAssertTrue(view.recordingPanel === panel, "the restart keeps the panel: \(label)")
                    try assertTouches(keyboard, "restarted, \(label)")
                    // The first exit's completion has fired by now and must not have taken anything back.
                    try await waitUntil { view.stripView.isHidden }
                    XCTAssertTrue(view.recordingPanel === panel, label)
                    try assertTouches(keyboard, "restarted and settled, \(label)")

                    keyboard.set(false)
                    XCTAssertTrue(view.recordingPanel === panel, "still on its way out again: \(label)")
                    try assertTouches(keyboard, "leaving again, \(label)")
                    try await waitUntil { view.recordingPanel == nil }
                    try assertTouches(keyboard, "idle, \(label)")
                }
            }
        }
    }

    /// The same point must start a second dictation after Undo and the countdown appear.
    func testMicrophoneCountdownLeavesTheNextTapOnDictate() async throws {
        for placement in [HexKeyPlacement.stripLeading, .stripTrailing] {
            let keyboard = try LiveKeyboard(placement)
            defer { keyboard.window.isHidden = true; keyboard.view.finishRecordingPresentation() }
            let view = keyboard.view
            let point = view.hexKey.center
            XCTAssertTrue(keyboard.hit(point) === view.hexKey)
            view.didInsertDictation("Bin gleich da", before: "", after: "")
            keyboard.model.setMicHoldSecondsLeft(59)
            let notice = try XCTUnwrap(view.micHoldNotice)
            try await waitUntil { view.stripView.content == .notice(notice) }
            view.layoutIfNeeded()
            XCTAssertTrue(keyboard.hit(point) === view.hexKey)
            XCTAssertEqual(view.hexKey.center, point)
        }
    }

    /// Seeded walks through start, stop, collapse and expand including changes within one frame.
    /// The rule holds immediately after each step and again after its gap.
    func testRandomRecordingSequencesNeverSwallowATouch() async throws {
        defer { StripMotion.reduceMotionOverrideForTesting = nil }
        var seed: UInt64 = 320
        func pick(_ upper: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 32) % upper
        }
        let gaps = [0, 0, 0, 16, 50]
        for placement in [HexKeyPlacement.stripLeading, .stripTrailing] {
            for reduced in [false, true] {
                StripMotion.reduceMotionOverrideForTesting = reduced
                let keyboard = try LiveKeyboard(placement)
                defer { keyboard.window.isHidden = true; keyboard.view.finishRecordingPresentation() }
                let view = keyboard.view
                var recording = false, collapsed = false
                var trace = "\(placement), reduced \(reduced):"
                for _ in 0..<40 {
                    if recording, pick(3) == 0 {
                        collapsed.toggle()
                        view.setRecordingCollapsed(collapsed)
                        trace += collapsed ? " collapse" : " expand"
                    } else {
                        recording.toggle()
                        collapsed = false
                        keyboard.set(recording)
                        trace += recording ? " start" : " stop"
                    }
                    XCTAssertEqual(view.showsRecording, recording, trace)
                    XCTAssertEqual(view.isRecordingCollapsed, collapsed, trace)
                    try assertTouches(keyboard, trace)
                    let gap = gaps[pick(gaps.count)]
                    guard gap > 0 else { continue }
                    try await Task.sleep(for: .milliseconds(gap))
                    trace += " \(gap)ms"
                    try assertTouches(keyboard, trace)
                }
            }
        }
    }

    private func buttons(in panel: HexKeyRecordingPanel) throws -> (left: PanelKeyButton, right: PanelKeyButton) {
        panel.layoutIfNeeded()
        let buttons = panel.subviews.compactMap { $0 as? PanelKeyButton }.sorted { $0.frame.midX < $1.frame.midX }
        XCTAssertEqual(buttons.count, 2)
        return (try XCTUnwrap(buttons.first), try XCTUnwrap(buttons.last))
    }
}

@MainActor
final class TellBottomRowTests: XCTestCase {
    func testBottomRowKeepsItsTargetsAcrossPages() throws {
        let cases: [(CGFloat, KeyboardOrientation, KeyboardPhoneSize, KeyboardPadPlacement?)] = [
            (375, .portrait, .homeButton, nil), (390, .portrait, .regular, nil),
            (402, .portrait, .regular, nil), (440, .portrait, .large, nil),
            (667, .landscape, .homeButton, nil),
            (844, .landscape, .regular, nil), (320, .portrait, .regular, .floating),
            (744, .portrait, .regular, .docked(.mini)), (1194, .landscape, .regular, .docked(.medium))
        ]
        for (width, orientation, size, pad) in cases {
            for emoji in [true, false] {
                for globe in [false, true] where pad != .floating || !globe {
                    var previous: [CGRect]?
                    for page in [KeyboardLayer.letters, .numbers, .symbols] {
                        let layout = KeyboardLayout(width: width, orientation: orientation, layer: page,
                                                    showsGlobe: globe, showsEmoji: emoji, language: .german,
                                                    phoneSize: size, pad: pad)
                        let row = layout.keys.filter { $0.row == 3 }.sorted { $0.frame.minX < $1.frame.minX }
                        let first = try XCTUnwrap(row.first)
                        XCTAssertEqual(first.kind, .layerSwitch(page == .letters ? .numbers : .letters))
                        XCTAssertEqual(layout.key(.emoji) != nil, emoji)
                        XCTAssertEqual(layout.key(.globe) != nil, globe)
                        if emoji {
                            XCTAssertEqual(row[1].kind, .emoji)
                            XCTAssertEqual(row[1].frame.width, first.frame.width, accuracy: 0.01)
                        }
                        if globe {
                            let index = emoji ? 2 : 1
                            let switcher = row[index]
                            XCTAssertEqual(switcher.kind, .globe)
                            XCTAssertLessThan(switcher.frame.width, first.frame.width)
                            XCTAssertGreaterThanOrEqual(switcher.hitFrame.width, 35.99)
                            XCTAssertEqual(switcher.hitFrame.minX, row[index - 1].hitFrame.maxX, accuracy: 0.01)
                            XCTAssertEqual(switcher.hitFrame.maxX, row[index + 1].hitFrame.minX, accuracy: 0.01)
                        }
                        if let previous { XCTAssertEqual(previous, row.map(\.frame), "width \(width), \(page)") }
                        previous = row.map(\.frame)
                        for key in [first, try XCTUnwrap(layout.key(.space))] {
                            for x in [key.frame.minX + 1, key.frame.midX, key.frame.maxX - 1] {
                                XCTAssertEqual(layout.hitTest(CGPoint(x: x, y: key.frame.midY))?.kind, key.kind)
                            }
                        }
                    }
                }
            }
        }
    }

    #if targetEnvironment(simulator)
    func testBottomRowInBothAppearances() throws {
        let cases: [(String, CGFloat, KeyboardOrientation, KeyboardPadPlacement?, Bool, Bool)] = [
            ("emoji-aus", 390, .portrait, nil, false, false),
            ("se-emoji-aus", 375, .portrait, nil, false, true),
            ("quer", 844, .landscape, nil, true, false),
            ("se-quer", 667, .landscape, nil, true, true),
            ("ipad", 744, .portrait, .docked(.mini), true, true),
            ("ipad-frei", 320, .portrait, .floating, true, false)
        ]
        for (name, width, orientation, pad, emoji, globe) in cases {
            for dark in [false, true] {
                let model = KeyboardViewModel()
                model.needsGlobeKey = globe
                let view = FullKeyboardView(model: model, target: FixtureTextTarget())
                view.engine.pad = pad
                view.engine.phoneSize = globe && pad == nil ? .homeButton : .regular
                view.orientationOverride = orientation
                view.emojiOverride = emoji
                view.appearanceOverride = dark
                view.drawsBackdrop = true
                view.languageOverride = .german
                view.hexPlacementOverride = .stripTrailing
                view.frame = CGRect(x: 0, y: 0, width: width, height: view.preferredHeight)
                view.layoutIfNeeded()
                XCTAssertEqual(view.globeButton.isHidden, !globe)
                XCTAssertEqual(view.engine.layout.key(.emoji) != nil, emoji)
                XCTAssertEqual(view.palette.isDark, dark)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 2
                let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image {
                    view.layer.render(in: $0.cgContext)
                }
                let item = XCTAttachment(image: image)
                item.name = "tastatur-\(name)-\(dark ? "dunkel" : "hell")"
                item.lifetime = .keepAlways
                add(item)
            }
        }
    }
    #endif

    func testFastPageAndSpaceTapsAndEmojiPanel() throws {
        for globe in [false, true] {
            let model = KeyboardViewModel()
            model.needsGlobeKey = globe
            let target = FixtureTextTarget(text: "")
            let view = FullKeyboardView(model: model, target: target)
            view.emojiOverride = true
            view.hexPlacementOverride = .stripTrailing
            view.languageOverride = .german
            view.frame = CGRect(x: 0, y: 0, width: globe ? 375 : 390, height: view.preferredHeight)
            view.layoutIfNeeded()
            let engine = view.engine
            var time = 10.0
            engine.clock = { time }
            func press(_ kind: KeyKind, fraction: CGFloat = 0.5) throws {
                let key = try XCTUnwrap(engine.layout.key(kind))
                let pt = CGPoint(x: key.frame.minX + key.frame.width * fraction, y: key.frame.midY)
                engine.touchBegan(id: 1, at: pt)
                time += 0.035
                engine.touchEnded(id: 1, at: pt)
                time += 0.045
            }
            XCTAssertEqual(view.globeButton.isHidden, !globe)
            try press(.emoji)
            let panel = try XCTUnwrap(view.emojiPanel)
            panel.onLetters?()
            XCTAssertNil(view.emojiPanel)
            for i in 0..<20 {
                let fraction = [0.08, 0.5, 0.92][i % 3]
                try press(.layerSwitch(.numbers), fraction: fraction)
                XCTAssertEqual(engine.layout.layer, .numbers)
                try press(.layerSwitch(.letters), fraction: fraction)
                XCTAssertEqual(engine.layout.layer, .letters)
                try press(.character("a"))
                try press(.space, fraction: fraction)
                XCTAssertTrue(target.text.hasSuffix(" "))
                XCTAssertNil(view.emojiPanel)
            }
        }
    }
}
