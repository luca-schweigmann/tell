import AppKit
import SwiftUI
import ServiceManagement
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

    func testTransientControlsResetWhenLeavingCachedPages() throws {
        _ = NSApplication.shared
        let suite = "test.settings.lifecycle.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(settings: Settings(defaults: defaults))
        state.agents = .sample(.open)
        state.previewScreenCapture = .allowed
        state.settingsTab = .advanced
        let surface = state.settingsSurface
        let controller = SettingsWindowController(state: state)
        controller.windowFrameAutosaveName = ""
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentViewController as? NSHostingController<SettingsRootView>)
        func layout() {
            for _ in 0..<3 {
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
                host.view.superview?.layoutSubtreeIfNeeded()
            }
        }
        layout()
        surface.topic = .keys
        layout()
        XCTAssertEqual(surface.topic, .keys)
        host.rootView.select(.general)
        layout()
        XCTAssertNil(surface.topic)

        host.rootView.select(.advanced)
        layout()
        surface.topic = .look
        controller.search.query = "profil"
        layout()
        XCTAssertNil(surface.topic)
        surface.topic = .capture
        controller.prepareToShow(tab: .dictation)
        XCTAssertNil(surface.topic)
        layout()

        var stops = 0
        state.onStopMicTest = { [weak state] in stops += 1; state?.micMeter.testing = false }
        surface.testsMic = true
        state.micMeter.testing = true
        layout()
        host.rootView.select(.capture)
        layout()
        XCTAssertFalse(surface.testsMic)
        XCTAssertEqual(stops, 1)

        host.rootView.select(.dictation)
        layout()
        surface.testsMic = true
        state.micMeter.testing = true
        var cancellations = 0
        var delivery: ((Trigger) -> Void)?
        state.onRecordTrigger = { callback in
            if let callback { delivery = callback } else { cancellations += 1 }
        }
        var assigned = false
        _ = state.recordSettingsTrigger { _ in assigned = true }
        XCTAssertNotNil(surface.recordingTrigger)
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertFalse(surface.testsMic)
        XCTAssertEqual(stops, 2)
        XCTAssertNil(surface.recordingTrigger)
        XCTAssertEqual(cancellations, 1)
        controller.prepareToShow(tab: nil)
        layout()
        XCTAssertFalse(surface.testsMic)
        XCTAssertNil(surface.recordingTrigger)
        try XCTUnwrap(delivery)(state.settings.triggers.primary.trigger)
        XCTAssertFalse(assigned, "Vor dem Schließen eingereihte Eingabe")
        _ = state.recordSettingsTrigger { _ in assigned = true }
        try XCTUnwrap(delivery)(state.settings.triggers.primary.trigger)
        XCTAssertTrue(assigned)
        XCTAssertNil(surface.recordingTrigger)

        host.rootView.select(.advanced)
        layout()
        surface.topic = .privacy
        state.micMeter.testing = true // Pegel gehört nicht den Einstellungen
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertNil(surface.topic)
        XCTAssertEqual(stops, 2)
    }

    func testOpeningPreloadsBothStatusesAndRefocusingOnlyRefreshesLogin() async throws {
        _ = NSApplication.shared
        let state = SettingsRenderer.sampleState()
        let surface = state.settingsSurface
        let controller = SettingsWindowController(state: state)
        controller.windowFrameAutosaveName = ""
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        controller.prepareToShow(tab: .advanced)
        let login = try XCTUnwrap(surface.loginRefresh)
        let t3 = try XCTUnwrap(surface.t3Refresh)
        await login.value
        await t3.value
        let expected = await Task.detached { (SMAppService.mainApp.status, T3Bridge.isT3Installed) }.value
        XCTAssertEqual(surface.login, expected.0)
        XCTAssertEqual(surface.t3Installed, expected.1)
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        let resumed = try XCTUnwrap(surface.loginRefresh)
        XCTAssertNotEqual(login, resumed)
        XCTAssertEqual(t3, surface.t3Refresh)
        await resumed.value
        controller.prepareToShow(tab: .capture)
        XCTAssertNotEqual(resumed, surface.loginRefresh)
        XCTAssertNotEqual(t3, surface.t3Refresh)
    }

    func testProfileEditorSheetHeight() {
        for (available, expected): (CGFloat, CGFloat) in [(480, 420), (540, 480), (600, 520), (840, 520)] {
            let height = ProfileEditor.sheetHeight(availableHeight: available)
            XCTAssertEqual(height, expected)
            XCTAssertGreaterThanOrEqual(height, 420)
            XCTAssertLessThanOrEqual(height, available - 60)
        }
    }

    func testProfileEditorFitsSettingsWindow() throws {
        _ = NSApplication.shared
        // SwiftUI erzeugt erst damit den vollständigen Bedienungshilfen-Baum.
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let old = NSApp.accessibilityAttributeValue(enhanced) as? Bool ?? false
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(old, forAttribute: enhanced) }

        for display in [NSSize(width: 960, height: 600), NSSize(width: 1344, height: 840)] {
            let visible = NSSize(width: display.width, height: display.height - 40)
            var standard = SettingsWindowController.size
            standard.height = min(standard.height, visible.height)
            for size in [SettingsWindowController.minSize, standard] {
                for dark in [false, true] {
                    let state = SettingsRenderer.sampleState()
                    state.settingsTab = .dictation
                    let window = SettingsRenderer.settingsWindow(state: state, size: size, dark: dark)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
                    window.contentView?.layoutSubtreeIfNeeded()
                    XCTAssertEqual(window.frame.size, size)
                    let screen = NSRect(origin: window.frame.origin, size: visible)
                    for existing in [false, true] {
                        try checkProfileEditor(in: window, screen: screen, existing: existing)
                    }
                }
            }
        }
    }

    private func checkProfileEditor(in window: NSWindow, screen: NSRect, existing: Bool) throws {
        let profile = DictationProfile(name: "Beispiel")
        let previous = MacProfiles.shared.profiles
        MacProfiles.shared.profiles = existing ? [profile] : []
        defer { MacProfiles.shared.profiles = previous }
        let editor = ProfileEditor(profile: profile, hook: "", availableHeight: min(window.frame.height, screen.height)) {}
        let host = NSHostingView(rootView: editor)
        let size = host.fittingSize
        let area = window.convertToScreen(window.contentLayoutRect)
        // Ohne sichtbares Fenster die ideale Sheet-Größe direkt unter der echten Toolbar anlegen.
        let frame = NSRect(x: area.midX - size.width / 2, y: area.maxY - size.height, width: size.width, height: size.height)
        let sheet = Sheet(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.owner = window
        sheet.appearance = window.appearance
        sheet.contentView = host
        defer { sheet.close() }

        func elements(_ ax: AnyObject) -> [AnyObject] {
            [ax] + (ax.accessibilityChildren?() ?? []).flatMap { elements($0 as AnyObject) }
        }
        var nodes: [AnyObject] = []
        for _ in 0..<10 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            nodes = elements(host)
            if nodes.contains(where: { $0.accessibilityRole?() == .textField }) { break }
        }
        XCTAssertTrue(screen.contains(sheet.frame))
        XCTAssertTrue(area.contains(sheet.frame))
        XCTAssertEqual(host.bounds.size, size)
        let scroll = try XCTUnwrap(nodes.first { $0.accessibilityRole?() == .scrollArea }?.accessibilityFrame?())
        let name = try XCTUnwrap(nodes.first { node in
            let value: Any? = node.accessibilityValue?()
            return node.accessibilityRole?() == .textField && value as? String == profile.name
        })
        func check(_ node: AnyObject, within bounds: NSRect) throws {
            let rect = try XCTUnwrap(node.accessibilityFrame?())
            XCTAssertTrue(node.isAccessibilityEnabled?() == true)
            XCTAssertFalse(rect.isEmpty)
            XCTAssertTrue(bounds.contains(rect))
            let hit = host.accessibilityHitTest(NSPoint(x: rect.midX, y: rect.midY))
            XCTAssertTrue(hit as AnyObject? === node)
        }
        try check(name, within: scroll)
        XCTAssertTrue(sheet.frame.contains(scroll))
        var footer = sheet.frame
        footer.size.height = scroll.minY - footer.minY
        for title in existing ? ["Löschen …", "Abbrechen", "Sichern"] : ["Abbrechen", "Anlegen"] {
            let button = try XCTUnwrap(nodes.first { $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == title }, title)
            try check(button, within: footer)
        }
    }

    func testSettingsScrollStaysBelowToolbar() throws {
        _ = NSApplication.shared
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap { scrollViews($0) }
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let state = SettingsRenderer.sampleState()
            state.settingsTab = .general
            let controller = SettingsWindowController(state: state)
            let window = try XCTUnwrap(controller.window)
            defer { window.close() }
            controller.windowFrameAutosaveName = ""
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(SettingsWindowController.minSize)
            let host = try XCTUnwrap(window.contentView)
            func layout() {
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
                host.layoutSubtreeIfNeeded()
            }
            layout()

            let root = SettingsRootView(state: state, settings: state.settings, search: controller.search)
            controller.search.query = "zwischenablage"
            layout()
            root.open(try XCTUnwrap(root.matches.first))
            layout()
            XCTAssertEqual(state.settingsTab, .dictation)
            XCTAssertEqual(window.frame.size, SettingsWindowController.minSize)
            let scroll = try XCTUnwrap(scrollViews(host).max { $0.bounds.width < $1.bounds.width })
            let clip = scroll.contentView
            let doc = try XCTUnwrap(scroll.documentView)
            XCTAssertGreaterThan(clip.bounds.minY, 0)
            XCTAssertEqual(window.contentLayoutRect.maxY - clip.convert(clip.bounds, to: nil).maxY, 20, accuracy: 1)
            XCTAssertGreaterThan(doc.bounds.height, clip.bounds.height)
            let bottom = doc.bounds.height - clip.bounds.height
            for y in [bottom / 2, bottom, 0] {
                clip.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(clip)
                layout()
                let item = try XCTUnwrap(window.toolbar?.visibleItems?.first { $0.itemIdentifier.rawValue == "tell.settings.newProfile" })
                let button = try XCTUnwrap(item.view)
                XCTAssertTrue(item.isEnabled)
                XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
                XCTAssertNotNil(button.hitTest(NSPoint(x: button.frame.midX, y: button.frame.midY)))
                XCTAssertEqual(clip.bounds.minY, y, accuracy: 1)
                XCTAssertLessThanOrEqual(clip.convert(clip.bounds, to: nil).maxY, window.contentLayoutRect.maxY + 1)
            }
            XCTAssertLessThanOrEqual(doc.convert(doc.bounds, to: nil).maxY, window.contentLayoutRect.maxY + 1)
        }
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
