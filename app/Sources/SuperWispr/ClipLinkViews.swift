import AppKit
import SwiftUI
import TellClips
import TellCore

// MARK: - Share-Link über den eigenen Video-Server (D-012/D-013)
//
// „Link erstellen“ exportiert den Ausschnitt (share.mp4) und lädt Video, Vorschaubild und meta.json in den eigenen
// Video-Server. POINT und Kunde sehen den Knopf nie; selbst ein direkter Aufruf endet in `ClipUploader` vor dem ersten Request.
// Jeder Fehler lässt den Clip lokal unverändert und bietet, wo es Sinn hat, „Erneut versuchen“.

/// Wo die Zugangsdaten des Video-Servers liegen (Schlüsselbund; Render und Selftest tauschen auf Speicher)
@MainActor
enum ClipWorkerAccess {
    static var credentials: any ClipWorkerCredentialStore = KeychainClipWorkerCredentials()
    static var transport: any ClipHTTPTransport = URLSessionClipTransport()
}

/// Zustand der Link-Zeile eines Clips
@MainActor
final class ClipLinkModel: ObservableObject {
    enum State: Equatable {
        case idle
        case working(String)
        case live(ClipShareLink)
        case failed(message: String, canRetry: Bool, tokenProblem: Bool)
    }

    @Published var state: State
    @Published var showSetup = false
    @Published var copied = false
    /// Satz unter der Zeile, wenn ein Widerruf nicht durchging (Link bleibt stehen)
    @Published var revokeError: String?
    /// Upload abgebrochen und Rückbau nicht bestätigt: ID liegt als `pending` in `link.json`, „Widerrufen“ bleibt da
    @Published var pendingLink: ClipShareLink?
    /// Laufender Export samt Upload; `cancel()` bricht ihn ab (der Uploader baut eine angelegte Sitzung zurück)
    @Published private(set) var uploadTask: Task<Void, Never>?

    static let pendingMessage = "Upload wurde nicht fertig, Teile könnten noch online sein. Widerrufen räumt sie ab. Das Video bleibt lokal."

    init(clip: ClipPackage, state: State? = nil) {
        if let state {
            self.state = state
        } else if let link = clip.shareLink(), link.isLive {
            self.state = .live(link)
        } else if let link = clip.shareLink(), link.state == .pending {
            self.state = .failed(message: Self.pendingMessage, canRetry: true, tokenProblem: false)
            pendingLink = link
        } else {
            self.state = .idle
        }
    }

    var isWorking: Bool { if case .working = state { true } else { false } }

    /// Eigene Zeile nur für aktiven Link oder Fehler (sonst kein leerer Abstand im Detail)
    var hasRow: Bool {
        switch state {
        case .live, .failed: true
        case .idle, .working: false
        }
    }

    /// Ausschnitt exportieren und hochladen. Ohne Video-Server: erst die Einrichtung, danach geht es von selbst weiter.
    func create(_ pkg: ClipPackage, store: ClipStore) {
        guard pkg.allows(.cloudLink), !isWorking else { return }
        guard let config = ClipWorkerAccess.credentials.load() else {
            showSetup = true
            return
        }
        revokeError = nil
        state = .working("Ausschnitt wird vorbereitet …")
        let uploader = ClipUploader(config: config, transport: ClipWorkerAccess.transport)
        uploadTask = Task {
            defer { uploadTask = nil }
            do {
                // eigene Exportdatei nur für diesen Upload; der Uploader entfernt sie danach
                let export = try await ClipExporter.export(pkg)
                // in Stücken direkt aus der Datei (auch große Clips belegen nur ein Stück im Speicher), mit Fortschritt
                // die Rückmeldungen halten das Modell nur so lange wie der Upload selbst (der Task hält es ohnehin)
                let link = try await uploader.uploadStreamed(pkg, export: export, store: store, onStep: { step in
                    Task { @MainActor in
                        guard self.isWorking else { return }
                        self.state = .working(ClipLinkModel.stepText(step))
                    }
                }, onProgress: { fraction in
                    Task { @MainActor in
                        guard case .working(let text) = self.state, text.hasPrefix(ClipLinkModel.videoPrefix) else { return }
                        self.state = .working(ClipLinkModel.videoText(fraction))
                    }
                })
                pendingLink = nil
                state = .live(link)
            } catch is CancellationError {
                settleCancelled(pkg)
            } catch let e as ClipShareError {
                state = .failed(message: Self.message(for: e), canRetry: e.canRetry,
                                 tokenProblem: e == .unauthorized || e == .notConfigured)
                pendingLink = pkg.shareLink().flatMap { $0.state == .pending ? $0 : nil }
            } catch {
                // auch ein Export, der wegen des Abbruchs mit eigenem Fehler endet, gilt als ruhiger Abbruch
                if Task.isCancelled {
                    settleCancelled(pkg)
                    return
                }
                state = .failed(message: "Export hat nicht geklappt. Das Video bleibt lokal.", canRetry: true, tokenProblem: false)
                pendingLink = pkg.shareLink().flatMap { $0.state == .pending ? $0 : nil }
            }
        }
    }

    /// Laufenden Export oder Upload abbrechen. Die Zeile kehrt ohne Fehlermeldung zurück (siehe `settleCancelled`).
    func cancel() {
        uploadTask?.cancel()
    }

    /// Nach einem Abbruch: zurück auf „Link erstellen“. Steht noch ein Link (alter aktiver Link oder ein unbestätigter
    /// Rückbau), zeigt die Zeile ihn bzw. den Hinweis mit „Widerrufen“.
    private func settleCancelled(_ pkg: ClipPackage) {
        let link = pkg.shareLink()
        pendingLink = link.flatMap { $0.state == .pending ? $0 : nil }
        if let link, link.isLive {
            state = .live(link)
        } else if pendingLink != nil {
            state = .failed(message: Self.pendingMessage, canRetry: true, tokenProblem: false)
        } else {
            state = .idle
        }
    }

    /// Widerruf eines aktiven oder eines unsicheren (`pending`) Links; beliebig oft wiederholbar
    func revoke(_ pkg: ClipPackage, store: ClipStore) {
        let previous = state
        let live: ClipShareLink? = if case .live(let link) = state { link } else { nil }
        guard live != nil || pendingLink != nil, !isWorking else { return }
        revokeError = nil
        state = .working("Link wird widerrufen …")
        let uploader = ClipUploader(config: ClipWorkerAccess.credentials.load(), transport: ClipWorkerAccess.transport)
        Task {
            do {
                try await uploader.revoke(pkg, store: store)
                pendingLink = nil
                state = .idle
            } catch {
                state = previous
                revokeError = "Widerruf hat nicht geklappt. \(live != nil ? "Der Link ist noch aktiv." : "Bitte erneut widerrufen.")"
            }
        }
    }

    func copy(_ link: ClipShareLink) {
        guard let url = link.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            copied = false
        }
    }

    /// Ruhige Meldung für die Oberfläche: „Video-Server“ und „Zugangsschlüssel“ statt roher Fehlertexte.
    static func message(for error: ClipShareError) -> String {
        let keep = "Das Video bleibt lokal."
        switch error {
        case .privacyLocalOnly(let reason): return "\(reason) Kein Upload."
        case .notConfigured: return "Kein Video-Server eingerichtet. Adresse und Zugangsschlüssel eintragen, dann erneut teilen."
        case .insecureWorker: return "Der Video-Server braucht eine https-Adresse. \(keep)"
        case .missingFile(let name): return "\(name) fehlt im Video-Paket. \(keep)"
        case .linkNotSaved(_): return "Link-Status ließ sich nicht sichern. Kein Link ist aktiv. \(keep)"
        case .metaTooLarge(_): return "Metadaten sind zu groß. \(keep)"
        case .unauthorized: return "Zugangsschlüssel passt nicht zum Video-Server. Zugangsschlüssel prüfen und erneut versuchen. \(keep)"
        case .rejectedByWorker: return "Der Video-Server lehnt dieses Video ab (Schutzprofil). \(keep)"
        case .tooLarge: return "Der Video-Server nimmt so große Daten nicht an. \(keep)"
        case .quotaExceeded: return "Tageslimit des Video-Servers erreicht. Morgen erneut versuchen. \(keep)"
        case .gone: return "Upload-Sitzung ist abgelaufen oder wurde widerrufen. Bitte erneut teilen. \(keep)"
        case .badRequest(let code): return "Der Video-Server versteht die Anfrage nicht (\(code)). \(keep)"
        case .server(let status): return "Der Video-Server meldet einen Fehler (\(status)). Gleich noch einmal versuchen. \(keep)"
        case .offline: return "Keine Verbindung zum Video-Server. Erneut versuchen, sobald du online bist. \(keep)"
        case .timeout: return "Der Video-Server antwortet nicht rechtzeitig. Erneut versuchen. \(keep)"
        case .network: return "Upload abgebrochen. \(keep)"
        case .badResponse: return "Unerwartete Antwort vom Video-Server. \(keep)"
        case .otherWorker(let host): return "Der Link liegt auf \(host), eingerichtet ist ein anderer Video-Server."
        case .linkUnreadable(_): return "Die Link-Datei des Videos ist nicht lesbar. Tell widerruft oder ersetzt keinen Link, den es nicht sicher lesen kann. Im Video-Server prüfen. \(keep)"
        case .exportMismatch: return "Export passt nicht zum Video. Bitte erneut teilen."
        }
    }

    static let videoPrefix = "Video wird hochgeladen"

    /// „Video wird hochgeladen … 42 %“
    static func videoText(_ fraction: Double) -> String {
        "\(videoPrefix) … \(Int((min(1, max(0, fraction)) * 100).rounded(.down))) %"
    }

    static func stepText(_ step: ClipUploader.Step) -> String {
        switch step {
        case .video: "\(videoPrefix) …"
        case .poster: "Vorschaubild wird hochgeladen …"
        case .meta: "Kapitel und Transkript werden hochgeladen …"
        case .revoke: "Link wird widerrufen …"
        }
    }
}

/// Knopf in der Aktionszeile: „Link erstellen“ bzw. Zustand
struct ClipLinkButton: View {
    @ObservedObject var model: ClipLinkModel
    var create: () -> Void

    var body: some View {
        switch model.state {
        case .idle, .failed:
            Button(action: create) { Label("Link erstellen", systemImage: "link") }
                .buttonStyle(TellSecondaryButtonStyle())
                .help("Eigenen Video-Server nutzen: Video, Vorschaubild, Kapitel und Transkript, widerrufbar mit einem Klick")
        case .working(let text):
            HStack(spacing: DS.Clip.gap) {
                Label(text, systemImage: "icloud.and.arrow.up")
                    .font(DS.Typo.rowSubtitle)
                    .foregroundStyle(.secondary)
                if model.uploadTask != nil {
                    Button("Abbrechen", action: model.cancel)
                        .buttonStyle(TellSecondaryButtonStyle(height: DS.Clip.iconButtonSize - 4))
                        .help("Bricht das Teilen ab. Schon Hochgeladenes wird im eigenen Video-Server gelöscht, das Video bleibt hier.")
                }
            }
        case .live:
            EmptyView()
        }
    }
}

/// Zeile unter den Aktionen: aktiver Link (Kopieren, Widerrufen) oder Fehler mit nächstem Schritt
struct ClipLinkRow: View {
    @ObservedObject var model: ClipLinkModel
    var retry: () -> Void = {}
    var revoke: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Clip.tight) {
            switch model.state {
            case .live(let link):
                HStack(spacing: DS.Clip.gap) {
                    Image(systemName: "link").foregroundStyle(.secondary)
                    Text(link.url?.absoluteString ?? "")
                        .font(DS.Clip.linkText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(link.url?.absoluteString ?? "")
                    Spacer(minLength: DS.Clip.gap)
                    Button { model.copy(link) } label: {
                        Label(model.copied ? "Kopiert" : "Kopieren", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(TellSecondaryButtonStyle(height: DS.Clip.iconButtonSize - 4))
                    Button(role: .destructive, action: revoke) {
                        Label("Widerrufen", systemImage: "xmark.circle")
                    }
                    .buttonStyle(TellSecondaryButtonStyle(height: DS.Clip.iconButtonSize - 4))
                    .help("Löscht Video, Vorschaubild und Metadaten im eigenen Video-Server. Der Link ist sofort tot, das Video bleibt hier.")
                }
                .padding(.horizontal, DS.Clip.gap)
                .padding(.vertical, DS.Clip.rowPadding)
                .background(RoundedRectangle(cornerRadius: DS.Clip.rowRadius, style: .continuous).fill(DS.Clip.linkFill))
                if let revokeError = model.revokeError {
                    Text(revokeError).font(DS.Typo.rowSubtitle).foregroundStyle(DS.warning)
                }
            case .failed(let message, let canRetry, let tokenProblem):
                HStack(alignment: .firstTextBaseline, spacing: DS.Clip.gap) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(DS.warning)
                    Text(message)
                        .font(DS.Typo.rowSubtitle)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: DS.Clip.gap)
                    if tokenProblem {
                        Button("Video-Server ändern") { model.showSetup = true }
                            .buttonStyle(TellSecondaryButtonStyle(height: DS.Clip.iconButtonSize - 4))
                    }
                    if canRetry {
                        Button(action: retry) { Label("Erneut versuchen", systemImage: "arrow.clockwise") }
                            .buttonStyle(TellSecondaryButtonStyle(height: DS.Clip.iconButtonSize - 4))
                    }
                    if model.pendingLink != nil {
                        Button(role: .destructive, action: revoke) { Label("Widerrufen", systemImage: "xmark.circle") }
                            .buttonStyle(TellSecondaryButtonStyle(height: DS.Clip.iconButtonSize - 4))
                            .help("Löscht alles, was vom abgebrochenen Upload im eigenen Video-Server liegen könnte.")
                    }
                }
                .padding(.horizontal, DS.Clip.gap)
                .padding(.vertical, DS.Clip.rowPadding)
                .background(RoundedRectangle(cornerRadius: DS.Clip.rowRadius, style: .continuous).fill(DS.Clip.warningFill))
                if let revokeError = model.revokeError {
                    Text(revokeError).font(DS.Typo.rowSubtitle).foregroundStyle(DS.warning)
                }
            case .idle, .working:
                EmptyView()
            }
        }
        .controlSize(.small)
    }
}

/// Einmal einrichten: Adresse des eigenen Video-Servers und Zugangsschlüssel (landet im Schlüsselbund dieses Macs).
/// „Verbindung testen“ prüft Adresse und Zugangsschlüssel mit einem Request, der nichts speichert oder löscht (`testConnection`).
struct ClipWorkerSetupView: View {
    var onSaved: () -> Void = {}
    var onCancel: () -> Void = {}
    @State private var address = ""
    @State private var token = ""
    @State private var error: String?
    @State private var testing = false
    @State private var test: ClipConnectionStatus?

    init(onSaved: @escaping () -> Void = {}, onCancel: @escaping () -> Void = {}, address: String = "", token: String = "",
         test: ClipConnectionStatus? = nil) {
        self.onSaved = onSaved
        self.onCancel = onCancel
        _address = State(initialValue: address)
        _token = State(initialValue: token)
        _test = State(initialValue: test)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Clip.section) {
            VStack(alignment: .leading, spacing: DS.Clip.tight) {
                Text("Eigener Videoserver").font(DS.Clip.title)
                Text("Das Video liegt dann in deinem eigenen Cloudflare-Speicher. Adresse und Zugangsschlüssel bekommst du von deinem Video-Server.")
                    .font(DS.Typo.rowSubtitle)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: DS.Clip.gap) {
                TextField("Adresse, z. B. clips.example.com", text: $address).tellField()
                SecureField("Zugangsschlüssel", text: $token).tellField()
            }
            .onChange(of: address) { _, _ in test = nil }
            .onChange(of: token) { _, _ in test = nil }
            VStack(alignment: .leading, spacing: DS.Clip.gap) {
                Button(action: runTest) { Label("Verbindung testen", systemImage: "antenna.radiowaves.left.and.right") }
                    .buttonStyle(TellSecondaryButtonStyle())
                    .disabled(address.isEmpty || token.isEmpty || testing)
                    .help("Ein Request an deinen Video-Server mit dem Zugangsschlüssel. Es wird nichts gespeichert oder gelöscht.")
                status
            }
            HStack(spacing: DS.Clip.gap) {
                Spacer()
                Button("Abbrechen", action: onCancel)
                    .buttonStyle(TellSecondaryButtonStyle(height: 30))
                    .fixedSize()
                Button("Sichern und teilen", action: save)
                    .buttonStyle(TellPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(address.isEmpty || token.isEmpty)
                    .fixedSize()
            }
        }
        .lineLimit(nil)   // die Knopfzeile, an der das Fenster hängt, vererbt sonst „eine Zeile“ und schneidet den Text ab
        .controlSize(.small)
        .padding(DS.Clip.panelPadding)
        .frame(width: DS.Clip.setupWidth)
    }

    /// Zeile unter den Feldern: Speicherfehler, laufender Test, Testergebnis oder der ruhige Hinweis zum Schlüsselbund
    @ViewBuilder private var status: some View {
        if let error {
            Text(error).font(DS.Typo.rowSubtitle).foregroundStyle(DS.warning)
        } else if testing {
            Text("Verbindung wird getestet …").font(DS.Typo.rowSubtitle).foregroundStyle(.secondary)
        } else if let test {
            HStack(alignment: .firstTextBaseline, spacing: DS.Clip.tight) {
                Image(systemName: test.isOK ? "checkmark" : "exclamationmark.triangle")
                    .foregroundStyle(test.isOK ? Color.secondary : DS.warning)
                Text(test.message)
                    .foregroundStyle(test.isOK ? Color.primary : DS.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(DS.Typo.rowSubtitle)
        } else {
            Text("Der Zugangsschlüssel liegt nur im Schlüsselbund dieses Macs.").font(DS.Typo.rowSubtitle).foregroundStyle(.secondary)
        }
    }

    private func runTest() {
        guard !testing else { return }
        error = nil
        test = nil
        testing = true
        let a = address, t = token
        Task {
            let result = await ClipUploader.testConnection(address: a, token: t, transport: ClipWorkerAccess.transport)
            testing = false
            // Eingabe inzwischen geändert: altes Ergebnis nicht anzeigen
            if a == address, t == token { test = result }
        }
    }

    private func save() {
        guard let config = ClipWorkerConfig(base: address, token: token) else {
            error = "Nur https-Adressen, Zugangsschlüssel darf nicht leer sein."
            return
        }
        guard ClipWorkerAccess.credentials.save(config) else {
            error = "Schlüsselbund nimmt den Zugangsschlüssel nicht an."
            return
        }
        error = nil
        onSaved()
    }
}
