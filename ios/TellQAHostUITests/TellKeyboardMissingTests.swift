import XCTest

/// iOS can take Tell's keyboard off its list (`docs/ios-tastatur-liste.md`). Tell can't put it
/// back, so it has to notice at once and lead to the switch. Simulator only: this starts with the
/// real list, where Tell isn't in, and the trace a keyboard with Full Access leaves.
@MainActor
final class TellKeyboardMissingTests: XCTestCase {
    private let tell = XCUIApplication(bundleIdentifier: QALab.tellBundleID)
    private let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    private var notice: XCUIElement { tell.buttons["keyboard-missing-open-settings"].firstMatch }

    override func setUp() async throws {
        continueAfterFailure = false
        try XCTSkipIf(!QALab.isSimulator, "Switches a keyboard on and off")
        try QALab.requireTellInstalled()
        settings.terminate()  // each test starts on its first page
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
        if QALab.isSimulator { fullAccess("gone") }
    }

    private func fullAccess(_ report: String) {
        let host = XCUIApplication(bundleIdentifier: QALab.hostBundleID)
        host.launchArguments = ["--qa-note", "--qa-full-access", report]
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
            reach(row("Apps")).tap()
            reach(row("Tell")).tap()
        }
        keyboards.qaWait(5, "Keyboards on Tell's page").tap()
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
