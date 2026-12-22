import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import TellCore
import TellMCP
import TellSync

/// Die vier Bereiche des Hauptfensters (Things/Linear: wenige ruhige Einträge, für immer).
/// Ein fünfter Eintrag muss einen bestehenden ersetzen. Einstellungen leben im eigenen ⌘,-Fenster (`SettingsTab`).
enum MainSection: String, CaseIterable, Identifiable, Hashable {
    case history, meetings, videos, words

    /// Alte Namen: „Wörterbuch“ und „Gelerntes“ heißen jetzt „Wörter“
    static let dictionary: MainSection = .words
    static let learned: MainSection = .words

    var id: String { rawValue }
    var title: String {
        switch self {
        case .history: return "Verlauf"
        case .meetings: return "Meetings"
        case .videos: return "Videos"
        case .words: return "Wörter"
        }
    }
    var symbol: String {
        switch self {
        case .history: return "clock"
        case .meetings: return "person.2"
        case .videos: return "video"
        case .words: return "character.book.closed"
        }
    }
    /// ⌘1 bis ⌘4 in Sidebar-Reihenfolge
    var shortcut: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }
    /// Kein Bereich ist mehr eine Einstellung (die liegen im eigenen Fenster)
    var isSettings: Bool { false }
    /// Sidebar-Einträge in Reihenfolge
    static var primary: [MainSection] { allCases }
}

/// Ziel eines Sprungs ins Hauptfenster oder in die Einstellungen (Deep-Links, Suche, alte Aufrufer).
/// `.general`, `.privacy` usw. öffnen das Einstellungsfenster auf dem Reiter, `.settings` auf dem zuletzt offenen.
enum MainRoute: Hashable {
    case section(MainSection)
    case settingsTab(SettingsTab?)

    static let history: MainRoute = .section(.history)
    static let meetings: MainRoute = .section(.meetings)
    static let videos: MainRoute = .section(.videos)
    static let words: MainRoute = .section(.words)
    static let dictionary: MainRoute = .section(.words)
    static let learned: MainRoute = .section(.words)
    static let settings: MainRoute = .settingsTab(nil)
    static let general: MainRoute = .settingsTab(.general)
    static let dictation: MainRoute = .settingsTab(.dictation)
    static let capture: MainRoute = .settingsTab(.capture)
    static let agents: MainRoute = .settingsTab(.agents)
    static let advanced: MainRoute = .settingsTab(.advanced)

    /// Pfad wie in `tell://verlauf`, `tell://meetings`, `tell://videos`, `tell://woerter`, `tell://einstellungen/agents`
    /// (deutsch und englisch, Groß/Klein egal). nil = unbekannt.
    init?(path: String) {
        let parts = path.lowercased().split(separator: "/").map(String.init)
        guard let head = parts.first else { return nil }
        switch head {
        case "verlauf", "history": self = .history
        case "meetings", "meeting": self = .meetings
        case "videos", "video", "clips", "clip": self = .videos
        case "woerter", "wörter", "words", "dictionary", "woerterbuch", "wörterbuch", "learned", "snippets": self = .words
        case "einstellungen", "settings", "preferences":
            self = .settingsTab(parts.count > 1 ? SettingsTab(path: parts[1]) : nil)
        default:
            guard let tab = SettingsTab(path: head) else { return nil }
            self = .settingsTab(tab)
        }
    }
}

struct MainRootView: View {
    private static let sidebarMaximum: CGFloat = 215
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    var body: some View {
        Group {
            if #available(macOS 26, *) {
                systemWindow
            } else {
                legacyWindow
            }
        }
        .overlay { CommandSearchHost(model: state.search) }
        .frame(minWidth: MainWindowController.minSize.width, minHeight: 0)
        .environment(\.showHitboxes, state.previewHitboxes)
    }

    @available(macOS 26, *)
    private var systemWindow: some View {
        NavigationSplitView {
            List(selection: Binding<MainSection?>(get: { state.section }, set: {
                if let section = $0 { state.section = section }
            })) {
                ForEach(MainSection.primary) { section in
                    SidebarSectionLabel(title: section.title, symbol: section.symbol, selected: state.section == section)
                        .tag(section)
                }
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 28)
            .navigationSplitViewColumnWidth(min: 168, ideal: 188, max: Self.sidebarMaximum)
            .safeAreaInset(edge: .bottom) {
                SidebarItem(title: "Einstellungen", symbol: "gearshape", selected: false,
                            shortcutLabel: "⌘,", showsShortcut: true) { state.open(.settings) }
                    .padding(10)
            }
        } detail: {
            detail
                // Bei der Mindestmessung mit Breite null würde der Rechte-Hinweis
                // buchstabenweise umbrechen und die ganze Split View nach oben schieben.
                .frame(minWidth: MainWindowController.minSize.width - Self.sidebarMaximum - 1)
                .navigationTitle(state.section.title)
                .toolbar {
                    if state.section == .history {
                        ToolbarItem { HistoryMoreMenu(state: state) }
                    }
                    ToolbarItem {
                        Button("Suchen", systemImage: "magnifyingglass") { state.search.present() }
                            .labelStyle(.titleAndIcon)
                            .help("In Tell suchen (⌘K)")
                    }
                }
        }

    }

    private var legacyWindow: some View {
        HStack(spacing: 0) {
            MainSidebar(state: state)
                .frame(width: DS.sidebarWidth)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(SidebarMaterial().ignoresSafeArea())
            Rectangle().fill(DS.hairline).frame(width: 1).ignoresSafeArea()
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(DS.canvas.ignoresSafeArea())
        }
    }

    @ViewBuilder private var detail: some View {
        switch state.section {
        case .history: HistoryPane(state: state, settings: settings)
        case .meetings: MeetingsPane(state: state, meetings: state.meetings)
        case .videos: VideosPane(state: state, settings: settings)
        case .words: WordsPane(state: state, settings: settings)
        }
    }
}

// MARK: - Sidebar

/// Native Sidebar-Vibrancy hinter der Navigation
struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .sidebar
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Sidebar wie Things 3: Wortmarke, ein ruhiges Suchfeld (öffnet ⌘K), vier Bereiche, unten angeheftet die Einstellungen.
struct MainSidebar: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                TellAppTile(size: 22, mark: 17)
                Text("Tell").font(DS.Typo.sidebarBrand)
            }
            .padding(.leading, 10)
            .padding(.top, 12)
            .padding(.bottom, 12)
            .accessibilityElement(children: .combine)

            SidebarSearchButton { state.search.present() }
                .padding(.bottom, 10)

            ForEach(MainSection.allCases) { s in
                SidebarItem(title: s.title, symbol: s.symbol, selected: state.section == s,
                            shortcut: KeyEquivalent(Character("\(s.shortcut)")), shortcutLabel: "⌘\(s.shortcut)") {
                    state.section = s
                }
            }
            Spacer(minLength: 0)
            SidebarItem(title: "Einstellungen", symbol: "gearshape", selected: false,
                        shortcutLabel: "⌘,", showsShortcut: true) {
                state.open(.settings)
            }
            .padding(.bottom, 10)
        }
        .padding(.horizontal, 10)
    }
}

/// Sieht aus wie ein Suchfeld und öffnet die ⌘K-Suche (eine Suche für Verlauf, Meetings und Wörter).
struct SidebarSearchButton: View {
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(DS.Typo.rowSubtitle.weight(.medium))
                Text("Suchen").font(DS.Typo.pageSubtitle)
                Spacer(minLength: 4)
                Text("⌘K").font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
            }
            .foregroundStyle(DS.detail)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hover ? DS.sidebarHover : DS.inset))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.hairline, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Verlauf, Meetings und Wörter durchsuchen (⌘K)")
        .accessibilityLabel("Suchen")
        .accessibilityHint("Verlauf, Meetings und Wörter durchsuchen")
    }
}

/// Eine Sidebar-Zeile: ganze Breite klickbar, aktive Auswahl als ruhige Pille, monochromes Symbol.
struct SidebarItem: View {
    let title: String
    let symbol: String
    let selected: Bool
    var shortcut: KeyEquivalent? = nil
    var shortcutLabel: String? = nil
    /// Kürzel rechts als leiser Text zeigen (nur „Einstellungen ⌘,“; die Bereiche nennen es im Tooltip)
    var showsShortcut = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(DS.Typo.rowTitle)
                    .foregroundStyle(selected ? Color.primary : DS.detail)
                    .frame(width: 18)
                Text(title)
                    .font(DS.Typo.rowTitle.weight(selected ? .medium : .regular))
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 0)
                if showsShortcut, let shortcutLabel {
                    Text(shortcutLabel).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                }
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected ? DS.sidebarSelection : (hover ? DS.sidebarHover : Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(OptionalShortcut(key: shortcut))
        .onHover { h in withAnimation(DS.Motion.respecting(.easeOut(duration: 0.1))) { hover = h } }
        .help(shortcutLabel.map { "\(title) (\($0))" } ?? title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }
}

/// Ein Bereich in der nativen macOS-26-Sidebar (`List` mit `.sidebar`).
/// Das Symbol bekommt eine eigene semantische Farbe wie `SidebarItem` („Einstellungen“). Ein nacktes
/// `Label(_, systemImage:)` überlässt die Farbe der Sidebar-Liste; die zeichnete die vier Symbole schwarz,
/// im Dunkelmodus also fast unsichtbar auf Anthrazit. `.listItemTint(.monochrome)` allein ändert daran nichts.
struct SidebarSectionLabel: View {
    let title: String
    let symbol: String
    let selected: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var activeState

    /// Auf der grauen, inaktiven Auswahl bleibt die Beschriftung im Hellmodus dunkel.
    private var labelColor: Color {
        colorScheme == .light && activeState == .key ? .primary : Color(nsColor: .labelColor)
    }

    var body: some View {
        Label {
            Text(title).foregroundStyle(labelColor)
        } icon: {
            Image(systemName: symbol)
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(selected ? labelColor : DS.detail)
        }
    }
}

/// ⌘-Kürzel nur, wenn eins gesetzt ist (⌘, gehört dem App-Menü)
private struct OptionalShortcut: ViewModifier {
    let key: KeyEquivalent?
    func body(content: Content) -> some View {
        if let key { content.keyboardShortcut(key, modifiers: .command) } else { content }
    }
}

// MARK: - Seitenrahmen

struct PagePrimaryAction: View {
    let title: String
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if #available(macOS 26, *) {
            let dark = scheme == .dark
            Button(action: action) {
                Text(title).fontWeight(.semibold).foregroundStyle(dark ? Color.black : Color.white)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.extraLarge)
            .tint(dark ? Color.white : Color.black)
        } else {
            Button(title, action: action).buttonStyle(TellPrimaryButtonStyle())
        }
    }
}

/// Seitenkopf: klarer Titel (20 pt), höchstens eine kurze Zeile darunter, Werkzeuge rechts.
struct PageHeader<Subtitle: View, Accessory: View>: View {
    let title: String
    @ViewBuilder var subtitle: Subtitle
    @ViewBuilder var accessory: Accessory

    var body: some View {
        if #available(macOS 26, *) {
            HStack(spacing: 0) { subtitle }
                .font(DS.Typo.pageSubtitle)
                .foregroundStyle(DS.detail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DS.pageHorizontal)
                .toolbar { ToolbarItem { accessory }.sharedBackgroundVisibility(.hidden) }
        } else {
            legacyHeader
        }
    }

    private var legacyHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: DS.inlineGap) {
                Text(title).font(DS.Typo.pageTitle).tracking(-0.2).accessibilityAddTraits(.isHeader)
                subtitle.font(DS.Typo.pageSubtitle).foregroundStyle(DS.detail)
            }
            Spacer(minLength: 12)
            accessory
        }
        .frame(maxWidth: DS.contentMaxWidth, alignment: .leading)
        .padding(.horizontal, DS.pageHorizontal)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }
}

extension PageHeader where Subtitle == Text? {
    init(title: String, subtitle: String? = nil, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.subtitle = subtitle.map { Text($0) }
        self.accessory = accessory()
    }
}

struct TellScrollEdges: Equatable {
    var top: CGFloat = 0
    var bottom: CGFloat = 0

    nonisolated init(viewport: CGRect = .zero, height: CGFloat = 0) {
        top = min(18, max(0, viewport.minY))
        bottom = min(18, max(0, height - viewport.maxY))
    }
}

/// Die Maske lässt den jeweiligen Fensterhintergrund durchscheinen.
struct TellScrollFade: ViewModifier {
    let edges: TellScrollEdges

    func body(content: Content) -> some View {
        content.mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: edges.top)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: edges.bottom)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

struct TellScrollView<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var edges = TellScrollEdges()

    var body: some View {
        ScrollView {
            content.onGeometryChange(for: TellScrollEdges.self) { geometry in
                guard let viewport = geometry.bounds(of: .scrollView(axis: .vertical)) else { return TellScrollEdges() }
                return TellScrollEdges(viewport: viewport, height: geometry.size.height)
            } action: { edges = $0 }
        }
        .modifier(TellScrollFade(edges: edges))
    }
}

/// Seite einer Einstellung: fester Kopf, darunter ruhig scrollende Abschnitte (max. 640 pt breit, mittig).
struct TellPage<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var content: Content

    /// Im Einstellungsfenster steht der Titel in der Fensterleiste (Apple-Stil), der Inhalt beginnt direkt
    @Environment(\.inSettingsWindow) private var inSettingsWindow

    var body: some View {
        VStack(spacing: 0) {
            if !inSettingsWindow {
                PageHeader(title: title, subtitle: subtitle) { EmptyView() }
            }
            TellScrollView {
                VStack(alignment: .leading, spacing: 18) { content }
                    .frame(maxWidth: DS.contentMaxWidth, alignment: .leading)
                    .padding(.horizontal, DS.pageHorizontal)
                    .padding(.top, inSettingsWindow ? 0 : 2)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity)
            }
            // Abstand außen halten, damit macOS die Scrollfläche nicht unter die gläserne Toolbar verlängert.
            .padding(.top, inSettingsWindow ? 20 : 0)
        }
    }
}

// MARK: - Hinweis-Banner (nur bei echtem Handlungsbedarf)

struct AttentionBanner: View {
    var text: String
    var button: String?
    var action: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(DS.warning)
            Text(text).font(DS.Typo.pageSubtitle).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let button { Button(button, action: action).buttonStyle(TellSecondaryButtonStyle()) }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DS.warning.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DS.warning.opacity(0.22), lineWidth: 1))
    }
}


/// Wahl der Erkennung. Ohne Cohere-Modell steht hier der 1-Klick-Download. Sprache und Füllwörter stehen unter „Diktieren“.
struct CohereRows: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    private var selected: Bool { settings.asrEngine == .cohereNano }

    static func engineLine(selected: ASREngine, installed: Bool, active: String?, failed: Bool, last: String?) -> String {
        if selected == .parakeet {
            return active == LocalSTT.parakeetName ? "Bereit." : "Die Erkennung ist noch nicht bereit."
        }
        if active == LocalSTT.parakeetName {
            if !installed { return "Neues Modell fehlt. Die bisherige Erkennung läuft." }
            return failed ? "Neues Modell nicht bereit. Die bisherige Erkennung läuft." : "Bisherige Erkennung läuft, bis das neue Modell geladen ist."
        }
        guard active != nil else {
            if failed { return "Neues Modell nicht bereit. Keine Erkennung bereit." }
            return installed ? "Neues Modell ist noch nicht bereit." : "Neues Modell fehlt. Keine Erkennung bereit."
        }
        let ready = "Bereit."
        return last == LocalSTT.parakeetName ? ready + " Letztes Diktat mit der bisherigen Erkennung." : ready
    }

    private var downloadLine: String {
        if let p = state.cohereDownloadProgress { return "Lädt, \(AppState.percent(p))" }
        return state.cohereDownloadError.map { "Nicht geladen: \($0)" }
            ?? "Einmalig \(CohereSTT.preferredDownloadSizeMB) MB, danach offline."
    }

    var body: some View {
        let line = Self.engineLine(selected: settings.asrEngine, installed: state.cohereInstalled, active: state.activeASRName,
                                   failed: state.cohereLoadError != nil, last: state.lastDictationEngine)
        TellRow(title: "Modell", subtitle: line,
                subtitleColor: selected && state.cohereBackend == nil ? .primary : DS.detail, namedControl: true) {
            Picker("Modell", selection: $settings.asrEngine) {
                ForEach(ASREngine.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
        if !state.cohereInstalled {
            TellDivider()
            TellRow(title: "Neues Modell laden", subtitle: downloadLine,
                    subtitleColor: state.cohereDownloadError == nil ? DS.detail : DS.warning) {
                if state.cohereDownloadProgress == nil {
                    Button("Laden und verwenden") { state.onDownloadCohere() }
                        .buttonStyle(TellSecondaryButtonStyle())
                } else {
                    Button("Abbrechen") { state.onCancelCohereDownload() }
                        .buttonStyle(TellSecondaryButtonStyle())
                }
            }
        }
    }
}

// MARK: - Ausgenommene Apps und lokale Etiketten

/// Anzeigenamen der ausgeschlossenen Apps: bekannte Passwort-Manager fest, sonst der Name der installierten App.
@MainActor
enum ExcludedApps {
    static let known = ["com.1password.1password": "1Password", "com.apple.passwords": "Passwörter",
                        "com.bitwarden.desktop": "Bitwarden", "org.keepassxc.keepassxc": "KeePassXC"]

    @Observable fileprivate final class Names {
        var values: [String: String] = [:]
    }
    private static let names = Names()

    static func name(for bundleID: String) -> String {
        known[bundleID.lowercased()] ?? AppNames.systemNames[bundleID.lowercased()] ?? names.values[bundleID] ?? bundleID
    }

    static func resolve(_ ids: [String]) async {
        let missing = Set(ids.filter { known[$0.lowercased()] == nil && AppNames.systemNames[$0.lowercased()] == nil && names.values[$0] == nil })
        guard !missing.isEmpty else { return }
        let resolved = await Task.detached(priority: .utility) {
            Dictionary(uniqueKeysWithValues: missing.map { id in
                let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                let name = url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
                return (id, name ?? id)
            })
        }.value
        names.values.merge(resolved) { _, new in new }
    }

    /// Neue Bundle-IDs anhängen, ohne Dopplungen (Groß/Klein egal), leere fallen weg.
    nonisolated static func adding(_ ids: [String], to list: [String]) -> [String] {
        var out = list
        for id in ids.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !id.isEmpty && !Settings.isExcluded(id, in: out) {
            out.append(id)
        }
        return out
    }

    /// Bundle-IDs der gewählten Programme (nur auf Klick, nie im Selftest)
    static func pick(title: String = "App ausnehmen", prompt: String = "Ausnehmen",
                     message: String = "Diktate in diesen Apps werden nicht gespeichert.") -> [String] {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.message = message
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
    }
}

/// Sync-Zeile in „Allgemein“: öffnet das schlanke Sync-Sheet (ohne iCloud-Drive-Pflicht).
struct DeviceSyncRow: View {
    @ObservedObject var sync: DeviceSync
    var onManage: () -> Void
    static let title = "Mit iPhone und anderen Geräten abgleichen"
    private var failed: Bool {
        switch sync.phase {
        case .failed, .rotationFailed: return true
        default: return false
        }
    }

    private var subtitle: String? {
        if failed || sync.deviceOnly { return sync.statusLine }
        if sync.pairedForDisplay { return DeviceSync.lastSyncedText(sync.lastSync) }
        return nil
    }

    var body: some View {
        TellRow(title: Self.title, subtitle: subtitle, subtitleColor: failed ? DS.warning : DS.detail) {
            Button(sync.pairedForDisplay ? "Verwalten …" : "Einrichten …", action: onManage)
                .buttonStyle(TellSecondaryButtonStyle())
                .accessibilityLabel("\(Self.title) \(sync.pairedForDisplay ? "verwalten" : "einrichten")")
        }
    }
}

/// Ausgenommene Apps (Erweitert › Privatsphäre).
struct ExcludedAppsSection: View {
    @ObservedObject var settings: Settings

    var body: some View {
        TellSection(title: "Ausgenommene Apps", footer: "Diktate dort werden nicht gespeichert und kein Agent sieht sie.") {
                FlowLayout(spacing: DS.Clip.rowPadding) {
                    ForEach(MCPAccessSettings.passwordApps, id: \.self) { LockedChip(title: ExcludedApps.name(for: $0)) }
                    ForEach(settings.excludedApps.filter { !Settings.isExcluded($0, in: []) }, id: \.self) { id in
                        RemovableChip(title: ExcludedApps.name(for: id), help: id,
                                      removeLabel: "\(ExcludedApps.name(for: id)) nicht mehr ausnehmen") {
                            withAnimation(DS.Motion.respecting(DS.Motion.snappy)) { settings.excludedApps.removeAll { $0 == id } }
                        }
                    }
                    Button {
                        let picked = ExcludedApps.pick()
                        withAnimation(DS.Motion.respecting(DS.Motion.snappy)) {
                            settings.excludedApps = ExcludedApps.adding(picked, to: settings.excludedApps)
                        }
                    } label: {
                        Label("App wählen …", systemImage: "plus").font(DS.Typo.rowSubtitle)
                    }
                    .buttonStyle(TellSecondaryButtonStyle())
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DS.rowInset)
        }
        .task(id: settings.excludedApps) { await ExcludedApps.resolve(settings.excludedApps) }
    }
}

/// Wörter, die ein Diktat vor KI-Agents und Webhooks verbergen (`Kunde` + eigene). Auf Meetings, Videos und Abgleich wirken sie nicht.
struct LocalLabelsSection: View {
    @ObservedObject var settings: Settings
    @State private var draft = ""

    var body: some View {
        TellSection(title: "Geschützte Wörter", footer: "Diktate, in denen eines dieser Wörter vorkommt, sieht kein KI-Agent.") {
                VStack(alignment: .leading, spacing: DS.Clip.section) {
                    FlowLayout(spacing: DS.Clip.rowPadding) {
                        ForEach(MCPAccessSettings.builtinLabels, id: \.self) { name in
                            LockedChip(title: name)
                        }
                        ForEach(settings.customLocalLabels, id: \.self) { label in
                            RemovableChip(title: label, removeLabel: "\(label) entfernen") {
                                withAnimation(DS.Motion.respecting(DS.Motion.snappy)) {
                                    settings.customLocalLabels.removeAll { $0 == label }
                                }
                            }
                        }
                    }
                    HStack(spacing: DS.Clip.gap) {
                        TextField("Neues Wort, z. B. Praxis", text: $draft)
                            .accessibilityLabel("Neues Wort")
                            .tellField()
                            .frame(maxWidth: .infinity)
                            .onSubmit(add)
                        Button("Hinzufügen", action: add)
                            .buttonStyle(TellSecondaryButtonStyle())
                            .fixedSize()
                            .disabled(cleaned.isEmpty)
                    }
                }
                .padding(DS.rowInset)
        }
    }

    private var cleaned: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func add() {
        let name = cleaned
        guard !name.isEmpty else { return }
        let existing = (MCPAccessSettings.builtinLabels + settings.customLocalLabels).map { $0.lowercased() }
        if !existing.contains(name.lowercased()) {
            withAnimation(DS.Motion.respecting(DS.Motion.snappy)) { settings.customLocalLabels.append(name) }
        }
        draft = ""
    }
}

/// Nur im öffentlichen Build (mit Update-Feed) sichtbar.
struct UpdateRow: View {
    @ObservedObject var updater: AppUpdater

    var body: some View {
        TellRow(title: "Updates", subtitle: updater.checkStatus ?? AboutTell.versionLine(info: Bundle.main.infoDictionary)) {
            VStack(alignment: .trailing, spacing: DS.Clip.tight) {
                Button(updater.checkTitle) { updater.checkForUpdates() }
                    .buttonStyle(TellSecondaryButtonStyle())
                    .disabled(!updater.canCheckForUpdates && updater.availableVersion == nil)
                if let title = updater.pendingAction {
                    Button(title) { updater.showPendingUpdate() }
                        .buttonStyle(TellPrimaryButtonStyle())
                }
            }
        }
    }
}

// MARK: - Bausteine

/// Live-Pegel + 4-s-Test des gewählten Mikrofons (öffnet das Mikrofon nur auf Klick).
struct MicLevelRow: View {
    @ObservedObject var meter: MicMeter
    var bluetooth: Bool
    var onTest: () -> Void

    var body: some View {
        TellRow(title: "Mikrofon testen", subtitle: bluetooth ? "Bluetooth wechselt beim Test kurz in den Telefonmodus." : nil, namedControl: true) {
            HStack(spacing: 10) {
                LevelBar(level: meter.testing ? meter.level : 0)
                    .frame(width: 140, height: 5)
                    .opacity(meter.testing ? 1 : 0.6)
                Button(meter.testing ? "Stopp" : "Testen", action: onTest)
                    .buttonStyle(TellSecondaryButtonStyle())
                    .accessibilityLabel(meter.testing ? "Mikrofontest beenden" : "Mikrofon testen")
            }
        }
    }
}

struct LevelBar: View {
    var level: Float
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(DS.switchOff)
                Capsule().fill(level > 0.85 ? DS.warning : DS.success)
                    .frame(width: max(0, g.size.width * CGFloat(min(1, level))))
            }
        }
        .animation(DS.reducedMotion ? nil : .linear(duration: 1.0 / 30), value: level)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Mikrofonpegel")
        .accessibilityValue("\(Int(level * 100)) Prozent")
    }
}

/// Schlanker Fortschrittsbalken in Tinte (monochrom, zeichnet sich auch offscreen in echter Farbe)
struct InkProgressBar: View {
    var value: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(DS.switchOff)
                Capsule().fill(Color.primary.opacity(0.78))
                    .frame(width: max(0, g.size.width * CGFloat(min(1, max(0, value)))))
            }
        }
        .accessibilityValue("\(Int(value * 100)) Prozent")
    }
}

/// Miniatur-Bildschirm mit 6 klickbaren Snap-Zonen (synchron mit Ziehen & Andocken).
/// Jede Zone ist ein ganzes Drittel × eine Hälfte: ein Klick irgendwo im Bereich dockt dort an.
struct AnchorPicker: View {
    @Binding var selection: HUDAnchor
    var onPick: () -> Void = {}
    static let size = CGSize(width: 176, height: 106)
    static let bar: CGFloat = 8
    @FocusState private var focused: Bool

    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.inset)
            UnevenRoundedRectangle(topLeadingRadius: 8, topTrailingRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.07))
                .frame(height: Self.bar)
            VStack(spacing: 0) {
                ForEach([true, false], id: \.self) { top in
                    HStack(spacing: 0) {
                        ForEach(HUDAnchor.allCases.filter { $0.isTop == top }) { a in
                            AnchorCell(anchor: a, selected: a == selection, focused: focused) { pick(a) }
                        }
                    }
                }
            }
            .padding(.top, Self.bar)
            RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.hairline, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .animation(DS.Motion.respecting(DS.Motion.snappy), value: selection)
        // Ein Tab-Halt wie bei Optionsfeldern: Der Fokus sitzt immer auf der Auswahl, Pfeiltasten verschieben sie.
        .focusable(interactions: .activate)
        .focused($focused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            let next = selection.moved(direction)
            if next != selection { pick(next) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Position der Aufnahme-Pille")
    }

    private func pick(_ anchor: HUDAnchor) {
        selection = anchor
        onPick()
    }
}

/// Eine Snap-Zone: ganze Fläche klickbar, Hover zeigt dezent, wo die Pille landen würde.
struct AnchorCell: View {
    let anchor: HUDAnchor
    let selected: Bool
    var focused = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            ZStack {
                Rectangle().fill(Color.primary.opacity(hover && !selected ? 0.045 : 0))
                marker
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: Alignment(horizontal: anchor.isLeft ? .leading : (anchor.isRight ? .trailing : .center),
                                                vertical: anchor.isTop ? .top : .bottom))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { h in withAnimation(DS.Motion.respecting(.easeOut(duration: 0.12))) { hover = h } }
        .help(anchor.title)
        .accessibilityLabel(anchor.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Gewählt: kleine Pille – hell Obsidian wie die echte, dunkel Platin (sonst verschwindet sie im Grund).
    /// Sonst ein leiser Umriss als Landeplatz.
    @ViewBuilder private var marker: some View {
        if selected {
            Capsule().fill(scheme == .dark ? DS.platinum : DS.pillGlass).frame(width: 34, height: 10)
                .overlay(Capsule().strokeBorder(DS.pillRim, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                .overlay(Capsule().inset(by: -3).strokeBorder(Color.accentColor, lineWidth: 1.5).opacity(focused ? 1 : 0))
        } else if hover {
            Capsule().fill(Color.primary.opacity(0.22)).frame(width: 34, height: 10)
        } else {
            Capsule().strokeBorder(DS.detail, lineWidth: 1).frame(width: 22, height: 8)
                .frame(width: 34, height: 10)
        }
    }
}

/// „Bildschirm“: immer aktiver Bildschirm oder ein fester (live mit Ziehen auf einen anderen Bildschirm).
struct ScreenMenu: View {
    @Binding var selection: String
    @State private var names: [String] = ScreenMenu.connected()

    static func connected() -> [String] {
        var seen = Set<String>()
        return NSScreen.screens.map(\.localizedName).filter { seen.insert($0).inserted }
    }
    /// gemerkter Bildschirm ist gerade abgesteckt
    static func isMissing(_ selection: String) -> Bool { !selection.isEmpty && !connected().contains(selection) }

    var body: some View {
        Picker("Bildschirm", selection: $selection) {
            Text("Immer aktiver Bildschirm").tag("")
            if !names.isEmpty { Divider() }
            ForEach(names, id: \.self) { Text($0).tag($0) }
            if !selection.isEmpty, !names.contains(selection) {
                Text("\(selection) (nicht angeschlossen)").tag(selection)
            }
        }
        .labelsHidden()
        .fixedSize()
        .help("Bildschirm der Aufnahme-Anzeige")
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            names = Self.connected()
        }
    }
}

extension EnvironmentValues {
    /// Offscreen-Render: Trefferflächen eingefärbt zeigen
    @Entry var showHitboxes = false
    /// Ansicht steht im ⌘,-Einstellungsfenster (Titel in der Fensterleiste statt im Inhalt)
    @Entry var inSettingsWindow = false
}

/// Schalter-Zeile, bei der die ganze Zeile klickt (nicht nur der kleine Schalter rechts).
struct ToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool
    @State private var hover = false
    @Environment(\.showHitboxes) private var showHitboxes

    var body: some View {
        Button {
            withAnimation(DS.Motion.respecting(DS.Motion.snappy)) { isOn.toggle() }
        } label: {
            HStack(alignment: .center, spacing: 16) {
                TellRowLabel(title: title, subtitle: subtitle)
                Spacer(minLength: 8)
                TellSwitch(isOn: isOn)
            }
            .modifier(TellRowLayout())
            .background(showHitboxes ? Color.accentColor.opacity(0.20) : (hover ? DS.rowHover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(DS.Motion.respecting(.easeOut(duration: 0.12))) { hover = h } }
        // Für VoiceOver und Sprachsteuerung ein echter Schalter: `.accessibilityElement(children: .ignore)` nähme dem Knopf
        // seine Aktion, eine eigene Aktion machte aus dem Schalter eine Taste
        .accessibilityRepresentation { Toggle(title, isOn: $isOn).accessibilityHint(subtitle ?? "") }
    }
}

/// Umbrechende Reihe (Chips): füllt die Breite, bricht in die nächste Zeile um.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let a = arrange(width: proposal.width ?? .infinity, subviews)
        return CGSize(width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? a.width, height: a.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let a = arrange(width: bounds.width, subviews)
        for (i, pt) in a.points.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + pt.x, y: bounds.minY + pt.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, _ subviews: Subviews) -> (points: [CGPoint], width: CGFloat, height: CGFloat) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let size = v.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (points, widest, y + rowHeight)
    }
}

/// Taktiler Chip mit × (Begriffe, ausgeschlossene Apps). Das × hat eine 24 × 26 pt große Trefferfläche.
/// Fester Eintrag mit Schloss: gehört immer dazu
struct LockedChip: View {
    let title: String

    var body: some View {
        HStack(spacing: DS.Clip.tight) {
            Image(systemName: "lock.fill").font(DS.Clip.smallGlyph).foregroundStyle(DS.detail)
            Text(title).font(DS.Typo.rowSubtitle)
        }
        .padding(.horizontal, DS.Clip.rowGap)
        .frame(height: DS.Clip.iconButtonSize - 2)
        .background(Capsule().fill(DS.inset))
        .overlay(Capsule().strokeBorder(DS.hairline, lineWidth: DS.Clip.hair))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), immer geschützt")
        .accessibilityAddTraits(.isStaticText)
    }
}

struct RemovableChip: View {
    let title: String
    var help: String? = nil
    let removeLabel: String
    let onRemove: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 0) {
            Text(title).font(DS.Typo.pageSubtitle).lineLimit(1).truncationMode(.middle)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(DS.Typo.removeGlyph)
                    .foregroundStyle(hover ? Color.primary.opacity(0.8) : DS.detail)
                    .frame(width: 24, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .help(removeLabel)
            .accessibilityLabel(removeLabel)
        }
        .padding(.leading, 10)
        .frame(height: 26)
        .background(Capsule().fill(DS.inset))
        .overlay(Capsule().strokeBorder(DS.hairline, lineWidth: 1))
        .help(help ?? title)
    }
}

/// Symbolknopf mit 28×28-pt-Trefferfläche und dezenter Hover-Fläche (Kopieren, Korrigieren, Entfernen).
struct IconButton: View {
    let systemImage: String
    let label: String
    var help: String?
    var tint: Color = .secondary
    let action: () -> Void
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(DS.Typo.rowTitle)
                .foregroundStyle(hover ? Color.primary.opacity(0.85) : tint)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(hover ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(DS.Motion.respecting(.easeOut(duration: 0.1))) { hover = h } }
        .help(help ?? label)
        .accessibilityLabel(label)
    }
}

/// „Beim Anmelden starten“ über SMAppService (Status live, Fehler klar).
struct LaunchAtLoginRow: View {
    let surface: SettingsSurface
    private var status: SMAppService.Status? { surface.login }
    @State private var error: String?

    var body: some View {
        ToggleRow(title: "Beim Anmelden starten",
                  subtitle: status == .requiresApproval ? "Wartet auf Freigabe in den Anmeldeobjekten." : error,
                  isOn: Binding(get: { status == .enabled || status == .requiresApproval }, set: set))
        .disabled(status == nil)
        if status == .requiresApproval {
            TellDivider()
            TellRow(title: "Anmeldeobjekte") {
                Button("Öffnen") { SMAppService.openSystemSettingsLoginItems() }
                    .buttonStyle(TellSecondaryButtonStyle())
            }
        }
    }

    private func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            error = nil
        } catch {
            self.error = "Ging nicht: \(error.localizedDescription)"
        }
        surface.refreshLogin()
    }
}

struct RemoveButton: View {
    var label: String
    var action: () -> Void
    var body: some View {
        IconButton(systemImage: "xmark.circle.fill", label: label, tint: DS.detail, action: action)
            .padding(.vertical, -4)   // Zeilenhöhe bleibt, Trefferfläche bleibt 28 pt
            .padding(.trailing, -6)
    }
}
