import SwiftUI

/// Aufnahmefeld für einen Auslöser: Klick, dann Taste/Modifier/Maustaste drücken. Zeigt, was wirklich ankam,
/// auch wenn es abgelehnt wird (Kollision).
struct TriggerRecorder: View {
    let label: String
    let trigger: Trigger?
    @ObservedObject var state: AppState
    /// gibt einen Ablehnungsgrund zurück oder nil (übernommen)
    var onRecord: (Trigger) -> String?
    var onClear: (() -> Void)?

    @State private var recording = false
    @State private var arrived: String?
    @State private var rejection: String?

    private var note: String? {
        if let rejection { return "\(arrived ?? ""): \(rejection)" }
        if let arrived, !recording { return "Angekommen: \(arrived)" }
        return nil
    }

    var body: some View {
        TellRow(title: label, subtitle: note, subtitleColor: rejection != nil ? DS.warning : .secondary) {
            HStack(spacing: 2) {
                KeycapButton(title: recording ? "Taste drücken …" : (trigger?.title ?? "Keine"),
                             recording: recording, empty: trigger == nil) { toggle() }
                if let onClear, trigger != nil, !recording {
                    IconButton(systemImage: "xmark.circle.fill", label: "\(label) entfernen", tint: Color.secondary.opacity(0.5),
                               action: onClear)
                        .padding(.vertical, -4)
                        .padding(.trailing, -6)
                }
            }
        }
        .onDisappear { if recording { state.onRecordTrigger(nil) } }
    }

    private func toggle() {
        if recording { recording = false; state.onRecordTrigger(nil); return }
        recording = true; rejection = nil; arrived = nil
        state.onRecordTrigger { t in
            recording = false
            arrived = t.title
            rejection = onRecord(t)
        }
    }
}

/// Taste als Keycap: eingelassene Fläche mit feiner Unterkante, beim Aufnehmen in Akzentfarbe.
struct KeycapButton: View {
    let title: String
    var recording: Bool
    var empty: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(recording ? Color.accentColor : (empty ? Color.secondary : Color.primary))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(minWidth: 72, minHeight: 26)
                .background(shape.fill(recording ? Color.accentColor.opacity(0.12) : (hover ? DS.sidebarSelection : DS.inset)))
                .overlay(shape.strokeBorder(recording ? Color.accentColor.opacity(0.55) : DS.hairline, lineWidth: 1))
                .background(shape.fill(Color.black.opacity(recording ? 0 : 0.06)).offset(y: 1))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(DS.Motion.respecting(.easeOut(duration: 0.1))) { hover = h } }
        .accessibilityHint("Danach die gewünschte Taste oder Maustaste drücken")
    }
}

/// Abschnitt „Auslöser“ (Einstellungen › Allgemein): drei Kernzeilen, die Sende-Kürzel ruhig eingeklappt darunter.
struct TriggerSettingsSection: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings
    @State private var showSend = false

    /// Eine Zeile, was beim Senden aktiv ist (nil = nichts an)
    static func sendSummary(_ t: TriggerConfig) -> String? {
        let parts = [t.send.map { "Senden mit \($0.title)" }, t.shiftSends ? "Shift beim Stoppen" : nil,
                     t.enterSends ? "Enter in der Aufnahme" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    var body: some View {
        TellSection(title: "Auslöser") {
            TriggerRecorder(label: "Diktieren", trigger: settings.triggers.primary.trigger, state: state) { t in
                TriggerAssign.assign(t, role: .primary, settings: settings)
            }
            TellDivider()
            TellRow(title: "Verhalten") {
                Picker("Verhalten", selection: $settings.triggers.primary.mode) {
                    ForEach(ActivationMode.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            TellDivider()
            TriggerRecorder(label: "Zweitauslöser", trigger: settings.triggers.secondary?.trigger, state: state,
                            onRecord: { TriggerAssign.assign($0, role: .secondary, settings: settings) },
                            onClear: { settings.triggers.secondary = nil })
            if settings.triggers.secondary != nil {
                TellDivider()
                TellRow(title: "Verhalten (Zweitauslöser)") {
                    Picker("Verhalten", selection: $settings.triggers.secondaryMode) {
                        ForEach(ActivationMode.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            TellDivider()
            DisclosureRow(title: "Senden & Tastenkürzel", summary: showSend ? nil : Self.sendSummary(settings.triggers),
                          isExpanded: $showSend)
            if showSend {
                VStack(alignment: .leading, spacing: 0) {
                    TellDivider()
                    TriggerRecorder(label: "Senden", trigger: settings.triggers.send, state: state,
                                    onRecord: { TriggerAssign.assign($0, role: .send, settings: settings) },
                                    onClear: { settings.triggers.send = nil })
                    TellDivider()
                    ToggleRow(title: "Shift beim Stoppen sendet", isOn: $settings.triggers.shiftSends)
                    TellDivider()
                    ToggleRow(title: "Enter während der Aufnahme sendet", isOn: $settings.triggers.enterSends)
                }
                .transition(.opacity)
            }
            if state.hotkeyActive && !state.tapActive {
                TellDivider()
                Label("Ohne Bedienungshilfen hört Tell nur mit. Auslöser kommen auch in der App vorne an.",
                      systemImage: "exclamationmark.triangle")
                    .font(DS.Typo.rowSubtitle).foregroundStyle(DS.warning)
                    .padding(.horizontal, DS.rowInset).padding(.vertical, DS.Clip.rowGap)
            }
        }
    }
}

/// Aufklappzeile in einer Karte: Titel, eine ruhige Zusammenfassung, Pfeil rechts; die ganze Zeile klickt.
struct DisclosureRow: View {
    let title: String
    var summary: String?
    @Binding var isExpanded: Bool
    @State private var hover = false

    var body: some View {
        Button {
            withAnimation(DS.Motion.respecting(DS.Motion.gentle)) { isExpanded.toggle() }
        } label: {
            HStack(alignment: .center, spacing: DS.cardGap) {
                VStack(alignment: .leading, spacing: DS.Onboard.gapHair) {
                    Text(title).font(DS.Typo.rowTitle)
                    if let summary {
                        Text(summary).font(DS.Typo.rowSubtitle).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                }
                Spacer(minLength: DS.Clip.gap)
                Image(systemName: "chevron.right")
                    .font(DS.Typo.disclosureChevron)
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .padding(.horizontal, DS.rowInset)
            .padding(.vertical, DS.Clip.rowPadding)
            .frame(maxWidth: .infinity, minHeight: DS.rowMinHeight, alignment: .leading)
            .background(hover ? DS.rowHover : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(DS.Motion.respecting(DS.Motion.fade)) { hover = h } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(isExpanded ? "Aufgeklappt" : "Eingeklappt")
        .accessibilityHint(summary ?? "")
        .accessibilityAddTraits(.isButton)
    }
}

/// Abschnitt „App-Shots“ (Einstellungen › Aufnahme & Pille): kompakt auf 1 Viewport, Details im ruhigen Sheet.
struct AppShotSettingsSection: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings
    @State private var showDetails = false

    private var detailsSummary: String {
        var parts: [String] = []
        if settings.t3ScreenshotDefault {
            parts.append(settings.t3ShotScope.title)
            if settings.t3DrawEnabled { parts.append("Live-Stift") }
            if settings.t3AutoZoom { parts.append("Detail-Lupe") }
        }
        if settings.t3RichContext { parts.append("Tiefenkontext") }
        return parts.isEmpty ? "Nur Text" : parts.joined(separator: ", ")
    }

    var body: some View {
        TellSection(title: "App-Shots") {
            TriggerRecorder(label: "App-Shot-Taste", trigger: settings.triggers.t3Quick?.trigger, state: state,
                            onRecord: { TriggerAssign.assign($0, role: .t3Quick, settings: settings) },
                            onClear: { settings.triggers.t3Quick = nil })
            if settings.triggers.t3Quick != nil {
                if state.t3Installed {
                    TellDivider()
                    TellRow(title: "Ziel") {
                        Picker("Ziel", selection: $settings.t3DeliveryMode) {
                            ForEach(T3DeliveryMode.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                }
                if !state.t3Installed || settings.t3DeliveryMode == .clipboard {
                    TellDivider()
                    ToggleRow(title: "Direkt an letzten Coding-Agent senden",
                              subtitle: state.lastCodingAgent.map { "Zuletzt aktiv: \($0), ⌘V bleibt aktiv." }
                                  ?? "Einfügen im letzten Coding-Agent, ⌘V bleibt aktiv.",
                              isOn: $settings.appShotToLastAgent)
                }
                TellDivider()
                ToggleRow(title: "Screenshot anhängen",
                          subtitle: "Bild, Text und Kontext per ⌘V. S schaltet um.",
                          isOn: $settings.t3ScreenshotDefault)
                if settings.t3ScreenshotDefault {
                    ScreenCaptureAccessRows(state: state)
                }
                TellDivider()
                TellRow(title: "Bild & Kontext", subtitle: detailsSummary) {
                    Button("Anpassen …") { showDetails = true }
                        .buttonStyle(TellSecondaryButtonStyle())
                }
            }
        }
        .sheet(isPresented: $showDetails) {
            AppShotDetailsSheet(settings: settings) { showDetails = false }
        }
    }
}

/// Kompaktes Sheet für sekundäre App-Shot-Optionen (Bereich, Live-Stift, Detail-Lupe, Zeiger, Tiefenkontext).
struct AppShotDetailsSheet: View {
    @ObservedObject var settings: Settings
    var onClose: () -> Void

    var body: some View {
        TellSheet(title: "App-Shot-Optionen", subtitle: "Bildbereich, Zeichenwerkzeuge und Kontext.", onClose: onClose) {
            TellCard {
                if settings.t3ScreenshotDefault {
                    TellRow(title: "Bereich") {
                        Picker("Bereich", selection: $settings.t3ShotScope) {
                            ForEach(T3ShotScope.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    TellDivider()
                    ToggleRow(title: "Live-Stift", subtitle: AppShotLegend.text, isOn: $settings.t3DrawEnabled)
                    TellDivider()
                    ToggleRow(title: "Detail-Lupe (2× unter dem Bild)", isOn: $settings.t3AutoZoom)
                    TellDivider()
                    ToggleRow(title: "Mauszeiger markieren", isOn: $settings.t3CursorMarker)
                    TellDivider()
                }
                ToggleRow(title: "Tiefenkontext", subtitle: "URL, Datei und Element unter der Maus, nie Passwortfelder.",
                          isOn: $settings.t3RichContext)
            }
        }
    }
}

/// Auslöser übernehmen (gemeinsam für Allgemein und App-Shots): Kollision → Grund, sonst setzen.
@MainActor
enum TriggerAssign {
    static func assign(_ t: Trigger, role: TriggerConfig.Role, settings: Settings) -> String? {
        if let why = settings.triggers.collision(t, for: role) { return why }
        switch role {
        case .primary: settings.triggers.setPrimary(DictationBinding(trigger: t, mode: t.defaultMode))
        case .secondary: settings.triggers.secondary = DictationBinding(trigger: t, mode: t.defaultMode)
        case .send: settings.triggers.send = t
        case .t3Quick: settings.triggers.t3Quick = DictationBinding(trigger: t, mode: t.isModifierOnly ? .hold : .toggle)
        }
        return nil
    }
}
