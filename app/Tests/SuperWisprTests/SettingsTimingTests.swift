import AppKit
import SwiftUI
import TellCore
import TellSync
import XCTest
@testable import SuperWispr

@MainActor
final class SettingsTimingTests: XCTestCase {
    func testNavigationOnlyInvalidatesTheSettingsSurface() throws {
        let suite = "test.settings.selection.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let state = AppState(settings: settings)
        var broadcasts = 0
        let app = state.objectWillChange.sink { broadcasts += 1 }
        let preferences = settings.objectWillChange.sink { broadcasts += 1 }
        withExtendedLifetime((app, preferences)) {
            for tab in SettingsTab.allCases {
                state.settingsTab = tab
                XCTAssertEqual(state.settingsSurface.tab, tab)
                XCTAssertEqual(defaults.string(forKey: "settingsTab"), tab.rawValue)
            }
            XCTAssertEqual(broadcasts, 0)
            state.feedbackPresented.toggle()
            XCTAssertEqual(broadcasts, 1)
        }
    }

    func testSecondVisitReusesTheScrollViewOfEachPage() throws {
        _ = NSApplication.shared
        let state = SettingsRenderer.sampleState()
        state.persistsSettingsTab = false
        state.settingsTab = .general
        let controller = SettingsWindowController(state: state)
        controller.windowFrameAutosaveName = ""
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }

        func detailScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.bounds.width > window.frame.width / 2 { return scroll }
            for child in view.subviews where !child.isHidden {
                if let scroll = detailScroll(in: child) { return scroll }
            }
            return nil
        }

        var firstVisit: [SettingsTab: NSScrollView] = [:]
        for visit in 1...2 {
            for tab in SettingsTab.allCases {
                state.settingsTab = tab
                for _ in 0..<2 {
                    _ = RunLoop.main.run(mode: .default, before: .distantPast)
                    window.contentView?.superview?.layoutSubtreeIfNeeded()
                    window.layoutIfNeeded()
                }
                XCTAssertEqual(window.title, tab.title)
                let scroll = try XCTUnwrap(detailScroll(in: try XCTUnwrap(window.contentView)))
                if visit == 1 { firstVisit[tab] = scroll }
                else { XCTAssertTrue(firstVisit[tab] === scroll, tab.title) }
                for (other, inactive) in firstVisit where other != tab {
                    XCTAssertNil(inactive.window, other.title)
                }
            }
        }
    }

    // Opt-in: echte Systemabfragen und Wanduhrzeiten gehören nicht ins normale Testbudget.
    func testTabSwitches() throws {
        guard ProcessInfo.processInfo.environment["TELL_SETTINGS_TIMING"] == "1" else { return }
        _ = NSApplication.shared
        let suite = "test.settings.timing.\(UUID())"
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }
        let settings = Settings(defaults: defaults)
        settings.triggers.t3Quick = TriggerConfig.defaultT3Quick
        settings.t3ScreenshotDefault = true
        let sync = DeviceSync(
            home: home, folder: .some(nil), relay: .some(nil), device: suite, defaults: defaults,
            glossary: LocalGlossaryStore(url: home.appendingPathComponent("data/glossary.json")),
            snippets: SnippetStore(url: home.appendingPathComponent("snippets/snippets.json"), device: suite),
            settings: settings, scheduleInitialSync: false
        )
        defer { sync.disable() }
        let state = AppState(settings: settings, deviceSync: sync)
        state.agents = .sample(.open) // keine Login-Shell im Benchmark
        let tabs = SettingsTab.allCases
        func render(_ window: NSWindow) {
            for _ in 0..<2 {
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
                window.contentView?.superview?.layoutSubtreeIfNeeded()
                window.layoutIfNeeded()
                window.displayIfNeeded()
            }
        }
        var samples: [String] = []
        func measureEdge(_ window: NSWindow, _ to: SettingsTab, _ kind: String) {
            let from = state.settingsTab
            let start = CFAbsoluteTimeGetCurrent()
            state.settingsTab = to
            let set = CFAbsoluteTimeGetCurrent()
            render(window)
            let end = CFAbsoluteTimeGetCurrent()
            XCTAssertEqual(window.title, to.title)
            samples.append("EDGE \(kind) \(from.rawValue) \(to.rawValue) \((end - start) * 1000) \((set - start) * 1000)")
        }
        for _ in 0..<5 {
            for from in tabs {
                for to in tabs where to != from {
                    try autoreleasepool {
                        state.settingsTab = from
                        let controller = SettingsWindowController(state: state)
                        controller.windowFrameAutosaveName = ""
                        let window = try XCTUnwrap(controller.window)
                        defer { window.close() }
                        render(window)
                        XCTAssertEqual(window.title, from.title)
                        measureEdge(window, to, "cold")
                    }
                }
            }
        }
        state.settingsTab = .general
        let controller = SettingsWindowController(state: state)
        controller.windowFrameAutosaveName = ""
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        render(window)
        for _ in 0..<20 {
            for step in 1..<tabs.count {
                for i in 1...tabs.count {
                    autoreleasepool { measureEdge(window, tabs[i * step % tabs.count], "warm") }
                }
            }
        }
        FileHandle.standardOutput.write(Data((samples.joined(separator: "\n") + "\n").utf8))
    }
}
