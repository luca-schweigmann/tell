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

@MainActor @Observable
final class SettingsSearch {
    var query = "" {
        didSet { if !query.isEmpty { highlight = nil } }
    }
    var isPresented = false
    var highlight: SettingsTarget?

    func clear() {
        query = ""
        isPresented = false
        highlight = nil
    }
}

private extension EnvironmentValues {
    @Entry var settingsHighlight: SettingsTarget?
}

private struct SettingsAnchor: ViewModifier {
    let target: SettingsTarget
    @Environment(\.settingsHighlight) private var highlight

    func body(content: Content) -> some View {
        content
            .background(Color.accentColor.opacity(highlight == target ? 0.17 : 0))
            .id(target)
    }
}

extension View {
    func settingsTarget(_ target: SettingsTarget) -> some View {
        modifier(SettingsAnchor(target: target))
    }
}

struct SettingsRootView: View {
    static let feedbackLabel = "Problem oder Idee melden"
    private static let sidebarMaximum: CGFloat = 215
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings
    @Bindable var search = SettingsSearch()

    var matches: [SettingsSearchIndex.Hit] {
        SettingsSearchIndex.search(search.query).filter { hit in
            switch hit.id {
            case .permissions:
                GeneralPage.missing(mic: state.micAuthorized, keyboard: state.hotkeyActive && state.accessibility,
                                    screen: state.previewScreenCapture ?? ScreenCaptureAccess.status,
                                    needsScreen: settings.triggers.t3Quick != nil && settings.t3ScreenshotDefault) != nil
            case .updates: state.updater?.isAvailable == true
            case .language, .fillers: settings.asrEngine == .cohereNano && state.cohereInstalled
            case .shotTarget: settings.triggers.t3Quick != nil
            case .access, .connect: state.agents.access.enabled
            default: true
            }
        }
    }

    func open(_ hit: SettingsSearchIndex.Hit) {
        search.clear()
        state.settingsTab = hit.id.tab
        search.highlight = hit.id
    }

    var body: some View {
        let hits = matches
        let searching = !search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        NavigationSplitView {
            List(selection: Binding<SettingsTab?>(get: { searching ? nil : state.settingsTab }, set: {
                if let tab = $0 {
                    search.clear()
                    state.settingsTab = tab
                }
            })) {
                ForEach(SettingsTab.allCases) { tab in
                    SidebarSectionLabel(title: tab.title, symbol: tab.symbol, selected: !searching && state.settingsTab == tab)
                        .tag(tab)
                }
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 32)
            .navigationSplitViewColumnWidth(min: 168, ideal: 188, max: Self.sidebarMaximum)
        } detail: {
            Group {
                if searching {
                    SettingsResults(hits: hits, open: open)
                } else {
                    ScrollViewReader { proxy in
                        page
                            .environment(\.settingsHighlight, search.highlight)
                            .task(id: search.highlight) {
                                guard let target = search.highlight else { return }
                                await Task.yield()
                                guard !Task.isCancelled, search.highlight == target else { return }
                                proxy.scrollTo(target, anchor: .center)
                                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                                withAnimation(DS.Motion.respecting(DS.Motion.hit)) {
                                    search.highlight = nil
                                }
                            }
                    }
                }
            }
            .frame(minWidth: SettingsWindowController.minSize.width - Self.sidebarMaximum - 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(DS.canvas.ignoresSafeArea())
            .navigationTitle(searching ? "Suchergebnisse" : state.settingsTab.title)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(Self.feedbackLabel, systemImage: "bubble.left") { state.feedbackPresented = true }
                        .labelStyle(.iconOnly)
                        .help(Self.feedbackLabel)
                        .accessibilityIdentifier("tell.settings.feedback")
                }
            }
        }
        .searchable(text: $search.query, isPresented: $search.isPresented, placement: .sidebar, prompt: "Suchen")
        .onExitCommand { if searching { search.clear() } }
        .onSubmit(of: .search) {
            if let first = hits.first { open(first) }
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

private struct SettingsResults: View {
    let hits: [SettingsSearchIndex.Hit]
    let open: (SettingsSearchIndex.Hit) -> Void
    @State private var hovered: SettingsTarget?

    var body: some View {
        if hits.isEmpty {
            ContentUnavailableView("Keine passende Einstellung gefunden", systemImage: "magnifyingglass")
        } else {
            TellPage(title: "Suchergebnisse") {
                TellCard {
                    ForEach(hits) { hit in
                        if hit.id != hits.first?.id { TellDivider() }
                        Button {
                            open(hit)
                        } label: {
                            TellRow(title: hit.title, subtitle: hit.summary) {
                                HStack(spacing: 6) {
                                    Text(hit.id.tab.title).font(DS.Typo.rowSubtitle)
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .accessibilityHidden(true)
                                }
                                .foregroundStyle(DS.detail)
                            }
                            .background(hovered == hit.id ? DS.rowHover : Color.clear)
                            .contentShape(Rectangle())
                            .onHover { inside in
                                if inside { hovered = hit.id }
                                else if hovered == hit.id { hovered = nil }
                            }
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(hit.id == hits.first?.id ? .defaultAction : nil)
                    }
                }
            }
            .id(hits.first?.id)
        }
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    static let size = NSSize(width: 780, height: 580)
    static let minSize = NSSize(width: 700, height: 480)
    static let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    private let state: AppState
    let search = SettingsSearch()

    init(state: AppState) {
        self.state = state
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: Self.styleMask, backing: .buffered, defer: false)
        Self.install(SettingsRootView(state: state, settings: state.settings, search: search), in: window)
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

    static func handleFind(_ key: String?, in window: NSWindow?) -> Bool {
        guard key == "f" else { return false }
        if window?.sheetParent?.windowController is SettingsWindowController { return true }
        guard let controller = window?.windowController as? SettingsWindowController else { return false }
        controller.focusSearch()
        return true
    }

    func focusSearch() {
        search.isPresented = true
        func searchField(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            for child in view.subviews {
                if let field = searchField(in: child) { return field }
            }
            return nil
        }
        guard let window, let content = window.contentView, let field = searchField(in: content),
              window.makeFirstResponder(field) else { return }
        field.selectText(nil)
    }

    func showAndFocus(tab: SettingsTab? = nil) {
        prepareToShow(tab: tab)
        if let window { DockPresence.shared.show(window) }
    }

    func prepareToShow(tab: SettingsTab?) {
        search.clear()
        if let tab { state.settingsTab = tab }
        // Aufnahme- und Meeting-Fenster merken sich ihre letzte Wahl selbst.
        state.settings.reloadFromDefaults()
        state.agents.refresh()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        search.clear()
        sender.orderOut(nil)
        DockPresence.shared.closed(sender)
        return false
    }
}
