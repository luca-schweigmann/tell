import Foundation
import Testing
@testable import TellCore

@Suite("Privacy-Profile")
struct PrivacyProfileTests {
    static let probeURLs = [
        "https://api.anthropic.com/v1/messages", "https://generativelanguage.googleapis.com/v1beta/models",
        "https://api.openai.com/v1/chat/completions", "https://api.deepgram.com/v1/listen", "https://api.granola.ai/v1/notes",
        "https://hooks.zapier.com/x", "http://api.anthropic.com/v1/messages", "https://example.com",
    ].map { URL(string: $0)! }

    @Test("POINT und Kunde: leere Allowlist, kein Cloud-LLM, keine Cloud-Embeddings", arguments: [MeetingPrivacyProfile.point, .kunde])
    func strictProfilesHaveNoHosts(_ p: MeetingPrivacyProfile) {
        #expect(p.capabilities.networkAllowlist.isEmpty)
        #expect(p.capabilities.cloudLLM == .never)
        #expect(!p.capabilities.cloudEmbeddings)
        #expect(!p.capabilities.studioAudio)
    }

    @Test("POINT und Kunde: jeder Cloud-Call wird hart geblockt, auch mit Klick", arguments: [MeetingPrivacyProfile.point, .kunde])
    func strictProfilesBlockEveryHost(_ p: MeetingPrivacyProfile) {
        for url in Self.probeURLs {
            #expect(p.cloudPermit(for: url) == nil, "\(p) darf \(url) nicht erreichen")
            #expect(p.cloudPermit(for: url, userClicked: true) == nil, "\(p) darf \(url) auch nach Klick nicht erreichen")
        }
    }

    @Test("Privat: Cloud nur nach Klick und nur für gelistete HTTPS-Hosts")
    func privatNeedsClick() {
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        #expect(MeetingPrivacyProfile.privat.cloudPermit(for: url) == nil)
        #expect(MeetingPrivacyProfile.privat.cloudPermit(for: url, userClicked: true)?.host == "api.anthropic.com")
        #expect(MeetingPrivacyProfile.privat.cloudPermit(for: URL(string: "http://api.anthropic.com/v1")!, userClicked: true) == nil)
        #expect(MeetingPrivacyProfile.privat.cloudPermit(for: URL(string: "https://api.openai.com/v1")!, userClicked: true) == nil)
    }

    @Test("Generation AI: gelistete Hosts ohne Klick, fremde nie")
    func genaiAllowed() {
        #expect(MeetingPrivacyProfile.genai.cloudPermit(for: URL(string: "https://generativelanguage.googleapis.com/x")!) != nil)
        #expect(MeetingPrivacyProfile.genai.cloudPermit(for: URL(string: "https://api.deepgram.com/v1")!) == nil)
    }

    @Test("Profilwechsel nur strenger, nie POINT → offener")
    func onlyStricter() {
        #expect(MeetingPrivacyProfile.genai.canChange(to: .point))
        #expect(MeetingPrivacyProfile.privat.canChange(to: .kunde))
        #expect(!MeetingPrivacyProfile.point.canChange(to: .kunde))
        #expect(!MeetingPrivacyProfile.point.canChange(to: .privat))
        #expect(!MeetingPrivacyProfile.kunde.canChange(to: .genai))
        for p in MeetingPrivacyProfile.allCases { #expect(p.canChange(to: p)) }
    }

    @Test("Granola-Ordner bleiben die vier heutigen")
    func folders() {
        #expect(Set(MeetingPrivacyProfile.allCases.map(\.folderName)) == ["POINT", MeetingPrivacyProfile.kundeFolderOverride ?? "Kunde", "Personal", "Generation AI"])
    }

    @Test("Audio-Löschfristen: POINT 2 h, Kunde/Privat 24 h, Generation AI 7 Tage")
    func retention() {
        #expect(MeetingPrivacyProfile.point.capabilities.audioRetention == 7_200)
        #expect(MeetingPrivacyProfile.kunde.capabilities.audioRetention == 86_400)
        #expect(MeetingPrivacyProfile.privat.capabilities.audioRetention == 86_400)
        #expect(MeetingPrivacyProfile.genai.capabilities.audioRetention == 604_800)
    }
}

/// Netz-Inventar (Trust-Spec 4.4): Im ganzen Paket gibt es keinen Netz-Code. Kommt einer dazu, muss er hier bewusst
/// eingetragen werden und eine `CloudPermit` verlangen.
@Suite("Netz-Inventar")
struct NetworkInventoryTests {
    static let networkAPIs = ["URLSession", "URLRequest", "NWConnection", "NWPathMonitor", "CFStream", "CFHTTP",
                              "socket(", "getaddrinfo", "Network.framework", "import Network", "WebSocket", "http://"]
    /// Dateien (exakter Pfad ab Repo-Wurzel), die Netz-APIs nutzen dürfen. Eine gleichnamige Datei in einem anderen
    /// Ordner ist nicht freigegeben:
    /// - `BonjourSyncTransport.swift` (TellSync): opt-in Geräte-Sync nur im LAN, AES-256-GCM nach gegenseitigem
    ///   Tresor-Handshake, transportiert nur `TSB1`-Blobs aus `TellSyncStore`, das POINT/Kunde nie exportiert.
    /// - `ClipUploader.swift` (TellClips, D-012/D-013): jeder Upload-Request entsteht nur über
    ///   `ClipWorkerRequests(permit:)`, und `ClipUploadPermit` gibt es für POINT/Kunde nie.
    /// - `ClipStreamUpload.swift` (TellClips, D-022): Streaming-Upload; `init` nur über `ClipWorkerRequests.streamInit(permit:)`,
    ///   alle weiteren Requests über `ClipWorkerRequests(permit:)`, geprüft vor dem ersten Byte wie beim Direkt-Upload.
    /// - `TellRelayTransport.swift`, `BYOStorageTransport.swift` (TellSync, D-017): opt-in Geräte-Sync über Tell Relay
    ///   bzw. eigenen S3/R2-/WebDAV-Speicher. Jeder Upload prüft `SyncEnvelope.hasSealedShape` (nur gepaddete TSB1-Hüllen),
    ///   die Inhalte stammen aus `TellSyncStore`, das POINT/Kunde nie exportiert (`PrivacyIsolationTests`).
    /// - `WebhookDispatcher.swift` (TellMCP, Tell Webhooks): ausgehende Ereignisse nur an vom Menschen eingetragene Endpunkte.
    ///   Eingereiht wird ausschließlich mit einem `WebhookPermit` (für POINT/Kunde nicht konstruierbar), das Ziel prüft
    ///   `WebhookTargetValidator` (https, SSRF-Sperrliste, DNS), `URLSession` folgt keinen Weiterleitungen. Ohne aktiven Endpunkt
    ///   kein Netzaufruf (`WebhookEngineTests`).
    /// - `PinnedWebhook.swift` (TellMCP): iOS-HTTPS nur zur geprüften IP mit TLS für den Zielnamen.
    ///   Der Dispatcher prüft die Freigabe nach dem Verbindungsaufbau erneut. Keine Weiterleitungen.
    /// - `LocalAPIServer.swift` (TellMCP): eingehendes HTTP nur nach CLI-Start, standardmäßig IPv4-Loopback.
    ///   LocalAPI prüft Host, Origin, Token, Scopes und Freigaben vor der Antwort (LocalAPITests).
    static let allowed: Set<String> = [
        "TellCore/Sources/TellMCP/LocalAPIServer.swift",
        "TellCore/Sources/TellMCP/WebhookDispatcher.swift",
        "TellCore/Sources/TellMCP/PinnedWebhook.swift",
        "TellCore/Sources/TellSync/BonjourSyncTransport.swift",
        "TellCore/Sources/TellClips/ClipUploader.swift",
        "TellCore/Sources/TellClips/ClipStreamUpload.swift",
        "TellCore/Sources/TellSync/TellRelayTransport.swift",
        "TellCore/Sources/TellSync/BYOStorageTransport.swift",
    ]

    static var sourcesRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    @Test("Keine Netz-API in TellCore, TellMeetings oder dem CLI")
    func noNetworkCode() throws {
        let fm = FileManager.default
        let files = try fm.subpathsOfDirectory(atPath: Self.sourcesRoot.path).filter { $0.hasSuffix(".swift") }
        #expect(files.count >= 20, "Quellen nicht gefunden: \(Self.sourcesRoot.path)")
        var hits: [String] = []
        #expect(Self.allowed.allSatisfy { files.map { "TellCore/Sources/" + $0 }.contains($0) }, "Allowlist zeigt ins Leere")
        for f in files where !Self.allowed.contains("TellCore/Sources/" + f) {
            let text = try String(contentsOf: Self.sourcesRoot.appendingPathComponent(f), encoding: .utf8)
            let code = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            for api in Self.networkAPIs where code.contains(api) { hits.append("\(f): \(api)") }
        }
        #expect(hits.isEmpty, "Netz-Code gefunden: \(hits)")
    }

    @Test("Freigegebener LAN-Sync-Code: liegt in TellSync, kein HTTP/URLSession/WebSocket")
    func allowedIsLANOnly() throws {
        let files = try FileManager.default.subpathsOfDirectory(atPath: Self.sourcesRoot.path)
        let name = "BonjourSyncTransport.swift"
        let paths = files.filter { ($0 as NSString).lastPathComponent == name }
        #expect(paths == ["TellSync/\(name)"], "\(name) liegt außerhalb von TellSync: \(paths)")
        let text = try String(contentsOf: Self.sourcesRoot.appendingPathComponent("TellSync/\(name)"), encoding: .utf8)
        for api in ["URLSession", "URLRequest", "http://", "https://", "WebSocket", "CFHTTP"] { #expect(!text.contains(api), "\(name): \(api)") }
    }

    @Test("HTTP-Sync-Transporte (Relay, BYO) verschicken nur TSB1-Hüllen und nur über https")
    func syncTransportsOnlySealed() throws {
        for name in ["TellRelayTransport.swift", "BYOStorageTransport.swift"] {
            let text = try String(contentsOf: Self.sourcesRoot.appendingPathComponent("TellSync/\(name)"), encoding: .utf8)
            #expect(text.contains("guard SyncEnvelope.hasSealedShape(data) else { throw SyncTransportError.unsealed }"), "\(name)")
            #expect(!text.contains("http://"), "\(name): Klartext-http")
            #expect(!text.contains("TellDatabase") && !text.contains("tell-protected"), "\(name)")
        }
    }

    @Test("HTTP-Netz-Code im Clip-Upload ist an den Upload-Permit gebunden, kein Klartext-http")
    func clipUploaderNeedsPermit() throws {
        let text = try String(contentsOf: Self.sourcesRoot.appendingPathComponent("TellClips/ClipUploader.swift"), encoding: .utf8)
        #expect(text.contains("public init?(permit: ClipUploadPermit"))
        #expect(text.contains("policy.uploadPermit(to: config.baseURL)"))
        #expect(!text.contains("http://"))
        // Streaming (D-022): init nur mit Permit, Profil vor jedem Request, kein Klartext-http
        let stream = try String(contentsOf: Self.sourcesRoot.appendingPathComponent("TellClips/ClipStreamUpload.swift"), encoding: .utf8)
        #expect(stream.contains("static func streamInit(permit: ClipUploadPermit"))
        #expect(stream.contains("try Self.checkedPolicy(package, store: store)"))
        #expect(stream.contains("policy.uploadPermit(to: config.baseURL)"))
        #expect(!stream.contains("http://"))
    }
}
