import AppKit
import SwiftUI

/// Fünf Bereiche des Einstellungsfensters (⌘,), je höchstens sechs Zeilen. Alles mit guter Voreinstellung steht unter „Erweitert“.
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

    /// Gemerkter Bereich, auch mit den Namen bis 5.9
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
}

struct SettingsRootView: View {
    static let feedbackLabel = "Problem oder Idee melden"
    private static let sidebarMaximum: CGFloat = 215
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<SettingsTab?>(get: { state.settingsTab }, set: {
                if let tab = $0 { state.settingsTab = tab }
            })) {
                ForEach(SettingsTab.allCases) { tab in
                    SidebarSectionLabel(title: tab.title, symbol: tab.symbol, selected: state.settingsTab == tab)
                        .tag(tab)
                }
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 32)
            .navigationSplitViewColumnWidth(min: 168, ideal: 188, max: Self.sidebarMaximum)
        } detail: {
            page
                .frame(minWidth: SettingsWindowController.minSize.width - Self.sidebarMaximum - 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(DS.canvas.ignoresSafeArea())
                .navigationTitle(state.settingsTab.title)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button(Self.feedbackLabel, systemImage: "bubble.left") { state.feedbackPresented = true }
                            .labelStyle(.iconOnly)
                            .help(Self.feedbackLabel)
                            .accessibilityIdentifier("tell.settings.feedback")
                    }
                }
        }
        .frame(minWidth: SettingsWindowController.minSize.width, minHeight: SettingsWindowController.minSize.height)
        .environment(\.inSettingsWindow, true)
        .environment(\.showHitboxes, state.previewHitboxes)
        .sheet(isPresented: $state.feedbackPresented) {
            FeedbackSheet(state: state)
        }
    }

    @ViewBuilder private var page: some View {
        switch state.settingsTab {
        case .general: GeneralPage(state: state, settings: settings, sync: state.deviceSync)
        case .dictation: DictationPage(state: state, settings: settings)
        case .capture: CapturePage(state: state, settings: settings)
        case .agents: AgentsPage(agents: state.agents, settings: settings)
        case .advanced: AdvancedPage(state: state, settings: settings)
        }
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    static let size = NSSize(width: 780, height: 580)
    static let minSize = NSSize(width: 700, height: 480)
    static let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    private let state: AppState

    init(state: AppState) {
        self.state = state
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: Self.styleMask, backing: .buffered, defer: false)
        Self.install(SettingsRootView(state: state, settings: state.settings), in: window)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.center()
        super.init(window: window)
        windowFrameAutosaveName = "TellSettings7"
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func install<Content: View>(_ content: Content, in window: NSWindow) {
        let initialSize = window.frame.size
        let host = NSHostingController(rootView: content)
        host.sizingOptions = [.minSize]
        // Die Titelleiste ist in der Mindesthöhe des ganzen Fensters bereits enthalten.
        host.safeAreaRegions = []
        window.toolbarStyle = .unified
        window.contentViewController = host
        window.contentMinSize = minSize
        window.setContentSize(initialSize)
    }

    var isOpen: Bool { window?.isVisible == true }

    func showAndFocus(tab: SettingsTab? = nil) {
        if let tab { state.settingsTab = tab }
        // Aufnahme- und Meeting-Fenster merken sich ihre letzte Wahl selbst.
        state.settings.reloadFromDefaults()
        if let window { DockPresence.shared.show(window) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        DockPresence.shared.closed(sender)
        return false
    }
}
