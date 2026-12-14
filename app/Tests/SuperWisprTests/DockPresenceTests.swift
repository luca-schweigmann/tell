import AppKit
import XCTest
@testable import SuperWispr

/// Wann Tell im Dock steht und wer den Fokus behält. Das System ist ersetzt: kein Fenster und kein Dock-Symbol auf diesem Mac.
/// Die echte Bedienung mit Dock, Minimieren und TextEdit läuft in der VM (`scripts/vm/tell-vm.py dock`).
@MainActor
final class DockPresenceTests: XCTestCase {
    final class Win: NSWindow {
        var mini = false, log: [String] = []
        override var isMiniaturized: Bool { mini }
        override func deminiaturize(_ sender: Any?) { mini = false; log.append("auf") }
        override func makeKeyAndOrderFront(_ sender: Any?) { log.append("vorn") }
        override func orderFrontRegardless() { log.append("still") }
    }
    private var active = false, log: [String] = []
    private func make() -> DockPresence {
        DockPresence(system: .init(isActive: { self.active }, setRegular: { self.log.append($0 ? "dock an" : "dock aus") },
                                   activate: { self.active = true; self.log.append("fokus") },
                                   hide: { self.active = false; self.log.append("zurück") }, unhideQuietly: {}), linger: .milliseconds(60))
    }
    private func window() -> Win { Win(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled, .miniaturizable], backing: .buffered, defer: true) }

    func testDockFollowsRealWindowsWithoutFlicker() async {
        let dock = make(), main = window(), settings = window()
        dock.show(main)
        XCTAssertEqual(log, ["dock an", "fokus"])
        dock.show(settings)
        dock.closed(main)
        XCTAssertTrue(dock.inDock)
        dock.closed(settings)
        dock.show(main)   // schnell zu und auf
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(log.contains("dock aus"))
        XCTAssertEqual(log.filter { $0 == "dock an" }.count, 1)
        main.mini = true
        XCTAssertTrue(dock.reopen())
        XCTAssertFalse(main.mini, "Dock-Klick holt das minimierte Fenster")
        dock.closed(main)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(log.suffix(2), ["zurück", "dock aus"])
        XCTAssertFalse(dock.reopen())
    }

    func testCommandQClosesEveryWindowAndTellKeepsRunning() async {
        final class Hiding: NSObject, NSWindowDelegate {   // Hauptfenster und Einstellungen: verstecken statt schließen
            let dock: DockPresence
            init(_ d: DockPresence) { dock = d }
            func windowShouldClose(_ w: NSWindow) -> Bool { w.orderOut(nil); dock.closed(w); return false }
        }
        let dock = make(), main = window(), settings = window(), hiding = Hiding(dock)
        XCTAssertFalse(dock.closeAll())
        for w in [main, settings] { w.delegate = hiding; dock.show(w) }
        main.mini = true
        XCTAssertTrue(dock.closeAll())
        XCTAssertTrue(dock.open.isEmpty)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(log.suffix(2), ["zurück", "dock aus"])
    }

    func testDictationIntoAnotherAppKeepsTheFocus() async {
        let dock = make(), main = window()
        dock.dictating = { true }
        dock.show(main)
        dock.closed(main)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(log, ["dock an", "dock aus"], "kein Fokuswechsel")
        XCTAssertEqual(main.log, ["still"])
    }
}
