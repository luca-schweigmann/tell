import SwiftUI

/// Aufnahmefeld für einen Auslöser: Klick, dann Taste/Modifier/Maustaste drücken. Zeigt, was wirklich ankam,
/// auch wenn es abgelehnt wird (Kollision).
struct TriggerRecorder: View {
    let label: String
    let trigger: Trigger?
    /// Ruhige Unterzeile, solange nichts zu melden ist
    var hint: String?
    @ObservedObject var state: AppState
    /// gibt einen Ablehnungsgrund zurück oder nil (übernommen)
    var onRecord: (Trigger) -> String?
    var onClear: (() -> Void)?

    @State private var attempt: UUID?
    @State private var arrived: String?
    @State private var rejection: String?

    private var recording: Bool { attempt != nil && state.settingsSurface.recordingTrigger == attempt }

    private var note: String? {
        if let rejection { return "\(arrived ?? ""): \(rejection)" }
        if let arrived, !recording { return "Angekommen: \(arrived)" }
        return hint
    }

    var body: some View {
        TellRow(title: label, subtitle: note, subtitleColor: rejection != nil ? DS.warning : DS.detail, namedControl: true) {
            HStack(spacing: 2) {
                Button(recording ? "Taste drücken …" : (trigger?.title ?? "Festlegen …"), action: toggle)
                    .buttonStyle(TellSecondaryButtonStyle())
                    .accessibilityLabel(label)
                    .accessibilityValue(recording ? "Wartet auf Eingabe" : (trigger?.title ?? "Nicht belegt"))
                    .accessibilityHint(note ?? "Danach die gewünschte Taste oder Maustaste drücken")
                if let onClear, trigger != nil, !recording {
                    IconButton(systemImage: "xmark.circle.fill", label: "\(label) entfernen", tint: DS.detail,
                               action: onClear)
                        .padding(.vertical, -4)
                        .padding(.trailing, -6)
                }
            }
        }
        .onDisappear {
            if recording { cancel() }
            arrived = nil
            rejection = nil
        }
    }

    private func cancel() {
        state.settingsSurface.recordingTrigger = nil
        state.onRecordTrigger(nil)
    }

    private func toggle() {
        if recording { cancel(); return }
        rejection = nil
        arrived = nil
        attempt = state.recordSettingsTrigger { t in
            arrived = t.title
            rejection = onRecord(t)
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
                VStack(alignment: .leading, spacing: DS.Clip.tight) {
                    Text(title).font(DS.Typo.rowTitle)
                    if let summary {
                        Text(summary).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail).lineLimit(1).truncationMode(.tail)
                    }
                }
                Spacer(minLength: DS.Clip.gap)
                Image(systemName: "chevron.right")
                    .font(DS.Typo.disclosureChevron)
                    .foregroundStyle(DS.detail)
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
        .accessibilityAction { isExpanded.toggle() }
        .accessibilityHint(summary ?? "")
        .accessibilityAddTraits(.isButton)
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
        case .video: settings.triggers.video = t
        }
        return nil
    }
}
