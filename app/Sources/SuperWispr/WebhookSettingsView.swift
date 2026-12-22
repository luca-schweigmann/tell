import AppKit
import SwiftUI
import TellMCP

/// Deutsche Namen der abonnierbaren Ereignisse (`contract/events-v1.md`)
extension WebhookEvent {
    var title: String {
        switch self {
        case .dictationCreated: return "Diktat gespeichert"
        case .meetingCreated: return "Meeting erstellt"
        case .meetingUpdated: return "Meeting geändert"
        case .meetingDeleted: return "Meeting gelöscht"
        case .meetingStarted: return "Meeting gestartet"
        case .meetingCompleted: return "Meeting beendet"
        case .meetingFailed: return "Meeting unvollständig"
        case .transcriptReady: return "Transkript fertig"
        case .clipCreated: return "Video aufgenommen"
        case .test: return "Test"
        }
    }

    var shortTitle: String {
        switch self {
        case .dictationCreated: return "Diktat"
        case .meetingCreated: return "Meeting erstellt"
        case .meetingUpdated: return "Meeting geändert"
        case .meetingDeleted: return "Meeting gelöscht"
        case .meetingStarted: return "Meeting-Start"
        case .meetingCompleted: return "Meeting-Ende"
        case .meetingFailed: return "Meeting-Fehler"
        case .transcriptReady: return "Transkript"
        case .clipCreated: return "Video"
        case .test: return "Test"
        }
    }
}

extension WebhookPayloadMode {
    var title: String { self == .idOnly ? "Nur IDs" : "Mit Text" }
}

extension WebhookTargetError {
    /// Ehrlicher Satz zur Eingabe, warum die Adresse nicht geht
    var message: String {
        switch self {
        case .invalidURL: return "Das ist keine gültige Adresse."
        case .schemeNotAllowed: return "Nur https, oder http für 127.0.0.1 und localhost."
        case .credentialsInURL: return "Keine Zugangsdaten in der Adresse, dafür gibt es das Secret."
        case .hostNotAllowed: return "Der Host enthält unzulässige Zeichen."
        case .ambiguousAddress: return "Mehrdeutige Adresse. Bitte einen Namen oder eine normale IP schreiben."
        case .blockedAddress: return "Diese Adresse ist gesperrt (lokales Netz, Metadaten, Multicast)."
        }
    }
}

// MARK: - Abschnitt „Webhooks“ (Erweitert › Für Entwickler)

/// Abschnitt im Fenster „Für Entwickler“: Endpunkte mit Zustand der letzten Zustellung,
/// Schalter, Test und Entfernen. Standard leer, dann sendet Tell nichts.
struct WebhooksSection: View {
    static let title = "Webhooks"
    static let footer = "Gesendet wird nur, was unter KI-Agents ganz an ist. Lokales und ausgenommene Apps nie."

    @ObservedObject var service: WebhookService
    @State private var showAdd = false

    var body: some View {
        TellSection(title: Self.title, footer: Self.footer) {
            ForEach(service.endpoints) { ep in
                WebhookEndpointRow(endpoint: ep, delivery: service.delivery[ep.id], testing: service.testing.contains(ep.id),
                                   onEnabled: { service.setEnabled($0, id: ep.id) },
                                   onTest: { Task { await service.sendTest(id: ep.id) } },
                                   onRemove: { service.remove(id: ep.id) })
                TellDivider()
            }
            TellRow(title: service.endpoints.isEmpty ? "Ereignisse an eine Adresse senden" : "Weitere Adresse",
                    subtitle: service.endpoints.isEmpty ? "Tell meldet neue Diktate, Meetings und Videos an deinen Server." : nil) {
                Button("Hinzufügen …") { showAdd = true }
                    .buttonStyle(TellSecondaryButtonStyle())
                    .accessibilityLabel("Webhook hinzufügen")
            }
        }
        .onAppear { service.refreshDelivery() }
        .sheet(isPresented: $showAdd) {
            WebhookAddSheet(service: service) { showAdd = false }
        }
    }
}

/// Eine Adresse: URL, Modus und Ereignisse, Zustand der letzten Zustellung, Test, Schalter, Entfernen
struct WebhookEndpointRow: View {
    let endpoint: WebhookEndpoint
    let delivery: WebhookService.Delivery?
    var testing = false
    let onEnabled: (Bool) -> Void
    let onTest: () -> Void
    let onRemove: () -> Void
    @State private var confirmRemove = false

    private var summary: String {
        "\(endpoint.payloadMode.title): " + WebhookEvent.subscribable.filter(endpoint.events.contains).map(\.shortTitle).joined(separator: ", ")
    }

    /// Symbol und Farbe zur Zustellung. Der Zustand steht zusätzlich als Text daneben.
    private func mark(_ state: WebhookService.Delivery.State) -> (symbol: String, color: Color)? {
        switch state {
        case .ok: return ("checkmark.circle.fill", DS.success)
        case .retrying: return ("arrow.clockwise.circle.fill", DS.warning)
        case .failed: return ("exclamationmark.circle.fill", DS.failure)
        case .none: return nil
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: DS.cardGap) {
            VStack(alignment: .leading, spacing: DS.textLineGap) {
                Text(endpoint.url).font(DS.Typo.rowTitle).lineLimit(1).truncationMode(.middle)
                Text(summary).font(DS.Typo.rowSubtitle).foregroundStyle(.secondary).lineLimit(1)
                statusLine
            }
            .opacity(endpoint.enabled ? 1 : 0.55)
            Spacer(minLength: DS.Clip.gap)
            Button(testing ? "Sende …" : "Test senden", action: onTest)
                .buttonStyle(TellSecondaryButtonStyle())
                .disabled(testing)
                .fixedSize()
            Button { onEnabled(!endpoint.enabled) } label: { TellSwitch(isOn: endpoint.enabled) }
                .buttonStyle(.plain)
                .accessibilityLabel("Webhook aktiv")
                .accessibilityValue(endpoint.enabled ? "Ein" : "Aus")
                .accessibilityAddTraits(.isToggle)
            IconButton(systemImage: "trash", label: "Webhook entfernen") { confirmRemove = true }
        }
        .padding(.horizontal, DS.rowInset)
        .padding(.vertical, DS.Clip.gap)
        .frame(maxWidth: .infinity, minHeight: DS.rowMinHeight, alignment: .leading)
        .confirmationDialog("Webhook entfernen?", isPresented: $confirmRemove) {
            Button("Entfernen", role: .destructive, action: onRemove)
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Das Secret wird aus dem Schlüsselbund gelöscht, offene Zustellungen werden verworfen.")
        }
    }

    @ViewBuilder private var statusLine: some View {
        let d = delivery ?? WebhookService.Delivery(state: .none, detail: endpoint.enabled ? "Noch nichts gesendet" : "Aus")
        HStack(spacing: DS.Clip.tight) {
            if let m = mark(d.state) {
                Image(systemName: m.symbol).foregroundStyle(m.color)
            }
            Text(endpoint.enabled ? d.detail : "Aus").foregroundStyle(.secondary)
        }
        .font(DS.Typo.rowSubtitle)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Sheet „Webhook hinzufügen“

struct WebhookAddSheet: View {
    enum Phase: Equatable {
        case form
        case secret(url: String, secret: String)
    }

    @ObservedObject var service: WebhookService
    var onClose: () -> Void
    @State private var url: String
    @State private var events: Set<WebhookEvent>
    @State private var mode: WebhookPayloadMode = .idOnly
    @State private var phase: Phase
    @State private var failure: String?
    @State private var copied = false

    /// Vorbelegt sind die Ereignisse, die Tell heute selbst auslöst
    init(service: WebhookService, url: String = "", phase: Phase = .form, onClose: @escaping () -> Void) {
        self.service = service
        self.onClose = onClose
        _url = State(initialValue: url)
        _events = State(initialValue: [.dictationCreated, .clipCreated])
        _phase = State(initialValue: phase)
    }

    private var trimmed: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var urlError: String? {
        guard !trimmed.isEmpty, case .failure(let e) = WebhookTargetValidator.validate(trimmed) else { return nil }
        return e.message
    }

    private var canAdd: Bool { !trimmed.isEmpty && urlError == nil && !events.isEmpty }

    var body: some View {
        switch phase {
        case .form:
            TellSheet(title: "Webhook hinzufügen",
                      subtitle: "Tell sendet signierte Ereignisse per POST an diese Adresse.", onClose: onClose) { form }
        case .secret(let target, let secret):
            TellSheet(title: "Secret kopieren", subtitle: "Webhook für \(target) ist angelegt.", onClose: onClose) { secretView(secret) }
        }
    }

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: DS.Clip.gap) {
            Text("Adresse").font(DS.Typo.sectionLabel).foregroundStyle(.secondary)
            TextField("https://example.com/tell", text: $url)
                .tellField()
                .accessibilityLabel("Webhook-Adresse")
            if let message = urlError ?? failure {
                Text(message).font(DS.Typo.rowSubtitle).foregroundStyle(DS.failure).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("https, oder http nur für 127.0.0.1 und localhost.").font(DS.Typo.rowSubtitle).foregroundStyle(.secondary)
            }
        }
        TellCard {
            ForEach(Array(WebhookEvent.subscribable.enumerated()), id: \.element) { i, event in
                if i > 0 { TellDivider() }
                ToggleRow(title: event.title, isOn: Binding(get: { events.contains(event) },
                                                            set: { if $0 { events.insert(event) } else { events.remove(event) } }))
            }
            TellDivider()
            TellRow(title: "Inhalt", subtitle: mode == .idOnly ? "Nur IDs, den Text holt der Empfänger selbst."
                                                              : "Diktat- und Video-Titel stehen im Ereignis.",
                    namedControl: true) {
                Picker("Inhalt", selection: $mode) {
                    ForEach([WebhookPayloadMode.idOnly, .inline], id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        }
        HStack {
            Text("Secret wird automatisch erzeugt und im Schlüsselbund gespeichert.")
                .font(DS.Typo.rowSubtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DS.Clip.gap)
            Button("Webhook anlegen", action: add)
                .buttonStyle(TellPrimaryButtonStyle())
                .disabled(!canAdd)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func secretView(_ secret: String) -> some View {
        VStack(alignment: .leading, spacing: DS.Clip.section) {
            TellCard {
                HStack(spacing: DS.Clip.gap) {
                    Text(secret).font(DS.Typo.rowSubtitle.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    Button(copied ? "Kopiert" : "Kopieren") { copy(secret) }
                        .buttonStyle(TellSecondaryButtonStyle())
                        .fixedSize()
                }
                .padding(DS.rowInset)
            }
            Text("Das Secret erscheint nur jetzt. Tell legt es im Schlüsselbund ab und zeigt es danach nie wieder. "
                 + "Der Empfänger prüft damit den Header X-Tell-Signature-256 (HMAC-SHA256 über Zeitstempel, Punkt und Body).")
                .font(DS.Typo.rowSubtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func add() {
        switch service.add(url: trimmed, events: Array(events), mode: mode) {
        case .success(let result):
            failure = nil
            phase = .secret(url: result.endpoint.url, secret: result.secret)
        case .failure(let error):
            switch error {
            case .target(let e): failure = e.message
            case .noEvents: failure = "Mindestens ein Ereignis wählen."
            case .secretNotStored: failure = "Das Secret ließ sich nicht im Schlüsselbund speichern."
            case .notSaved: failure = "Ließ sich nicht speichern."
            }
        }
    }

    private func copy(_ secret: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(secret, forType: .string)
        copied = true
    }
}
