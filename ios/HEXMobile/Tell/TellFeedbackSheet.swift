import AVFAudio
import SwiftUI

private final class FeedbackRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct TellFeedbackDiagnostics {
    let appVersion: String
    let osVersion: String
    let device: String
    let microphone: AVAudioApplication.recordPermission
    let speechReady: Bool
    let syncConnected: Bool

    var microphoneStatus: String {
        switch microphone {
        case .granted: "erlaubt"
        case .denied: "gesperrt"
        default: "noch nicht gefragt"
        }
    }

    var text: String {
        [
            "Tell " + appVersion, "iOS " + osVersion, "Gerät: " + device,
            "Mikrofon: " + microphoneStatus,
            "Sprachmodell: " + (speechReady ? "geladen" : "nicht geladen"),
            "Geräte-Sync: " + (syncConnected ? "aktiv" : "aus")
        ].joined(separator: "\n")
    }

    @MainActor static func current(speechReady: Bool, syncConnected: Bool) -> Self {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        var hardware = utsname()
        uname(&hardware)
        let model = withUnsafeBytes(of: &hardware.machine) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return Self(appVersion: "\(version) (\(build))", osVersion: UIDevice.current.systemVersion,
                    device: model, microphone: AVAudioApplication.shared.recordPermission,
                    speechReady: speechReady, syncConnected: syncConnected)
    }
}

enum TellFeedbackKind: String, CaseIterable, Identifiable, Codable {
    case bug, idea
    var id: String { rawValue }
    var detailsPrompt: String { self == .bug ? "Was ist passiert?" : "Was wünschst du dir?" }
}

/// Genau das, was an `feedback.usetell.app` geht (Felder wie im Worker)
struct TellFeedbackPayload: Codable, Equatable {
    var kind: String
    var platform = "ios"
    var source = "app"
    var summary: String
    var details: String
    var appVersion: String
    var osVersion: String
    var diagnostics: String
    var contact: String

    /// Ohne Diagnose bleiben Version, iOS und Diagnose leer
    static func make(kind: TellFeedbackKind, summary: String, details: String, contact: String,
                     includeDiagnostics: Bool, diagnostics: TellFeedbackDiagnostics) -> TellFeedbackPayload {
        let trim = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
        return TellFeedbackPayload(kind: kind.rawValue, summary: trim(summary), details: trim(details),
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

/// Tests can inspect the complete request without contacting support.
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
        let session = URLSession(configuration: config, delegate: FeedbackRedirectPolicy(), delegateQueue: nil)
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
    static func request(for payload: TellFeedbackPayload, endpoint: URL = endpoint) throws -> URLRequest {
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

    static func send(_ payload: TellFeedbackPayload, transport: any FeedbackTransport) async -> FeedbackResult {
        do {
            let (data, status) = try await transport.send(try request(for: payload))
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200..<300).contains(status), body?["ok"] as? Bool == true, let id = body?["id"] as? String, isTicketID(id) {
                return .sent(id: id)
            }
            if status == 429 { return .failed(message: "Gerade kamen zu viele Meldungen an. Versuche es gleich noch mal.") }
            if status == 400 { return .failed(message: "Titel oder Beschreibung sind noch zu kurz.") }
            return .failed(message: "Senden ging nicht. Im Browser klappt es auch.")
        } catch {
            return .failed(message: "Keine Verbindung. Im Browser klappt es auch.")
        }
    }


}

// MARK: - Zustand des Sheets

/// Eingaben und Versand-Zustand. Ins Netz geht es ausschließlich in `submit()` (Klick auf „Meldung absenden“).
@MainActor
final class FeedbackModel: ObservableObject {
    enum Phase: Equatable { case editing, sending, sent(id: String), failed(message: String) }

    @Published var kind: TellFeedbackKind = .bug
    @Published var summary = ""
    @Published var details = ""
    @Published var contact = ""
    @Published var includeDiagnostics = true
    @Published var showDiagnostics = false
    @Published var phase: Phase = .editing
    let diagnostics: TellFeedbackDiagnostics
    private let transport: any FeedbackTransport

    init(diagnostics: TellFeedbackDiagnostics, transport: any FeedbackTransport = URLSessionFeedbackTransport()) {
        self.diagnostics = diagnostics
        self.transport = transport
    }

    var payload: TellFeedbackPayload {
        .make(kind: kind, summary: summary, details: details, contact: contact,
              includeDiagnostics: includeDiagnostics, diagnostics: diagnostics)
    }

    var canSend: Bool {
        phase != .sending
            && summary.trimmingCharacters(in: .whitespacesAndNewlines).count >= FeedbackClient.minSummary
            && details.trimmingCharacters(in: .whitespacesAndNewlines).count >= FeedbackClient.minDetails
    }

    var browserURL: URL { URL(string: "https://usetell.app/support/?source=app&platform=ios#melden")! }

    func submit() async {
        guard canSend else { return }
        phase = .sending
        switch await FeedbackClient.send(payload, transport: transport) {
        case .sent(let id): phase = .sent(id: id)
        case .failed(let message): phase = .failed(message: message)
        }
    }
}

struct TellFeedbackSheet: View {
    @StateObject private var model: FeedbackModel
    @Environment(\.dismiss) private var dismiss
    /// For „Diagnose kopieren“: more than is sent, and only to the clipboard.
    private let localDiagnostics: String
    @State private var copiedDiagnostics = false

    init(diagnostics: TellFeedbackDiagnostics, localDiagnostics: String) {
        self.localDiagnostics = localDiagnostics
        _model = StateObject(wrappedValue: FeedbackModel(diagnostics: diagnostics))
    }

    var body: some View {
        NavigationStack {
            Form {
                if case .sent(let id) = model.phase {
                    Section("Meldung angekommen") { Text(id).textSelection(.enabled) }
                } else {
                    Section {
                        Picker("Art der Meldung", selection: $model.kind) {
                            Text("Problem").tag(TellFeedbackKind.bug)
                            Text("Idee").tag(TellFeedbackKind.idea)
                        }.pickerStyle(.segmented)
                        TextField("Kurzer Titel", text: $model.summary)
                        TextField(model.kind.detailsPrompt, text: $model.details, axis: .vertical)
                            .lineLimit(4...12)
                        TextField("E-Mail für Rückfragen (optional)", text: $model.contact)
                            .keyboardType(.emailAddress).textInputAutocapitalization(.never)
                    }
                    Section {
                        Toggle("Diagnose mitsenden", isOn: $model.includeDiagnostics)
                        if model.includeDiagnostics {
                            DisclosureGroup("Diagnose ansehen") { Text(model.diagnostics.text).font(.footnote) }
                        }
                        Button(copiedDiagnostics ? "Diagnose kopiert" : "Diagnose kopieren") {
                            UIPasteboard.general.string = localDiagnostics
                            copiedDiagnostics = true
                        }
                        .accessibilityIdentifier("settings-copy-diagnostics")
                    }
                    Section {
                        Button(model.phase == .sending ? "Wird gesendet …" : "Meldung senden") {
                            Task { await model.submit() }
                        }.disabled(!model.canSend)
                        if case .failed(let message) = model.phase { Text(message) }
                        Link("Im Browser melden", destination: model.browserURL)
                    }
                }
            }
            .disabled(model.phase == .sending)
            .interactiveDismissDisabled(model.phase == .sending)
            .navigationTitle("Problem oder Idee melden")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Schließen") { dismiss() }.disabled(model.phase == .sending) }
        }
    }
}
