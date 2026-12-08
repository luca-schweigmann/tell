import UIKit
import XCTest
@testable import Tell

/// Build 16 keyboard cut (P0-4): the compact 40 + 6 pt bar, sentence starters right after a
/// dictation's final mark, Undo beside the starters, and only English and German left.
@MainActor
final class TellBuild16KeyboardCutTests: XCTestCase {
    private var runningSystemMajorVersion = 0
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        runningSystemMajorVersion = KeyboardLanguage.systemMajorVersion
        KeyboardLanguage.systemMajorVersion = 27
        suiteName = "TellBuild16KeyboardCutTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        KeyboardLanguage.systemMajorVersion = runningSystemMajorVersion
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - Compact bar

    func testThePhoneBarIs40PointsWithA6PointGapUprightAndTurned() {
        for orientation in [KeyboardOrientation.portrait, .landscape] {
            for size in [KeyboardPhoneSize.regular, .large, .homeButton] {
                let label = "\(orientation) \(size)"
                let m = KeyboardMetrics.for(orientation, phoneSize: size)
                XCTAssertTrue(m.appleBar, label)
                XCTAssertEqual(m.stripHeight, 40, label)
                XCTAssertEqual(m.stripBottom, 6, label)
                XCTAssertEqual(m.stripArea, 46, label)
                // Nothing in the bar is clipped: words, pills, chips and the band all fit inside it.
                XCTAssertGreaterThanOrEqual(m.stripInset, 10, label + ": pills clear the rounded top corners")
                XCTAssertLessThanOrEqual(m.stripInset + m.stripPillHeight, m.stripHeight, label)
                XCTAssertLessThanOrEqual(m.stripChipHeight, m.stripHeight, label)
                XCTAssertGreaterThanOrEqual(m.stripTextCenter - m.stripChipHeight / 2, 0, label)
                XCTAssertLessThanOrEqual(m.stripTextCenter + m.stripChipHeight / 2, m.stripHeight, label)
                XCTAssertLessThanOrEqual(KeyboardMetrics.appleBarDividerHeight, m.stripHeight, label)
                XCTAssertLessThanOrEqual(KeyboardMetrics.barHexKeyHeight, m.stripHeight, label)
                let band = m.stripLineBand
                XCTAssertGreaterThanOrEqual(band.top, 0, label)
                XCTAssertLessThanOrEqual(band.top + band.height, m.stripHeight, label)
            }
        }
        for layout in [KeyboardLayout(width: 402), KeyboardLayout(width: 874, orientation: .landscape, horizontalInset: 62)] {
            let rowOneTop = layout.keys.filter { $0.row == 0 }.map(\.frame.minY).min()
            XCTAssertEqual(rowOneTop ?? -1, 46, accuracy: 0.001, "\(layout.orientation): row 1 right under bar and gap")
            XCTAssertEqual(layout.stripFrame.height, 40, "\(layout.orientation)")
            let hex = try? XCTUnwrap(layout.key(.hex))
            XCTAssertLessThanOrEqual(hex?.frame.maxY ?? .infinity, 40, "\(layout.orientation): the Hex mark inside the bar")
        }
    }

    /// iOS 26 and later round the keyboard's top corners (about 28 pt on a tester's iPhone). While
    /// recording, ✕ and ✓ sat 2 pt under the top edge and 6.5 pt in from the side, ✓ inside the
    /// corner's curve (Build 23). They now start 12 pt down and 14 pt in, clear of a 30 pt corner.
    func testRecordingControlsClearTheKeyboardsRoundedCorners() throws {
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
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        view.layoutIfNeeded()
        let panel = try XCTUnwrap(view.recordingPanel)
        panel.layoutIfNeeded()
        let buttons = panel.subviews.compactMap { $0 as? PanelKeyButton }
        XCTAssertEqual(buttons.count, 2, "✕ and ✓")
        let radius: CGFloat = 30
        for button in buttons {
            let size = button.bounds.size
            let center = panel.convert(button.center, to: view)
            let frame = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
            XCTAssertGreaterThanOrEqual(frame.minY, 10, "room above the controls")
            XCTAssertGreaterThanOrEqual(frame.minX, HexKeyRecordingPanel.cornerClearance - 0.5)
            XCTAssertLessThanOrEqual(frame.maxX, width - HexKeyRecordingPanel.cornerClearance + 0.5)
            // The round button lies wholly inside both top corners' arcs.
            for cornerX in [radius, width - radius] {
                let d = hypot(center.x - cornerX, center.y - radius)
                if (cornerX < width / 2 && center.x < radius) || (cornerX > width / 2 && center.x > width - radius) {
                    XCTAssertLessThanOrEqual(d + size.width / 2, radius, "inside the \(cornerX < width / 2 ? "left" : "right") corner")
                }
            }
        }
        // Keys keep their size and place under the bar: only the bar grew.
        let rowOne = view.engine.layout.keys.filter { $0.row == 0 }
        XCTAssertEqual(rowOne.map(\.frame.minY).min() ?? -1, 46, accuracy: 0.001)

        if let dir = ProcessInfo.processInfo.environment["TELL_SNAPSHOT_DIR"] {
            view.overrideUserInterfaceStyle = .dark
            view.backgroundColor = UIColor(white: 0.17, alpha: 1)
            view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { ctx in
                view.layer.render(in: ctx.cgContext)
                UIColor.systemRed.setStroke()
                let corner = UIBezierPath(roundedRect: view.bounds, cornerRadius: radius)
                corner.lineWidth = 1
                corner.stroke()
            }
            try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("keyboard-recording-after.png"))
        }
    }

    // MARK: - Sentence starters after a dictation

    private func germanEngine(text: String) throws -> (FullKeyboardEngine, FixtureTextTarget) {
        let target = FixtureTextTarget(text: text)
        target.autocapitalizationType = .sentences
        let engine = FullKeyboardEngine(target: target, autocorrect: AutocorrectEngine(learnedWords: LearnedWordsStore(defaults: defaults)))
        engine.width = 402
        engine.language = .german
        engine.letterOdds = try XCTUnwrap(TypingDecoderModel.bundled("de"))
        engine.configureForField()
        engine.refreshSuggestions()
        return (engine, target)
    }

    func testADictationsFinalMarkWithoutASpaceOffersCapitalizedStarters() throws {
        for mark in [".", "!", "?"] {
            let (engine, _) = try germanEngine(text: "Hallo" + mark)
            XCTAssertEqual(engine.suggestions.map(\.replacement), ["Ich", "Das", "Die"], mark)
            XCTAssertTrue(engine.suggestions.allSatisfy { $0.kind == .nextWord && !$0.willAutoReplace }, mark)
        }
        XCTAssertTrue(AutocorrectEngine.endsSentenceWithoutSpace("Hallo."))
        XCTAssertTrue(AutocorrectEngine.endsSentenceWithoutSpace("Wirklich?!"))
        XCTAssertFalse(AutocorrectEngine.endsSentenceWithoutSpace("Hallo. "), "a space already follows")
        XCTAssertFalse(AutocorrectEngine.endsSentenceWithoutSpace("."), "a mark alone is no sentence")
        XCTAssertFalse(AutocorrectEngine.endsSentenceWithoutSpace("Hallo"))
    }

    func testAcceptingAStarterPutsASpaceBeforeIt() throws {
        for mark in [".", "!", "?"] {
            let (engine, target) = try germanEngine(text: "Hallo" + mark)
            let starter = try XCTUnwrap(engine.suggestions.first, mark)
            engine.acceptSuggestion(starter)
            XCTAssertEqual(target.text, "Hallo\(mark) Ich ", mark)
        }
        // After a space the starter goes in as before, without a second space.
        let (engine, target) = try germanEngine(text: "Hallo. ")
        let starter = try XCTUnwrap(engine.suggestions.first)
        XCTAssertEqual(starter.replacement, "Ich")
        engine.acceptSuggestion(starter)
        XCTAssertEqual(target.text, "Hallo. Ich ")
    }

    // MARK: - Undo beside the starters

    func testUndoShowsBesideTheStartersInsteadOfAnEmptyBar() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 80))
        let strip = KeyboardStripView(frame: CGRect(x: 0, y: 0, width: 402, height: 30))
        strip.appearing = false
        strip.holdsStill = true
        window.addSubview(strip)
        window.makeKeyAndVisible()
        defer {
            strip.removeFromSuperview()
            window.isHidden = true
        }
        let starters = ["Ich", "Das", "Die"].map { KeyboardSuggestion(displayText: $0, replacement: $0, kind: .nextWord) }
        strip.update(suggestions: starters, showsUndo: true, statusText: nil)
        strip.layoutIfNeeded()

        XCTAssertEqual(strip.shownUndoTitle, "Undo", "the compact Undo chip")
        XCTAssertEqual(KeyboardStripView.slots(for: starters, besideUndo: true), [1, 2], "Undo takes the first slot")
        XCTAssertEqual(strip.debugSlotInspection(at: 1)?.activeGlyphs.joined(), "Ich")
        XCTAssertEqual(strip.debugSlotInspection(at: 2)?.activeGlyphs.joined(), "Das")

        // With nothing to suggest, Undo fills the bar alone, as before.
        strip.update(suggestions: [], showsUndo: true, statusText: nil)
        strip.layoutIfNeeded()
        XCTAssertEqual(strip.shownUndoTitle, "Undo")
        strip.update(suggestions: starters, showsUndo: false, statusText: nil)
        strip.layoutIfNeeded()
        XCTAssertNil(strip.shownUndoTitle)
    }

    // MARK: - What Build 16 strips out

    func testOnlyEnglishAndGermanAreLeft() {
        XCTAssertEqual(KeyboardLanguage.allCases, [.english, .german])
        XCTAssertEqual(LanguageSettings(defaults: defaults).letterLayout(for: .german), .own)
        XCTAssertFalse(KeyboardLanguage.german.letterLayouts.map(\.rawValue).contains("dvorak"), "no Dvorak")
    }

    func testTheLabsPageIsGone() {
        XCTAssertFalse(SettingsPage.allCases.map(\.rawValue).contains("experiments"))
        XCTAssertEqual(SettingsPage.allCases, [.dictation, .keyboard, .privacy])
    }

    func testDeletedFilesStayDeleted() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("project.yml").path) else {
            throw XCTSkip("sources not reachable from the simulator here")
        }
        for path in [
            "HEXMobile/Settings/ExperimentsSettingsPage.swift",
            "HEXMobile/WhatsNew/WhatsNew.swift",
            "HEXShared/FullKeyboard/HangulComposer.swift",
            "HEXMobileTests/KeyboardDuoCoverTests.swift",
        ] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path), path)
        }
    }

    // MARK: - Hex #3292

    /// Hex #3292's Core Haptics driver is a Labs switch, off by default, so it stays out; its
    /// warm-microphone fix is in: key haptics stay allowed after every `.playAndRecord`.
    func testKeyHapticsStayAllowedWhileTheMicrophoneRecords() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = ["HEXMobile/AudioBackend.swift", "HEXKeyboard/KeyboardLocalDictation.swift"]
        guard files.allSatisfy({ FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }) else {
            throw XCTSkip("sources not reachable from the simulator here")
        }
        for file in files {
            let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let category = try XCTUnwrap(source.range(of: #"setCategory\(\s*\.playAndRecord"#, options: .regularExpression), file)
            let allow = try XCTUnwrap(
                source.range(of: "setAllowHapticsAndSystemSoundsDuringRecording(true)", range: category.upperBound..<source.endIndex),
                "\(file): haptics allowed after the recording category"
            )
            XCTAssertLessThan(category.upperBound, allow.lowerBound, file)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("HEXShared/FullKeyboard/CoreHapticsKeyTickDriver.swift").path))
    }
}
