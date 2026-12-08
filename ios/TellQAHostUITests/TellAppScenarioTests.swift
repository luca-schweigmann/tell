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
        }
        _ = openSettings(app)
        for row in ["Diktat", "Tastatur", "Datenschutz", "Geräte-Sync"] {
            app.staticTexts[row].firstMatch.qaWait(4, "Settings row \(row)")
        }
        for gone in ["Labor", "Labs", "Neuigkeiten", "What's New"] {
            XCTAssertFalse(app.staticTexts[gone].exists, "\(gone) was cut in Build 16 and must not come back")
        }
    }

    // 6 · „Diagnose kopieren“ copies structured diagnostics with 0 dictation text
    func test06_DiagnoseKopierenHasNoDictationText() {
        let app = QALab.launchTell(fixture: "build13-verlauf-light")
        self.app = app
        _ = openSettings(app)
        let copy = app.buttons["settings-copy-diagnostics"].qaWait(6, "Diagnose kopieren row")
        copy.tap()
        app.staticTexts["Diagnose kopiert"].qaWait(3, "Row must confirm the copy")

        // Read the copy back the way a user would: paste into the QA host (a user paste never prompts).
        let host = XCUIApplication(bundleIdentifier: QALab.hostBundleID)
        host.launch()
        host.textViews["qa-field-multiline"].qaWait(10, "QA host must come forward")
        host.buttons["qa-paste"].qaWait(4, "Paste control").tap()
        let field = host.textViews["qa-field-multiline"]
        let filled = expectation(for: NSPredicate(format: "value BEGINSWITH 'Tell iOS '"), evaluatedWith: field)
        wait(for: [filled], timeout: 5)
        let text = field.qaText
        guard !text.isEmpty else {
            return XCTFail("Nothing pasted after Diagnose kopieren")
        }
        host.terminate()
        XCTAssertTrue(text.hasPrefix("Tell iOS "), "Header line must lead: \(text.prefix(80))")
        for key in ["RAM:", "Model:", "Meeting:", "Audio:"] {
            XCTAssertTrue(text.contains(key), "Diagnostics must carry \(key)")
        }
        for key in ["transcript=", "heard=", "text=", "inserted=", "document="] {
            for line in text.split(separator: "\n") where line.localizedCaseInsensitiveContains(key) {
                XCTAssertTrue(line.contains("\(key)<redacted>"), "Unredacted \(key) in: \(line)")
            }
        }
        if QALab.isSimulator {
            // The fixture's own dictations must never reach the export.
            for fragment in ["Wir treffen uns morgen", "Bitte das neue Wörterbuch", "Studio Nord"] {
                XCTAssertFalse(text.contains(fragment), "Dictation text leaked: \(fragment)")
            }
        }
    }

    // 7 · Meetings: `Lokal · POINT` lock + 1-click § 201 notice
    func test07_MeetingsLokalPointLockAndNotice() {
        let app = QALab.launchTell(fixture: "build13-meetings")
        self.app = app
        app.buttons["Meetings"].firstMatch.qaWait(10, "Meetings tab").tap()
        let lokal = app.buttons["Lokal"].firstMatch.qaWait(6, "Standard/Lokal selector")
        let wasStandard = app.buttons["Standard"].firstMatch.isSelected
        lokal.tap()
        app.staticTexts["Teilnehmende informieren"].qaWait(4, "§ 201 row must appear for Lokal")
        let notice = app.buttons["meeting-copy-201-notice"].qaWait(4, "Hinweis kopieren")
        notice.tap()
        XCTAssertTrue(notice.wait(for: \.label, toEqual: "Kopiert", timeout: 3), "Notice button must confirm, got \(notice.label)")
        if QALab.isSimulator {
            XCTAssertTrue(app.staticTexts["Lokal · POINT"].firstMatch.exists || app.buttons["Lokal · POINT"].firstMatch.exists,
                          "Fixture POINT meeting must show its lock label")
        }
        if wasStandard { app.buttons["Standard"].firstMatch.tap() }
    }

    // 8 · Meeting start → record → marker → stop → relaunch persistence (needs a real microphone: iPhone only)
    func test08_MeetingLifecycleStartMarkerStop() throws {
        guard !QALab.isSimulator else {
            throw XCTSkip("Meeting capture needs a physical microphone; runs with run-tell-qa-lab.sh --device")
        }
        let app = QALab.launchTell(fixture: nil)
        self.app = app
        app.buttons["Meetings"].firstMatch.qaWait(10, "Meetings tab").tap()
        let wasStandard = app.buttons["Standard"].firstMatch.isSelected
        // Lokal keeps the QA recording off every sync transport.
        app.buttons["Lokal"].firstMatch.tap()
        let meetingsBefore = app.cells.count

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
        let added = NSPredicate(format: "count > %d", meetingsBefore)
        expectation(for: added, evaluatedWith: app.cells)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Lokal'")).firstMatch.waitForExistence(timeout: 3),
            "Saved local meeting must display its Lokal privacy badge"
        )

        app.terminate()
        let relaunched = QALab.launchTell(fixture: nil)
        self.app = relaunched
        relaunched.buttons["Meetings"].firstMatch.qaWait(10, "Meetings tab after relaunch").tap()
        XCTAssertGreaterThan(
            relaunched.cells.count,
            meetingsBefore,
            "P1.7: saved meeting must still be visible after app relaunch"
        )
        if wasStandard { relaunched.buttons["Standard"].firstMatch.tap() }
    }

    // 9 · Geräte-Sync renders; „Vom Relay löschen“ visible when connected with valid Relay URL (only cancelled, never confirmed)
    func test09_DeviceSyncRendersRelayDeleteWhenConnected() {
        let app = QALab.launchTell(fixture: QALab.isSimulator ? "build13-sync" : nil)
        self.app = app
        if !QALab.isSimulator {
            _ = openSettings(app)
            app.staticTexts["Geräte-Sync"].firstMatch.qaWait(6, "Geräte-Sync row").tap()
        }
        app.navigationBars["Geräte-Sync"].qaWait(10, "Geräte-Sync page")
        let delete = app.buttons["sync-relay-delete"]
        let connected = app.staticTexts["Verbindung trennen"].waitForExistence(timeout: 4)
        if QALab.isSimulator {
            XCTAssertTrue(connected, "Fixture vault must be connected")
        }
        guard connected else {
            XCTAssertFalse(delete.exists, "Relay delete must not show without a vault")
            app.staticTexts["12 Sync-Wörter erzeugen"].qaWait(4, "Setup card when not connected")
            return
        }
        if !delete.isHittable { app.swipeUp() }
        delete.qaWait(4, "„Vom Relay löschen“ must show when connected with valid Relay URL (even if Relay is off for retry)")
        delete.tap()
        let alert = app.alerts["Vom Tell Relay löschen?"].qaWait(4, "Confirmation alert must guard the delete")
        XCTAssertTrue(alert.buttons["Vom Relay löschen"].exists)
        alert.buttons["Abbrechen"].tap()
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertTrue(app.staticTexts["Verbindung trennen"].exists, "Cancel must leave the pairing untouched")
    }
}
