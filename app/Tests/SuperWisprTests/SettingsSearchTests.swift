import XCTest
@testable import SuperWispr

final class SettingsSearchTests: XCTestCase {
    @MainActor
    func testDictationSyncRequiresPairingAndPermission() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", home.path, 1)
        defer {
            if let previous { setenv("SUPERWISPR_HOME", previous, 1) } else { unsetenv("SUPERWISPR_HOME") }
            try? FileManager.default.removeItem(at: home)
        }
        let state = AppState()
        state.persistsSettingsTab = false
        let root = SettingsRootView(state: state, settings: state.settings)
        root.search.query = "sync"
        XCTAssertFalse(root.matches.contains { $0.id == .dictationSync })
        XCTAssertTrue(root.matches.contains { $0.id == .profileSync })
        try state.deviceSync.store.enable(key: .random())
        state.deviceSync.refreshPairing()
        root.open(try XCTUnwrap(root.matches.first { $0.id == .dictationSync }))
        XCTAssertTrue(state.deviceSyncPresented)
        try state.deviceSync.setDeviceOnly(true)
        root.search.query = "sync"
        XCTAssertFalse(root.matches.contains { $0.id == .dictationSync })
    }

    @MainActor
    func testSearchExplainsCaptureDestinationsAndAccess() throws {
        let target = try XCTUnwrap(SettingsSearchIndex.search("zwischenablage").first { $0.id == .shotTarget })
        XCTAssertTrue(target.summary.contains("Zwischenablage"))
        let access = try XCTUnwrap(SettingsSearchIndex.search("Videos").first { $0.id == .access(.captures) })
        XCTAssertTrue(access.summary.contains("KI-Agents"))
        XCTAssertFalse(SettingsSearchIndex.search("datei").contains { $0.id == .access(.captures) })
        XCTAssertTrue(TellCLIRow.subtitle(.installed).contains("Es gelten die unter „KI-Agents“ freigegebenen Bereiche."))
    }

    func testClipboardIsFirstEvenWhenAppShotsCanAlsoUseIt() throws {
        for query in ["Zwischenablage", "CLIPBoard", "  kopieren ", "Diktate auch kopieren", "ablage diktieren"] {
            let hit = try XCTUnwrap(SettingsSearchIndex.search(query).first, query)
            XCTAssertEqual(hit.id, .keepInClipboard, query)
            XCTAssertEqual(hit.id.tab, .dictation)
            XCTAssertEqual(hit.title, "Diktat in Zwischenablage behalten")
        }
        XCTAssertEqual(SettingsSearchIndex.search("Zwischenablage").map(\.id), [.keepInClipboard, .shotTarget])
    }

    func testNaturalQueriesAcrossAllTabs() {
        let examples: [(String, SettingsTarget)] = [
            ("Sync", .sync), ("Inkognito", .history), ("Verlauf", .history),
            ("Mikrofon", .microphone), ("Hotkey", .dictationKey), ("Taste", .dictationKey),
            ("Abbrechen Esc", .dictationKey), ("Sprache", .language), ("fuellwoerter", .fillers),
            ("Meetings lokal", .localMeetings), ("Videos Taste", .videoKey),
            ("Agent verbinden", .connect), ("KI-Agents Wörter", .access(.words)),
            ("Datenschutz", .advanced(.privacy)), ("MCP", .advanced(.developer)),
            ("Webhook", .advanced(.developer)), ("Pille", .advanced(.look)),
            ("WÖRTERBUCH", .advanced(.recognition)), ("worterbuch", .advanced(.recognition)),
            ("woerterbuch", .advanced(.recognition)), ("Text glatten", .advanced(.recognition)),
            ("Umschalttaste", .advanced(.keys)), ("Mauszeiger markieren", .advanced(.capture)),
        ]
        for (query, target) in examples {
            XCTAssertEqual(SettingsSearchIndex.search(query).first?.id, target, query)
        }
    }

    func testEveryEntryIsReachableByTabAndTitle() {
        let entries = SettingsSearchIndex.entries
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)
        XCTAssertEqual(Set(entries.map { $0.id.tab }), Set(SettingsTab.allCases))
        for entry in entries {
            let query = "\(entry.id.tab.title) \(entry.title)"
            XCTAssertEqual(SettingsSearchIndex.search(query).first?.id, entry.id, query)
        }
    }

    @MainActor
    func testOnlyVisibleSettingsAreSearchable() {
        let suite = "test.settings.search.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: UserDefaults(suiteName: suite)!)
        let state = AppState()
        let root = SettingsRootView(state: state, settings: settings)
        func finds(_ query: String, _ target: SettingsTarget) -> Bool {
            root.search.query = query
            return root.matches.contains { $0.id == target }
        }

        state.agents = .sample(.fresh)
        XCTAssertFalse(finds("Agent verbinden", .connect))
        XCTAssertFalse(finds("KI-Agents Wörter", .access(.words)))
        state.agents = .sample(.open)
        XCTAssertTrue(finds("Agent verbinden", .connect))
        XCTAssertTrue(finds("KI-Agents Wörter", .access(.words)))

        for (engine, installed, visible) in [(ASREngine.parakeet, true, false), (.cohereNano, false, false), (.cohereNano, true, true)] {
            settings.asrEngine = engine
            state.cohereInstalled = installed
            XCTAssertTrue(finds("Sprache", .language), "Die Sprachwahl gilt für beide Engines: \(engine)")
            XCTAssertEqual(finds("Füllwörter", .fillers), visible)
        }
        state.hotkeyActive = true
        state.accessibility = true
        state.micAuthorized = true
        state.previewScreenCapture = .missing
        settings.t3ScreenshotDefault = true
        settings.triggers.t3Quick = nil
        XCTAssertFalse(finds("Zwischenablage", .shotTarget))
        XCTAssertFalse(finds("Berechtigungen", .permissions))
        settings.triggers.t3Quick = TriggerConfig.defaultT3Quick
        XCTAssertTrue(finds("Zwischenablage", .shotTarget))
        XCTAssertTrue(finds("Berechtigungen", .permissions))
        state.previewScreenCapture = .allowed
        XCTAssertFalse(finds("Berechtigungen", .permissions))
        state.micAuthorized = false
        XCTAssertTrue(finds("Berechtigungen", .permissions))
        state.updater = AppUpdater(previewAvailable: false)
        XCTAssertFalse(finds("Updates", .updates))
        state.updater = AppUpdater(previewAvailable: true)
        XCTAssertTrue(finds("Updates", .updates))
    }

    @MainActor
    func testJumpHighlightAndCancellation() throws {
        let state = AppState()
        state.persistsSettingsTab = false
        state.settingsTab = .general
        let root = SettingsRootView(state: state, settings: state.settings)
        let search = root.search
        search.query = "clipboard"
        search.isPresented = true
        let hit = try XCTUnwrap(root.matches.first)
        root.open(hit)
        XCTAssertEqual(state.settingsTab, .dictation)
        XCTAssertEqual(search.highlight, .keepInClipboard)
        XCTAssertEqual(search.query, "")
        XCTAssertFalse(search.isPresented)
        search.query = "Mikrofon"
        XCTAssertNil(search.highlight)
        search.clear()
        XCTAssertEqual(search.query, "")
        XCTAssertEqual(state.settingsTab, .dictation)
        root.open(hit)
        search.clear()
        XCTAssertNil(search.highlight)
    }

    func testEmptyAndUnmatchedQueries() {
        for query in ["", "  \t\n", "Wolkenkratzer", "Mikrofon Webhook"] {
            XCTAssertTrue(SettingsSearchIndex.search(query).isEmpty, query)
        }
    }
}
