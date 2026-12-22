import AppKit
import SwiftUI
import ServiceManagement

/// Tabwechsel betreffen nur das Einstellungsfenster. Systemabfragen liefern Anzeigewerte,
/// die eigentliche Auslieferung prüft T3 und Berechtigungen weiterhin unmittelbar.
@MainActor @Observable
final class SettingsSurface {
    var tab = SettingsTab.general
    var monitoring = true
    var screen: ScreenCaptureStatus?
    var topic: AdvancedTopic?
    var testsMic = false
    var recordingTrigger: UUID?
    private(set) var t3Installed: Bool?
    private(set) var login: SMAppService.Status?

    // Die Rückkehr aus den Anmeldeobjekten darf nur die Login-Abfrage ersetzen.
    @ObservationIgnored private(set) var loginRefresh: Task<Void, Never>?
    @ObservationIgnored private(set) var t3Refresh: Task<Void, Never>?

    func refreshLogin() {
        loginRefresh?.cancel()
        loginRefresh = Task { [weak self] in
            let status = await Task.detached { SMAppService.mainApp.status }.value
            guard !Task.isCancelled else { return }
            self?.login = status
        }
    }

    func refresh() {
        refreshLogin()
        t3Refresh?.cancel()
        t3Refresh = Task { [weak self] in
            let installed = await Task.detached { T3Bridge.isT3Installed }.value
            guard !Task.isCancelled else { return }
            self?.t3Installed = installed
        }
    }

    func monitorScreen() async {
        while !Task.isCancelled {
            let status = await ScreenCaptureAccess.readStatus()
            guard !Task.isCancelled else { return }
            screen = status
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }
}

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

#if DEBUG
// Offscreen-Tests markieren die tatsächlich montierten Zeilen, ohne ihre AX-IDs zu ändern.
enum SettingsLandmark: Hashable {
    case detail, empty, row(SettingsTarget), hit(SettingsTarget)
}

struct SettingsMark: NSViewRepresentable {
    final class Node: NSView { var landmark: SettingsLandmark? }
    let landmark: SettingsLandmark
    func makeNSView(context: Context) -> Node { Node() }
    func updateNSView(_ view: Node, context: Context) { view.landmark = landmark }
}

extension EnvironmentValues {
    @Entry var measureSettings = false
}
#endif

private extension EnvironmentValues {
    @Entry var settingsHighlight: SettingsTarget?
}

/// Der Treffer scrollt genau einmal beim Layout seiner Zeile. Eine später ausgeführte
/// ScrollViewReader-Aktion könnte eine manuelle Scrollbewegung wieder rückgängig machen.
private struct RevealSettingsRow: NSViewRepresentable {
    final class Marker: NSView {
        private var revealed = false

        override func layout() {
            super.layout()
            guard !revealed, window != nil, !bounds.isEmpty,
                  let scroll = enclosingScrollView, let document = scroll.documentView,
                  scroll.contentView.bounds.height > 0, !document.bounds.isEmpty else { return }
            revealed = true
            let center = convert(bounds, to: document).midY
            let clip = scroll.contentView
            var rect = clip.bounds
            rect.origin.y = center - rect.height / 2
            clip.scroll(to: clip.constrainBoundsRect(rect).origin)
            scroll.reflectScrolledClipView(clip)
        }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}

private struct SettingsAnchor: ViewModifier {
    let target: SettingsTarget
    #if DEBUG
    @Environment(\.measureSettings) private var measure
    #endif
    @Environment(\.settingsHighlight) private var highlight

    func body(content: Content) -> some View {
        content
            .background(Color.accentColor.opacity(highlight == target ? 0.17 : 0))
            #if DEBUG
            .background { if measure { SettingsMark(landmark: .row(target)) } }
            #endif
            .background { if highlight == target { RevealSettingsRow().allowsHitTesting(false) } }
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
    @Bindable var editing: ProfileEditing
    var highlightDuration: Duration? = .seconds(1.5)
    @Bindable var search: SettingsSearch
    // Änderungen der verschachtelten Modelle veröffentlicht AppState nicht selbst.
    @ObservedObject private var sync: DeviceSync
    @ObservedObject private var agents: AgentSettings

    init(state: AppState, settings: Settings, search: SettingsSearch = SettingsSearch(),
         editing: ProfileEditing = ProfileEditing()) {
        self.state = state
        self.settings = settings
        self.search = search
        self.editing = editing
        sync = state.deviceSync
        agents = state.agents
    }

    #if DEBUG
    var measure = false
    #endif

    private var canSyncDictations: Bool { sync.pairedForDisplay && !sync.deviceOnly }

    var matches: [SettingsSearchIndex.Hit] {
        SettingsSearchIndex.search(search.query).filter { hit in
            switch hit.id {
            case .permissions:
                GeneralPage.missing(mic: state.micAuthorized, keyboard: state.hotkeyActive && state.accessibility,
                                    screen: state.previewScreenCapture ?? state.settingsSurface.screen ?? .allowed,
                                    needsScreen: settings.triggers.t3Quick != nil && settings.t3ScreenshotDefault) != nil
            case .dictationSync: canSyncDictations
            case .updates: state.updater?.isAvailable == true
            case .language, .fillers: settings.asrEngine == .cohereNano && state.cohereInstalled
            case .shotTarget: settings.triggers.t3Quick != nil
            case .access, .connect: state.agents.access.enabled
            default: true
            }
        }
    }

    private func resetPage() {
        editing.profile = nil
        state.resetSettingsPage()
    }

    func select(_ tab: SettingsTab) {
        resetPage()
        search.clear()
        state.settingsTab = tab
    }

    func open(_ hit: SettingsSearchIndex.Hit) {
        select(hit.id.tab)
        search.highlight = hit.id.anchor
        // Der Schalter für Diktate liegt im Sync-Fenster: gleich dorthin, sofern Sync auf diesem Mac erlaubt ist
        if hit.id == .dictationSync, canSyncDictations {
            state.deviceSyncPresented = true
        }
    }

    var body: some View {
        @Bindable var surface = state.settingsSurface
        let searching = !search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hits = searching ? matches : []
        let checkScreen = state.settingsSurface.monitoring && state.previewScreenCapture == nil
            && settings.triggers.t3Quick != nil && settings.t3ScreenshotDefault
            && (searching || state.settingsTab == .general || state.settingsTab == .capture)
        NavigationSplitView {
            List(selection: Binding<SettingsTab?>(get: { searching ? nil : state.settingsTab }, set: {
                if let tab = $0 { select(tab) }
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
                    SettingsPages(tab: state.settingsTab, state: state, search: search,
                                  editing: editing, highlightDuration: highlightDuration)
                }
            }
            .frame(minWidth: SettingsWindowController.minSize.width - Self.sidebarMaximum - 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            #if DEBUG
            .background { if measure { SettingsMark(landmark: .detail) } }
            .environment(\.measureSettings, measure)
            #endif
            .background(DS.canvas.ignoresSafeArea())
            .navigationTitle(searching ? "Suchergebnisse" : state.settingsTab.title)
            .toolbar {
                // Die dauerhafte Feedback-Aktion bleibt rechts, auch wenn das Profil dazukommt.
                ToolbarItem(id: "tell.settings.newProfile", placement: .primaryAction) {
                    if !searching && state.settingsTab == .dictation {
                        Button("Neues Profil …", action: editing.create)
                            .fixedSize()
                            .accessibilityIdentifier("tell.settings.newProfile")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(Self.feedbackLabel, systemImage: "bubble.left") { state.feedbackPresented = true }
                        .labelStyle(.iconOnly)
                        .help(Self.feedbackLabel)
                        .accessibilityIdentifier("tell.settings.feedback")
                }
            }
        }
        .task(id: checkScreen) {
            if checkScreen { await state.settingsSurface.monitorScreen() }
        }
        .searchable(text: $search.query, isPresented: $search.isPresented, placement: .sidebar, prompt: "Suchen")
        .onExitCommand { if searching { search.clear() } }
        .onSubmit(of: .search) {
            if let first = hits.first { open(first) }
        }
        .environment(\.inSettingsWindow, true)
        .environment(\.showHitboxes, state.previewHitboxes)
        .onChange(of: searching) { _, active in if active { resetPage() } }
        .onChange(of: state.settingsTab) { _, _ in resetPage() }
        .sheet(item: $surface.topic) { topic in
            AdvancedSheet(topic: topic, state: state, settings: settings) { surface.topic = nil }
        }
        .sheet(item: $editing.profile) { profile in
            ProfileEditor(profile: profile, hook: LocalHook.configured(for: profile)?.path ?? "",
                          availableHeight: editing.availableHeight) {
                MacProfiles.shared.reload()
                sync.scheduleSync()
            }
        }
        .sheet(isPresented: $state.deviceSyncPresented) {
            DeviceSyncSheet(sync: sync) { state.deviceSyncPresented = false }
        }
        .sheet(isPresented: $state.feedbackPresented) {
            FeedbackSheet(state: state)
        }
    }
}

/// Jede Seite behält ihren SwiftUI-Baum und ihre Scrollposition. Nur die aktive Seite
/// hängt im Fenster und ist für Tastatur, Bedienungshilfen und Scroll-Ereignisse erreichbar.
struct SettingsPages: NSViewRepresentable {
    let tab: SettingsTab
    let state: AppState
    let search: SettingsSearch
    let editing: ProfileEditing
    let highlightDuration: Duration?
    #if DEBUG
    @Environment(\.measureSettings) private var measure
    #endif

    final class Container: NSView {
        fileprivate var pages: [SettingsTab: NSHostingView<SettingsDetail>] = [:]
    }

    func makeNSView(context: Context) -> Container { Container() }

    func updateNSView(_ view: Container, context: Context) {
        let host: NSHostingView<SettingsDetail>
        if let cached = view.pages[tab] {
            host = cached
            #if DEBUG
            if host.rootView.measure != measure || host.rootView.highlightDuration != highlightDuration {
                var detail = host.rootView
                detail.measure = measure
                detail.highlightDuration = highlightDuration
                host.rootView = detail
            }
            #endif
        } else {
            var detail = SettingsDetail(tab: tab, state: state, search: search, editing: editing,
                                        highlightDuration: highlightDuration)
            #if DEBUG
            detail.measure = measure
            #endif
            host = NSHostingView(rootView: detail)
            host.sceneBridgingOptions = []
            host.sizingOptions = []
            host.autoresizingMask = [.width, .height]
            view.pages[tab] = host
        }
        guard host.superview !== view else { return }
        view.subviews.first?.removeFromSuperview()
        host.frame = view.bounds
        view.addSubview(host)
    }
}

fileprivate struct SettingsDetail: View {
    let tab: SettingsTab
    let state: AppState
    let search: SettingsSearch
    let editing: ProfileEditing
    var highlightDuration: Duration?
    var settings: Settings { state.settings }
    #if DEBUG
    var measure = false
    #endif

    var body: some View {
        page
            .environment(\.settingsHighlight, search.highlight)
            .task(id: search.highlight) {
                guard let target = search.highlight, let highlightDuration else { return }
                do { try await Task.sleep(for: highlightDuration) } catch { return }
                guard search.highlight == target else { return }
                withAnimation(DS.Motion.respecting(DS.Motion.hit)) {
                    search.highlight = nil
                }
            }
            .background(DS.canvas)
            .environment(\.inSettingsWindow, true)
            .environment(\.showHitboxes, state.previewHitboxes)
            #if DEBUG
            .environment(\.measureSettings, measure)
            #endif
    }

    @ViewBuilder private var page: some View {
        switch tab {
        case .general: GeneralPage(state: state, settings: settings, sync: state.deviceSync)
        case .dictation:
            DictationPage(state: state, settings: settings, editing: editing)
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
    #if DEBUG
    @Environment(\.measureSettings) private var measure
    #endif

    var body: some View {
        if hits.isEmpty {
            ContentUnavailableView("Keine passende Einstellung gefunden", systemImage: "magnifyingglass")
                #if DEBUG
                .background { if measure { SettingsMark(landmark: .empty) } }
                #endif
        } else {
            TellPage(title: "Suchergebnisse") {
                TellCard {
                    ForEach(hits) { hit in
                        if hit.id != hits.first?.id { TellDivider() }
                        Button {
                            open(hit)
                        } label: {
                            TellRow(title: hit.title, subtitle: hit.summary) {
                                HStack(spacing: DS.inlineGap) {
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
                        #if DEBUG
                        .background { if measure { SettingsMark(landmark: .hit(hit.id)) } }
                        #endif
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
    let editing = ProfileEditing()

    init(state: AppState) {
        self.state = state
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: Self.styleMask, backing: .buffered, defer: false)
        Self.install(SettingsRootView(state: state, settings: state.settings, search: search, editing: editing), in: window)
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
        host.sizingOptions = []
        window.toolbarStyle = .unified
        window.contentViewController = host
        window.contentMinSize = minSize
        // Die Mindestgröße umfasst die Toolbar. SwiftUIs Mindesthöhe würde deren Höhe zusätzlich anfordern.
        NSLayoutConstraint.activate([
            host.view.widthAnchor.constraint(greaterThanOrEqualToConstant: minSize.width),
            host.view.heightAnchor.constraint(greaterThanOrEqualToConstant: minSize.height)
        ])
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
        state.resetSettingsPage()
        state.settingsSurface.monitoring = true
        state.settingsSurface.refresh()
        editing.profile = nil
        search.clear()
        if let tab { state.settingsTab = tab }
        // Aufnahme- und Meeting-Fenster merken sich ihre letzte Wahl selbst.
        state.settings.reloadFromDefaults()
        state.deviceSync.refreshPairing()
        state.agents.refresh()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        state.settingsSurface.refreshLogin()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        state.settingsSurface.monitoring = false
        state.resetSettingsPage(closing: true)
        editing.profile = nil
        search.clear()
        sender.orderOut(nil)
        DockPresence.shared.closed(sender)
        return false
    }
}
