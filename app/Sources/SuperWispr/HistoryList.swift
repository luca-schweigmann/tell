import AppKit
import SwiftUI
import TellCore
import TellMCP

// MARK: - Verlauf (T10: dichte Liste wie Raycast Clipboard History und Things)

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
    @State private var dropTargeted = false

    /// Was beim Loslassen passiert. nil = Tell nimmt die Dateien, sonst der Satz, warum nicht.
    static func dropRefusal(_ urls: [URL], busy: Bool) -> String? {
        guard !urls.isEmpty else { return FileTranscription.Failure.unsupported.localizedDescription }
        if busy { return "Eine Datei wird bereits verarbeitet." }
        let ok = urls.allSatisfy { $0.isFileURL && FileTranscription.extensions.contains($0.pathExtension.lowercased()) }
        return ok ? nil : FileTranscription.Failure.unsupported.localizedDescription
    }

    /// so viele Diktate lädt die Liste (neueste zuerst)
    static let limit = 400
    /// Ruhiger Leerzustand, gleiche Worte wie auf iOS.
    static let emptyCopy = "Dein erstes Diktat. Drücke deine Diktat-Taste und sprich. Jeder fertige Text bleibt hier griffbereit."

    var body: some View {
        VStack(spacing: 0) {
            if #available(macOS 26, *) {
                if state.dictating || !state.sttReady || (loaded && items.isEmpty && state.previewHistory == nil) {
                    status.padding(.horizontal, DS.pageHorizontal).padding(.bottom, DS.History.inset)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                PageHeader(title: MainSection.history.title, subtitle: { status }) {
                    HistoryMoreMenu(state: state)
                }
            }
            if state.previewHistory == nil { HistoryImport(state: state) }
            rescueCard
            banners
            content.overlay { if dropTargeted { dropHint } }
            invitation
        }
        .animation(DS.Motion.respecting(DS.Motion.fade), value: dropTargeted)
        .dropDestination(for: URL.self) { urls, _ in
            guard state.previewHistory == nil else { return false }
            if let refusal = Self.dropRefusal(urls, busy: HistoryAudio.shared.busy) {
                HistoryAudio.shared.problem = refusal
                return false
            }
            let model = MacProfiles.shared
            HistoryAudio.shared.transcribe(urls, profile: model.profiles.first { $0.id == model.selected }, state: state)
            return true
        } isTargeted: { dropTargeted = $0 && state.previewHistory == nil }
        .onDisappear { HistoryAudio.shared.stop() }
        .task { reload() }
        .onChange(of: state.historyRevision) { _, _ in reload() }
    }

    /// Ruhige Fläche beim Ziehen: gestrichelter Rand und ein Satz, was beim Loslassen passiert
    private var dropHint: some View {
        let shape = RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous)
        return shape.fill(Color.accentColor.opacity(0.06))
            .overlay(shape.strokeBorder(Color.accentColor.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
            .overlay {
                Label("Loslassen, um Audio oder Video zu transkribieren", systemImage: "waveform.badge.plus")
                    .font(DS.Typo.rowTitle)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(DS.popover, in: Capsule())
            }
            .padding(.horizontal, DS.History.inset)
            .allowsHitTesting(false)
            .transition(.opacity)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var status: some View {
        if !state.needsPermission && !state.inputFellBack {
            if state.dictating, let hud = HUDController.liveModel {
                HistoryRecordingStatus(hud: hud)
            } else {
                if state.sttReady {
                    Text(instruction)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Sprachmodell \(state.recognitionText)").lineLimit(1)
                }
            }
        }
    }

    private var instruction: String {
        let binding = settings.triggers.primary
        let key = binding.trigger == .rightOption ? "Rechte Optionstaste" : binding.trigger.title
        switch binding.mode {
        case .hold: return "\(key) zum Diktieren halten"
        case .toggle: return "\(key) zum Starten und Stoppen drücken"
        case .auto: return "\(key) zum Diktieren drücken oder halten"
        }
    }

    private var emptyHint: String {
        state.needsPermission ? "Gib Tell zuerst die fehlenden Rechte." : Self.emptyCopy
    }

    /// Rettung auch ohne Menüleisten-Icon erreichbar: ruhige Karte oben im Verlauf, solange ein Eintrag im RAM-Puffer liegt.
    @ViewBuilder private var rescueCard: some View {
        if let item = state.rescueItem {
            let info = RescueCardInfo(item)
            TellCard {
                VStack(alignment: .leading, spacing: DS.Clip.tight) {
                    HStack {
                        Text(RescueCardInfo.title).font(DS.Typo.rowTitle)
                        Spacer()
                        IconButton(systemImage: "xmark", label: "Gerettetes Diktat verwerfen", help: "Verwerfen") {
                            state.onRescueDiscard(item.id)
                        }
                        .accessibilityIdentifier("tell.history.discardRescue")
                        .padding(.vertical, -6)
                        .padding(.trailing, -6)
                    }
                    Text(info.text)
                        .font(DS.Typo.pageSubtitle)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(info.detail)
                        .font(DS.Typo.rowSubtitle)
                        .foregroundStyle(DS.detail)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: DS.buttonGap) {
                        if info.canInsert {
                            Button(RescueCardInfo.insertTitle) { state.onRescueInsert(item.id) }
                                .buttonStyle(TellPrimaryButtonStyle())
                            Button(RescueCardInfo.copyTitle) { state.onRescueCopy(item.id) }
                                .buttonStyle(TellSecondaryButtonStyle())
                        } else {
                            Button(RescueCardInfo.copyTitle) { state.onRescueCopy(item.id) }
                                .buttonStyle(TellPrimaryButtonStyle())
                        }
                    }
                    .padding(.top, DS.Clip.tight)
                }
                .padding(DS.rowInset)
                .frame(maxWidth: DS.contentMaxWidth, alignment: .leading)
            }
            .frame(maxWidth: DS.contentMaxWidth)
            .padding(.horizontal, DS.pageHorizontal)
            .padding(.bottom, DS.History.bannerBottom)
            .frame(maxWidth: .infinity)
            .transition(.opacity)
        }
    }

    @ViewBuilder private var banners: some View {
        let showPerm = state.needsPermission
        let showMic = state.inputFellBack
        if showPerm || showMic {
            VStack(spacing: DS.History.inset) {
                if showPerm {
                    AttentionBanner(text: permissionText, button: "Berechtigungen …") { state.onShowPermissions() }
                }
                if showMic {
                    AttentionBanner(text: "\(settings.inputDeviceName.isEmpty ? "Dein Mikrofon" : settings.inputDeviceName) fehlt, \(state.inputInUse ?? "der Systemstandard") springt ein.")
                }
            }
            .frame(maxWidth: DS.contentMaxWidth)
            .padding(.horizontal, DS.pageHorizontal)
            .padding(.bottom, DS.History.bannerBottom)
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
        } else if unavailable && items.isEmpty {
            ContentUnavailableView {
                Label("Verlauf lädt …", systemImage: "clock")
            } description: {
                Text("Tell startet gerade. Deine Diktate sind sicher gespeichert.")
            }
            .frame(maxHeight: .infinity)
        } else if items.isEmpty && loaded {
            ContentUnavailableView {
                Label("Noch keine Diktate", systemImage: "waveform")
            } description: {
                Text(emptyHint)
            }
            .frame(maxHeight: .infinity)
        } else {
            list(items)
        }
    }

    private func list(_ items: [HistoryItem]) -> some View {
        let days = HistoryDay.group(items)
        return Group {
            if days.isEmpty {
                ContentUnavailableView {
                    Label("Noch keine Diktate", systemImage: "waveform")
                } description: {
                    Text(emptyHint)
                }
                .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    TellScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                                Text(day.title)
                                    .font(DS.Typo.dayHeader)
                                    .foregroundStyle(DS.detail)
                                    .padding(.leading, DS.History.inset)
                                    .padding(.top, index == 0 ? 6 : 14)
                                    .padding(.bottom, DS.History.dayBottom)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(day.items) { item in
                                    HistoryRow(item: item, state: state, highlighted: flash == item.id)
                                        .id(item.id)
                                }
                            }
                        }
                        .frame(maxWidth: DS.contentMaxWidth)
                        .padding(.horizontal, DS.pageHorizontal - DS.History.inset)
                        .padding(.top, DS.History.listTop)
                        .padding(.bottom, DS.History.listBottom)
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
        proxy.scrollTo(id, anchor: .center)
        flash = id
        state.historyHighlight = nil
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            if flash == id { withAnimation(DS.Motion.respecting(.easeOut(duration: 0.25))) { flash = nil } }
        }
    }

    private func reload() {
        guard state.previewHistory == nil else { return }
        loadTask?.cancel()
        loadTask = Task {
            let limit = Self.limit
            let rows = await Task.detached(priority: .userInitiated) { HistoryItem.linked(DeviceHistory.timeline(limit: limit)) }.value
            guard !Task.isCancelled else { return }
            HistoryAudio.shared.stopIfMissing(from: rows)
            items = rows; unavailable = false; loaded = true
        }
    }
}

/// Inhalt der Rettungs-Karte im Verlauf (rein testbar): Text, Ablauf-Hinweis und erlaubte Aktion.
struct RescueCardInfo: Equatable {
    static let title = "Gerettetes Diktat"
    static let insertTitle = "Einfügen"
    static let copyTitle = "Kopieren"
    var text: String
    var detail: String
    var canInsert: Bool

    init(_ item: RescueBuffer.Item) {
        text = item.text
        if let until = item.privateUntil {
            detail = "Privat bis \(until), nur im Arbeitsspeicher. \(item.reason.detail)."
        } else {
            let actions = item.reason.copyOnly ? "kopierst oder verwirfst" : "einfügst, kopierst oder verwirfst"
            detail = "\(item.reason.detail). Bleibt gesichert, bis du es \(actions)."
        }
        canInsert = !item.reason.copyOnly
    }
}

/// Nur die Statuszeile beobachtet den Pegel, die Liste bleibt beim Sprechen in Ruhe.
private struct HistoryRecordingStatus: View {
    @ObservedObject var hud: HUDModel

    var body: some View {
        HStack(spacing: DS.inlineGap) {
            TellStateMark(state: PillContent.markState(hud.audio), level: Float(HUDPill.glow(hud.phase, hud.levels)),
                          size: 14, onDark: false)
                .accessibilityHidden(true)
            if let fault = hud.audio.message {
                Text(fault).foregroundStyle(DS.warning)
            } else {
                Text(hud.audio == .live ? "Aufnahme läuft" : "Mikrofon startet …")
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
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

/// Eine Verlaufszeile ohne Karte: echtes 16-pt-Icon der Ziel-App, Text höchstens 2 Zeilen (Klick klappt auf,
/// dann auswählbar; Klick neben den Text klappt zu), rechts die Uhrzeit. Beim Überfahren stehen dort Kopieren und Korrigieren.
struct HistoryRow: View {
    let item: HistoryItem
    @ObservedObject var state: AppState
    var highlighted = false
    @State private var hover = false
    @State private var disclosure = Disclosure()
    @State private var correcting = false
    @State private var permissionError = false
    @State private var draft = ""
    @FocusState private var editing: Bool
    @State private var learnedText: String?
    @State private var sending = false
    @State private var copied = false
    @State private var localText: String?
    @State private var fixingWord: WordFixSelection?

    private var text: String { localText ?? item.displayText }
    /// Zeilenhintergrund als festes `Color`, damit der Typprüfer `.clear` eindeutig auflöst.
    /// Klick-auf-Wort nur aufgeklappt und korrigierbar; eigener Typ hält den Body-Ausdruck für den Typprüfer klein.
    private var wordTapHandler: ((Int) -> Void)? {
        guard disclosure.isOpen, canCorrect, !text.isEmpty else { return nil }
        return { openWordFix($0) }
    }
    private var rowFill: Color { highlighted ? DS.sidebarSelection : (hover ? DS.rowHover : Color.clear) }
    /// Korrigieren lernt ins Glossar (nicht in Render-Beispieldaten)
    private var canCorrect: Bool { state.previewHistory == nil && item.id > 0 }
    /// Aktionen bleiben sichtbar, solange die Korrektur offen ist oder „Kopiert“ bestätigt
    private var showsActions: Bool { hover || correcting || copied }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.inlineGap) {
            HStack(alignment: .top, spacing: DS.History.rowGap) {
                AppIconView(bundleID: item.app, size: 21)
                    .padding(.top, DS.History.iconTop)
                    .help(AppNames.name(for: item.app) ?? "Unbekannte App")
                if item.id < 0 { Image(systemName: "lock.fill").help(PrivacyMode.local.title) }
                ExpandableText(text: text.isEmpty ? "Kein Text" : text, lines: 2, expanded: disclosure.isOpen,
                               onTapWord: wordTapHandler)
                    .font(DS.Typo.historyText)
                    .lineSpacing(2.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ZStack(alignment: .topTrailing) {
                    Text(Self.time(item))
                        .font(DS.Typo.rowSubtitle)
                        .monospacedDigit()
                        .foregroundStyle(DS.detail)
                        .padding(.top, 1.5)
                        .opacity(showsActions ? 0 : 1)
                    actions
                        .opacity(showsActions ? 1 : 0)
                        .allowsHitTesting(showsActions)
                }
                .frame(minWidth: 44, alignment: .topTrailing)
            }
            // Nur die Zeile ist ein Element: Korrekturfeld und Rückmeldung darunter bleiben für VoiceOver erreichbar
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(text.isEmpty ? "Leeres Diktat" : text), \(spokenDetail)")
            .accessibilityActions {
                if canCorrect { Button(correcting ? "Korrektur schließen" : "Korrigieren", action: startCorrecting) }
                Button("Kopieren", action: copy)
            }
            // Player und „Neu verarbeiten“ nur am aufgeklappten Eintrag: die dichte Liste bleibt ruhig
            if disclosure.isOpen, let url = item.audioURL {
                HistoryAudioControls(item: item, url: url, state: state)
            }
            if disclosure.isOpen && canCorrect && !correcting {
                Text("Wort anklicken, um die Schreibweise zu ändern.")
                    .font(DS.Typo.rowSubtitle)
                    .foregroundStyle(DS.detail)
                    .padding(.leading, DS.History.editorInset)
            }
            if let learnedText {
                Text(learnedText).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail).lineLimit(1)
                    .padding(.leading, DS.History.editorInset)
            }
            if correcting { editor.padding(.leading, DS.History.editorInset) }
        }
        .padding(.horizontal, DS.History.inset)
        .padding(.vertical, DS.History.rowGap)
        .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(highlighted ? DS.sidebarSelection : (hover ? DS.rowHover : Color.clear)))
        .contentShape(Rectangle())
        .onTapGesture {
            if let active = HistoryAudio.shared.active, active != item.id { HistoryAudio.shared.stop() }
            disclosure.tap()
            if !disclosure.isOpen, HistoryAudio.shared.active == item.id { HistoryAudio.shared.stop() }
        }
        .onHover { hover = $0 }
        .contextMenu {
            Button("Kopieren", action: copy)
            if let url = item.audioURL {
                Button("Aufnahme abspielen") {
                    if !disclosure.isOpen { disclosure.tap() }
                    HistoryAudio.shared.toggle(id: item.id, url: url)
                }
            }
            if disclosure.isOpen {
                Button("Einklappen") {
                    disclosure.close()
                    if HistoryAudio.shared.active == item.id { HistoryAudio.shared.stop() }
                }
            }
            if canCorrect { Button("Korrigieren …") { startCorrecting() } }
            if canCorrect, let ts = item.ts, AgentDictationAccess.isEnabled {
                let key = AgentPrivacy.historyID(item.id, ts)
                let policy = AgentPrivacyStore().load()
                let permitted = policy.permitsHistory(key)
                Button(permitted ? "Agent-Zugriff widerrufen" : "Für Agents freigeben") {
                    do {
                        try AgentPrivacyStore().update {
                            if permitted {
                                $0.hiddenDictations.insert(key)
                                $0.selectedDictations?.remove(key)
                            } else {
                                $0.hiddenDictations.remove(key)
                                $0.selectedDictations?.insert(key)
                            }
                        }
                        state.historyRevision += 1
                    } catch { permissionError = true }
                }
                .disabled(policy.deviceOnly)
            }
        }
        .popover(item: $fixingWord, arrowEdge: .bottom) { selection in
            WordFixPopover(heard: selection.heard, onRemember: { written, heard in
                applyWordFix(selection, written: written, heard: heard, remember: true)
            }, onOnce: { written in
                applyWordFix(selection, written: written, heard: selection.heard, remember: false)
            })
            .id(selection.id)
        }
        .onChange(of: item) { _, _ in
            localText = nil
            fixingWord = nil
        }
        .alert("Agent-Zugriff konnte nicht geändert werden", isPresented: $permissionError) { Button("OK") {} }
    }

    /// Nach dem Text: Uhrzeit, App und ob der Eintrag nur auf diesem Mac liegt (sichtbar nur als Symbole)
    private var spokenDetail: String {
        [Self.time(item), AppNames.name(for: item.app) ?? "", item.id < 0 ? PrivacyMode.local.title : "", copied ? "Kopiert" : ""]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private var actions: some View {
        HStack(spacing: 0) {
            if canCorrect {
                IconButton(systemImage: "pencil", label: "Korrigieren", help: "Korrigieren, Tell lernt daraus", action: startCorrecting)
            }
            IconButton(systemImage: copied ? "checkmark" : "doc.on.doc", label: copied ? "Kopiert" : "Kopieren",
                       help: "Kopieren", tint: copied ? DS.successText : .secondary, action: copy)
        }
        .padding(.vertical, -6)
        .padding(.trailing, -6)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: DS.History.inset) {
            // `.roundedBorder` zeigt auf dem Mac trotz `lineLimit` nur eine Zeile: lange Diktate wären blind zu korrigieren
            TextField("Richtiger Text", text: $draft, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...8)
                .font(DS.Typo.historyText)
                .padding(DS.editorInset)
                .background(RoundedRectangle(cornerRadius: DS.editorRadius, style: .continuous).fill(DS.inset))
                .overlay(RoundedRectangle(cornerRadius: DS.editorRadius, style: .continuous)
                    .strokeBorder(editing ? Color.accentColor.opacity(0.6) : DS.hairline, lineWidth: 1))
                .focused($editing)
                .task { await focusAtEnd() }
                .onExitCommand { correcting = false }
            HStack(spacing: DS.Clip.gap) {
                Spacer()
                Button("Abbrechen") { correcting = false }
                    .buttonStyle(TellSecondaryButtonStyle())
                Button(sending ? "Speichere …" : "Übernehmen") { send() }
                    .buttonStyle(TellPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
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

    /// macOS markiert beim Fokus alles: Ein Tastendruck würde das ganze Diktat ersetzen. Cursor deshalb ans Ende.
    private func focusAtEnd() async {
        editing = true
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(15))
            guard let field = NSApp.keyWindow?.firstResponder as? NSTextView, field.string == draft else { continue }
            let end = (draft as NSString).length
            field.setSelectedRange(NSRange(location: end, length: 0))
            return
        }
    }

    private func openWordFix(_ index: Int) {
        guard let match = WordFix.word(at: index, in: text) else { return }
        fixingWord = WordFixSelection(index: index, heard: match.word)
    }

    /// Klick-auf-Wort-Korrektur: Text sofort sichtbar aktualisieren, Verlauf sichern und auf Wunsch ins Glossar legen.
    private func applyWordFix(_ selection: WordFixSelection, written: String, heard: String, remember: Bool) {
        let base = text
        let trimmed = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LocalGlossaryStore.validTerm(trimmed) else { return }
        let next = WordFix.replacingWord(at: selection.index, in: base, with: trimmed)
        fixingWord = nil
        if next != base {
            guard DictationHistory.shared.setCorrected(id: item.id, corrected: next) else {
                learnedText = "Gerade nicht gespeichert. Verlauf nicht beschreibbar."
                return
            }
            localText = next
            state.historyRevision += 1
        }
        guard remember else {
            learnedText = next != base ? "Nur diesmal geändert." : nil
            return
        }
        let term = trimmed
        Task { @MainActor in
            let saved = await state.rememberWordFix(term: term, heard: heard)
            if saved {
                learnedText = next != base ? "Geändert und gemerkt: \(term)" : "Gemerkt: \(term)"
            } else {
                learnedText = next != base ? "Geändert, aber nicht gemerkt. Unter Wörter geht es jederzeit." : "Nicht gemerkt. Unter Wörter geht es jederzeit."
            }
        }
    }

    private func startCorrecting() {
        fixingWord = nil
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
        guard draft != text else { correcting = false; return }   // nichts geändert: nichts lernen, nichts schreiben
        sending = true
        let t = draft
        Task {
            defer { sending = false }
            let item = item
            let l = LocalGlossaryStore.shared.learnCorrection(raw: item.raw ?? item.text ?? "", polished: item.displayText,
                                                              corrected: t, mode: item.mode ?? "default", app: item.app)
            guard DictationHistory.shared.setCorrected(id: item.id, corrected: t) else {
                learnedText = "Gerade nicht gespeichert. Verlauf nicht beschreibbar."
                return
            }
            localText = t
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
                .init(title: state.repasteTitle() + " (⌃⌥V)") { state.onRepaste() },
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
    // Finder kann auch bei deutscher Systemsprache den englischen Dateinamen liefern.
    // Deutsche Anzeigenamen aus den InfoPlist-Ressourcen, auch unter macOS 14 und ohne Bundle-I/O.
    static let systemNames = [
        "com.apple.notes": "Notizen", "com.apple.mobilesms": "Nachrichten",
        "com.apple.reminders": "Erinnerungen", "com.apple.ical": "Kalender",
        "com.apple.addressbook": "Kontakte", "com.apple.preview": "Vorschau",
        "com.apple.photos": "Fotos", "com.apple.maps": "Karten", "com.apple.music": "Musik",
        "com.apple.voicememos": "Sprachmemos", "com.apple.dictionary": "Lexikon",
        "com.apple.passwords": "Passwörter", "com.apple.systempreferences": "Systemeinstellungen",
    ]
    private static var cache: [String: String] = [:]
    static func name(for bundleID: String?) -> String? {
        guard let id = bundleID, !id.isEmpty else { return nil }
        if let n = cache[id] ?? systemNames[id.lowercased()] { return n }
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
        let img = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.resolvingSymlinksInPath().path) }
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
                ZStack {
                    if let first = AppNames.name(for: bundleID)?.first(where: { $0.isLetter || $0.isNumber }) {
                        Text(String(first).uppercased()).font(DS.History.initial(size))
                    } else {
                        Image(systemName: "waveform").font(DS.History.waveform(size))
                    }
                }
                .frame(width: size, height: size)
                .background(.primary.opacity(0.10), in: Circle())
                .foregroundStyle(DS.detail)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
