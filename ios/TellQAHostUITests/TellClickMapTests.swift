import XCTest

/// Every page, switch and button of the real Tell app, tapped (`docs/klickwege-ios.md`): what a
/// tap changes must show, and a setting must still be there after the settings were closed. What
/// each setting then does to the keyboard and the text is `SettingsEffectTests`' part.
///
/// Simulator only. Only the disposable smoke simulator writes to Tell's real store.
@MainActor
final class TellClickMapTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        try QALab.requireTellInstalled()
        try XCTSkipUnless(QALab.isSimulator, "Changes settings and deletes entries: fixtures only")
    }

    override func tearDown() async throws {
        app?.terminate()
    }

    // MARK: Einstellungen

    func test20_FirstSettingsPage() {
        app = QALab.launchTell(fixture: "settings-start")
        // Polished to start with, whatever the last run left.
        for style in ["Locker", "Wörtlich", "Ausformuliert"] {
            pick(style, in: "Stil")
        }
        pick("Locker", in: "Stil")
        pick("Diktierleiste", in: "Tastatur")
        reopenSettings()
        expect("Stil", is: "Locker")
        expect("Tastatur", is: "Diktierleiste")

        // Only the dictation bar starts by itself; what only the full keyboard has is gone.
        XCTAssertFalse(toggleElement("Live-Vorschau").exists)
        open("Erweitert", title: "Erweitert")
        row("Autostart")
        XCTAssertFalse(app.switches["Autokorrektur"].exists)
        pick("Immer", in: "Autostart")
        back()
        pick("Vollständig", in: "Tastatur")
        let preview = isOn("Live-Vorschau")
        flip("Live-Vorschau")
        reopenSettings()
        XCTAssertEqual(isOn("Live-Vorschau"), !preview)
        // The dictation bar only hides the choice.
        pick("Diktierleiste", in: "Tastatur")
        XCTAssertTrue(toggleElement("Live-Vorschau").waitForNonExistence(timeout: 3))
        pick("Vollständig", in: "Tastatur")
        XCTAssertEqual(isOn("Live-Vorschau"), !preview)
        flip("Live-Vorschau")
        pick("Ausformuliert", in: "Stil")
        open("Erweitert", title: "Erweitert")
        XCTAssertTrue(toggle("Autokorrektur").exists)
        XCTAssertFalse(app.buttons["Autostart"].exists)
    }

    func test21_InstantStartStaysAsChosen() {
        app = QALab.launchTell(fixture: "settings-start")
        let label = "Sofortstart"
        let before = isOn(label)
        flip(label)
        reopenSettings()
        XCTAssertEqual(isOn(label), !before)
        flip(label)
        reopenSettings()
        XCTAssertEqual(isOn(label), before)
    }

    /// Every switch and menu on Erweitert, as someone sees it who changed everything before.
    func test22_EverySwitchOnAdvancedKeepsWhatYouChoose() {
        app = QALab.launchTell(fixture: "settings-advanced-changed")
        app.navigationBars["Erweitert"].qaWait(10, "Erweitert")
        let switches = ["Übersetzen", "Autokorrektur", "Kraftausdrücke vorschlagen", "Zahlenreihe", "Haptik", "Mein Tippen lernen"]
        let menus = [("Mikrofon", ["iPhone", "Automatisch"]), ("Tell-Taste", ["Links", "Rechts"])]
        // „Von dir geändert“ goes back to what Tell does and then no longer shows.
        let changed = ["Ähms entfernen", "Zahlen als Ziffern"].filter { find(toggleElement($0)) }
        XCTAssertEqual(changed, ["Ähms entfernen", "Zahlen als Ziffern"])
        changed.forEach { flip($0) }

        var before: [Bool] = []
        for label in switches {
            before.append(isOn(label))
            flip(label)
        }
        for (menu, choices) in menus { choices.forEach { pick($0, in: menu) } }
        reopen("Erweitert")
        XCTAssertEqual(switches.map(isOn), before.map { !$0 })
        for (menu, choices) in menus { expect(menu, is: choices[choices.count - 1]) }
        changed.forEach { XCTAssertFalse(app.switches[$0].exists, "\($0) is Tell's choice again") }

        XCTAssertFalse(isOn("Mein Tippen lernen"))
        let learned = app.buttons["typing-learned-open"]
        XCTAssertTrue(find(learned), "Previously learned data stays accessible with learning off")
        learned.tap()
        app.navigationBars["Gelerntes"].qaWait(5, "Gelerntes")
    }

    func test28_LearnedCorrectionsAreFoundChangedAndDeleted() {
        app = QALab.launchTell(fixture: "settings-advanced-changed")
        app.navigationBars["Erweitert"].qaWait(10, "Erweitert")
        let learned = app.buttons["typing-learned-open"]
        find(learned)
        learned.tap()
        let all = app.buttons["typing-corrections-open"]
        all.qaWait(5, "Alle ansehen und bearbeiten")
        find(all)
        all.tap()
        let rows = app.buttons.matching(identifier: "typing-correction-row")
        let search = app.searchFields.firstMatch.qaWait(5, "Suche")
        search.tap()
        search.typeText("xyz")
        XCTAssertTrue(rows.firstMatch.waitForNonExistence(timeout: 3), "Nothing matches")
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3) + "teh")
        let row = rows.firstMatch.qaWait(3, "teh → the")
        XCTAssertGreaterThanOrEqual(row.frame.height, 44)

        row.tap()
        let save = app.buttons["typing-correction-save"].firstMatch.qaWait(5, "Sichern")
        XCTAssertFalse(save.isEnabled, "Nothing changed yet")
        let target = app.alerts.textFields.firstMatch
        target.typeText(" zwei")
        XCTAssertFalse(save.isEnabled, "One word only")
        target.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8) + "Telefon")
        XCTAssertTrue(save.isEnabled)
        save.tap()
        rows.matching(NSPredicate(format: "label CONTAINS 'Telefon'")).firstMatch.qaWait(5, "teh → Telefon")

        rows.firstMatch.swipeLeft()
        app.buttons["Löschen"].firstMatch.qaWait(3, "Löschen").tap()
        XCTAssertTrue(rows.firstMatch.waitForNonExistence(timeout: 5), "Deleted")
    }

    func test23_ClearingTheEmojiHistoryAsksFirst() {
        app = QALab.launchTell(fixture: "settings-advanced-changed")
        app.navigationBars["Erweitert"].qaWait(10, "Erweitert")
        let clear = app.buttons["Emoji-Verlauf löschen"]
        find(clear)
        clear.tap()
        app.buttons["Leeren"].firstMatch.qaWait(5, "It asks first").tap()
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5), "Nothing left to clear")
    }

    func test24_TypingLogsAskBeforeTheyRecord() {
        app = QALab.launchTell(fixture: "settings-advanced")
        app.navigationBars["Erweitert"].qaWait(10, "Erweitert")
        let logs = "Tipp-Protokolle aufzeichnen"
        XCTAssertFalse(isOn(logs))
        toggle(logs).tap()
        app.alerts.buttons["Abbrechen"].qaWait(5, "It asks first").tap()
        XCTAssertFalse(isOn(logs), "Cancel records nothing")
        toggle(logs).tap()
        app.alerts.buttons["Einschalten"].qaWait(5, "It asks again").tap()
        app.buttons["Tipp-Protokolle"].qaWait(5, "The logs can be opened")
        reopen("Erweitert")
        XCTAssertTrue(isOn(logs))
        toggle(logs).tap()
        XCTAssertFalse(isOn(logs), "Off needs no question")
    }

    func test25_LanguagesOrderAndLayout() {
        app = QALab.launchTell(fixture: "settings-languages")
        app.navigationBars["Sprachen"].qaWait(10, "Sprachen")
        let automatic = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Automatisch,' AND label CONTAINS 'Diktieren'")).firstMatch
        // Off and on, whatever the keyboard had. Two languages, as only then dictation can follow.
        for language in ["Englisch", "Deutsch"] {
            find(choice(language))
            if !choice(language).isSelected { choice(language).tap() }
            becomes(choice(language), selected: true)
        }
        choice("Deutsch").tap()
        becomes(choice("Deutsch"), selected: false)
        XCTAssertFalse(app.switches.matching(NSPredicate(format: "label CONTAINS 'Diktieren'")).firstMatch.exists, "One language: nothing to follow")
        find(choice("Deutsch"))
        choice("Deutsch").tap()
        becomes(choice("Deutsch"), selected: true)
        let follow = app.switches.matching(NSPredicate(format: "label CONTAINS 'Diktieren'")).firstMatch
        find(follow)
        let before = follow.value as? String
        follow.switches.firstMatch.tap()
        let flipped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", before ?? ""), object: follow)
        XCTAssertEqual(XCTWaiter.wait(for: [flipped], timeout: 4), .completed)
        reopen("Sprachen")
        XCTAssertTrue(choice("Englisch").isSelected)
        XCTAssertNotEqual(follow.value as? String, before)
        XCTAssertFalse(automatic.isSelected)
    }

    func test29_CohereOfferGoesForGoodOnceDeclined() {
        app = QALab.launchTell(fixture: "settings-languages-cohere")
        app.navigationBars["Sprachen"].qaWait(10, "Sprachen")
        app.buttons["cohere-offer-load"].qaWait(5, "The offer waits for a tap")
        app.buttons["cohere-offer-decline"].tap()
        XCTAssertTrue(app.buttons["cohere-offer-load"].waitForNonExistence(timeout: 5))
        reopen("Sprachen")
        XCTAssertFalse(app.buttons["cohere-offer-load"].exists, "It doesn't come back")
    }

    func test26_HelpOpensEachOfItsPages() {
        app = QALab.launchTell(fixture: "settings-help")
        app.navigationBars["Hilfe"].qaWait(10, "Hilfe")
        app.buttons["Lizenzen & Hinweise"].tap()
        app.buttons["Fertig"].firstMatch.qaWait(5, "Licences open").tap()
        app.buttons["Problem oder Idee melden"].qaWait(5, "Back on Hilfe").tap()
        let diagnostics = app.switches["Diagnose mitsenden"].qaWait(5, "Feedback opens")
        let before = diagnostics.value as? String
        diagnostics.switches.firstMatch.tap()
        XCTAssertNotEqual(diagnostics.value as? String, before)
        XCTAssertTrue(app.buttons["Meldung senden"].exists)
        app.buttons["Schließen"].tap()
        app.buttons["Einrichtung wiederholen"].qaWait(5, "Back on Hilfe").tap()
        XCTAssertTrue(app.navigationBars["Hilfe"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Verlauf"].waitForNonExistence(timeout: 5), "The setup covers the app")
        app.buttons["onboarding-speak-start"].qaWait(5, "Repeat opens the speaking step")
    }

    func test27_OnboardingUsesOnePermissionActionAndAnAccessibleGuide() {
        app = QALab.launchTell(fixture: "onboarding-speak")
        let start = app.buttons["onboarding-speak-continue"].qaWait(5, "First launch")
        XCTAssertEqual(start.label, "Weiter")
        XCTAssertFalse(app.buttons["Überspringen"].exists)
        start.tap()
        app.buttons["onboarding-speak-done"].qaWait(5, "Finish sample").tap()
        let next = app.buttons["onboarding-speak-next"].qaWait(5, "Use my sentence")
        XCTAssertEqual(next.label, "Auf der Tastatur ausprobieren")
        XCTAssertTrue(app.buttons["onboarding-speak-again"].exists)
        let result = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Bin in fünf Minuten da."))
        XCTAssertTrue(result.firstMatch.exists, "The spoken example has no quotation marks or second full stop")
        let styles = app.descendants(matching: .any)["onboarding-style-menu"].qaWait(5, "Style switcher under the sentence")
        XCTAssertTrue(styles.isHittable)
        styles.tap()
        app.buttons["onboarding-style-notes"].qaWait(5, "Notes style").tap()
        next.tap()
        app.buttons["onboarding-keyboard-open-settings"].qaWait(5, "Keyboard setup follows the sentence, no style page")
        for step in ["Tastaturen öffnen", "Tell einschalten", "Vollen Zugriff erlauben"] {
            let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", step))
            XCTAssertGreaterThanOrEqual(row.count, 1, step)
        }
        let access = app.buttons["onboarding-keyboard-step-3"].qaWait(5, "Full Access opens Settings directly")
        XCTAssertTrue(access.isHittable)
        XCTAssertTrue(access.label.contains("Vollen Zugriff erlauben"))
        XCTAssertEqual(app.switches.count, 0)
        app.buttons["Später"].tap()
        app.buttons["Verlauf"].qaWait(5, "Später goes straight to History")
    }

    // MARK: Verlauf

    func test30_HistoryCopiesSharesAndDeletesOnlyAfterAsking() throws {
        app = QALab.launchTell(fixture: "build13-verlauf-light")
        let last = history("Viele Grüße und bis Donnerstag!")
        XCTAssertTrue(find(last), "Demo history")
        last.swipeLeft()
        // The share action belongs to this row and sits next to Delete.
        let delete = app.buttons["Löschen"].firstMatch.qaWait(4, "Swipe actions").frame
        let actions = app.buttons.matching(NSPredicate(format: "label == %@", "Teilen"))
            .allElementsBoundByIndex.filter { $0.frame.midX > delete.maxX && abs($0.frame.midY - delete.midY) < 1 }
        XCTAssertEqual(actions.count, 1)
        let share = try XCTUnwrap(actions.first)
        XCTAssertTrue(share.isHittable)
        share.tap()
        let sheet = app.otherElements["ActivityListView"].firstMatch.qaWait(8, "The share sheet opens")
        app.buttons["header.closeButton"].firstMatch.qaWait(4, "Close the share sheet").tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: last)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 6), .completed, "Back on the history")
        XCTAssertFalse(sheet.exists)

        last.swipeLeft()
        app.buttons["Löschen"].firstMatch.qaWait(4, "Delete action").tap()
        app.staticTexts["Diktat löschen?"].firstMatch.qaWait(4, "It asks first")
        app.buttons.matching(identifier: "Löschen").allElementsBoundByIndex.last { $0.isHittable }?.tap()
        XCTAssertTrue(last.waitForNonExistence(timeout: 5))

        // The whole dictation: copied, then deleted, and only after asking here too.
        let first = history("Wir treffen uns morgen")
        XCTAssertTrue(find(first))
        first.tap()
        app.navigationBars["Diktat"].qaWait(5, "The whole dictation")
        app.buttons["Kopieren"].firstMatch.tap()
        app.buttons["Kopiert"].firstMatch.qaWait(3, "It says so")
        app.navigationBars["Diktat"].buttons["Löschen"].tap()
        app.staticTexts["Diktat löschen?"].firstMatch.qaWait(4, "It asks first")
        app.buttons.matching(identifier: "Löschen").allElementsBoundByIndex.last { $0.isHittable }?.tap()
        XCTAssertTrue(app.navigationBars["Diktat"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(first.exists)

        paste("Wir treffen uns morgen um 10:00 Uhr")
    }

    // MARK: Wörter und Suche

    func test31_WordsAndSnippetsComeAndGo() {
        let persistent = ProcessInfo.processInfo.environment["TELL_QA_PERSISTENCE"] == "1"
        if persistent {
            app = XCUIApplication(bundleIdentifier: QALab.tellBundleID)
            app.launchArguments = ["-onboarding.completed", "YES", "-tell.sync.bonjourEnabled", "NO",
                                   "-tell.sync.relayURL", "http://127.0.0.1:9"]
            app.launch()
            app.buttons["Wörter"].firstMatch.qaWait(10, "Words tab").tap()
        } else {
            app = QALab.launchTell(fixture: "build13-woerter")
        }
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue BEGINSWITH 'Neues Wort'")).firstMatch
        field.qaWait(10, "Wörter")
        XCTAssertFalse(app.buttons["Wort hinzufügen"].isEnabled, "Nothing to add yet")
        field.tap()
        field.typeText("Zwirbelfix")
        app.buttons["Wort hinzufügen"].tap()
        // The restored keyboard otherwise covers the middle of the row during the swipe.
        let done = app.keyboards.buttons["Done"].firstMatch
        if done.exists { done.tap() }
        XCTAssertFalse(app.buttons["Zwirbelfix entfernen"].exists)

        // The word alone: what Tell hears is added by tapping it (the row says so in its hint and the footer).
        app.buttons.matching(NSPredicate(format: "label == 'Zwirbelfix'")).firstMatch.qaWait(4, "The word's row").tap()
        let alias = app.alerts["Gehört als"].qaWait(4, "Heard as")
        alias.textFields.firstMatch.typeText("zwirbel fix")
        alias.buttons["Sichern"].tap()
        let word = app.buttons.matching(NSPredicate(format: "label CONTAINS 'zwirbel fix'")).firstMatch
        word.qaWait(4, "The alias shows").swipeLeft()
        app.buttons["Zwirbelfix entfernen"].qaWait(4, "Remove word").tap()
        XCTAssertTrue(word.waitForNonExistence(timeout: 4))

        app.buttons["Snippets"].firstMatch.tap()
        let trigger = app.textFields.matching(NSPredicate(format: "placeholderValue BEGINSWITH 'Neues Kürzel'")).firstMatch
        trigger.qaWait(4, "Snippets").tap()
        trigger.typeText("gruss\n")
        let text = app.descendants(matching: .any).matching(NSPredicate(format: "placeholderValue == 'Wird zu…'")).firstMatch
        text.qaWait(4, "What it becomes").tap()
        text.typeText("Schöne Grüße")
        app.buttons["Snippet sichern"].tap()
        let snippet = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'snippet-row' AND label BEGINSWITH 'gruss'")).firstMatch
        XCTAssertTrue(find(snippet), "Added")
        if persistent {
            app.terminate()
            app.launch()
            app.buttons["Wörter"].firstMatch.qaWait(10, "Words after relaunch").tap()
            app.buttons["Snippets"].firstMatch.qaWait(4, "Snippets after relaunch").tap()
            XCTAssertTrue(snippet.qaWait(4, "Saved snippet").label.contains("Schöne Grüße"))
        }
        snippet.swipeLeft()
        app.buttons["gruss entfernen"].qaWait(4, "Remove snippet").tap()
        XCTAssertTrue(snippet.waitForNonExistence(timeout: 4))
    }

    func test32_SearchFindsFiltersAndCopies() {
        app = QALab.launchTell(fixture: "build13-verlauf-light")
        app.buttons["Suche"].firstMatch.qaWait(10, "Suche").tap()
        let field = app.searchFields.firstMatch.qaWait(6, "Search field")
        field.tap()
        field.typeText("Supabase")
        // The filters carry their count, the tabs below don't.
        func filter(_ name: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name + " (")).firstMatch
        }
        let dictation = app.buttons.matching(NSPredicate(format: "label CONTAINS 'neuen Fachbegriffe'")).firstMatch
        dictation.qaWait(6, "The dictation with it")
        filter("Wörter").tap()
        XCTAssertTrue(dictation.waitForNonExistence(timeout: 4), "Only words now")
        filter("Verlauf").tap()
        dictation.qaWait(4, "Only dictations now")
        app.buttons["Diktat kopieren"].firstMatch.tap()
        dictation.tap()
        app.navigationBars["Diktat"].qaWait(5, "It opens")
        app.navigationBars["Diktat"].buttons.firstMatch.tap()
        paste("Bitte die neuen Fachbegriffe")
    }

    // MARK: Meetings

    func test33_MeetingIsMadeLockedAndDeleted() {
        app = QALab.launchTell(fixture: "build13-meetings")
        app.buttons["Neues Meeting"].qaWait(10, "Neues Meeting").tap()
        let save = app.buttons["Sichern"].qaWait(5, "The sheet opens")
        XCTAssertFalse(save.isEnabled, "A title first")
        app.textFields["Titel"].tap()
        app.textFields["Titel"].typeText("Probe Klickkarte")
        save.tap()
        let made = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'meeting-row-' AND label CONTAINS 'Probe Klickkarte'")).firstMatch
        made.qaWait(5, "It is in the list").tap()

        app.buttons["Als Lokal sperren"].qaWait(5, "It opens").tap()
        let lock = app.alerts["Als Lokal sperren"].qaWait(4, "It asks for a label")
        lock.textFields.firstMatch.typeText("Intern")
        lock.buttons["Sperren"].tap()
        app.staticTexts["Bleibt ausschließlich auf diesem iPhone, ohne Sync und ohne Netz."].qaWait(5, "Locked")
        XCTAssertFalse(app.buttons["Als Lokal sperren"].exists, "Locked stays locked")

        app.buttons["meeting-delete"].tap()
        app.alerts["Meeting löschen?"].qaWait(4, "It asks first").buttons["Abbrechen"].tap()
        XCTAssertTrue(app.buttons["meeting-delete"].exists, "Cancel keeps it")
        app.buttons["meeting-delete"].tap()
        app.alerts["Meeting löschen?"].qaWait(4, "It asks again").buttons["Löschen"].tap()
        XCTAssertTrue(app.buttons["meeting-delete"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(made.exists)
    }

    func test34_MeetingTabsAndLockedFromTheStart() {
        app = QALab.launchTell(fixture: "build13-meetings")
        let meeting = app.buttons["meeting-row-demo-local-team"].qaWait(10, "A meeting with a transcript")
        meeting.tap()
        app.buttons["Transkript"].firstMatch.qaWait(5, "Transcript tab").tap()
        app.staticTexts["Den finalen Entwurf besprechen wir am Dienstag direkt im kleinen Kreis."].firstMatch.qaWait(4, "The transcript")
        XCTAssertTrue(app.buttons["Transkript"].firstMatch.isSelected)
    }

    // MARK: Helpers

    private func toggleElement(_ label: String) -> XCUIElement {
        app.switches.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", label, label + ",")).firstMatch
    }

    private func toggle(_ label: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let element = toggleElement(label)
        XCTAssertTrue(find(element), "No switch \(label)", file: file, line: line)
        let inner = element.switches.firstMatch
        return inner.exists ? inner : element
    }

    private func isOn(_ label: String) -> Bool {
        _ = toggle(label)
        return toggleElement(label).value as? String == "1"
    }

    private func flip(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let before = isOn(label)
        toggle(label).tap()
        let flipped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", before ? "0" : "1"), object: toggleElement(label))
        XCTAssertEqual(XCTWaiter.wait(for: [flipped], timeout: 4), .completed, "\(label) did not change", file: file, line: line)
    }

    private func menu(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ AND value != ''", label)).firstMatch
    }

    private func pick(_ choice: String, in label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(find(menu(label)), "No menu \(label)", file: file, line: line)
        menu(label).tap()
        let item = app.collectionViews.buttons[choice].firstMatch
        (item.waitForExistence(timeout: 3) ? item : app.buttons[choice].firstMatch).tap()
        expect(label, is: choice, file: file, line: line)
    }

    private func expect(_ label: String, is choice: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(find(menu(label)), "No menu \(label)", file: file, line: line)
        XCTAssertTrue(shows(choice, menu(label)), "\(label) is \(menu(label).value ?? "?")", file: file, line: line)
    }

    private func row(_ label: String) {
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
        XCTAssertTrue(find(row), "No row \(label)")
    }

    private func choice(_ language: String) -> XCUIElement {
        // Chosen, the row has a handle to drag it ("Englisch, neu anordnen").
        app.buttons.matching(NSPredicate(format: "(label == %@ OR label BEGINSWITH %@) AND NOT label ENDSWITH 'neu anordnen'", language, language + ",")).firstMatch
    }

    /// The row moves to the chosen languages or back, which takes a moment.
    private func becomes(_ row: XCUIElement, selected: Bool, line: UInt = #line) {
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isSelected == %@", NSNumber(value: selected)), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed, "\(row.label) selected: \(selected)", line: line)
    }

    private func history(_ start: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", start)).firstMatch
    }

    /// Scrolls down, then up, until the element can be tapped.
    @discardableResult
    private func find(_ element: XCUIElement) -> Bool {
        if element.waitForExistence(timeout: 2), element.isHittable { return true }
        for up in [true, false] {
            for _ in 0..<6 {
                up ? app.swipeUp(velocity: .slow) : app.swipeDown(velocity: .slow)
                if element.exists, element.isHittable { return true }
            }
        }
        return false
    }

    private func open(_ label: String, title: String) {
        let link = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
        XCTAssertTrue(find(link), "No row \(label)")
        link.tap()
        app.navigationBars[title].qaWait(5, title)
    }

    private func back() {
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars["Einstellungen"].qaWait(5, "Back on the first page")
    }

    /// Closes the settings and opens them again: what shows then was saved.
    private func reopenSettings() {
        app.buttons["Fertig"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Einstellungen"].waitForNonExistence(timeout: 5))
        app.buttons["Einstellungen"].firstMatch.qaWait(5, "Gear").tap()
        app.navigationBars["Einstellungen"].qaWait(5, "Settings open again")
    }

    private func reopen(_ page: String) {
        back()
        reopenSettings()
        open(page, title: page)
    }

    /// What Tell copied, pasted into its own search: what is on the clipboard, not what a button says.
    private func paste(_ start: String, file: StaticString = #filePath, line: UInt = #line) {
        app.buttons["Suche"].firstMatch.tap()
        let field = app.searchFields.firstMatch.qaWait(6, "Search field")
        let clear = field.buttons.firstMatch
        if (field.value as? String).map({ !$0.isEmpty && $0 != field.placeholderValue }) == true, clear.exists { clear.tap() }
        field.tap()
        let item = app.menuItems["Einsetzen"].firstMatch
        if !item.waitForExistence(timeout: 2) { field.press(forDuration: 1) }
        item.qaWait(4, "Paste").tap()
        let pasted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", start), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [pasted], timeout: 5), .completed, "Pasted: \(field.qaText)", file: file, line: line)
    }

    private func shows(_ value: String, _ element: XCUIElement) -> Bool {
        let matches = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        return XCTWaiter.wait(for: [matches], timeout: 4) == .completed
    }
}
