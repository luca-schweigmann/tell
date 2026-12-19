import AppKit
import XCTest
@testable import SuperWispr

final class MainMenuTests: XCTestCase {
    /// Liest nur die Menüs des Testprozesses. Kein Fenster, keine Tastendrücke, kein Beenden.
    @MainActor
    func testNavigationKeepsSearchAndQuitShortcutsDistinct() throws {
        let app = NSApplication.shared
        let previous = app.mainMenu, windows = app.windowsMenu
        let tabbing = NSWindow.allowsAutomaticWindowTabbing
        defer {
            app.mainMenu = previous
            app.windowsMenu = windows
            NSWindow.allowsAutomaticWindowTabbing = tabbing
        }
        let target = NSObject()
        let close = #selector(AppController.closeWindowsAction(_:))
        let search = #selector(AppController.openSearchAction(_:))
        let section = #selector(AppController.openSectionAction(_:))
        MainMenu.install(target: target, openSettings: #selector(AppController.openSettingsAction(_:)),
                         openSearch: search, openSection: section, closeWindows: close)
        let items = try XCTUnwrap(app.mainMenu).items.flatMap { $0.submenu?.items ?? [] }
        func unique(_ key: String, _ flags: NSEvent.ModifierFlags = .command) throws -> NSMenuItem {
            let matches = items.filter { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == flags }
            XCTAssertEqual(matches.count, 1, key)
            return try XCTUnwrap(matches.first)
        }
        let settings = try unique(",")
        XCTAssertEqual(settings.action, #selector(AppController.openSettingsAction(_:)))
        XCTAssertTrue(settings.target === target)
        let q = try unique("q")
        XCTAssertEqual(q.action, close)
        XCTAssertTrue(q.target === target)
        XCTAssertEqual(try unique("q", [.option, .command]).action, #selector(NSApplication.terminate(_:)))
        XCTAssertEqual(try unique("w").action, #selector(NSWindow.performClose(_:)))
        for key in ["f", "k"] {
            let item = try unique(key)
            XCTAssertEqual(item.action, search)
            XCTAssertTrue(item.target === target)
        }
        if #available(macOS 26, *) {
            for (index, page) in [MainSection.history, .meetings, .videos, .words].enumerated() {
                let item = try unique(String(index + 1))
                XCTAssertEqual(item.action, section)
                XCTAssertTrue(item.target === target)
                XCTAssertEqual(item.representedObject as? String, page.rawValue)
            }
        }
    }
}
