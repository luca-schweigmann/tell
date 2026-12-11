import AppKit
import Foundation
import SwiftUI
import TellCore

// MARK: - Diagnose (nur Technik, nie Inhalte)

/// Technischer Block, der auf Wunsch einer Meldung beiliegt. Harte Invariante: nie Diktattext, Audio, Transkripte,
/// Dateinamen, Pfade, lokale Benutzernamen oder eigene Begriffe. Der Hinweis (letzte Statusmeldung) fällt weg,
/// sobald er nach Pfad, Adresse, Benutzername oder einem privaten Begriff aussieht.
struct FeedbackDiagnostics: Equatable {
    var appVersion: String
    var osVersion: String
    var architecture: String
    var memoryGB: Int
    var speech: String
    var speechEngine: String
    var microphone: String
    var accessibility: String
    var screenCapture: String
    var runningFromDiskImage: Bool
    var note: String?

    var lines: [String] {
        var out = [
            appVersion,
            osVersion,
            "Mac: \(architecture), \(memoryGB) GB RAM",
            "Spracherkennung: \(speech) (\(speechEngine))",
            "Mikrofon: \(microphone)",
            "Bedienungshilfen: \(accessibility)",
            "Bildschirmaufnahme: \(screenCapture)",
        ]
        if runningFromDiskImage {
            out.append("Startort: Disk-Image")
        }
        if let note {
            out.append("Hinweis: \(note)")
        }
        return out
    }

    var text: String { lines.joined(separator: "\n") }

    /// Strikte Allowlist für den Engine-Namen (nie Pfade oder Freitext).
    static func normalizeEngine(_ raw: String?) -> String {
        guard let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !key.isEmpty else {
            return LocalSTT.parakeetName
        }
        switch key {
        case LocalSTT.parakeetName, "cohere-nano-metal", "cohere-nano-coreml", "cohere-nano-fallback":
            return key
        default:
            return "unbekannt"
        }
    }

    static func build(info: [String: Any]?, os: OperatingSystemVersion, architecture: String, memoryBytes: UInt64,
                      sttReady: Bool, sttLoading: Bool, micAuthorized: Bool?, accessibility: Bool,
                      screenCapture: Bool = false, speechEngine: String? = nil, runningFromDiskImage: Bool = false,
                      statusNote: String?, privateTerms: [String]) -> FeedbackDiagnostics {
        let short = (info?["CFBundleShortVersionString"] as? String) ?? "Entwicklungs-Build"
        let build = (info?["CFBundleVersion"] as? String).map { " (Build \($0))" } ?? ""
        let osText = "macOS \(os.majorVersion).\(os.minorVersion)" + (os.patchVersion > 0 ? ".\(os.patchVersion)" : "")
        let gib = Double(memoryBytes) / 1_073_741_824
        return FeedbackDiagnostics(
            appVersion: "Tell \(short)\(build)", osVersion: osText, architecture: architecture,
            memoryGB: Int(gib.rounded()),
            speech: sttReady ? "Bereit" : (sttLoading ? "Lädt" : "Nicht geladen"),
            speechEngine: normalizeEngine(speechEngine),
            microphone: micAuthorized == true ? "erlaubt" : (micAuthorized == false ? "fehlt" : "nicht gefragt"),
            accessibility: accessibility ? "erlaubt" : "fehlt",
            screenCapture: screenCapture ? "erlaubt" : "fehlt",
            runningFromDiskImage: runningFromDiskImage,
            note: sanitize(note: statusNote, privateTerms: privateTerms))
    }

    /// Statusmeldung nur, wenn sie sicher nichts Persönliches enthält; sonst fällt sie ganz weg (nie halb gekürzt)
    static func sanitize(note: String?, privateTerms: [String]) -> String? {
        guard let raw = note?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let markers = ["/", "\\", "~", "@", "file:", "http", ".wav", ".m4a", ".caf", ".json"]
        if markers.contains(where: { raw.localizedCaseInsensitiveContains($0) }) { return nil }
        let terms = privateTerms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 2 }
        if terms.contains(where: { raw.localizedCaseInsensitiveContains($0) }) { return nil }
        let calm = raw.replacingOccurrences(of: " \u{2013} ", with: ", ").replacingOccurrences(of: " \u{2014} ", with: ", ")
        return calm.count > 120 ? String(calm.prefix(120)) + " …" : calm
    }

    static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    /// Echter Zustand dieses Macs (nur auf Anzeige des Sheets, kein Netz)
    @MainActor
    static func current(state: AppState) -> FeedbackDiagnostics {
        let home = FileManager.default.homeDirectoryForCurrentUser.lastPathComponent
        let privateTerms = [NSUserName(), NSFullUserName(), home] + state.settings.customLocalLabels
            + state.localGlossary.terms + Array(state.localGlossary.aliases.keys)
        let engine = state.settings.asrEngine == .cohereNano && state.cohereBackend == nil
            ? "cohere-nano-fallback" : state.activeASRName
        return build(info: Bundle.main.infoDictionary, os: ProcessInfo.processInfo.operatingSystemVersion,
                     architecture: currentArchitecture, memoryBytes: ProcessInfo.processInfo.physicalMemory,
                     sttReady: state.sttReady, sttLoading: state.sttLoading, micAuthorized: state.micAuthorized,
                     accessibility: state.accessibility, screenCapture: ScreenCaptureAccess.granted,
                     speechEngine: engine, runningFromDiskImage: ScreenCaptureAccess.isRunningFromDiskImage,
                     statusNote: state.statusNote, privateTerms: privateTerms)
    }
}

// MARK: - Meldung und Versand

enum FeedbackKind: String, CaseIterable, Identifiable, Codable {
    case bug, idea
    var id: String { rawValue }
    var title: String { self == .bug ? "Bug melden" : "Idee" }
    var detailsPrompt: String { self == .bug ? "Was ist passiert?" : "Was wünschst du dir?" }
}

/// Genau das, was an `feedback.usetell.app` geht (Felder wie im Worker)
struct FeedbackPayload: Codable, Equatable {
    var kind: String
    var platform = "mac"
    var source = "app"
    var summary: String
    var details: String
    var appVersion: String
    var osVersion: String
    var diagnostics: String
    var contact: String

    /// Ohne Diagnose bleiben Version, macOS und Diagnose leer
    static func make(kind: FeedbackKind, summary: String, details: String, contact: String,
                     includeDiagnostics: Bool, diagnostics: FeedbackDiagnostics) -> FeedbackPayload {
        let trim = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
        return FeedbackPayload(kind: kind.rawValue, summary: trim(summary), details: trim(details),
                               appVersion: includeDiagnostics ? diagnostics.appVersion : "",
                               osVersion: includeDiagnostics ? diagnostics.osVersion : "",
                               diagnostics: includeDiagnostics ? diagnostics.text : "", contact: trim(contact))
    }

    func json() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try e.encode(self)
    }
}

/// Transport austauschbar: der Selftest zählt Aufrufe, ohne je ins Netz zu gehen
protocol FeedbackTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

/// Echter Versand: flüchtige Sitzung ohne Cookies und Cache, 15 s Frist
struct URLSessionFeedbackTransport: FeedbackTransport {
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = FeedbackClient.timeout
        config.timeoutIntervalForResource = FeedbackClient.timeout
        config.waitsForConnectivity = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

enum FeedbackResult: Equatable {
    case sent(id: String)
    case failed(message: String)
}

enum FeedbackClient {
    static let endpoint = URL(string: "https://feedback.usetell.app/v1/feedback")!
    static let timeout: TimeInterval = 15
    static let minSummary = 4
    static let minDetails = 8

    /// POST, JSON, nur HTTPS
    static func request(for payload: FeedbackPayload, endpoint: URL = endpoint) throws -> URLRequest {
        guard endpoint.scheme == "https", endpoint.host != nil else { throw URLError(.appTransportSecurityRequiresSecureConnection) }
        var r = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.httpShouldHandleCookies = false
        r.httpBody = try payload.json()
        return r
    }

    /// Ticket-Nummer wie im Worker: `fb-<14 Ziffern>-<8 hex>`
    static func isTicketID(_ id: String) -> Bool {
        id.range(of: #"^fb-\d{14}-[0-9a-f]{8}$"#, options: .regularExpression) != nil
    }

    static func send(_ payload: FeedbackPayload, transport: any FeedbackTransport) async -> FeedbackResult {
        do {
            let (data, status) = try await transport.send(try request(for: payload))
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200..<300).contains(status), body?["ok"] as? Bool == true, let id = body?["id"] as? String, isTicketID(id) {
                return .sent(id: id)
            }
            if status == 429 { return .failed(message: "Gerade kamen zu viele Meldungen an. Versuch es gleich noch mal.") }
            if status == 400 { return .failed(message: "Titel oder Beschreibung sind noch zu kurz.") }
            return .failed(message: "Senden ging nicht. Im Browser klappt es auch.")
        } catch {
            return .failed(message: "Keine Verbindung. Im Browser klappt es auch.")
        }
    }

    /// Ausweg ohne App-Versand: Support-Seite mit Version
    static func browserURL(version: String?) -> URL {
        var c = URLComponents(string: "https://usetell.app/support/")!
        c.queryItems = [URLQueryItem(name: "source", value: "app"), URLQueryItem(name: "platform", value: "mac"),
                        URLQueryItem(name: "version", value: version ?? "")]
        c.fragment = "melden"
        return c.url!
    }
}

// MARK: - Zustand des Sheets

/// Eingaben und Versand-Zustand. Ins Netz geht es ausschließlich in `submit()` (Klick auf „Meldung absenden“).
@MainActor
final class FeedbackModel: ObservableObject {
    enum Phase: Equatable { case editing, sending, sent(id: String), failed(message: String) }

    @Published var kind: FeedbackKind = .bug
    @Published var summary = ""
    @Published var details = ""
    @Published var contact = ""
    @Published var includeDiagnostics = true
    @Published var showDiagnostics = false
    @Published var phase: Phase = .editing
    let diagnostics: FeedbackDiagnostics
    private let transport: any FeedbackTransport

    init(diagnostics: FeedbackDiagnostics, transport: any FeedbackTransport = URLSessionFeedbackTransport()) {
        self.diagnostics = diagnostics
        self.transport = transport
    }

    var payload: FeedbackPayload {
        .make(kind: kind, summary: summary, details: details, contact: contact,
              includeDiagnostics: includeDiagnostics, diagnostics: diagnostics)
    }

    var canSend: Bool {
        phase != .sending
            && summary.trimmingCharacters(in: .whitespacesAndNewlines).count >= FeedbackClient.minSummary
            && details.trimmingCharacters(in: .whitespacesAndNewlines).count >= FeedbackClient.minDetails
    }

    var browserURL: URL { FeedbackClient.browserURL(version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) }

    func submit() async {
        guard canSend else { return }
        phase = .sending
        switch await FeedbackClient.send(payload, transport: transport) {
        case .sent(let id): phase = .sent(id: id)
        case .failed(let message): phase = .failed(message: message)
        }
    }
}

// MARK: - Sheet

/// „Problem oder Idee melden“: ruhiges natives Sheet, ein Primär-Knopf, Diagnose zum Nachlesen.
struct FeedbackSheet: View {
    @StateObject private var model: FeedbackModel
    var onClose: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    init(state: AppState) {
        _model = StateObject(wrappedValue: FeedbackModel(diagnostics: .current(state: state)))
    }

    /// Render und Selftest: fester Zustand
    init(model: FeedbackModel, onClose: (() -> Void)? = nil) {
        _model = StateObject(wrappedValue: model)
        self.onClose = onClose
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Feedback.gap) {
            if case .sent(let id) = model.phase {
                FeedbackConfirmation(id: id) { close() }
            } else {
                form
            }
        }
        .padding(DS.Feedback.padding)
        .frame(width: DS.Feedback.width)
        .background(DS.canvas)
        .animation(DS.Motion.respecting(DS.Motion.gentle), value: model.phase)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: DS.Feedback.gap) {
            TellRowLabel(title: SettingsToolbar.feedbackLabel, subtitle: "Ohne Konto und ohne Tracking, direkt an mich.")

            Picker("Art", selection: $model.kind) {
                ForEach(FeedbackKind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            VStack(alignment: .leading, spacing: DS.Feedback.fieldGap) {
                TextField("Kurzer Titel", text: $model.summary).tellField()
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $model.details).scrollIndicators(.never).tellTextArea()
                    if model.details.isEmpty {
                        Text(model.kind.detailsPrompt)
                            .font(DS.Typo.rowTitle)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, DS.Feedback.editorPlaceholderInset)
                            .padding(.vertical, DS.Feedback.editorPlaceholderInset)
                            .allowsHitTesting(false)
                    }
                }
                TextField("E-Mail für Rückfragen (optional, bleibt privat)", text: $model.contact).tellField()
            }

            TellCard {
                ToggleRow(title: "Technische Diagnose anhängen", subtitle: "Version, macOS und Freigaben. Nie Diktate oder Audio.",
                          isOn: $model.includeDiagnostics)
                TellDivider()
                DisclosureRow(title: "Diagnose ansehen", isExpanded: $model.showDiagnostics)
                if model.showDiagnostics {
                    // lange Diagnose scrollt im Kasten, das Sheet bleibt unter der Fensterhöhe und die Knöpfe sichtbar
                    CappedScrollView(maxHeight: DS.Feedback.diagnosticsMaxHeight) {
                        Text(model.diagnostics.text)
                            .font(DS.Feedback.diagnosticsFont)
                            .lineSpacing(DS.Feedback.diagnosticsLineSpacing)
                            .foregroundStyle(model.includeDiagnostics ? Color.secondary : Color.secondary.opacity(0.5))
                            .strikethrough(!model.includeDiagnostics)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(DS.Feedback.diagnosticsPadding)
                    }
                    .background(RoundedRectangle(cornerRadius: DS.Feedback.diagnosticsRadius, style: .continuous).fill(DS.inset))
                    .padding(.horizontal, DS.rowInset)
                    .padding(.bottom, DS.rowInset)
                    .transition(.opacity)
                }
            }

            if case .failed(let message) = model.phase {
                HStack(alignment: .center, spacing: DS.Clip.gap) {
                    Text(message).font(DS.Typo.rowSubtitle).foregroundStyle(DS.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: DS.Clip.gap)
                    Button("Im Browser öffnen") { NSWorkspace.shared.open(model.browserURL) }
                        .buttonStyle(TellSecondaryButtonStyle())
                        .fixedSize()
                }
                .transition(.opacity)
            }

            HStack(spacing: DS.Clip.gap) {
                Spacer()
                Button("Abbrechen") { close() }
                    .buttonStyle(TellSecondaryButtonStyle(height: 30))
                    .fixedSize()
                    .keyboardShortcut(.cancelAction)
                Button(model.phase == .sending ? "Wird gesendet …" : "Meldung absenden") {
                    Task { await model.submit() }
                }
                .buttonStyle(TellPrimaryButtonStyle())
                .fixedSize()
                .disabled(!model.canSend)
            }
        }
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
}

/// Ruhige Bestätigung mit Ticket-Nummer (auswählbar), ein Knopf
struct FeedbackConfirmation: View {
    let id: String
    var onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Feedback.gap) {
            HStack(alignment: .center, spacing: DS.Feedback.gap) {
                Image(systemName: "checkmark.circle")
                    .font(DS.Feedback.confirmGlyph)
                    .foregroundStyle(.secondary)
                TellRowLabel(title: "Danke, ist angekommen.", subtitle: "Ich melde mich, falls ich Rückfragen habe.")
            }
            HStack(spacing: DS.Clip.gap) {
                Text("Ticket").font(DS.Typo.rowSubtitle).foregroundStyle(.secondary)
                Text(id).font(DS.Feedback.ticketFont).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Fertig", action: onDone)
                    .buttonStyle(TellPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .transition(.opacity)
    }
}

/// Zeile „Problem oder Idee melden“ (Allgemein › Hilfe & Feedback, Datenschutz › System)
struct FeedbackRow: View {
    @ObservedObject var state: AppState
    /// kurze Fassung ohne Unterzeile (System-Karte)
    var compact = false

    var body: some View {
        TellRow(title: SettingsToolbar.feedbackLabel, subtitle: compact ? nil : "Bug oder Wunsch direkt senden, ohne Tracking.") {
            Button { state.feedbackPresented = true } label: {
                Label("Melden …", systemImage: "ladybug")
            }
            .buttonStyle(TellSecondaryButtonStyle())
        }
    }
}
