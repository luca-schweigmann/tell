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
    static let appShots: MainRoute = .settingsTab(.appShots)
    static let speech: MainRoute = .settingsTab(.speech)
    static let privacy: MainRoute = .settingsTab(.privacy)

    /// Pfad wie in `tell://verlauf`, `tell://meetings`, `tell://videos`, `tell://woerter`, `tell://einstellungen/datenschutz`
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
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    var body: some View {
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
        .overlay { CommandSearchHost(model: state.search) }
        .frame(minWidth: MainWindowController.minSize.width, minHeight: MainWindowController.minSize.height)
        .environment(\.showHitboxes, state.previewHitboxes)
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

/// ⌘-Kürzel nur, wenn eins gesetzt ist (⌘, gehört dem App-Menü)
private struct OptionalShortcut: ViewModifier {
    let key: KeyEquivalent?
    func body(content: Content) -> some View {
        if let key { content.keyboardShortcut(key, modifiers: .command) } else { content }
    }
}

// MARK: - Seitenrahmen

/// Seitenkopf: klarer Titel (20 pt), höchstens eine kurze Zeile darunter, Werkzeuge rechts.
struct PageHeader<Subtitle: View, Accessory: View>: View {
    let title: String
    @ViewBuilder var subtitle: Subtitle
    @ViewBuilder var accessory: Accessory

    var body: some View {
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
            ScrollView {
                VStack(alignment: .leading, spacing: 18) { content }
                    .frame(maxWidth: DS.contentMaxWidth, alignment: .leading)
                    .padding(.horizontal, DS.pageHorizontal)
                    .padding(.top, inSettingsWindow ? 20 : 2)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity)
            }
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


// MARK: - Einstellungen › Allgemein

struct GeneralPane: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    var body: some View {
        TellPage(title: SettingsTab.general.title) {
            TriggerSettingsSection(state: state, settings: settings)

            TellSection(title: "Mikrofon") {
                // „Aktiv: …“ nur, wenn der Picker das benutzte Mikrofon nicht schon zeigt (Systemstandard oder Rückfall)
                TellRow(title: "Eingang", subtitle: Self.micSubtitle(followsSystem: settings.inputDeviceUID.isEmpty,
                                                                      fellBack: state.inputFellBack, active: state.micText),
                        subtitleColor: state.inputFellBack ? DS.warning : DS.detail) {
                    Picker("Eingang", selection: $settings.inputDeviceUID) {
                        Text("Systemstandard").tag("")
                        ForEach(state.inputDevices) { d in
                            Text(d.name).tag(d.uid)
                        }
                        if !settings.inputDeviceUID.isEmpty, !state.inputDevices.contains(where: { $0.uid == settings.inputDeviceUID }) {
                            Text("\(settings.inputDeviceName.isEmpty ? "Gewähltes Mikrofon" : settings.inputDeviceName) (nicht angeschlossen)")
                                .tag(settings.inputDeviceUID)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 250)
                    .help(state.micText)
                }
                if settings.inputDeviceUID.isEmpty {
                    TellDivider()
                    ToggleRow(title: "AirPods-Ton schützen", subtitle: "Internes oder USB-Mikrofon statt Bluetooth.",
                              isOn: $settings.avoidBluetoothMic)
                }
                TellDivider()
                MicLevelRow(meter: state.micMeter, bluetooth: selectedIsBluetooth) { state.onMicTest() }
            }

            TellSection(title: "Start & Rückmeldung") {
                LaunchAtLoginRow()
                TellDivider()
                ToggleRow(title: "In Menüleiste zeigen",
                          subtitle: settings.showMenuBarIcon ? nil : "Tell öffnest du dann über Spotlight.",
                          isOn: $settings.showMenuBarIcon)
                TellDivider()
                ToggleRow(title: "Bestätigungstöne", subtitle: "Kurzer Klang bei Start, Stopp und Einfügen.",
                          isOn: $settings.soundEffects)
                if settings.soundEffects {
                    TellDivider()
                    TellRow(title: "Klang") {
                        Picker("Klang", selection: $settings.soundTheme) {
                            ForEach(SoundTheme.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
            .onChange(of: settings.soundTheme) { _, theme in TellSounds.shared.preview(theme, settings: settings) }
        }
    }

    /// Unterzeile des Eingangs: nur bei Systemstandard oder Rückfall, sonst steht das Mikrofon schon im Picker
    static func micSubtitle(followsSystem: Bool, fellBack: Bool, active: String) -> String? {
        followsSystem || fellBack ? "Aktiv: \(active)" : nil
    }

    private var selectedIsBluetooth: Bool {
        if let d = state.inputDevices.first(where: { $0.uid == settings.inputDeviceUID }) { return d.bluetooth }
        return state.inputDevices.first { $0.name == state.inputInUse }?.bluetooth ?? false
    }
}

// MARK: - Einstellungen › Aufnahme & Pille

struct AppShotsPane: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    var body: some View {
        TellPage(title: SettingsTab.appShots.title) {
            TellSection(title: "Aufnahme-Pille") {
                HStack(alignment: .center, spacing: DS.cardGap) {
                    VStack(alignment: .leading, spacing: DS.Clip.rowGap + DS.Clip.tight) {
                        TellRowLabel(title: "Position", subtitle: settings.hudAnchor.title)
                        HStack(spacing: DS.Clip.gap) {
                            ScreenMenu(selection: $settings.hudScreenName)
                                .onChange(of: settings.hudScreenName) { _, _ in state.onPreviewHUD() }
                            Button("Testen") { state.onPreviewHUD() }
                                .buttonStyle(TellSecondaryButtonStyle())
                        }
                        if ScreenMenu.isMissing(settings.hudScreenName) {
                            Text("Bildschirm nicht angeschlossen, bis dahin der aktive.")
                                .font(DS.Typo.rowSubtitle).foregroundStyle(DS.warning)
                        }
                    }
                    Spacer(minLength: DS.Clip.gap)
                    AnchorPicker(selection: $settings.hudAnchor) { state.onPreviewHUD() }
                }
                .padding(.horizontal, DS.rowInset)
                .padding(.vertical, DS.Clip.section)
            }

            AppShotSettingsSection(state: state, settings: settings)

            TellSection(title: "Videos") {
                TriggerRecorder(label: "Video-Taste", trigger: settings.triggers.video, state: state,
                                onRecord: { TriggerAssign.assign($0, role: .video, settings: settings) },
                                onClear: { settings.triggers.video = nil })
                TellDivider()
                TellRow(title: "Standard-Schutz", subtitle: settings.clipsDefaultProfile.lockSummary) {
                    Picker("Video-Schutz", selection: $settings.clipsDefaultProfile) {
                        ForEach(MeetingPrivacyProfile.publicCases(including: settings.clipsDefaultProfile), id: \.self) { p in
                            Text(p.unifiedTitle).tag(p)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                TellDivider()
                ToggleRow(title: "Auto-Zoom", subtitle: "Zoomt beim Teilen sanft auf Mausklicks.",
                          isOn: $settings.clipsDefaultAutoZoom)
            }

            TellSection(title: "Meetings") {
                TellRow(title: "Standard-Schutz", subtitle: settings.meetingsDefaultProfile.lockSummary) {
                    Picker("Meetings-Schutz", selection: $settings.meetingsDefaultProfile) {
                        ForEach(MeetingPrivacyProfile.publicCases(including: settings.meetingsDefaultProfile), id: \.self) { p in
                            Text(p.unifiedTitle).tag(p)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }

            TellSection(title: "Experimente") {
                ToggleRow(title: "Pfeil ins Textfeld",
                          subtitle: DS.reducedMotion ? "Pausiert, solange „Bewegung reduzieren“ an ist."
                              : "Nach dem Diktat schießt der Pfeil dorthin, wo dein Text erscheint.",
                          isOn: $settings.arrowShot)
                    .onChange(of: settings.arrowShot) { _, on in if on { state.onPreviewArrow() } }
            }
        }
    }
}

// MARK: - Einstellungen › Sprache

struct SpeechPane: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    private var engines: [PolishEngine] { PolishEngine.allCases }
    private var needsApple: Bool { settings.polishEngine == .appleIntelligence && !state.appleIntelligenceAvailable }

    /// Zustand von Apple Intelligence als reiner Text
    static func appleLine(available: Bool, status: String) -> String {
        if available { return "Verfügbar" }
        return status.prefix(1).uppercased() + status.dropFirst()
    }

    /// Spracherkennung als reiner Text
    static func recognitionLine(ready: Bool, fallback: String) -> String {
        ready ? "Bereit" : fallback.prefix(1).uppercased() + fallback.dropFirst()
    }

    var body: some View {
        TellPage(title: SettingsTab.speech.title) {
            TellSection(title: "Erkennung") {
                TellRow(title: "Spracherkennung", subtitle: state.statusNote ?? "Lokal auf diesem Mac",
                        subtitleColor: state.statusNote == nil ? DS.detail : DS.warning) {
                    Text(Self.recognitionLine(ready: state.sttReady, fallback: state.recognitionText))
                        .font(DS.Typo.rowTitle)
                        .foregroundStyle(state.statusIsHealthy ? DS.detail : DS.warning)
                }
                TellDivider()
                CohereRows(state: state, settings: settings)
                // Wirkt nur bei Parakeet: bei Cohere keinen Schalter zeigen, der nichts tut
                if settings.asrEngine == .parakeet {
                    TellDivider()
                    ToggleRow(title: "Eigene Wörter genauer erkennen",
                              subtitle: state.ctcDownloadProgress.map { "Zusatzmodell lädt, \(AppState.percent($0))" }
                                  ?? "Nutzt dein Wörterbuch direkt beim Erkennen.",
                              isOn: $settings.vocabularyBoost)
                }
            }

            TellSection(title: "Text-Politur") {
                TellRow(title: "Politur", subtitle: settings.polishEngine.helper) {
                    Picker("Politur", selection: $settings.polishEngine) {
                        ForEach(engines) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                TellDivider()
                TellRow(title: "Apple Intelligence",
                        subtitle: needsApple ? "Bis dahin poliert Tell auf dem schnellen Weg." : nil) {
                    Text(Self.appleLine(available: state.appleIntelligenceAvailable, status: state.appleIntelligenceStatus))
                        .font(DS.Typo.rowTitle)
                        .foregroundStyle(needsApple ? DS.warning : DS.detail)
                }
            }

            TellSection(title: "Verstehen") {
                ToggleRow(title: "Seitenkontext nutzen", subtitle: "Nie in Passwortfeldern.", isOn: $settings.contextEnabled)
                TellDivider()
                ToggleRow(title: "Still aus Korrekturen lernen", subtitle: "Nachgebessertes landet im Wörterbuch.",
                          isOn: $settings.autoLearn)
            }
        }
    }
}

/// Wahl der Erkennung. Ohne Cohere-Modell steht hier der 1-Klick-Download, mit Cohere Schreibweise und Sprache.
struct CohereRows: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    private var selected: Bool { settings.asrEngine == .cohereNano }

    static func engineLine(selected: ASREngine, installed: Bool, active: String?, failed: Bool, last: String?) -> String {
        if selected == .parakeet {
            return active == LocalSTT.parakeetName ? "Parakeet ist bereit." : "Parakeet ist noch nicht bereit."
        }
        if active == LocalSTT.parakeetName {
            if !installed { return "Cohere fehlt. Parakeet übernimmt." }
            return failed ? "Cohere ist nicht bereit. Parakeet übernimmt." : "Parakeet ist bereit, bis Cohere geladen ist."
        }
        guard let active else {
            if failed { return "Cohere ist nicht bereit. Kein Modell bereit." }
            return installed ? "Cohere ist noch nicht bereit." : "Cohere fehlt. Kein Modell bereit."
        }
        let ready = active == CohereBackend.metal.statusName ? "Cohere ist bereit (Metal)." : "Cohere ist bereit (Core ML)."
        return last == LocalSTT.parakeetName ? ready + " Letztes Diktat mit Parakeet." : ready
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
                subtitleColor: selected && state.cohereBackend == nil ? .primary : DS.detail) {
            Picker("Modell", selection: $settings.asrEngine) {
                ForEach(ASREngine.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
        if !state.cohereInstalled {
            TellDivider()
            TellRow(title: "Cohere 2.0 Nano laden", subtitle: downloadLine,
                    subtitleColor: state.cohereDownloadError == nil ? DS.detail : DS.warning) {
                if state.cohereDownloadProgress == nil {
                    Button("Laden und verwenden") { state.onDownloadCohere() }
                } else {
                    Button("Abbrechen") { state.onCancelCohereDownload() }
                }
            }
        } else if selected {
            TellDivider()
            TellRow(title: "Schreibweise", subtitle: settings.cohereMode == .clean ? "Ohne Füllwörter und Wiederholungen." : "Wie gesprochen.") {
                Picker("Schreibweise", selection: $settings.cohereMode) {
                    ForEach(CohereTranscriptMode.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            TellDivider()
            TellRow(title: "Sprache") {
                Picker("Sprache", selection: $settings.cohereLanguage) {
                    ForEach(CohereLanguage.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }
}

// MARK: - Einstellungen › Datenschutz & Geräte

/// Anzeigenamen der ausgeschlossenen Apps: bekannte Passwort-Manager fest, sonst der Name der installierten App.
@MainActor
enum ExcludedApps {
    static let known = ["com.1password.1password": "1Password", "com.apple.passwords": "Passwörter",
                        "com.bitwarden.desktop": "Bitwarden", "org.keepassxc.keepassxc": "KeePassXC"]

    static func name(for bundleID: String) -> String {
        if let n = known[bundleID.lowercased()] { return n }
        if NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil, let n = AppNames.name(for: bundleID) { return n }
        return bundleID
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
    static func pick() -> [String] {
        let panel = NSOpenPanel()
        panel.title = "App ausschließen"
        panel.prompt = "Ausschließen"
        panel.message = "In diesen Apps läuft jedes Diktat streng lokal ohne Verlauf."
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
    }
}

struct PrivacyPane: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings
    @State private var showExcludedSheet = false
    @State private var showLabelsSheet = false

    /// Im öffentlichen Build sucht Sparkle nach Updates – das ist die einzige Verbindung nach dem Modell-Download.
    static func offlineDetail(updates: Bool) -> String {
        "Nach dem Modell-Download 0 ausgehende Verbindungen beim Diktieren (prüfbar mit lsof oder Little Snitch)."
            + (updates ? " Nur die Update-Suche geht ins Netz." : "")
    }

    private var restoreClipboard: Binding<Bool> {
        Binding(get: { !settings.keepInClipboard }, set: { settings.keepInClipboard = !$0 })
    }

    private var permissionLine: String {
        if state.micAuthorized == false { return "Mikrofon nicht erlaubt" }
        if !state.hotkeyActive || !state.accessibility { return "Bedienungshilfen fehlen" }
        return "Mikrofon und Bedienungshilfen erlaubt"
    }

    private var excludedSummary: String {
        if settings.excludedApps.isEmpty { return "Keine Apps ausgeschlossen" }
        return settings.excludedApps.map(ExcludedApps.name(for:)).joined(separator: ", ")
    }

    private var localLabelsSummary: String {
        (MCPAccessSettings.builtinLabels + settings.customLocalLabels).joined(separator: ", ")
    }

    var body: some View {
        TellPage(title: SettingsTab.privacy.title) {
            TellSection(title: "Datenschutz") {
                DevicePrivacyRow(sync: state.deviceSync, meetings: state.meetings)
                TellDivider()
                TellRow(title: "Diktat-Schutz",
                        subtitle: settings.incognitoMode
                            ? "Inkognito speichert weder Verlauf noch Audio."
                            : "Verlauf auf diesem Mac. Agents brauchen deine Freigabe.") {
                    Picker("Diktat-Schutz", selection: $settings.incognitoMode) {
                        Text("Standard").tag(false)
                        Text("Inkognito").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                TellDivider()
                TellRow(title: "Ausgeschlossene Apps", subtitle: excludedSummary) {
                    Button("Bearbeiten …") { showExcludedSheet = true }
                        .buttonStyle(TellSecondaryButtonStyle())
                }
                TellDivider()
                TellRow(title: "Lokale Etiketten", subtitle: localLabelsSummary) {
                    Button("Verwalten …") { showLabelsSheet = true }
                        .buttonStyle(TellSecondaryButtonStyle())
                }
            }

            TellSection(title: "Einfügen") {
                ToggleRow(title: "Direkt einfügen", subtitle: "Ohne Zwischenablage, direkt ins Textfeld.", isOn: $settings.directAXInsert)
                TellDivider()
                ToggleRow(title: "Zwischenablage wiederherstellen", subtitle: "Stellt die vorige Zwischenablage nach dem Einfügen wieder her.",
                          isOn: restoreClipboard)
            }

            TellSection(title: "Geräte & Verbindungen") {
                DeviceSyncRow(sync: state.deviceSync) { state.deviceSyncPresented = true }
                    .disabled(state.deviceSync.deviceOnly)
                TellDivider()
                AgentAPIRow(state: state)
                TellDivider()
                MCPConfigRow()
                TellDivider()
                TellCLIRow(previewState: state.previewCLIState)
                TellDivider()
                AgentDictationsRow(settings: settings, previewOn: state.previewCLIState == nil ? nil : false)
            }

            WebhooksSection(service: WebhookService.shared)

            TellSection(title: "System") {
                TellRow(title: "Berechtigungen", subtitle: permissionLine,
                        subtitleColor: state.needsPermission ? DS.warning : DS.detail) {
                    Button("Prüfen …") { state.onShowPermissions() }
                        .buttonStyle(TellSecondaryButtonStyle())
                }
                if let updater = state.updater, updater.isAvailable {
                    TellDivider()
                    UpdateRow(updater: updater)
                }
            }

            AboutFooter(updates: state.updater?.isAvailable == true)
        }
        .sheet(isPresented: $state.deviceSyncPresented) {
            DeviceSyncSheet(sync: state.deviceSync) { state.deviceSyncPresented = false }
        }
        .sheet(isPresented: $showExcludedSheet) {
            ExcludedAppsSheet(settings: settings) { showExcludedSheet = false }
        }
        .sheet(isPresented: $showLabelsSheet) {
            LocalLabelsSheet(settings: settings) { showLabelsSheet = false }
        }
    }
}

/// Kompakte Sync-Zeile in „Datenschutz & Geräte“: öffnet das schlanke Sync-Sheet (ohne iCloud-Drive-Pflicht).
struct DeviceSyncRow: View {
    @ObservedObject var sync: DeviceSync
    var onManage: () -> Void
    private var failed: Bool { if case .failed = sync.phase { return true }; return false }

    var body: some View {
        TellRow(title: DeviceSyncSection.title, subtitle: sync.statusLine, subtitleColor: failed ? DS.warning : DS.detail) {
            Button(sync.isEnabled ? "Verwalten …" : "Einrichten …", action: onManage)
                .buttonStyle(TellSecondaryButtonStyle())
        }
    }
}

/// Kompaktes Sheet für ausgeschlossene Apps (entlastet „Datenschutz & Geräte“ von der Chip-Wand).
struct ExcludedAppsSheet: View {
    @ObservedObject var settings: Settings
    var onClose: () -> Void

    var body: some View {
        TellSheet(title: "Ausgeschlossene Apps",
                  subtitle: "Hier läuft jedes Diktat streng lokal, ohne Verlauf und Bildschirmkontext.", onClose: onClose) {
            TellCard {
                FlowLayout(spacing: DS.Clip.rowPadding) {
                    ForEach(settings.excludedApps, id: \.self) { id in
                        RemovableChip(title: ExcludedApps.name(for: id), help: id,
                                      removeLabel: "\(ExcludedApps.name(for: id)) nicht mehr ausschließen") {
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
        }
    }
}

/// Kompaktes Sheet für lokale Etiketten unter „Lokal“ (`POINT`, `Kunde` + eigene Namen).
struct LocalLabelsSheet: View {
    @ObservedObject var settings: Settings
    var onClose: () -> Void
    @State private var draft = ""

    var body: some View {
        TellSheet(title: "Lokale Etiketten",
                  subtitle: "Alle Etiketten unter Lokal bleiben ab Sekunde 1 auf diesem Mac, ohne Sync, Upload oder Agent.",
                  onClose: onClose) {
            TellCard {
                VStack(alignment: .leading, spacing: DS.Clip.section) {
                    FlowLayout(spacing: DS.Clip.rowPadding) {
                        ForEach(MCPAccessSettings.builtinLabels, id: \.self) { name in
                            HStack(spacing: DS.Clip.tight) {
                                Image(systemName: "lock.fill").font(DS.Clip.smallGlyph).foregroundStyle(DS.detail)
                                Text(name).font(DS.Typo.rowSubtitle)
                            }
                            .padding(.horizontal, DS.Clip.rowGap)
                            .frame(height: DS.Clip.iconButtonSize - 2)
                            .background(Capsule().fill(DS.inset))
                            .overlay(Capsule().strokeBorder(DS.hairline, lineWidth: DS.Clip.hair))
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
                        TextField("Neues Etikett, z. B. Praxis", text: $draft)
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
        TellRow(title: "Updates", subtitle: updater.checkStatus ?? AboutFooter.versionLine(info: Bundle.main.infoDictionary)) {
            VStack(alignment: .trailing) {
                Button(updater.checkTitle) { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates && updater.availableVersion == nil)
                if let title = updater.pendingAction { Button(title) { updater.showPendingUpdate() } }
            }
        }
    }
}

/// Eine ruhige Zeile am Ende von „Datenschutz“: Lizenzen + offline beim Diktieren (Details im Tooltip).
struct AboutFooter: View {
    var updates = false
    static let notice = "Parakeet TDT v3 (CC-BY-4.0), FluidAudio (Apache-2.0), Sparkle (MIT)"
    static let offline = "offline beim Diktieren"

    static func versionLine(info: [String: Any]?) -> String {
        guard let version = info?["CFBundleShortVersionString"] as? String else { return "Tell (Entwicklungs-Build)" }
        return "Tell \(version)" + ((info?["CFBundleVersion"] as? String).map { " (Build \($0))" } ?? "")
    }

    var body: some View {
        Text("\(Self.notice), \(Self.offline)")
            .font(DS.Typo.footnote)
            .foregroundStyle(DS.detail)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity)
            .help("\(Self.versionLine(info: Bundle.main.infoDictionary)). \(PrivacyPane.offlineDetail(updates: updates))")
    }
}

// MARK: - Bausteine

/// Live-Pegel + 4-s-Test des gewählten Mikrofons (öffnet das Mikrofon nur auf Klick).
struct MicLevelRow: View {
    @ObservedObject var meter: MicMeter
    var bluetooth: Bool
    var onTest: () -> Void

    var body: some View {
        TellRow(title: "Pegel", subtitle: bluetooth ? "Bluetooth wechselt beim Test kurz in den Telefonmodus." : nil) {
            HStack(spacing: 10) {
                LevelBar(level: meter.testing ? meter.level : 0)
                    .frame(width: 140, height: 5)
                    .opacity(meter.testing ? 1 : 0.6)
                Button(meter.testing ? "Stopp" : "Testen", action: onTest)
                    .buttonStyle(TellSecondaryButtonStyle())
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
        .help("Bildschirm der Pille")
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
            .padding(.horizontal, DS.rowInset)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: DS.rowMinHeight, alignment: .leading)
            .background(showHitboxes ? Color.accentColor.opacity(0.20) : (hover ? DS.rowHover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(DS.Motion.respecting(.easeOut(duration: 0.12))) { hover = h } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "Ein" : "Aus")
        .accessibilityHint(subtitle ?? "")
        .accessibilityAddTraits(.isToggle)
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

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(DS.Typo.rowTitle)
                .foregroundStyle(hover ? Color.primary.opacity(0.85) : tint)
                .contentTransition(.symbolEffect(.replace))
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
    @State private var status: SMAppService.Status = SMAppService.mainApp.status
    @State private var error: String?

    var body: some View {
        ToggleRow(title: "Beim Anmelden starten",
                  subtitle: status == .requiresApproval ? "Wartet auf Freigabe in den Anmeldeobjekten." : error,
                  isOn: Binding(get: { status == .enabled || status == .requiresApproval }, set: set))
        .onAppear { status = SMAppService.mainApp.status }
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
        status = SMAppService.mainApp.status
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
