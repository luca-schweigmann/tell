import XCTest

/// iOS can take Tell's keyboard off its list (`docs/ios-tastatur-liste.md`). Tell can't put it
/// back, so it has to notice at once and lead to the switch. Simulator only: this starts with the
/// real list, where Tell isn't in, and the trace a keyboard with Full Access leaves.
@MainActor
final class TellKeyboardMissingTests: XCTestCase {
    private let tell = XCUIApplication(bundleIdentifier: QALab.tellBundleID)
    private let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    private var notice: XCUIElement { tell.buttons["keyboard-missing-open-settings"].firstMatch }

    private var host: XCUIApplication?
    private var addedKeyboard = false

    override func setUp() async throws {
        continueAfterFailure = false
        try XCTSkipIf(!QALab.isSimulator, "Switches a keyboard on and off")
        try QALab.requireTellInstalled()
        settings.terminate()  // each test starts on its first page
    }

    func testTypingWithTellWithoutFullAccess() {
        let host = XCUIApplication()
        self.host = host
        tell.launchArguments = ["-onboarding.completed", "YES", "-tell.sync.relayEnabled", "NO", "-tell.sync.bonjourEnabled", "NO"]
        tell.launch()
        tell.buttons["Einstellungen"].firstMatch.qaWait(15, "Tell is ready")
        tell.terminate()
        settings.launch()
        openKeyboards()
        let keyboard = settings.switches["Tell"].firstMatch.qaWait(5, "Tell's switch")
        if keyboard.value as? String == "0" {
            addedKeyboard = true
            turn(on: true)
        }
        let access = settings.switches.matching(NSPredicate(
            format: "label CONTAINS[c] 'Zugriff' OR label CONTAINS[c] 'Full Access'"
        )).firstMatch.qaWait(5, "Full Access switch")
        XCTAssertEqual(access.value as? String, "0")
        host.launchArguments = ["--qa-note", "--qa-keys-only"]
        host.launch()
        let field = host.textViews["qa-note"].firstMatch.qaWait(10, "The empty note")
        let space = host.buttons["tell.row.space"].firstMatch
        if !space.waitForExistence(timeout: 3) {
            let switcher = host.buttons.matching(NSPredicate(
                format: "label IN %@", ["Emoji-Symbole", "Emoji", "Nächste Tastatur", "Next keyboard", "Tastatur wechseln", "Switch Keyboard"]
            )).firstMatch
            switcher.qaWait(4, "System input switcher").press(forDuration: 1)
            host.descendants(matching: .any).matching(NSPredicate(
                format: "label == 'Tell' OR label BEGINSWITH 'Tell – ' OR label ENDSWITH ' – Tell'"
            )).firstMatch.qaWait(4, "Tell in the system picker").tap()
        }
        space.qaWait(15, "Tell must own the keyboard")
        XCTAssertTrue(field.qaText.isEmpty)
        // After switching keyboards iOS 27 reports the extension's buttons in
        // local coordinates. The bottom row ends just above the system microphone.
        let screen = host.frame
        let key = space.frame
        let keyboardTop = host.otherElements["inputView"].firstMatch.frame.minY
        let systemRow = host.buttons["dictation"].firstMatch.frame.minY
        let offset = key.midY < keyboardTop ? systemRow - key.maxY : 0
        func tap(_ x: CGFloat, _ y: CGFloat) {
            let point = CGVector(dx: x / screen.width, dy: (offset + y) / screen.height)
            host.coordinate(withNormalizedOffset: point).tap()
        }
        let top = key.midY - 3 * (key.height + 11)
        let pitch = screen.width / 10
        tap(4.5 * pitch, top)
        tap(2.5 * pitch, top)
        XCTAssertEqual(field.qaText.lowercased(), "te")
        let completion = host.buttons.matching(NSPredicate(format: "label MATCHES[c] 'te[[:alpha:]]+'")).firstMatch
        completion.qaWait(6, "Tell offers a completion")
        let word = completion.label
        tap(completion.frame.midX, completion.frame.midY)
        XCTAssertEqual(field.qaText.trimmingCharacters(in: .whitespaces), word)
        let inserted = field.qaText
        let page = key.minX / 4
        tap(page, key.midY)
        tap(0.5 * pitch, top)
        XCTAssertEqual(field.qaText, inserted + "1")
        tap(page, key.midY)
        tap(3 * page, key.midY)
        let letters = host.buttons["tell.emoji.letters"].firstMatch.qaWait(6, "Emoji")
        tap(letters.frame.midX, letters.frame.midY)
        space.qaWait(5, "Back on letters")
        tap(4.5 * pitch, top)
        XCTAssertEqual(field.qaText, inserted + "1t")
    }

    func testKeyboardGoneIsNoticedAndLeadsToItsSwitch() {
        noticeLeadsToTheSwitch()
    }

    /// A language without a speech model keeps its error on screen: the way to the switch stays beside it.
    func testKeyboardGoneIsNoticedBesideASpeechError() {
        noticeLeadsToTheSwitch(arguments: ["-settings.dictationLanguage", "ru-RU"]) {
            self.tell.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Russisch' OR label CONTAINS 'Russian'"))
                .firstMatch.qaWait(60, "The speech error")
        }
    }

    private func noticeLeadsToTheSwitch(arguments: [String] = [], alongside error: () -> Void = {}) {
        fullAccess("on")

        tell.launchArguments = ["-onboarding.completed", "YES"] + arguments
        tell.launch()
        error()
        notice.qaWait(3, "The notice, right after opening")
        notice.tap()
        tell.buttons["setup-open-settings"].qaWait(5, "The guide opens before Settings").tap()
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 10), "Settings open")
        openKeyboards()

        turn(on: true)
        tell.activate()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 4), "The notice goes by itself")

        // Lost while Tell is in the background.
        settings.activate()
        turn(on: false)
        tell.activate()
        notice.qaWait(3, "The notice, right after coming back")
        error()
    }

    override func tearDown() async throws {
        if let host {
            host.terminate()
            if addedKeyboard {
                settings.activate()
                let keyboard = settings.switches["Tell"].firstMatch.qaWait(5, "Tell's switch")
                if keyboard.value as? String != "0" { turn(on: false) }
            }
        } else if QALab.isSimulator {
            fullAccess("gone")
        }
    }

    private func fullAccess(_ report: String) {
        let host = XCUIApplication(bundleIdentifier: QALab.hostBundleID)
        host.launchArguments = ["--qa-note", "--qa-keys-only", "--qa-full-access", report]
        host.launch()
        host.textViews["qa-note"].firstMatch.qaWait(10, "The note")
        let state = host.descendants(matching: .any)["qa-keyboard"].firstMatch
        let needsList = report == "on" && state.label.hasPrefix("list: unknown")
        host.terminate()
        if needsList {
            // A fresh simulator publishes AppleKeyboards only after the first change.
            settings.launch()
            openKeyboards()
            turn(on: true)
            turn(on: false)
            settings.terminate()
        }
    }

    /// The way the notice names: Apps › Tell › Keyboards. iOS should open Tell's page by itself;
    /// the simulator's Settings (iOS 27.0) stay on their first page for every app, Safari too.
    private func openKeyboards() {
        let keyboards = row("Tastaturen", "Keyboards")
        if !keyboards.waitForExistence(timeout: 4) {
            openApps()
            // On first boot Settings can open an empty Apps list that never updates.
            if !settings.cells.firstMatch.waitForExistence(timeout: 6) {
                settings.terminate()
                settings.launch()
                openApps()
                settings.cells.firstMatch.qaWait(10, "The system app list has loaded")
            }
            reach(row("Tell")).tap()
        }
        keyboards.qaWait(5, "Keyboards on Tell's page").tap()
    }

    private func openApps() {
        // Scroll past the floating search field even if Apps is already hittable.
        settings.swipeUp(velocity: .fast)
        reach(row("Apps")).tap()
        settings.navigationBars["Apps"].qaWait(6, "Apps in Settings")
    }

    private func row(_ names: String...) -> XCUIElement {
        settings.cells.containing(NSPredicate(format: "label IN %@", names)).firstMatch
    }

    private func reach(_ row: XCUIElement) -> XCUIElement {
        for _ in 0..<12 where !(row.exists && row.isHittable) { settings.swipeUp(velocity: .slow) }
        return row.qaWait(3, "The row in Settings")
    }

    private func turn(on: Bool) {
        let keyboard = settings.switches["Tell"].firstMatch.qaWait(5, "Tell's switch")
        XCTAssertEqual(keyboard.value as? String, on ? "0" : "1")
        keyboard.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        let turned = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", on ? "1" : "0"), object: keyboard)
        XCTAssertEqual(XCTWaiter.wait(for: [turned], timeout: 5), .completed, "The switch turns")
    }
}
