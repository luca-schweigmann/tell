import AppKit
import SwiftUI

/// Fünf Reiter des Einstellungsfensters (⌘,), je höchstens sechs Zeilen. Alles mit guter Voreinstellung steht unter „Erweitert“.
enum SettingsTab: String, CaseIterable, Identifiable, Hashable {
    case general, dictation, capture, agents, advanced

    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: return "Allgemein"
        case .dictation: return "Diktieren"
        case .capture: return "Aufnehmen"
        case .agents: return "KI-Agents"
        case .advanced: return "Erweitert"
        }
    }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .dictation: return "waveform"
        case .capture: return "camera.viewfinder"
        case .agents: return "app.connected.to.app.below.fill"
        case .advanced: return "slider.horizontal.3"
        }
    }

    /// Gemerkter Reiter, auch mit den Namen bis 5.9
    init(stored: String) {
        switch stored {
        case "appShots": self = .capture
        case "speech": self = .dictation
        default: self = Self(rawValue: stored) ?? .general
        }
    }

    /// Pfad wie in `tell://einstellungen/agents` (deutsch und englisch, alte Namen gelten weiter)
    init?(path: String) {
        switch path.lowercased() {
        case "general", "allgemein", "geraete", "geräte", "sync": self = .general
        case "dictation", "diktieren", "speech", "sprache", "mikrofon": self = .dictation
        case "capture", "aufnehmen", "appshots", "app-shots", "aufnahme", "clips", "meetings": self = .capture
        case "agents", "agent", "api", "ki", "ai": self = .agents
        case "advanced", "erweitert", "privacy", "datenschutz", "pille", "pill": self = .advanced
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
            case .general: GeneralPage(state: state, settings: settings, sync: state.deviceSync)
            case .dictation: DictationPage(state: state, settings: settings)
            case .capture: CapturePage(state: state, settings: settings)
            case .agents: AgentsPage(agents: state.agents, settings: settings)
            case .advanced: AdvancedPage(state: state, settings: settings)
            }
        }
        .environment(\.inSettingsWindow, true)
        .environment(\.showHitboxes, state.previewHitboxes)
        .environment(\.settingsWindowState, state)
        .frame(width: SettingsWindowController.width)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DS.canvas.ignoresSafeArea())
        .sheet(isPresented: $state.feedbackPresented) {
            FeedbackSheet(state: state)
        }
    }
}

/// Toolbar mit den fünf Reitern als auswählbare Segmente (Apple-Stil `.preference`, Symbol über dem Titel).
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

    /// Leiser Melden-Knopf rechts in der Titelleiste: aus jedem Reiter mit 1 Klick, nie ein eigener Reiter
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
    static let width: CGFloat = 700
    /// Nur bis die erste Seite gemessen ist, danach folgt die Höhe dem Inhalt
    static let size = NSSize(width: width, height: 420)
    static let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
    private let state: AppState
    private let tabs: SettingsToolbar
    private var tabObservation: Any?

    init(state: AppState) {
        self.state = state
        tabs = SettingsToolbar(state: state)
        let host = NSHostingController(rootView: SettingsRootView(state: state, settings: state.settings))
        host.sizingOptions = []
        host.sceneBridgingOptions = []
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: Self.styleMask, backing: .buffered, defer: false)
        w.contentViewController = host
        tabs.install(in: w)
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        w.setContentSize(Self.size)
        w.center()
        w.setFrameAutosaveName("TellSettings6")
        super.init(window: w)
        w.delegate = self
        state.onSettingsPageHeight = { [weak self] h in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.fit(h) } }
        }
        tabObservation = state.$settingsTab.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.tabs.sync(self?.window) } }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Fensterhöhe = Seitenhöhe, die Titelleiste bleibt stehen. Auf kleinen Bildschirmen scrollt die Seite.
    private func fit(_ height: CGFloat) {
        guard let w = window, height > 1 else { return }
        var frame = w.frameRect(forContentRect: NSRect(x: 0, y: 0, width: Self.width, height: height.rounded(.up)))
        let chrome = w.frame.height - w.contentLayoutRect.height
        frame.size.height = height.rounded(.up) + chrome
        let visible = (w.screen ?? NSScreen.main)?.visibleFrame
        if let visible { frame.size.height = min(frame.height, visible.height) }
        guard abs(frame.height - w.frame.height) > 0.5 || abs(frame.width - w.frame.width) > 0.5 else { return }
        frame.origin = NSPoint(x: w.frame.minX, y: w.frame.maxY - frame.height)
        if let visible, frame.minY < visible.minY { frame.origin.y = visible.minY }
        w.setFrame(frame, display: true, animate: w.isVisible && !DS.reducedMotion)
    }

    var isOpen: Bool { window?.isVisible == true }

    /// Öffnen auf dem gemerkten (oder übergebenen) Reiter und nach vorne holen
    func showAndFocus(tab: SettingsTab? = nil) {
        if let tab { state.settingsTab = tab }
        // Aufnahme- und Meeting-Fenster merken sich ihre letzte Wahl selbst: hier nie einen alten Stand zeigen
        state.settings.reloadFromDefaults()
        tabs.sync(window)
        if let window { DockPresence.shared.show(window) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        DockPresence.shared.closed(sender)
        return false
    }
}
