import XCTest

/// QA-Lab scenarios 1–4 on the `TellQAHost` app (simulator and iPhone).
@MainActor
final class TellQAHostScenarioTests: XCTestCase {
    private var app: XCUIApplication!

    // A third-party keyboard can appear as a separate window without an AX Keyboard.
    // In that case the Tell dictation key identifies the extension in the host.
    private var softwareKeyboard: XCUIElement {
        let predicate = NSPredicate(
            format: "elementType == %d OR (elementType == %d AND (label BEGINSWITH %@ OR label BEGINSWITH %@))",
            XCUIElement.ElementType.keyboard.rawValue, XCUIElement.ElementType.button.rawValue,
            "Mit Tell diktieren", "Dictate with Tell"
        )
        return app.descendants(matching: .any).matching(predicate).firstMatch
    }

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        if !QALab.isSimulator { app.launchArguments.append("--qa-export-metrics") }
        app.launch()
    }

    override func tearDown() async throws {
        if app.buttons["qa-audio-toggle"].exists, app.buttons["qa-audio-toggle"].label == "Musik stoppen" {
            app.buttons["qa-audio-toggle"].tap()
        }
        app.terminate()
    }

    // 1 · Host launch & text-field entry baseline
    func test01_HostLaunchAndTextEntryBaseline() {
        let plain = app.textFields["qa-field-plain"].qaWait(10, "Host must show the single-line field")
        XCTAssertTrue(app.textFields["qa-field-sentence"].exists)
        XCTAssertTrue(app.textViews["qa-field-multiline"].exists)

        plain.tap()
        plain.typeText("Hallo Tell")
        XCTAssertEqual(plain.qaText, "Hallo Tell")

        let multi = app.textViews["qa-field-multiline"]
        multi.tap()
        multi.typeText("Zeile eins\nZeile zwei")
        XCTAssertEqual(multi.qaText, "Zeile eins\nZeile zwei")

        app.buttons["qa-clear-fields"].tap()
        XCTAssertNotEqual(plain.qaText, "Hallo Tell", "Leeren must reset the fields")
    }

    // 2 · Post-dictation `.`/`!`/`?` presets keep keyboard focus in the sentence field
    func test02_SentencePresetsKeepKeyboardFocus() {
        let sentence = app.textFields["qa-field-sentence"].qaWait(10, "Sentence field")
        for (id, expected) in [
            ("qa-preset-sentence-dot", "Das ist ein Test."),
            ("qa-preset-sentence-bang", "Das ist ein Test!"),
            ("qa-preset-sentence-qmark", "Das ist ein Test?"),
        ] {
            app.buttons[id].tap()
            XCTAssertEqual(sentence.qaText, expected)
            if !QALab.isSimulator {
                // The simulator hides the software keyboard while a hardware keyboard is connected.
                XCTAssertTrue(softwareKeyboard.waitForExistence(timeout: 4), "\(id): keyboard must stay up on the sentence field")
            }
            XCTAssertTrue(sentence.value(forKey: "hasKeyboardFocus") as? Bool ?? false, "\(id): focus must sit in the sentence field")
        }
        sentence.typeText(" Weiter")
        XCTAssertEqual(sentence.qaText, "Das ist ein Test? Weiter")
    }

    // 3 · Host self-test: background audio interruption / resume pipeline through AVAudioSession.interruptionNotification
    // (Honest scope per Oracle 2nd Audit P1.7: validates host audio player telemetry; live Spotify/Apple Music + AirPods
    // handback via TellKeyboard capture stays an explicit physical-device check in the QA report.)
    func test03_BackgroundAudioInterruptionResumeTelemetry() {
        let toggle = app.buttons["qa-audio-toggle"].qaWait(10, "Audio toggle")
        let status = app.staticTexts["qa-audio-status"]
        XCTAssertEqual(status.label, "stopped")

        toggle.tap()
        XCTAssertTrue(status.wait(for: \.label, toEqual: "playing", timeout: 5), "Music must report playing, got \(status.label)")

        app.buttons["qa-audio-inject-interruption"].tap()
        XCTAssertTrue(status.wait(for: \.label, toEqual: "resumed", timeout: 5), "began + ended(.shouldResume) must resume, got \(status.label)")
        XCTAssertEqual(app.staticTexts["qa-audio-interruption-count"].label, "1")
        XCTAssertEqual(app.staticTexts["qa-audio-resume-count"].label, "1")
        XCTAssertEqual(app.staticTexts["qa-audio-last-event"].label, "ended+shouldResume")

        toggle.tap()
        XCTAssertTrue(status.wait(for: \.label, toEqual: "stopped", timeout: 5))
        XCTContext.runActivity(named: "Host audio-interruption self-test passed (Spotify/AirPods hardware handback is NOT verified by this test)") { _ in }
    }

    // 4 · Rapid keyboard open/close (< 0.5 s per cycle) stays stable
    func test04_RapidKeyboardOpenCloseStaysStable() {
        let plain = app.textFields["qa-field-plain"].qaWait(10, "Plain field")
        let clear = app.buttons["qa-clear-fields"]
        let started = Date()
        for _ in 0..<10 {
            plain.tap()
            if !QALab.isSimulator {
                XCTAssertTrue(softwareKeyboard.waitForExistence(timeout: 3), "Software keyboard must stay alive across rapid open/close cycles")
            }
            clear.tap()
            if !QALab.isSimulator {
                XCTAssertTrue(softwareKeyboard.waitForNonExistence(timeout: 3), "Clearing focus must dismiss the keyboard")
            }
        }
        let perCycle = Date().timeIntervalSince(started) / 10
        XCTAssertEqual(app.state, .runningForeground, "Host must survive rapid keyboard cycles")
        plain.tap()
        plain.typeText("stabil")
        XCTAssertEqual(plain.qaText, "stabil")
        XCTContext.runActivity(named: String(format: "Keyboard open/close cycle %.2f s", perCycle)) { _ in }
    }
}

#if !targetEnvironment(simulator)
/// Only the empty QA note. If iOS started with Apple’s keyboard, use the
/// in-field picker for an already enabled Tell. Never open keyboard settings.
@MainActor
final class TellKeyboardRowDeviceTests: XCTestCase {
    func testFaceIDKeyboardInNote() throws {
        continueAfterFailure = false
        let host = XCUIApplication()
        host.launchArguments = ["--qa-note", "--qa-keys-only"]
        host.launch()
        defer { host.terminate() }
        let field = host.textViews["qa-note"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertTrue(field.qaText.isEmpty)
        let page = host.buttons["tell.row.123"].firstMatch
        let emoji = host.buttons["tell.row.emoji"].firstMatch
        let space = host.buttons["tell.row.space"].firstMatch
        let abc = host.buttons["tell.row.abc"].firstMatch
        let close = host.buttons["tell.emoji.letters"].firstMatch
        let ownGlobe = host.buttons["tell.row.globe"].firstMatch

        if !page.waitForExistence(timeout: 5) {
            let switcher = host.buttons.matching(NSPredicate(
                format: "label IN %@", ["Emoji-Symbole", "Emoji", "Nächste Tastatur", "Next keyboard", "Tastatur wechseln", "Switch Keyboard"]
            )).firstMatch
            guard switcher.waitForExistence(timeout: 3), switcher.frame.midY > host.frame.maxY - 80,
                  switcher.frame.midX < 90, field.qaText.isEmpty else {
                return XCTFail("No input switcher in the empty note")
            }
            switcher.press(forDuration: 1.0)
            let tell = host.descendants(matching: .any).matching(NSPredicate(
                format: "label == %@ OR label BEGINSWITH %@ OR label ENDSWITH %@", "Tell", "Tell – ", " – Tell"
            )).firstMatch
            guard tell.waitForExistence(timeout: 3), tell.isHittable, tell.frame.midY > host.frame.midY else {
                return XCTFail("Tell not available from the system keyboard picker in this field")
            }
            tell.tap()
        }
        XCTAssertTrue(page.waitForExistence(timeout: 12), "Tell test keyboard must be active")
        XCTAssertTrue(emoji.exists && space.exists)
        XCTAssertFalse(ownGlobe.exists)
        let initial = [page.frame, emoji.frame, space.frame]
        XCTAssertEqual(initial[0].width, initial[1].width, accuracy: 1)
        XCTAssertTrue((0...12).contains(initial[1].minX - initial[0].maxX))
        XCTAssertTrue((0...12).contains(initial[2].minX - initial[1].maxX))
        func capture(_ name: String) {
            let item = XCTAttachment(screenshot: host.screenshot())
            item.name = name
            item.lifetime = .keepAlways
            add(item)
        }
        capture("tastatur-13-bereit")
        emoji.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 4))
        XCTAssertFalse(page.exists)
        close.tap()
        XCTAssertTrue(page.waitForExistence(timeout: 4))
        XCTAssertFalse(close.exists)
        XCTAssertEqual(initial, [page.frame, emoji.frame, space.frame])
        page.tap()
        XCTAssertTrue(abc.waitForExistence(timeout: 4))
        XCTAssertEqual(initial, [abc.frame, emoji.frame, space.frame])
        XCTAssertFalse(ownGlobe.exists)
        capture("tastatur-13-zahlen")
        abc.tap()
        XCTAssertTrue(page.waitForExistence(timeout: 4))
        XCTAssertEqual(initial, [page.frame, emoji.frame, space.frame])
        XCTAssertFalse(ownGlobe.exists)
        XCTAssertTrue(field.qaText.isEmpty)
        capture("tastatur-13-zurueck")
    }
}
#endif
