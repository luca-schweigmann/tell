import AppKit
import SwiftUI

/// Hauptfenster (820 × 600, Minimum 720 × 520). Schließen versteckt nur: Tell läuft oben in der Menüleiste weiter (Dock-Symbol: `DockPresence`).
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    static let size = NSSize(width: 820, height: 600)
    static let minSize = NSSize(width: 720, height: 520)
    private let state: AppState
    private var closesAfterFullScreen = false

    init(state: AppState) {
        self.state = state
        let host = NSHostingController(rootView: MainRootView(state: state, settings: state.settings))
        host.sizingOptions = [.minSize]
        if #unavailable(macOS 26) { host.sceneBridgingOptions = [] }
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

    /// SwiftUI owns the unified toolbar on current systems. Keep the original full-height
    /// sidebar and in-content title on earlier systems.
    static func style(_ w: NSWindow) {
        w.title = "Tell"
        if #available(macOS 26, *) {
            w.toolbarStyle = .unified
            return
        }
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.toolbar = nil
    }

    var isOpen: Bool { window?.isVisible == true }

    /// Öffnen und nach vorne holen (Menüleiste, ⌘,, erneuter Start über Spotlight/Programme)
    func showAndFocus(section: MainSection? = nil) {
        if let section { state.section = section }
        closesAfterFullScreen = false
        if let window { DockPresence.shared.show(window) }
    }

    /// Schließen (auch ⌘W) versteckt das Fenster nur und gibt den Fokus sofort an die vorige App zurück.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender.styleMask.contains(.fullScreen) {
            // Direkt versteckt bliebe es ein Vollbild-Fenster und käme ohne Titelleiste unter der Menüleiste zurück
            if !closesAfterFullScreen { closesAfterFullScreen = true; sender.toggleFullScreen(nil) }
            return false
        }
        sender.orderOut(nil)
        DockPresence.shared.closed(sender)
        return false
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard closesAfterFullScreen, let window else { return }
        closesAfterFullScreen = false
        _ = windowShouldClose(window)
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) { closesAfterFullScreen = false }
}

/// Hauptmenü der App: als Hintergrund-App unsichtbar, aber Tastenkürzel (⌘, ⌘K ⌘W ⌘Q, Bearbeiten) laufen darüber.
@MainActor
enum MainMenu {
    static func install(target: AnyObject, openSettings: Selector, openSearch: Selector,
                        openSection: Selector, closeWindows: Selector) {
        NSWindow.allowsAutomaticWindowTabbing = false   // sonst stehen sieben tote Tab-Einträge im Menü „Fenster“
        let main = NSMenu()

        let appItem = NSMenuItem()
        let app = NSMenu(title: "Tell")
        app.addItem(withTitle: "Über Tell", action: #selector(AboutTell.show(_:)), keyEquivalent: "").target = AboutTell.shared
        app.addItem(.separator())
        let open = app.addItem(withTitle: "Einstellungen …", action: openSettings, keyEquivalent: ",")
        open.target = target
        app.addItem(.separator())
        app.addItem(withTitle: "Tell ausblenden", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        // ⌘Q räumt nur die Fenster weg, Diktieren läuft weiter. Dock, Abmelden, Update und „Beenden“ oben beenden wirklich.
        let close = app.addItem(withTitle: "Fenster schließen", action: closeWindows, keyEquivalent: "q")
        close.target = target
        let quit = app.addItem(withTitle: "Tell ganz beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.keyEquivalentModifierMask = [.command, .option]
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

        if #available(macOS 26, *) {
            let navigation = NSMenu(title: "Gehe zu")
            for section in MainSection.primary {
                let item = navigation.addItem(withTitle: section.title, action: openSection,
                                              keyEquivalent: String(section.shortcut))
                item.representedObject = section.rawValue
                item.target = target
            }
            let root = NSMenuItem()
            root.submenu = navigation
            main.addItem(root)
        }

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
        // ⌘F ist dieselbe Suche wie ⌘K: eine Textsuche im Fenster hat Tell nirgends, der Eintrag war immer grau
        let find = edit.addItem(withTitle: "Suchen …", action: openSearch, keyEquivalent: "f")
        find.target = target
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
