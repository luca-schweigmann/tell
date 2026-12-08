import AppKit
import SwiftUI
import TellClips
import TellCore

// MARK: - Verlauf (T10: dichte Liste wie Raycast Clipboard History und Things)

/// Ruhiger Filter im Verlauf-Kopf (U4): sichtbar sobald Clips da sind, damit Clips den Diktat-Strom nicht überlagern.
enum HistoryFilter: String, CaseIterable, Identifiable {
    case all, dictations, clips
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "Alle"
        case .dictations: "Diktate"
        case .clips: "Clips"
        }
    }
}

/// Verlauf: Tageskopf, darunter rahmenlose Zeilen (App-Icon, Text in höchstens 2 Zeilen, Uhrzeit).
/// Gesucht wird über ⌘K, nicht im Kopf. Banner nur bei fehlenden Rechten oder Rückfall-Mikrofon.
struct HistoryPane: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings
    @State private var items: [HistoryItem] = []
    @State private var unavailable = false
    @State private var loaded = false
    @State private var loadTask: Task<Void, Never>?
    @State private var flash: Int?
    @State private var clips: [ClipPackage] = []
    @State private var expandedClip: UUID?

    /// so viele Diktate lädt die Liste (neueste zuerst)
    static let limit = 400

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: MainSection.history.title) {
                HStack(spacing: DS.Clip.gap) {
                    if !clips.isEmpty || state.historyFilter != .all {
                        Picker("Verlauf filtern", selection: $state.historyFilter) {
                            ForEach(HistoryFilter.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Verlauf filtern")
                    }
                    HistoryMoreMenu(state: state)
                }
            }
            banners
            content
            invitation
        }
        .task { reload(); reloadClips() }
        .onChange(of: state.historyRevision) { _, _ in reload() }
        .onChange(of: state.clipsRevision) { _, _ in reloadClips() }
    }

    @ViewBuilder private var banners: some View {
        let showPerm = state.needsPermission
        let showMic = state.inputFellBack
        if showPerm || showMic {
            VStack(spacing: 8) {
                if showPerm {
                    AttentionBanner(text: permissionText, button: "Berechtigungen …") { state.onShowPermissions() }
                }
                if showMic {
                    AttentionBanner(text: "\(settings.inputDeviceName.isEmpty ? "Dein Mikrofon" : settings.inputDeviceName) fehlt, \(state.inputInUse ?? "der Systemstandard") springt ein.")
                }
            }
            .frame(maxWidth: DS.contentMaxWidth)
            .padding(.horizontal, DS.pageHorizontal)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity)
        }
    }

    /// D-013: verdiente Einladung (nur lokal berechnet), ruhig unter der Liste angeheftet, genau einmal
    private var invite: EarnedInvitation.Offer? {
        if let minutes = state.previewEarnedInviteMinutes { return EarnedInvitation.Offer(minutes: minutes, period: .week) }
        guard state.previewHistory == nil, loaded, !items.isEmpty else { return nil }
        return EarnedInvitation.evaluate(items: items, firstUse: settings.firstUseTimestamp, dismissed: settings.earnedInviteDismissed)
    }

    @ViewBuilder private var invitation: some View {
        if let offer = invite {
            let preview = state.previewEarnedInviteMinutes != nil
            EarnedInvitationCard(offer: offer,
                                 onShow: { if !preview { answer { EarnedInvitation.accept(settings) } } },
                                 onDismiss: { if !preview { answer { EarnedInvitation.decline(settings) } } })
                .frame(maxWidth: DS.contentMaxWidth)
                .padding(.horizontal, DS.pageHorizontal)
                .padding(.bottom, DS.pageHorizontal - DS.rowInset)
                .frame(maxWidth: .infinity)
                .transition(.opacity)
        }
    }

    private func answer(_ action: () -> Void) {
        withAnimation(DS.Motion.respecting(DS.Motion.gentle)) { action() }
    }

    private var permissionText: String {
        if state.micAuthorized == false { return "Tell darf das Mikrofon nicht benutzen." }
        if !state.hotkeyActive { return "Deine Diktier-Taste ist aus: Bedienungshilfen fehlen." }
        return "Ohne Bedienungshilfen kann Tell Text nicht direkt einfügen."
    }

    @ViewBuilder private var content: some View {
        if let preview = state.previewHistory {
            list(preview)
        } else if unavailable && items.isEmpty && clips.isEmpty {
            ContentUnavailableView {
                Label("Verlauf lädt …", systemImage: "clock")
            } description: {
                Text("Der Dienst startet gerade. Deine Diktate sind sicher gespeichert.")
            }
            .frame(maxHeight: .infinity)
        } else if items.isEmpty && clips.isEmpty && loaded {
            ContentUnavailableView {
                Label("Noch keine Diktate", systemImage: "waveform")
            } description: {
                Text("Drück \(settings.triggers.primary.trigger.title) und sprich. Der Text landet am Cursor.")
            }
            .frame(maxHeight: .infinity)
        } else {
            list(items)
        }
    }

    private func list(_ items: [HistoryItem]) -> some View {
        let shownItems = state.historyFilter == .clips ? [] : items
        let shownClips = state.historyFilter == .dictations ? [] : clips
        let days = HistoryTimelineDay.days(items: shownItems, clips: shownClips)
        return Group {
            if days.isEmpty {
                ContentUnavailableView {
                    Label(state.historyFilter == .clips ? "Noch keine Clips" : "Noch keine Diktate",
                          systemImage: state.historyFilter == .clips ? "video" : "waveform")
                } description: {
                    Text(state.historyFilter == .clips
                         ? "Wechsle in der App-Shot-Pille auf Video oder drück V."
                         : "Drück \(settings.triggers.primary.trigger.title) und sprich. Der Text landet am Cursor.")
                }
                .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                                Text(day.title)
                                    .font(DS.Typo.dayHeader)
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 8)
                                    .padding(.top, index == 0 ? 0 : 14)
                                    .padding(.bottom, 3)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(day.entries) { entry in
                                    switch entry {
                                    case .dictation(let item):
                                        HistoryRow(item: item, state: state, highlighted: flash == item.id)
                                            .id(item.id)
                                    case .clip(let clip):
                                        ClipRow(clip: clip, expanded: expandedClip == clip.id,
                                                onToggle: { toggleClip(clip.id) }, onChanged: reloadClips)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: DS.contentMaxWidth)
                        .padding(.horizontal, DS.pageHorizontal - 8)
                        .padding(.top, 2)
                        .padding(.bottom, 24)
                        .frame(maxWidth: .infinity)
                    }
                    .onAppear { reveal(state.historyHighlight, proxy) }
                    .onChange(of: state.historyHighlight) { _, id in reveal(id, proxy) }
                }
            }
        }
    }

    /// Sprung aus der Suche: Eintrag mittig zeigen und kurz hinterlegen
    private func reveal(_ id: Int?, _ proxy: ScrollViewProxy) {
        guard let id else { return }
        if state.historyFilter == .clips { state.historyFilter = .all }
        proxy.scrollTo(id, anchor: .center)
        flash = id
        state.historyHighlight = nil
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            if flash == id { withAnimation(DS.Motion.respecting(.easeOut(duration: 0.25))) { flash = nil } }
        }
    }

    /// Clips liegen lokal als Pakete (TellHome/Clips), unabhängig vom Diktat-Dienst
    private func reloadClips() {
        if let preview = state.previewClips { clips = preview; expandedClip = state.previewExpandedClip; return }
        guard state.previewHistory == nil else { clips = []; return }
        clips = ClipStore.standard.list()
    }

    private func toggleClip(_ id: UUID) {
        withAnimation(DS.Motion.respecting(DS.Clip.bubbleMotion)) { expandedClip = expandedClip == id ? nil : id }
    }

    private func reload() {
        guard state.previewHistory == nil else { return }
        loadTask?.cancel()
        loadTask = Task {
            let limit = Self.limit
            let rows = await Task.detached(priority: .userInitiated) { DictationHistory.shared.search(limit: limit) }.value
            guard !Task.isCancelled else { return }
            items = rows.map(HistoryItem.init); unavailable = false; loaded = true
        }
    }
}

/// Diktate nach Kalendertagen: `Heute`, `Gestern`, dann das Datum (neueste zuerst, Reihenfolge der Quelle bleibt).
struct HistoryDay: Identifiable, Equatable {
    var id: String
    var title: String
    var items: [HistoryItem]

    static func group(_ items: [HistoryItem], now: Date = Date(), calendar: Calendar = .current) -> [HistoryDay] {
        var days: [HistoryDay] = []
        for item in items {
            let key: String, title: String
            if let ts = item.ts {
                let d = Date(timeIntervalSince1970: ts)
                let start = calendar.startOfDay(for: d)
                key = "\(Int(start.timeIntervalSince1970))"
                title = Self.title(for: d, now: now, calendar: calendar)
            } else {
                key = "ohne-zeit"; title = "Früher"
            }
            if let i = days.firstIndex(where: { $0.id == key }) { days[i].items.append(item) }
            else { days.append(HistoryDay(id: key, title: title, items: [item])) }
        }
        return days
    }

    static func title(for d: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(d, inSameDayAs: now) { return "Heute" }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(d, inSameDayAs: y) { return "Gestern" }
        let sameYear = calendar.component(.year, from: d) == calendar.component(.year, from: now)
        let style = Date.FormatStyle(calendar: calendar).weekday(.wide).day().month(.wide)
        return sameYear ? d.formatted(style) : d.formatted(style.year())
    }
}

/// Eine Verlaufszeile ohne Karte: echtes 16-pt-Icon der Ziel-App, Text höchstens 2 Zeilen (Klick zeigt alles),
/// rechts die Uhrzeit. Beim Überfahren stehen dort Kopieren und Korrigieren.
struct HistoryRow: View {
    let item: HistoryItem
    @ObservedObject var state: AppState
    var highlighted = false
    @State private var hover = false
    @State private var expanded = false
    @State private var correcting = false
    @State private var draft = ""
    @State private var learnedText: String?
    @State private var sending = false
    @State private var copied = false

    private var text: String { item.corrected ?? item.text ?? "" }
    /// Korrigieren lernt ins Glossar (nicht in Render-Beispieldaten)
    private var canCorrect: Bool { state.previewHistory == nil }
    /// Aktionen bleiben sichtbar, solange die Korrektur offen ist oder „Kopiert“ bestätigt
    private var showsActions: Bool { hover || correcting || copied }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                AppIconView(bundleID: item.app)
                    .padding(.top, 1)
                    .help(AppNames.name(for: item.app) ?? "Unbekannte App")
                Text(text.isEmpty ? "–" : text)
                    .font(DS.Typo.historyText)
                    .lineSpacing(1.5)
                    .lineLimit(expanded ? nil : 2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ZStack(alignment: .topTrailing) {
                    Text(Self.time(item))
                        .font(DS.Typo.rowSubtitle)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.top, 1.5)
                        .opacity(showsActions ? 0 : 1)
                    actions
                        .opacity(showsActions ? 1 : 0)
                        .allowsHitTesting(showsActions)
                }
                .frame(minWidth: 44, alignment: .topTrailing)
            }
            if let learnedText {
                Text(learnedText).font(DS.Typo.rowSubtitle).foregroundStyle(.secondary).lineLimit(1)
                    .padding(.leading, 26)
            }
            if correcting { editor.padding(.leading, 26) }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(highlighted ? DS.sidebarSelection : (hover ? DS.rowHover : Color.clear)))
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
        .onHover { hover = $0 }
        .contextMenu {
            Button("Kopieren", action: copy)
            if canCorrect { Button("Korrigieren …") { startCorrecting() } }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Kopieren", copy)
        .accessibilityAction(named: "Korrigieren") { if canCorrect { startCorrecting() } }
    }

    private var actions: some View {
        HStack(spacing: 0) {
            if canCorrect {
                IconButton(systemImage: "pencil", label: "Korrigieren", help: "Korrigieren, Tell lernt daraus", action: startCorrecting)
            }
            IconButton(systemImage: copied ? "checkmark" : "doc.on.doc", label: copied ? "Kopiert" : "Kopieren",
                       help: "Kopieren", action: copy)
        }
        .padding(.vertical, -6)
        .padding(.trailing, -6)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Richtiger Text", text: $draft, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...6)
            HStack {
                Spacer()
                Button("Abbrechen") { correcting = false }
                Button(sending ? "Speichere …" : "Übernehmen") { send() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
    }

    /// Uhrzeit der Zeile (der Tag steht im Kopf darüber)
    static func time(_ item: HistoryItem) -> String {
        guard let ts = item.ts else { return "" }
        return Date(timeIntervalSince1970: ts).formatted(date: .omitted, time: .shortened)
    }

    /// Zeitpunkt mit Tag, z. B. „14:32“, „Gestern, 14:32“, „23. Nov., 14:32“ (Suche, Meetings)
    static func when(_ d: Date) -> String {
        let time = d.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(d) { return time }
        if Calendar.current.isDateInYesterday(d) { return "Gestern, \(time)" }
        return "\(d.formatted(.dateTime.day().month(.abbreviated))), \(time)"
    }

    private func startCorrecting() {
        draft = text
        correcting.toggle()
    }

    private func copy() {
        let pb = NSPasteboard.general
        pb.clearContents(); pb.setString(text, forType: .string)
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
    }

    private func send() {
        sending = true
        let t = draft
        Task {
            defer { sending = false }
            let item = item
            let l = LocalGlossaryStore.shared.learnCorrection(raw: item.raw ?? item.text ?? "", polished: item.text ?? "",
                                                              corrected: t, mode: item.mode ?? "default", app: item.app)
            guard DictationHistory.shared.setCorrected(id: item.id, corrected: t) else {
                learnedText = "Gerade nicht gespeichert. Verlauf nicht beschreibbar."
                return
            }
            learnedText = l.isEmpty ? "Gespeichert" : "Gelernt: " + l.map { "\($0.heard) → \($0.canonical)" }.joined(separator: ", ")
            correcting = false
            if !l.isEmpty { state.onGlossaryChanged() }
            state.historyRevision += 1
        }
    }
}

/// Kopf-Menü `…` im Verlauf: letztes Diktat einfügen und gesicherte Aufnahmen erneut umwandeln (statt zwei
/// unbeschrifteter Symbole).
struct HistoryMoreMenu: View {
    @ObservedObject var state: AppState

    var body: some View {
        MoreMenuButton(help: "Einfügen und gesicherte Aufnahmen") {
            var items: [MoreMenuButton.Item] = [
                .init(title: "Letztes Diktat einfügen (⌃⌥V)") { state.onRepaste() },
                .separator,
                .init(title: "Letzte Aufnahme erneut umwandeln", enabled: !state.recordings.isEmpty) { state.onRetranscribe(nil) },
            ]
            for section in RecordingsMenu.sections(state.recordings) {
                items.append(.header(section.title))
                items += section.items.map { r in .init(title: RecordingsMenu.title(r)) { state.onRetranscribe(r.url) } }
            }
            return items
        }
    }
}

/// `…` in Seitenköpfen: natives Symbol-Knöpfchen (28 × 28 pt) mit echtem `NSMenu`. VoiceOver hört „Weitere Aktionen“
/// (ein SwiftUI-`Menu` nur mit Symbol kommt bei den Bedienungshilfen ohne Namen an).
struct MoreMenuButton: NSViewRepresentable {
    struct Item {
        var title: String
        var enabled = true
        var checked = false
        var kind = Kind.action
        var action: () -> Void = {}
        enum Kind { case action, separator, header }
        static var separator: Item { Item(title: "", kind: .separator) }
        static func header(_ t: String) -> Item { Item(title: t, kind: .header) }
    }

    static let label = "Weitere Aktionen"
    var help: String
    var items: () -> [Item]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        let image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: Self.label)?.withSymbolConfiguration(config)
        let b = NSButton(image: image ?? NSImage(), target: context.coordinator, action: #selector(Coordinator.open(_:)))
        b.isBordered = false
        b.imagePosition = .imageOnly
        b.contentTintColor = .secondaryLabelColor
        b.setAccessibilityLabel(Self.label)
        b.toolTip = help
        b.widthAnchor.constraint(equalToConstant: 28).isActive = true
        b.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return b
    }

    func updateNSView(_ b: NSButton, context: Context) {
        context.coordinator.items = items
        b.toolTip = help
    }

    @MainActor
    final class Coordinator: NSObject {
        var items: () -> [Item] = { [] }
        private var actions: [() -> Void] = []

        @objc func open(_ sender: NSButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            actions = []
            for item in items() {
                switch item.kind {
                case .separator: menu.addItem(.separator())
                case .header: menu.addItem(.sectionHeader(title: item.title))
                case .action:
                    let m = NSMenuItem(title: item.title, action: #selector(run(_:)), keyEquivalent: "")
                    m.target = self
                    m.tag = actions.count
                    m.isEnabled = item.enabled
                    m.state = item.checked ? .on : .off
                    actions.append(item.action)
                    menu.addItem(m)
                }
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        }

        @objc private func run(_ sender: NSMenuItem) {
            guard actions.indices.contains(sender.tag) else { return }
            actions[sender.tag]()
        }
    }
}

/// Titel einer gesicherten Aufnahme im Menü (Uhrzeit, Dauer), auch im Menüleisten-Menü
enum RecordingsMenu {
    /// Nicht eingefügte zuerst und vollständig, getrennt von den zuletzt eingefügten
    static func sections(_ recs: [RecordingStore.Recording]) -> [(title: String, items: [RecordingStore.Recording])] {
        [("Nicht eingefügt", recs.filter { !$0.done }), ("Zuletzt eingefügt", recs.filter(\.done))].filter { !$0.items.isEmpty }
    }

    static func title(_ r: RecordingStore.Recording) -> String {
        let day = Calendar.current.isDateInToday(r.date) ? "" : r.date.formatted(.dateTime.day().month()) + ", "
        return "\(day)\(r.date.formatted(date: .omitted, time: .shortened)) (\(RecordingStore.duration(r.seconds)))"
    }
}

// MARK: - App-Namen und App-Icons (Bundle-ID, zwischengespeichert)

/// Bundle-ID → Anzeigename der App (zwischengespeichert)
@MainActor
enum AppNames {
    private static var cache: [String: String] = [:]
    static func name(for bundleID: String?) -> String? {
        guard let id = bundleID, !id.isEmpty else { return nil }
        if let n = cache[id] { return n }
        var n = id.split(separator: ".").last.map(String.init) ?? id
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            n = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        cache[id] = n
        return n
    }
}

/// Bundle-ID → echtes App-Icon (einmal je App geladen; fehlt die App, nil)
@MainActor
enum AppIcons {
    private static var cache: [String: NSImage?] = [:]
    static func icon(for bundleID: String?) -> NSImage? {
        guard let id = bundleID, !id.isEmpty else { return nil }
        if let hit = cache[id] { return hit }
        let img = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.path) }
        cache[id] = img
        return img
    }
}

/// 16-pt-Icon der Ziel-App, ohne bekannte App ein ruhiges Symbol
struct AppIconView: View {
    let bundleID: String?
    var size: CGFloat = 16

    var body: some View {
        Group {
            if let img = AppIcons.icon(for: bundleID) {
                Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .clipped()
            } else {
                Image(systemName: "app").font(.system(size: size * 0.8)).foregroundStyle(.tertiary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
