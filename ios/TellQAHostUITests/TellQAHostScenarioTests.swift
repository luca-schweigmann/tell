import XCTest

/// QA-Lab scenarios 1–4 on the `TellQAHost` app (simulator and iPhone).
@MainActor
final class TellQAHostScenarioTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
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
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4), "\(id): keyboard must stay up on the sentence field")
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
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), "Software keyboard must stay alive across rapid open/close cycles")
            }
            clear.tap()
        }
        let perCycle = Date().timeIntervalSince(started) / 10
        XCTAssertEqual(app.state, .runningForeground, "Host must survive rapid keyboard cycles")
        plain.tap()
        plain.typeText("stabil")
        XCTAssertEqual(plain.qaText, "stabil")
        XCTContext.runActivity(named: String(format: "Keyboard open/close cycle %.2f s", perCycle)) { _ in }
    }
}
