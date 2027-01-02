import XCTest

/// QA-Lab scenarios 5–9 on the real Tell app (installed by `run-tell-qa-lab.sh`).
@MainActor
final class TellAppScenarioTests: XCTestCase {
    private var app: XCUIApplication?

    override func setUp() async throws {
        continueAfterFailure = false
        try QALab.requireTellInstalled()
    }

    override func tearDown() async throws {
        app?.terminate()
    }

    private func openSettings(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["Einstellungen"].firstMatch.qaWait(8, "Gear button must exist").tap()
        return app.navigationBars["Einstellungen"].qaWait(8, "Einstellungen sheet must open")
    }

    #if targetEnvironment(simulator)
    func testWordAndSnippetSurviveRelaunch() {
        let tell = XCUIApplication(bundleIdentifier: QALab.tellBundleID)
        app = tell
        tell.launchArguments = ["-onboarding.completed", "YES", "-tell.sync.relayEnabled", "NO", "-tell.sync.bonjourEnabled", "NO"]
        @MainActor func openWords() {
            tell.launch()
            tell.buttons["Wörter"].firstMatch.qaWait(15, "Words tab").tap()
        }
        openWords()
        let suffix = String(UUID().uuidString.prefix(6)).lowercased()
        let word = "Zwirbel" + suffix
        let trigger = "brief" + suffix
        let savedWord = tell.buttons[word].firstMatch
        let savedSnippet = tell.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'snippet-row' AND label BEGINSWITH %@ AND label CONTAINS 'Viele Grüße'", trigger
        )).firstMatch
        addTeardownBlock { @MainActor in
            let incomplete = self.testRun?.failureCount != 0
            self.continueAfterFailure = true
            @MainActor func remove(_ row: XCUIElement, named name: String) {
                guard row.waitForExistence(timeout: 5) else {
                    if !incomplete { XCTFail("Missing test entry before cleanup: \(name)") }
                    return
                }
                row.swipeLeft()
                tell.buttons[name + " entfernen"].firstMatch.qaWait(4, "Remove the test entry").tap()
                XCTAssertTrue(row.waitForNonExistence(timeout: 5))
            }
            // Relaunch to dismiss an unfinished editor if the test stopped mid-entry.
            openWords()
            remove(savedWord, named: word)
            tell.buttons["Snippets"].firstMatch.tap()
            remove(savedSnippet, named: trigger)
        }
        let field = tell.textFields.matching(NSPredicate(format: "placeholderValue BEGINSWITH 'Neues Wort'")).firstMatch
        field.qaWait(6, "Add a word").tap()
        field.typeText(word)
        tell.buttons["Wort hinzufügen"].firstMatch.tap()
        savedWord.qaWait(5, "Word on the list")
        tell.buttons["Snippets"].firstMatch.tap()
        let shortcut = tell.textFields.matching(NSPredicate(format: "placeholderValue BEGINSWITH 'Neues Kürzel'")).firstMatch
        shortcut.qaWait(5, "Shortcut").tap()
        shortcut.typeText(trigger + "\n")
        let text = tell.descendants(matching: .any).matching(NSPredicate(format: "placeholderValue == 'Wird zu…'")).firstMatch
        text.qaWait(5, "Replacement").tap()
        text.typeText("Viele Grüße")
        tell.buttons["Snippet sichern"].firstMatch.tap()
        savedSnippet.qaWait(5, "Snippet on the list")
        tell.terminate()

        openWords()
        savedWord.qaWait(6, "Word loaded from disk")
        tell.buttons["Snippets"].firstMatch.tap()
        savedSnippet.qaWait(6, "Snippet loaded from disk")
    }

    func testHistoryControlsAboveTabBar() {
        for recording in [false, true] {
            let tell = XCUIApplication(bundleIdentifier: QALab.tellBundleID)
            app = tell
            tell.launchArguments = recording ? ["--snap-state", "recording", "--snap-history"]
                                             : ["--snap-state", "build13-verlauf-light"]
            tell.launch()
            let action = tell.buttons[recording ? "Fertig" : "Diktieren"].firstMatch.qaWait(8, "Primary action")
            let tab = tell.buttons["Verlauf"].firstMatch.qaWait(4, "History tab")
            XCTAssertTrue(action.isHittable)
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
            XCTAssertGreaterThanOrEqual(tab.frame.minY - action.frame.maxY, 12)
            let copy = tell.buttons["Kopieren"].firstMatch.qaWait(4, "Copy")
            let share = tell.buttons["Teilen"].firstMatch
            XCTAssertFalse(share.exists)
            let image = XCTAttachment(screenshot: tell.screenshot())
            image.name = recording ? "verlauf-aufnahme-dunkel" : "verlauf-bereit-hell"
            image.lifetime = .keepAlways
            add(image)
            XCTAssertTrue(copy.isHittable)
            XCTAssertGreaterThanOrEqual(copy.frame.width, 44)
            XCTAssertGreaterThanOrEqual(copy.frame.height, 44)
            copy.swipeLeft()
            let button = share.qaWait(4, "Share after swiping")
            XCTAssertTrue(button.isHittable)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            tell.terminate()
        }
    }

    /// Exercise the system material switch in the reserved simulator and restore it
    /// even if a recording control goes missing. Snapshot scenes never open the mic.
    func testReducedTransparencyKeepsRecordingControlsReachable() throws {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        func open(_ names: [String]) {
            let cell = settings.cells.containing(NSPredicate(format: "label IN %@", names)).firstMatch
            for _ in 0..<6 where !(cell.exists && cell.isHittable) { settings.swipeUp() }
            cell.qaWait(5, names[0]).tap()
        }
        open(["Bedienungshilfen", "Accessibility"])
        open(["Anzeige & Textgröße", "Display & Text Size"])
        let toggle = settings.switches.matching(NSPredicate(
            format: "label IN %@", ["Transparenz reduzieren", "Reduce Transparency"]
        )).firstMatch.qaWait(5, "Reduce Transparency")
        let original = try XCTUnwrap(toggle.value as? String)
        func set(_ value: String) {
            if toggle.value as? String != value {
                toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            }
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: toggle)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
        }
        defer {
            settings.activate()
            set(original)
            settings.terminate()
        }
        set("1")
        for scene in ["build13-verlauf-light", "build13-verlauf-dark", "recording"] {
            let tell = QALab.launchTell(fixture: scene)
            app = tell
            let labels = scene == "recording" ? ["Diktat abbrechen", "Fertig"] : ["Diktieren"]
            for name in labels {
                let button = tell.buttons[name].firstMatch.qaWait(8, name)
                XCTAssertTrue(button.isHittable)
                XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            }
            let image = XCTAttachment(screenshot: tell.screenshot())
            image.name = "reduziert-\(scene)"
            image.lifetime = .keepAlways
            add(image)
            tell.terminate()
        }
    }
    #endif

    // 5 · Cold launch, 4 tabs, Einstellungen without Labs / WhatsNew
    func test05_TellColdLaunchTabsAndSettings() {
        let app = QALab.launchTell(fixture: "build13-verlauf-light")
        self.app = app
        for tab in ["Verlauf", "Meetings", "Wörter", "Suche"] {
            app.buttons[tab].firstMatch.qaWait(10, "Tab \(tab) must exist")
        }
        for tab in ["Meetings", "Wörter", "Suche", "Verlauf"] {
            app.buttons[tab].firstMatch.tap()
            XCTAssertEqual(app.state, .runningForeground, "Tell must stay up on tab \(tab)")
            if tab == "Suche" {
                app.searchFields.firstMatch.qaWait(6, "Suche must expose the native search field")
            }
        }
        XCTAssertTrue(app.searchFields.firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Verlauf"].firstMatch.isSelected, "Back on Verlauf after search")
        _ = openSettings(app)
        for row in ["Stil", "Sprachen", "Tastatur", "Sofortstart", "Geräte", "Hilfe", "Erweitert"] {
            let found = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH %@", row)).firstMatch
            found.qaWait(4, "Settings row \(row)")
        }
        for gone in ["Coding-Agents", "Datenschutz", "iOS-Einstellungen"] {
            XCTAssertFalse(app.staticTexts[gone].exists, "\(gone) is no longer on the first page")
        }
        for gone in ["Labor", "Labs", "Neuigkeiten", "What's New"] {
            XCTAssertFalse(app.staticTexts[gone].exists, "\(gone) was cut in Build 16 and must not come back")
        }
    }

    // 6 · „Diagnose kopieren“ copies structured diagnostics with 0 dictation text
    func test06_DiagnoseKopierenHasNoDictationText() {
        // Finish the host's cold launch before copying. The shared clipboard
        // can change while Xcode is setting up a new automation session.
        let host = XCUIApplication(bundleIdentifier: QALab.hostBundleID)
        host.launch()
        defer { host.terminate() }
        let field = host.textViews["qa-field-multiline"].qaWait(10, "QA host must be ready")
        let app = QALab.launchTell(fixture: "build13-verlauf-light")
        self.app = app
        _ = openSettings(app)
        app.buttons["Hilfe"].firstMatch.qaWait(6, "Hilfe row").tap()
        app.buttons["Problem oder Idee melden"].firstMatch.qaWait(6, "Feedback row").tap()
        let copy = app.buttons["settings-copy-diagnostics"].qaWait(6, "Diagnose kopieren row")
        copy.tap()
        app.buttons["Diagnose kopiert"].qaWait(3, "Row must confirm the copy")

        // Use the text editor's system paste action. On iOS 27 the SwiftUI
        // PasteButton can request cross-app clipboard access instead.
        host.activate()
        field.qaWait(10, "QA host must come forward")
        field.press(forDuration: 1)
        let paste = host.menuItems.matching(NSPredicate(format: "label IN %@", ["Einsetzen", "Paste"]))
            .firstMatch.qaWait(4, "System paste action")
        paste.tap()
        let filled = expectation(for: NSPredicate(format: "value BEGINSWITH 'Tell iOS '"), evaluatedWith: field)
        wait(for: [filled], timeout: 5)
        let text = field.qaText
        guard !text.isEmpty else {
            return XCTFail("Nothing pasted after Diagnose kopieren")
        }
        XCTAssertTrue(text.hasPrefix("Tell iOS "), "Header line must lead: \(text.prefix(80))")
        for key in ["Tastatur zuletzt:", "RAM:", "Modell:", "Meeting:", "Audio:"] {
            XCTAssertTrue(text.contains(key), "Diagnostics must carry \(key)")
        }
        for key in ["transcript=", "heard=", "text=", "inserted=", "document="] {
            for line in text.split(separator: "\n") where line.localizedCaseInsensitiveContains(key) {
                XCTAssertTrue(line.contains("\(key)<redacted>"), "Unredacted \(key) in: \(line)")
            }
        }
        if QALab.isSimulator {
            // The fixture's own dictations must never reach the export.
            for fragment in ["Wir treffen uns morgen", "Bitte das neue Wörterbuch", "Viele Grüße und bis Donnerstag"] {
                XCTAssertFalse(text.contains(fragment), "Dictation text leaked: \(fragment)")
            }
        }
    }

    // 7 · Meetings: `Lokal · Intern` lock + 1-click § 201 notice
    func test07_MeetingsLokalLockAndNotice() {
        let app = QALab.launchTell(fixture: "build13-meetings")
        self.app = app
        app.buttons["Meetings"].firstMatch.qaWait(10, "Meetings tab").tap()
        let lokal = app.buttons["Lokal"].firstMatch.qaWait(6, "Standard/Lokal selector")
        let wasStandard = app.buttons["Standard"].firstMatch.isSelected
        lokal.tap()
        app.staticTexts["Alle informieren"].qaWait(4, "§ 201 row must appear for Lokal")
        let notice = app.buttons["meeting-copy-201-notice"].qaWait(4, "Hinweis kopieren")
        notice.tap()
        XCTAssertTrue(notice.wait(for: \.label, toEqual: "Kopiert", timeout: 3), "Notice button must confirm, got \(notice.label)")
        if QALab.isSimulator {
            // Yesterday's rows sit below the capture card: scroll as a person would.
            let row = app.buttons["meeting-row-demo-kunde"].firstMatch
            for _ in 0..<4 where !(row.exists && row.isHittable) { app.swipeUp(velocity: .slow) }
            let locked = row.qaWait(4, "The fixture's local meeting")
            XCTAssertTrue(locked.label.contains("Lokal · Intern"), "It must show its lock label, got \(locked.label)")
        }
        if wasStandard { app.buttons["Standard"].firstMatch.tap() }
    }

    // 8 · Meeting start → record → marker → stop → relaunch persistence (iPhone only)
    func test08_MeetingLifecycleStartMarkerStop() throws {
        guard !QALab.isSimulator else {
            throw XCTSkip("Needs an installed Tell past its setup; runs with run-tell-qa-lab.sh --device")
        }
        let host = XCUIApplication(bundleIdentifier: QALab.hostBundleID)
        host.launch()
        host.descendants(matching: .any)["qa-digital-audio"].firstMatch.qaWait(10, "QA host must be ready")
        _ = host.staticTexts["wartet auf Tell"].waitForExistence(timeout: 10)
        let app = QALab.launchTell(fixture: nil)
        self.app = app
        host.activate()
        try QALab.requireDigitalAudio("app", in: host)
        app.activate()
        app.buttons["Meetings"].firstMatch.qaWait(10, "Meetings tab").tap()
        let wasStandard = app.buttons["Standard"].firstMatch.isSelected
        // Lokal keeps the QA recording off every sync transport.
        app.buttons["Lokal"].firstMatch.tap()
        // The meeting rows are NavigationLinks in a ScrollView, not table cells.
        let row = NSPredicate(format: "identifier BEGINSWITH 'meeting-row-'")
        let meetings = app.buttons.matching(row)
        let before = meetings.allElementsBoundByIndex.map(\.identifier)

        app.buttons["Meeting starten"].qaWait(6, "Starten button").tap()
        let stop = app.buttons["meeting-stop"].qaWait(8, "Recording must start")
        app.staticTexts["Aufnahme läuft"].qaWait(4, "Recording status")
        sleep(3)
        app.buttons["meeting-marker"].tap()
        app.staticTexts["· 1 Marker"].qaWait(3, "Marker count")

        let stopTapped = Date()
        stop.tap()
        app.buttons["Meeting starten"].qaWait(3, "Stop must return to idle at once")
        XCTAssertLessThan(Date().timeIntervalSince(stopTapped), 3, "Stop must be instant")
        XCTAssertFalse(app.buttons["meeting-stop"].exists, "No runaway recording after stop")

        // Oracle 2nd Audit P1.7: strictly assert a NEW meeting was saved (never >=) AND persists across relaunch!
        let added = NSPredicate(format: "count > %d", before.count)
        expectation(for: added, evaluatedWith: meetings)
        waitForExpectations(timeout: 5)
        let newIDs = Set(meetings.allElementsBoundByIndex.map(\.identifier)).subtracting(before)
        XCTAssertEqual(newIDs.count, 1, "Exactly one new meeting must appear")
        let savedID = try XCTUnwrap(newIDs.first)
        let saved = app.buttons[savedID]
        XCTAssertTrue(saved.label.contains("Lokal"), "New meeting must display its Lokal privacy badge")
        XCTAssertTrue(saved.label.contains("1 Marker"), "New meeting must keep the marker")

        app.terminate()
        let relaunched = QALab.launchTell(fixture: nil)
        self.app = relaunched
        relaunched.buttons["Meetings"].firstMatch.qaWait(10, "Meetings tab after relaunch").tap()
        XCTAssertGreaterThan(
            relaunched.buttons.matching(row).count,
            before.count,
            "P1.7: saved meeting must still be visible after app relaunch"
        )
        let persisted = relaunched.buttons[savedID].qaWait(3, "The same meeting must persist")
        XCTAssertTrue(persisted.label.contains("Lokal"))
        XCTAssertTrue(persisted.label.contains("1 Marker"))
        if wasStandard { relaunched.buttons["Standard"].firstMatch.tap() }
    }

    // 9 · Geräte renders; „Vom Relay löschen“ visible when connected with valid Relay URL (only cancelled, never confirmed)
    func test09_DeviceSyncRendersRelayDeleteWhenConnected() {
        let app = QALab.launchTell(fixture: QALab.isSimulator ? "build13-sync" : nil)
        self.app = app
        if !QALab.isSimulator {
            _ = openSettings(app)
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Geräte'")).firstMatch.qaWait(6, "Geräte row").tap()
        }
        app.navigationBars["Geräte"].qaWait(10, "Geräte page")
        let delete = app.buttons["sync-relay-delete"]
        let active = app.staticTexts["sync-status-title"]
        let connected = active.waitForExistence(timeout: 4)
        if QALab.isSimulator {
            XCTAssertTrue(connected, "Fixture vault must be connected")
            XCTAssertEqual(active.label, "Synchronisiert")
        }
        guard connected else {
            XCTAssertFalse(delete.exists, "Relay delete must not show without a vault")
            app.buttons["Hier starten, andere Geräte später koppeln"].qaWait(4, "Create a new vault")
            app.buttons["Mit Mac koppeln"].qaWait(4, "Pair with an existing vault")
            return
        }
        if !QALab.isSimulator {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Erweitert'"))
                .firstMatch.qaWait(4, "Advanced sync controls").tap()
        }
        if !delete.isHittable { app.swipeUp() }
        delete.qaWait(4, "„Vom Relay löschen“ must show when connected with valid Relay URL (even if Relay is off for retry)")
        delete.tap()
        let alert = app.alerts["Vom Tell Relay löschen?"].qaWait(4, "Confirmation alert must guard the delete")
        XCTAssertTrue(alert.buttons["Vom Relay löschen"].exists)
        alert.buttons["Abbrechen"].tap()
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertTrue(active.exists, "Cancel must leave the pairing untouched")
        XCTAssertTrue(app.buttons["Dieses iPhone trennen"].exists, "The vault must remain connected")
    }
}
