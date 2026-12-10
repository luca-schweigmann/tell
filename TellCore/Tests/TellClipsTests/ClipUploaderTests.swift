import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import TellClips
import TellCore

/// Mitschreiber statt Netz: jeder Request landet hier, Antworten kommen aus dem Skript. Es gibt keinen echten Netzaufruf.
final class RecordingTransport: ClipHTTPTransport, @unchecked Sendable {
    struct Sent {
        var request: URLRequest
        var body: Data
        var method: String { request.httpMethod ?? "" }
        var path: String { request.url?.path ?? "" }
        var teil: String? { URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "teil" }?.value }
        func header(_ name: String) -> String? { request.value(forHTTPHeaderField: name) }
    }

    private let lock = NSLock()
    private var log: [Sent] = []
    /// (laufende Nummer, Request) -> Status + Body oder ein Fehler (URLError)
    var respond: @Sendable (Int, URLRequest) -> Result<(Int, Data), Error>

    init(respond: @escaping @Sendable (Int, URLRequest) -> Result<(Int, Data), Error> = RecordingTransport.workerOK) {
        self.respond = respond
    }

    var sent: [Sent] { lock.withLock { log } }

    func send(_ request: URLRequest, body: ClipHTTPBody) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        switch body {
        case .none: data = Data()
        case .data(let d): data = d
        case .file(let url): data = (try? Data(contentsOf: url)) ?? Data()
        }
        let n = lock.withLock { () -> Int in
            log.append(Sent(request: request, body: data))
            return log.count - 1
        }
        switch respond(n, request) {
        case .failure(let e): throw e
        case .success(let (status, body)):
            return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
    }

    /// Antworten wie der echte Worker (201 je Teil, 200 beim Widerruf)
    static let workerOK: @Sendable (Int, URLRequest) -> Result<(Int, Data), Error> = { _, r in
        let id = r.url!.lastPathComponent
        if r.httpMethod == "DELETE" { return .success((200, Data("{\"ok\":true,\"revoked\":\"\(id)\"}".utf8))) }
        let host = r.url!.host!
        return .success((201, Data("{\"ok\":true,\"url\":\"https://\(host)/c/\(id)\"}".utf8)))
    }
}

@Suite("Clip-Upload über den eigenen clip-worker (D-012/D-013)", .serialized)
struct ClipUploaderTests {
    static let config = ClipWorkerConfig(base: "https://clips.example.com/", token: "geheim-123")!

    struct Fixture {
        var store: ClipStore
        var package: ClipPackage
        var share: URL
    }

    /// Echtes Paket auf der Platte (Video- und Bilddateien mit festen Bytes), ohne Aufnahme
    static func fixture(profile: MeetingPrivacyProfile = .privat, transcript: [ClipTranscriptSegment]? = nil,
                        title: String = "Angebot für Jürgen: Preise & Co / v2") async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tellclips-up-\(UUID().uuidString)", isDirectory: true)
        let store = ClipStore(root: root, keys: InMemoryJournalKey())
        var m = ClipManifest(createdAt: Date(timeIntervalSince1970: 1_796_000_000), duration: 12, pixelWidth: 1920, pixelHeight: 1080,
                             source: .window(windowID: 7, title: "Safari", bundleID: "com.apple.Safari"), audio: ClipAudio(),
                             markers: [FrameMarker(time: 3, kind: .arrow, point: CGPoint(x: 0.5, y: 0.5), quote: "Hier steht der Preis"),
                                       FrameMarker(time: 9, kind: .pin, point: CGPoint(x: 0.2, y: 0.7))],
                             profile: profile, state: .ready, transcript: .ready, title: title)
        var trim = ClipTrim(duration: 12)
        trim.setStart(1)
        trim.setEnd(11)
        m.trim = trim
        let dir = root.appendingPathComponent("\(m.id.uuidString).\(ClipPackage.pathExtension)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pkg = try store.register(m, in: dir)
        try Data(repeating: 0xA1, count: 200_000).write(to: pkg.videoURL)
        // echte kleine share.mp4 (0,5 s grau): das Poster entsteht aus ihr
        try await Self.writeMP4(pkg.shareURL, seconds: 0.5) { _ in CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1) }
        try Data([0xFF, 0xD8, 0xFF, 0xE0] + [UInt8](repeating: 7, count: 4000)).write(to: pkg.thumbnailURL)
        try store.saveTranscript(transcript ?? [ClipTranscriptSegment(start: 0, end: 2, text: "vor dem Schnitt"),
                                                ClipTranscriptSegment(start: 2, end: 5, text: "Hier steht der Preis"),
                                                ClipTranscriptSegment(start: 5, end: 10, text: "Und hier der Rabatt.")], for: pkg)
        return Fixture(store: store, package: pkg, share: pkg.shareURL)
    }

    /// Echte H.264-Datei ohne Ton: jedes Bild in der Farbe `color(t)`
    static func writeMP4(_ url: URL, seconds: Double, width: Int = 160, height: Int = 90,
                         color: (Double) -> CGColor) async throws {
        let w = try ClipWriter(url: url, width: width, height: height, fps: 30, audio: false, realtime: false)
        let frames = max(1, Int((seconds * 30).rounded()))
        for i in 0..<frames {
            let t = Double(i) / 30
            let pb = try ClipSynth.makeBuffer(width: width, height: height)
            ClipSynth.fill(pb) { ctx, w, h in
                ctx.setFillColor(color(t))
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            }
            #expect(w.appendVideo(pb, at: t))
        }
        try await w.finish(endTime: Double(frames) / 30)
    }

    static func digest(_ pkg: ClipPackage) -> [String: String] {
        var out: [String: String] = [:]
        for url in [pkg.videoURL, pkg.shareURL, pkg.thumbnailURL, pkg.transcriptURL, pkg.manifestURL] {
            let data = (try? Data(contentsOf: url)) ?? Data()
            out[url.lastPathComponent] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return out
    }

    @Test("Voller Upload: Video, Poster, meta.json exakt nach clip-worker-Protokoll, Link live")
    func fullUpload() async throws {
        let f = try await Self.fixture()
        let before = Self.digest(f.package)
        let t = RecordingTransport()
        let steps = StepLog()
        let link = try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store) { steps.add($0) }

        let s = t.sent
        #expect(s.count == 3)
        #expect(s.map(\.method) == ["PUT", "PUT", "PUT"])
        #expect(s.map(\.teil) == [nil, "poster", "meta"])
        #expect(Set(s.map(\.path)) == ["/upload/\(link.remoteID)"])
        #expect(s.allSatisfy { $0.request.url?.host == "clips.example.com" && $0.request.url?.scheme == "https" })
        #expect(s.allSatisfy { $0.header("Authorization") == "Bearer geheim-123" })
        #expect(ClipRemoteID.isValid(link.remoteID) && link.remoteID.count == 22)
        #expect(!link.remoteID.contains(f.package.id.uuidString))

        let v = s[0]
        #expect(v.header("Content-Type") == "video/mp4")
        #expect(v.header("X-Tell-Title")?.removingPercentEncoding == "Angebot für Jürgen: Preise & Co / v2")
        #expect(v.header("X-Tell-Title")?.contains(" ") == false && v.header("X-Tell-Title")?.contains("/") == false)
        #expect(v.header("X-Tell-Lang") == "de")
        #expect(v.header("X-Tell-Seconds") == "10")   // getrimmter Ausschnitt 1 … 11 s
        #expect(v.header("X-Tell-Recorded") == "2026-11-30T00:53:20Z")
        #expect(v.header("X-Tell-Width") == "1920")
        #expect(v.header("X-Tell-Height") == "1080")
        #expect(v.header("X-Tell-Privacy") == "privat")
        #expect(v.body == (try Data(contentsOf: f.share)))   // share.mp4, nicht das Original

        #expect(s[1].header("Content-Type") == "image/jpeg")
        // Poster kommt aus share.mp4, nie das rohe thumbnail.jpg
        let rawThumb = try Data(contentsOf: f.package.thumbnailURL)
        #expect(s[1].body.starts(with: [0xFF, 0xD8]) && s[1].body != rawThumb)

        let meta = s[2]
        #expect(meta.header("Content-Type") == "application/json")
        #expect(meta.body.count <= ClipWorkerMeta.maxBytes)
        let json = try #require(try JSONSerialization.jsonObject(with: meta.body) as? [String: Any])
        #expect(json["title"] as? String == "Angebot für Jürgen: Preise & Co / v2")
        #expect(json["lang"] as? String == "de")
        #expect(json["privacy"] as? String == "privat")
        let chapters = try #require(json["chapters"] as? [[String: Any]])
        #expect(chapters.count == 2)
        #expect(chapters[0]["t"] as? Double == 2 && chapters[0]["title"] as? String == "Hier steht der Preis")
        #expect(chapters[1]["title"] as? String == "Markierung 2")
        let lines = try #require(json["transcript"] as? [[String: Any]])
        // Ausschnitt ab 1 s: „vor dem Schnitt“ (0…2 s) liegt über dem Rand und fällt ganz weg, Zeiten ab Ausschnitt-Beginn
        #expect(lines.map { $0["text"] as? String } == ["Hier steht der Preis", "Und hier der Rabatt."])
        #expect(lines.map { $0["t"] as? Double } == [1, 4])

        #expect(link.isLive && link.url?.absoluteString == "https://clips.example.com/c/\(link.remoteID)")
        #expect(f.package.shareLink() == link)
        #expect(steps.all == [.video, .poster, .meta])
        #expect(Self.digest(f.package) == before)
    }

    @Test("Widerruf mit einem Klick: DELETE /upload/<id>, link.json weg, Clip lokal unverändert")
    func revoke() async throws {
        let f = try await Self.fixture()
        let t = RecordingTransport()
        let up = ClipUploader(config: Self.config, transport: t)
        let link = try await up.upload(f.package, store: f.store)
        let before = Self.digest(f.package)
        try await up.revoke(f.package, store: f.store)
        let d = try #require(t.sent.last)
        #expect(t.sent.count == 4)
        #expect(d.method == "DELETE" && d.path == "/upload/\(link.remoteID)" && d.teil == nil)
        #expect(d.header("Authorization") == "Bearer geheim-123")
        #expect(d.body.isEmpty)
        #expect(f.package.shareLink() == nil)
        #expect(Self.digest(f.package) == before)
    }

    @Test("Widerruf schlägt fehl (offline, 401): Link bleibt stehen, erneut versuchbar")
    func revokeFailureKeepsLink() async throws {
        let f = try await Self.fixture()
        _ = try await ClipUploader(config: Self.config, transport: RecordingTransport()).upload(f.package, store: f.store)
        let offline = RecordingTransport { _, _ in .failure(URLError(.notConnectedToInternet)) }
        await #expect(throws: ClipShareError.offline) {
            try await ClipUploader(config: Self.config, transport: offline).revoke(f.package, store: f.store)
        }
        #expect(f.package.shareLink()?.isLive == true)
        let denied = RecordingTransport { _, _ in .success((401, Data("{\"ok\":false,\"error\":\"unauthorized\"}".utf8))) }
        await #expect(throws: ClipShareError.unauthorized) {
            try await ClipUploader(config: Self.config, transport: denied).revoke(f.package, store: f.store)
        }
        #expect(f.package.shareLink()?.isLive == true)
    }

    @Test("POINT und Kunde: lokal abgelehnt, 0 Requests, kein link.json – auch mit gültigem Worker", arguments: [MeetingPrivacyProfile.point, .kunde])
    func offlineProfilesNeverSend(_ profile: MeetingPrivacyProfile) async throws {
        let f = try await Self.fixture(profile: profile)
        let before = Self.digest(f.package)
        let t = RecordingTransport()
        do {
            _ = try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
            Issue.record("Upload hätte lokal scheitern müssen")
        } catch let e as ClipShareError {
            guard case .privacyLocalOnly(let reason) = e else { Issue.record("falscher Fehler \(e)"); return }
            #expect(reason == (profile == .point ? "Lokal bleibt auf diesem Mac." : "Lokal (Kunde) bleibt auf diesem Mac."))
            #expect(e.description.hasSuffix("Kein Upload."))
            #expect(!e.canRetry)
        }
        #expect(t.sent.isEmpty)
        #expect(f.package.shareLink() == nil)
        #expect(Self.digest(f.package) == before)
        // Typgrenze: ohne Permit entsteht kein Request-Bauer
        #expect(ClipSharePolicy(profile: profile).uploadPermit(to: Self.config.baseURL) == nil)
        // auch ohne Worker-Konfiguration zuerst die Privacy-Antwort (kein Hinweis „einrichten“)
        await #expect(throws: ClipShareError.privacyLocalOnly(ClipSharePolicy(profile: profile).lockReason!)) {
            try await ClipUploader(config: nil, transport: t).upload(f.package, store: f.store)
        }
        #expect(t.sent.isEmpty)
    }

    @Test("401 beim Video: klarer Hinweis aufs Token, Rückbau versucht, ID bleibt widerrufbar, Retry mit derselben ID")
    func unauthorized() async throws {
        let f = try await Self.fixture()
        let before = Self.digest(f.package)
        let t = RecordingTransport { _, _ in .success((401, Data("{\"ok\":false,\"error\":\"unauthorized\"}".utf8))) }
        await #expect(throws: ClipShareError.unauthorized) {
            try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
        }
        #expect(t.sent.map(\.method) == ["PUT", "DELETE"])
        #expect(ClipShareError.unauthorized.description.contains("Upload-Token"))
        #expect(ClipShareError.unauthorized.description.contains("bleibt lokal"))
        #expect(ClipShareError.unauthorized.canRetry)
        let pending = try #require(f.package.shareLink())
        #expect(pending.state == .pending && !pending.isLive)
        #expect(Self.digest(f.package) == before)

        // neuer Versuch mit richtigem Token: dieselbe ID, Link live
        let ok = RecordingTransport()
        let link = try await ClipUploader(config: Self.config, transport: ok).upload(f.package, store: f.store)
        #expect(link.remoteID == pending.remoteID && link.isLive)
        #expect(ok.sent.count == 3)
    }

    @Test("500 bei meta.json: halber Link wird per DELETE zurückgebaut, Clip unverändert, erneut versuchbar")
    func serverErrorRollsBack() async throws {
        let f = try await Self.fixture()
        let before = Self.digest(f.package)
        let t = RecordingTransport { n, r in n == 2 ? .success((500, Data("Fehler".utf8))) : RecordingTransport.workerOK(n, r) }
        await #expect(throws: ClipShareError.server(500)) {
            try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
        }
        #expect(t.sent.map(\.method) == ["PUT", "PUT", "PUT", "DELETE"])
        #expect(t.sent[3].path == t.sent[0].path)
        #expect(f.package.shareLink() == nil)   // Rückbau bestätigt: nichts mehr online, nichts zu widerrufen
        #expect(ClipShareError.server(500).canRetry)
        #expect(Self.digest(f.package) == before)
    }

    @Test("Offline und Zeitüberschreitung: deutsche Hinweise, Clip unverändert, kein Link live")
    func offlineAndTimeout() async throws {
        for (code, expected) in [(URLError.Code.notConnectedToInternet, ClipShareError.offline), (.timedOut, .timeout),
                                 (.cannotFindHost, .offline), (.networkConnectionLost, .offline)] {
            let f = try await Self.fixture()
            let before = Self.digest(f.package)
            let t = RecordingTransport { _, _ in .failure(URLError(code)) }
            await #expect(throws: expected) {
                try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
            }
            // Video-PUT ohne Antwort: Rückbau versucht; geht er nicht durch, bleibt die ID als pending widerrufbar
            #expect(t.sent.map(\.method) == ["PUT", "DELETE"])
            #expect(f.package.shareLink()?.state == .pending)
            #expect(Self.digest(f.package) == before)
        }
        #expect(ClipShareError.offline.description == "Keine Verbindung zum Clip-Worker. Erneut versuchen, sobald du online bist. Der Clip bleibt lokal.")
        #expect(ClipShareError.timeout.canRetry && ClipShareError.offline.canRetry)
    }

    @Test("403 vom Worker (zweite Sicherung) und 413: kein Retry-Knopf, Clip bleibt lokal")
    func workerRejects() async throws {
        let f = try await Self.fixture()
        let t = RecordingTransport { _, _ in .success((403, Data("{\"ok\":false,\"error\":\"privacy_local_only\"}".utf8))) }
        await #expect(throws: ClipShareError.rejectedByWorker) {
            try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
        }
        #expect(!ClipShareError.rejectedByWorker.canRetry && !ClipShareError.tooLarge.canRetry)
        #expect(ClipShareError.from(status: 413, body: Data()) == .tooLarge)
        #expect(ClipShareError.from(status: 400, body: Data("{\"error\":\"invalid_id\"}".utf8)) == .badRequest("invalid_id"))
        #expect(ClipShareError.from(status: 201, body: Data()) == nil)
    }

    @Test("meta.json > 512 KiB: Transkript wird vor dem Senden gekürzt, nie über der Grenze; unkürzbar = lokaler Fehler")
    func metaLimit() async throws {
        let long = String(repeating: "Ein sehr langer Satz über das Angebot. ", count: 40)
        let huge = (0..<6000).map { ClipTranscriptSegment(start: Double($0) * 0.001 + 1, end: Double($0) * 0.001 + 1.0005, text: long) }
        let f = try await Self.fixture(transcript: huge)
        let t = RecordingTransport()
        _ = try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
        let meta = try #require(t.sent.first { $0.teil == "meta" })
        #expect(meta.body.count <= ClipWorkerMeta.maxBytes)
        #expect(meta.body.count > ClipWorkerMeta.maxBytes - 4 * 1024)   // so viel wie passt, nicht pauschal leer
        let json = try #require(try JSONSerialization.jsonObject(with: meta.body) as? [String: Any])
        #expect(json["truncated"] as? Bool == true)
        #expect((json["transcript"] as? [Any])?.isEmpty == false)
        #expect((json["chapters"] as? [Any])?.count == 2)

        // ungekürzt wäre es deutlich über 512 KiB gewesen
        let raw = ClipWorkerMeta.make(shared: f.package.manifest.trimmedForShare(), original: f.package.manifest.trim, segments: huge, lang: "de")
        #expect(try JSONEncoder().encode(raw).count > ClipWorkerMeta.maxBytes)

        // passt nicht einmal das nackte Objekt: Fehler vor jedem Request
        let tiny = ClipWorkerMeta(title: "x", lang: "de", privacy: "privat", chapters: [], transcript: [])
        #expect(throws: ClipShareError.metaTooLarge(91)) { try tiny.encoded(limit: 20) }
    }

    @Test("Worker-Adresse: nur https, ohne Pfad; http oder leeres Token gibt keine Konfiguration, ohne Konfiguration 0 Requests")
    func configValidation() async throws {
        #expect(ClipWorkerConfig(base: "http://clips.example.com", token: "t") == nil)
        #expect(ClipWorkerConfig(base: "https://clips.example.com", token: "  ") == nil)
        #expect(ClipWorkerConfig(base: "ftp://x", token: "t") == nil)
        #expect(ClipWorkerConfig(base: "Clips.Example.com/upload/abc?x=1", token: " t ")?.baseURL.absoluteString == "https://clips.example.com")
        #expect(ClipWorkerConfig(base: "Clips.Example.com", token: " t ")?.token == "t")
        let f = try await Self.fixture()
        let t = RecordingTransport()
        await #expect(throws: ClipShareError.notConfigured) {
            try await ClipUploader(config: nil, transport: t).upload(f.package, store: f.store)
        }
        try FileManager.default.removeItem(at: f.share)
        await #expect(throws: ClipShareError.missingFile(f.share.lastPathComponent)) {
            try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
        }
        #expect(t.sent.isEmpty)
    }

    @Test("Zufalls-IDs: 22 Zeichen base64url, passen zum Worker-Muster, nie gleich")
    func remoteIDs() {
        let ids = (0..<500).map { _ in ClipRemoteID.make() }
        #expect(Set(ids).count == 500)
        #expect(ids.allSatisfy { ClipRemoteID.isValid($0) && $0.count == 22 })
        #expect(!ClipRemoteID.isValid("abc") && !ClipRemoteID.isValid("../etc") && !ClipRemoteID.isValid(String(repeating: "a", count: 65)))
        #expect(ClipWorkerRequests.percentEncode("Jürgen & Co / v2") == "J%C3%BCrgen%20%26%20Co%20%2F%20v2")
    }

    @Test("Echter URLSession-Weg über URLProtocol (kein Netz): Methode, Pfad, Bearer und X-Tell-Header kommen an")
    func urlSessionTransport() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let transport = URLSessionClipTransport(configuration: cfg)
        StubURLProtocol.reset()
        let f = try await Self.fixture()
        let link = try await ClipUploader(config: Self.config, transport: transport).upload(f.package, store: f.store)
        try await ClipUploader(config: Self.config, transport: transport).revoke(f.package, store: f.store)
        let seen = StubURLProtocol.seen
        #expect(seen.map(\.method) == ["PUT", "PUT", "PUT", "DELETE"])
        #expect(seen.map(\.url) == ["https://clips.example.com/upload/\(link.remoteID)", "https://clips.example.com/upload/\(link.remoteID)?teil=poster",
                                    "https://clips.example.com/upload/\(link.remoteID)?teil=meta", "https://clips.example.com/upload/\(link.remoteID)"])
        #expect(seen.allSatisfy { $0.headers["Authorization"] == "Bearer geheim-123" })
        #expect(seen[0].headers["X-Tell-Privacy"] == "privat" && seen[0].headers["Content-Type"] == "video/mp4")
        #expect(seen[0].headers["X-Tell-Seconds"] == "10")
        #expect(link.url?.absoluteString == "https://clips.example.com/c/\(link.remoteID)")
    }

    @Test("Fehlendes oder unlesbares Transkript: Marker-Zitate aus Manifest werden nicht ungeprüft veröffentlicht")
    func markerQuotesDroppedWhenTranscriptEmpty() throws {
        var m = ClipManifest(duration: 20, pixelWidth: 640, pixelHeight: 360,
                             source: .window(windowID: 7, title: "Safari", bundleID: "com.apple.Safari"), audio: ClipAudio(),
                             markers: [FrameMarker(time: 12, kind: .arrow, point: CGPoint(x: 0.5, y: 0.5), quote: "Herausgeschnittenes Geheimwort")],
                             profile: .privat, state: .ready, transcript: .ready, title: "Test")
        var trim = ClipTrim(duration: 20)
        trim.setStart(10)
        m.trim = trim
        let meta = ClipWorkerMeta.make(shared: m.trimmedForShare(), original: m.trim, segments: [], lang: "de")
        #expect(meta.chapters.map { $0.title } == ["Markierung 1"])
        let json = String(decoding: try meta.encoded(), as: UTF8.self)
        #expect(!json.contains("Geheimwort"))
    }

    @Test("Worker-Wechsel (auch anderer Port) bricht vor saveLink ab, solange alter pending-Link besteht")
    func workerSwitchBlockedWhilePendingLinkExists() async throws {
        let f = try await Self.fixture()
        let oldLink = ClipShareLink(remoteID: "AbCdEf1234567890_12345", url: nil, workerHost: "clips.example.com:8443", state: .pending)
        try f.store.saveLink(oldLink, for: f.package)
        let transport = RecordingTransport()
        let otherPortConfig = try #require(ClipWorkerConfig(base: "https://clips.example.com:9443", token: "geheim-123"))
        do {
            _ = try await ClipUploader(config: otherPortConfig, transport: transport).upload(f.package, store: f.store)
            Issue.record("expected otherWorker")
        } catch let e as ClipShareError {
            #expect(e == .otherWorker("clips.example.com:8443"))
        }
        #expect(transport.sent.isEmpty)
        #expect(f.package.shareLink() == oldLink)
    }
}

final class StepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [ClipUploader.Step] = []
    func add(_ s: ClipUploader.Step) { lock.withLock { steps.append(s) } }
    var all: [ClipUploader.Step] { lock.withLock { steps } }
}

/// Fängt jeden Request der Test-Session ab und antwortet wie der Worker (nie ein Socket)
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Seen: Sendable { var method: String; var url: String; var headers: [String: String] }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var log: [Seen] = []
    static var seen: [Seen] { lock.withLock { log } }
    static func reset() { lock.withLock { log = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let r = request
        Self.lock.withLock {
            Self.log.append(Seen(method: r.httpMethod ?? "", url: r.url?.absoluteString ?? "", headers: r.allHTTPHeaderFields ?? [:]))
        }
        let id = r.url!.lastPathComponent
        let status = r.httpMethod == "DELETE" ? 200 : 201
        let body = r.httpMethod == "DELETE" ? "{\"ok\":true,\"revoked\":\"\(id)\"}" : "{\"ok\":true,\"url\":\"https://\(r.url!.host!)/c/\(id)\"}"
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                                              headerFields: ["Content-Type": "application/json"])!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
