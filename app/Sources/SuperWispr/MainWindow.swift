import AppKit
import SwiftUI

/// Hauptfenster (820 × 600, Minimum 720 × 520). Schließen versteckt nur: Tell läuft still weiter, kein Dock-Icon.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    static let size = NSSize(width: 820, height: 600)
    static let minSize = NSSize(width: 720, height: 520)
    private let state: AppState

    init(state: AppState) {
        self.state = state
        let host = NSHostingController(rootView: MainRootView(state: state, settings: state.settings))
        host.sizingOptions = [.minSize]
        host.sceneBridgingOptions = []
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                         styleMask: Self.styleMask, backing: .buffered, defer: false)
        w.contentViewController = host
        Self.style(w)
        w.contentMinSize = Self.minSize
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary, .moveToActiveSpace]
        w.setContentSize(Self.size)
        w.center()
        // neuer Name: die alte 760×540-Größe soll nicht zurückkommen
        w.setFrameAutosaveName("TellMain4")
        super.init(window: w)
        w.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]

    /// Gemeinsame Fenster-Optik (echtes Fenster und Offscreen-Render): transparente Titelleiste ohne Toolbar,
    /// Sidebar-Vibrancy und Fenstergrund laufen bis oben durch, der Seitentitel steht im Inhalt.
    static func style(_ w: NSWindow) {
        w.title = "Tell"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.toolbar = nil
    }

    var isOpen: Bool { window?.isVisible == true }

    /// Öffnen und nach vorne holen (Menüleiste, ⌘,, erneuter Start über Spotlight/Programme)
    func showAndFocus(section: MainSection? = nil) {
        if let section { state.section = section }
        NSApp.activate()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Schließen (auch ⌘W) versteckt das Fenster nur und gibt den Fokus sofort an die vorige App zurück.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        if NSApp.windows.allSatisfy({ !$0.isVisible || $0 is NSPanel }) {
            NSApp.hide(nil)
        }
        return false
    }
}

/// Hauptmenü der App: als Hintergrund-App unsichtbar, aber Tastenkürzel (⌘, ⌘K ⌘W ⌘Q, Bearbeiten) laufen darüber.
@MainActor
enum MainMenu {
    static func install(target: AnyObject, openSettings: Selector, openSearch: Selector) {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let app = NSMenu(title: "Tell")
        app.addItem(withTitle: "Über Tell", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        let open = app.addItem(withTitle: "Einstellungen …", action: openSettings, keyEquivalent: ",")
        open.target = target
        app.addItem(.separator())
        app.addItem(withTitle: "Tell ausblenden", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Tell beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = app
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let file = NSMenu(title: "Ablage")
        let search = file.addItem(withTitle: "Suchen …", action: openSearch, keyEquivalent: "k")
        search.target = target
        file.addItem(.separator())
        file.addItem(withTitle: "Fenster schließen", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = file
        main.addItem(fileItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Bearbeiten")
        edit.addItem(withTitle: "Widerrufen", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Wiederholen", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Ausschneiden", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Kopieren", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Einsetzen", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Alles auswählen", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        let find = edit.addItem(withTitle: "Suchen", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "f")
        find.tag = NSTextFinder.Action.showFindInterface.rawValue
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Fenster")
        window.addItem(withTitle: "Im Dock ablegen", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.windowsMenu = window

        NSApp.mainMenu = main
    }
}
