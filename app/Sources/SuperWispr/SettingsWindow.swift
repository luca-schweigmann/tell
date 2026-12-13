import AppKit
import SwiftUI

/// Vier schlanke Reiter des Einstellungsfensters (⌘,, D-017 / U4):
/// Allgemein · Aufnahme & Pille · Sprache · Datenschutz & Geräte.
enum SettingsTab: String, CaseIterable, Identifiable, Hashable {
    case general, appShots, speech, privacy

    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: return "Allgemein"
        case .appShots: return "Aufnahme & Pille"
        case .speech: return "Sprache"
        case .privacy: return "Datenschutz & Geräte"
        }
    }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .appShots: return "camera.viewfinder"
        case .speech: return "waveform"
        case .privacy: return "lock.shield"
        }
    }

    /// Pfad wie in `tell://einstellungen/datenschutz` (deutsch und englisch)
    init?(path: String) {
        switch path.lowercased() {
        case "general", "allgemein": self = .general
        case "appshots", "app-shots", "aufnahme", "clips", "meetings", "pille", "pill": self = .appShots
        case "speech", "sprache", "ki", "ai": self = .speech
        case "privacy", "datenschutz", "geraete", "geräte", "sync", "agent", "agents", "api": self = .privacy
        default: return nil
        }
    }

    var toolbarID: NSToolbarItem.Identifier { NSToolbarItem.Identifier("tell.settings.\(rawValue)") }
}

/// Inhalt des Einstellungsfensters: der gewählte Reiter, ohne eigenen Seitenkopf (Titel steht in der Fensterleiste).
struct SettingsRootView: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    var body: some View {
        Group {
            switch state.settingsTab {
            case .general: GeneralPane(state: state, settings: settings)
            case .appShots: AppShotsPane(state: state, settings: settings)
            case .speech: SpeechPane(state: state, settings: settings)
            case .privacy: PrivacyPane(state: state, settings: settings)
            }
        }
        .environment(\.inSettingsWindow, true)
        .environment(\.showHitboxes, state.previewHitboxes)
        .frame(minWidth: SettingsWindowController.minSize.width, minHeight: SettingsWindowController.minSize.height)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DS.canvas.ignoresSafeArea())
        .sheet(isPresented: $state.feedbackPresented) {
            FeedbackSheet(state: state)
        }
    }
}

/// Toolbar mit den vier Reitern als auswählbare Segmente (Apple-Stil `.preference`, Symbol über dem Titel).
/// Eigenes Objekt, damit auch der Offscreen-Render dieselbe Toolbar bekommt.
@MainActor
final class SettingsToolbar: NSObject, NSToolbarDelegate {
    private let state: AppState
    let toolbar: NSToolbar

    init(state: AppState) {
        self.state = state
        toolbar = NSToolbar(identifier: "TellSettingsToolbar")
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.selectedItemIdentifier = state.settingsTab.toolbarID
    }

    /// Fenster-Optik (echtes Fenster und Offscreen-Render): Toolbar-Reiter, Fenstertitel = Reiter
    func install(in w: NSWindow) {
        w.toolbar = toolbar
        w.toolbarStyle = .preference
        w.titleVisibility = .visible
        if !w.titlebarAccessoryViewControllers.contains(feedbackAccessory) { w.addTitlebarAccessoryViewController(feedbackAccessory) }
        sync(w)
    }

    func sync(_ w: NSWindow?) {
        toolbar.selectedItemIdentifier = state.settingsTab.toolbarID
        w?.title = state.settingsTab.title
    }

    /// Leiser Melden-Knopf rechts in der Titelleiste: aus jedem Reiter mit 1 Klick, nie ein fünfter Reiter
    /// (im `.preference`-Stil stehen Toolbar-Elemente immer mittig, daher als Titelleisten-Zubehör)
    static let feedbackLabel = "Problem oder Idee melden"
    static let feedbackSymbol = "bubble.left"

    private(set) lazy var feedbackButton: NSButton = {
        let image = NSImage(systemSymbolName: Self.feedbackSymbol, accessibilityDescription: Self.feedbackLabel) ?? NSImage()
        let b = NSButton(image: image, target: self, action: #selector(reportProblem(_:)))
        b.isBordered = false
        b.imagePosition = .imageOnly
        b.contentTintColor = .secondaryLabelColor
        b.toolTip = Self.feedbackLabel
        b.setAccessibilityLabel(Self.feedbackLabel)
        b.frame = NSRect(x: 0, y: 0, width: DS.Feedback.titlebarButton, height: DS.Feedback.titlebarButton)
        return b
    }()

    private lazy var feedbackAccessory: NSTitlebarAccessoryViewController = {
        let pad = DS.Feedback.titlebarTrailing
        // so hoch wie die Reiter, Knopf oben: steht auf einer Linie mit den Reiter-Symbolen statt mit deren Beschriftung
        let height = DS.Feedback.titlebarAccessoryHeight
        let container = NSView(frame: NSRect(x: 0, y: 0, width: DS.Feedback.titlebarButton + pad, height: height))
        feedbackButton.frame.origin = NSPoint(x: 0, y: height - DS.Feedback.titlebarButton)
        container.addSubview(feedbackButton)
        let vc = NSTitlebarAccessoryViewController()
        vc.view = container
        vc.layoutAttribute = .trailing
        return vc
    }()

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { SettingsTab.allCases.map(\.toolbarID) }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { SettingsTab.allCases.map(\.toolbarID) }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { SettingsTab.allCases.map(\.toolbarID) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = SettingsTab.allCases.first(where: { $0.toolbarID == id }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = tab.title
        item.paletteLabel = tab.title
        item.toolTip = tab.title
        item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
        item.target = self
        item.action = #selector(select(_:))
        item.isBordered = false
        return item
    }

    @objc private func reportProblem(_ sender: Any?) {
        state.feedbackPresented = true
    }

    @objc private func select(_ sender: NSToolbarItem) {
        guard let tab = SettingsTab.allCases.first(where: { $0.toolbarID == sender.itemIdentifier }) else { return }
        state.settingsTab = tab
        sync(sender.toolbar.flatMap { tb in NSApp.windows.first { $0.toolbar === tb } })
    }
}

/// Eigenes Einstellungsfenster (⌘,): merkt den letzten Reiter, Schließen versteckt nur (wie das Hauptfenster),
/// der Fokus geht an die vorige App zurück, wenn kein Tell-Fenster mehr sichtbar ist.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    static let size = NSSize(width: 700, height: 620)
    static let minSize = NSSize(width: 620, height: 460)
    static let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
    private let state: AppState
    private let tabs: SettingsToolbar
    private var tabObservation: Any?

    init(state: AppState) {
        self.state = state
        tabs = SettingsToolbar(state: state)
        let host = NSHostingController(rootView: SettingsRootView(state: state, settings: state.settings))
        host.sizingOptions = [.minSize]
        host.sceneBridgingOptions = []
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: Self.styleMask, backing: .buffered, defer: false)
        w.contentViewController = host
        tabs.install(in: w)
        w.contentMinSize = Self.minSize
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        w.setContentSize(Self.size)
        w.center()
        w.setFrameAutosaveName("TellSettings5")
        super.init(window: w)
        w.delegate = self
        tabObservation = state.$settingsTab.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.tabs.sync(self?.window) } }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var isOpen: Bool { window?.isVisible == true }

    /// Öffnen auf dem gemerkten (oder übergebenen) Reiter und nach vorne holen
    func showAndFocus(tab: SettingsTab? = nil) {
        if let tab { state.settingsTab = tab }
        tabs.sync(window)
        NSApp.activate()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        if NSApp.windows.allSatisfy({ !$0.isVisible || $0 is NSPanel }) {
            NSApp.hide(nil)
        }
        return false
    }
}
