import AppKit
import TellMCP
import TellCore
import XCTest
@testable import SuperWispr

/// Liest die offscreen gezeichnete Oberfläche (Bedienungshilfen und sichtbarer Text) aus einem eigenen Prozess.
@MainActor
final class SettingsSurfaceTests: XCTestCase {
    private final class Sheet: NSWindow {
        weak var owner: NSWindow?
        override var sheetParent: NSWindow? { owner }
    }

    func testFindRefocusesSettingsButLeavesSheetsAndGlobalSearchAlone() throws {
        _ = NSApplication.shared
        let state = AppState()
        state.persistsSettingsTab = false
        let controller = SettingsWindowController(state: state)
        let window = try XCTUnwrap(controller.window)
        let search = controller.search
        let sheet = Sheet()
        sheet.owner = window
        XCTAssertTrue(SettingsWindowController.handleFind("f", in: sheet))
        XCTAssertFalse(search.isPresented)
        XCTAssertFalse(SettingsWindowController.handleFind("k", in: sheet))
        XCTAssertFalse(SettingsWindowController.handleFind("k", in: window))
        XCTAssertFalse(SettingsWindowController.handleFind("f", in: nil))

        search.query = "Töne"
        XCTAssertTrue(SettingsWindowController.handleFind("f", in: window))
        XCTAssertTrue(search.isPresented)
        window.contentView?.layoutSubtreeIfNeeded()
        _ = window.makeFirstResponder(nil)
        XCTAssertTrue(SettingsWindowController.handleFind("f", in: window))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, "Töne")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 4))
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertTrue(SettingsWindowController.handleFind("f", in: window))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 4))
        search.highlight = .sounds
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertFalse(search.isPresented)
        XCTAssertTrue(search.query.isEmpty)
        XCTAssertNil(search.highlight)
    }

    func testSettingsReloadAgentAccessBeforeVisitingAgents() throws {
        _ = NSApplication.shared
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let old = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", home.path, 1)
        defer {
            if let old { setenv("SUPERWISPR_HOME", old, 1) } else { unsetenv("SUPERWISPR_HOME") }
            try? FileManager.default.removeItem(at: home)
        }
        let state = AppState()
        state.persistsSettingsTab = false
        let controller = SettingsWindowController(state: state)
        let root = SettingsRootView(state: state, settings: state.settings, search: controller.search)
        for enabled in [true, false] {
            try AgentAccessStore().update { $0.enabled = enabled }
            controller.prepareToShow(tab: .general)
            controller.search.query = "Agent verbinden"
            XCTAssertEqual(root.matches.contains { $0.id == .connect }, enabled)
        }
    }

    private func surfaces() throws -> [String: [SurfaceProbe.Node]] {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tell-surface-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let out = home.appendingPathComponent("surface.json")
        let process = Process()
        let program = OneTimeProgram()
        try program.create()
        defer { program.remove() }
        process.executableURL = program.url
        process.arguments = ["--render-settings", out.path]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "SUPERWISPR_HOME": home.path, "CFFIXED_USER_HOME": home.path, "TELL_DEFAULTS_SUITE": "test.surface.\(UUID().uuidString)",
        ]) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = expectation(description: "Offscreen-Abzug")
        process.terminationHandler = { _ in done.fulfill() }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        wait(for: [done], timeout: 120)
        XCTAssertEqual(process.terminationStatus, 0)
        return try JSONDecoder().decode([String: [SurfaceProbe.Node]].self, from: Data(contentsOf: out))
    }

    func testEverySettingIsReachableWithoutInternalTerms() throws {
        let nodes = try surfaces()
        func texts(_ key: String) -> [String] { (nodes[key] ?? []).map(\.text).filter { !$0.isEmpty } }

        XCTAssertEqual(MainSection.allCases.map(\.title), ["Verlauf", "Meetings", "Videos", "Wörter"])
        for title in ["Verlauf", "Meetings", "Videos", "Wörter", "Suchen", "Einstellungen"] {
            // Die Texterkennung verliert mitunter Umlaute („Worter“)
            XCTAssertTrue(texts("sidebar").contains { $0.range(of: title, options: .diacriticInsensitive) != nil }, "Sidebar: \(title)")
        }
        let expected: [String: [String]] = [
            "Allgemein": ["Beim Anmelden starten", "Töne abspielen", "Verlauf speichern", "Mit iPhone und anderen Geräten abgleichen",
                          "Tell unterstützen", "Kaffee spendieren ↗"],
            "Diktieren": ["Taste zum Diktieren", "Mikrofon", "Aus meinen Korrekturen lernen", "Diktat in Zwischenablage behalten"],
            "Aufnehmen": ["Taste für App-Shots", "App-Shot geht an", "Taste für Videos", "Neue Videos nur auf diesem Mac", "Neue Meetings nur auf diesem Mac"],
            "KI-Agents": ["KI-Agents dürfen Tell lesen", "Diktate", "Meetings", "App-Shots und Videos", "Wörter", "Agent verbinden"],
            "Erweitert": AdvancedTopic.allCases.map(\.title),
        ]
        XCTAssertEqual(Set(expected.keys), Set(SettingsTab.allCases.map(\.title)))
        let titles = SettingsTab.allCases.map(\.title)
        for tab in SettingsTab.allCases {
            let key = "settings-\(tab.rawValue)"
            let lines = texts(key)
            let visible = try XCTUnwrap(nodes[key]).filter { $0.role == "OCR" }.map(\.text)
            XCTAssertTrue((expected[tab.title] ?? []).contains { label in
                visible.contains { $0.range(of: label, options: .diacriticInsensitive) != nil }
            }, "\(tab.title): Seiteninhalt fehlt im Fensterabzug")
            let page = try XCTUnwrap(nodes[key]).filter { $0.role != "OCR" }
            XCTAssertTrue(page.contains { $0.role == "AXTextField" && $0.text.contains("Suchen") }, tab.title)
            let sidebar = page.filter { $0.role == "AXStaticText" && titles.contains($0.text) }
            XCTAssertEqual(sidebar.map(\.text), titles, tab.title)
            XCTAssertFalse(page.contains { $0.text == "Problem oder Idee melden" })
            let toolbar = try XCTUnwrap(nodes["settings-toolbar-\(tab.rawValue)"])
            XCTAssertEqual(toolbar.filter { $0.role == "AXButton" && $0.text == "Problem oder Idee melden" }.count, 1)
            XCTAssertFalse(toolbar.contains { titles.contains($0.text) })
            XCTAssertEqual(page.filter { $0.role == "AXButton" && $0.text == "Kaffee spendieren ↗" }.count, tab == .general ? 1 : 0)
            for label in expected[tab.title] ?? [] {
                // Die Texterkennung verliert mitunter Umlaute
                XCTAssertTrue(lines.contains { $0.range(of: label, options: .diacriticInsensitive) != nil }, "\(tab.title): \(label) fehlt")
            }
            XCTAssertFalse(lines.contains { $0.contains("T3 Code") || $0.hasPrefix("Aus:") || $0.contains("0 MB extra") }, "\(tab.title): interner Name")
        }
        XCTAssertTrue(nodes["settings-search"]?.contains {
            $0.role == "AXButton" && $0.text.contains("Diktat in Zwischenablage behalten") && $0.text.contains("Diktieren")
        } == true)
        XCTAssertTrue(texts("settings-empty").contains { $0.contains("Keine passende Einstellung gefunden") })
        let sheets: [AdvancedTopic: [String]] = [
            .keys: ["So reagiert die Taste", "Zweite Taste", "Taste zum Absenden", "Mit Umschalttaste stoppen sendet ab", "Eingabetaste beim Diktieren sendet ab"],
            .recognition: ["Modell", "Text glätten", "Text neben dem Cursor beachten", "AirPods-Ton schützen"],
            .capture: ["Bild mitschicken", "Bild zeigt", "Beim Sprechen zeichnen", "Markierte Stelle vergrößert anhängen", "Mauszeiger markieren",
                       "Adresse und Datei mitschicken", "Auf Klicks zoomen"],
            .privacy: ["Alles nur auf diesem Mac", "Ausgenommene Apps", "Geschützte Wörter"],
            .look: ["Platz der Aufnahme-Anzeige", "In der Menüleiste zeigen", "Klang", "Pfeil ins Textfeld"],
            .developer: [TellCLIRow.title, "MCP-Konfiguration", "Webhooks"],
        ]
        for topic in AdvancedTopic.allCases {
            let lines = texts("settings-advanced-\(topic.rawValue)")
            for label in sheets[topic] ?? [] {
                XCTAssertTrue(lines.contains { $0.range(of: label, options: .diacriticInsensitive) != nil }, "\(topic.title): \(label) fehlt")
            }
        }
        for key in ["settings-dictation", "settings-advanced-recognition"] {
            for term in ["FluidAudio", "TDT", "Neural Engine"] {
                XCTAssertFalse(texts(key).contains { $0.localizedCaseInsensitiveContains(term) }, "\(key): \(term)")
            }
        }
        let front = SettingsTab.allCases.map { "settings-\($0.rawValue)" }
        let plain = AdvancedTopic.allCases.filter { $0 != .developer }.map { "settings-advanced-\($0.rawValue)" }
        for key in front + plain {
            for term in ["Neural Engine", "Token", "Port", "localhost", "127.0.0.1", "/Users/", "~/", "http", "iCloud", "tell-mcp", "Relay", "JSON"] {
                XCTAssertFalse(texts(key).contains { $0.contains(term) }, "\(key): \(term)")
            }
        }
        // MCP und Webhooks stehen vorn nur in der Zusammenfassung von „Für Entwickler“
        for key in front where key != "settings-advanced" {
            for term in ["Webhook", "MCP"] { XCTAssertFalse(texts(key).contains { $0.contains(term) }, "\(key): \(term)") }
        }
        // Höchstens sechs Zeilen je Seite, genau ein Schalter fürs Kopieren
        for tab in SettingsTab.allCases {
            let rows = (nodes["settings-\(tab.rawValue)"] ?? []).filter { $0.role == "AXCheckBox" || $0.role == "AXSwitch" }
            XCTAssertLessThanOrEqual(rows.count, 6, tab.title)
        }
        XCTAssertEqual(nodes.filter { k, _ in k.hasPrefix("settings-") }.values.joined().filter { $0.role != "OCR" && $0.text.contains("Diktat in Zwischenablage behalten") && $0.role == "AXCheckBox" }.count, 1)
    }

    func testVoiceOverAnnouncesOutcome() {
        XCTAssertEqual(PillSpeech.announcement(.done(ms: 1)), "Eingefügt")
        XCTAssertEqual(PillSpeech.announcement(.rescued(.appSwitched))?.hasPrefix("Gerettet. "), true)
        XCTAssertNil(PillSpeech.announcement(.working("x")))
    }

    /// VoiceOver: jedes Bedienelement hat einen Namen, nichts kommt doppelt, Überschriften sind Überschriften.
    /// Ob der Ton stimmt und der Fokus auf die Pille kommt, bleibt Handprüfung.
    func testVoiceOverHearsNamesOnceAndInOrder() throws {
        let nodes = try surfaces()
        let spoken = nodes.mapValues { $0.filter { $0.role != "OCR" } }
        let controls: Set = ["AXButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXRadioButton", "AXRadioGroup", "AXTextField",
                             "AXTextArea", "AXSlider", "AXImage"]
        let covered = spoken.keys.filter { $0.hasPrefix("pill-") || $0.hasPrefix("settings-") || $0.hasPrefix("videos") }
            + ["history", "sidebar"]
        XCTAssertGreaterThan(covered.count, 30)
        for key in covered {
            let list = Array(spoken[key] ?? [])
            XCTAssertTrue(list.contains { !$0.text.isEmpty }, "\(key): nichts zu hören")
            for node in list where controls.contains(node.role) {
                XCTAssertFalse(node.text.isEmpty, "\(key): \(node.role) ohne Namen")
            }
            // Zeilentitel und gleich danach dasselbe Wort am Bedienelement
            for (a, b) in zip(list, list.dropFirst()) where !a.text.isEmpty {
                let name = b.text.components(separatedBy: " | ")[0]
                XCTAssertNotEqual(a.text, name, "\(key): „\(name)“ doppelt")
            }
        }
        // Die Pille ist genau ein Element, auch beim Überfahren; die Knöpfe stehen als Aktionen daran
        for key in covered where key.hasPrefix("pill-") {
            XCTAssertEqual(spoken[key]?.filter { !$0.text.isEmpty }.count, 1, key)
        }
        func pill(_ caption: String) -> SurfaceProbe.Node? { spoken["pill-\(caption)"]?.first { !$0.text.isEmpty } }
        XCTAssertEqual(pill("Gerettet")?.actions, ["Einfügen", "Schließen"])
        XCTAssertEqual(pill("Gerettet")?.actions, pill("Gerettet, Hover")?.actions)
        XCTAssertEqual(pill("Feld prüfen")?.actions, ["Kopieren", "Steht schon da"])
        XCTAssertEqual(pill("Gelernt (Hover)")?.text, "Gelernt: super base → Supabase")
        XCTAssertEqual(pill("Aufnahme ab 5 s mit Timer")?.actions, ["Aufnahme abbrechen"])
        XCTAssertEqual(spoken["settings-agents"]?.filter { $0.role == "AXHeading" }.map(\.text), ["Das dürfen sie lesen"])
        // Zeile vor ihrem Knopf, die Unterzeile nicht dahinter
        let agents = spoken["settings-agents"]?.map(\.text) ?? []
        let row = agents.firstIndex { $0.hasPrefix("Agent verbinden, ") }
        XCTAssertEqual(row.map { agents[$0 + 1] }, "Befehl kopieren")
    }

    func testLocalMeetingProfilesStayLocal() {
        XCTAssertEqual(MeetingPrivacyProfile.publicCases, [.privat, .kunde])
        XCTAssertEqual(MeetingPrivacyProfile.publicCases.map(\.unifiedTitle), ["Standard", "Nur auf diesem Gerät"])
        XCTAssertEqual(MeetingPrivacyProfile.publicCases(including: .point), [.privat, .point])
        XCTAssertTrue(MeetingPrivacyProfile.point.isLocalOnly && MeetingPrivacyProfile.kunde.isLocalOnly)
        XCTAssertFalse(MeetingPrivacyProfile.privat.isLocalOnly || MeetingPrivacyProfile.genai.isLocalOnly)
    }
}
