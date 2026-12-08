import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import TellClips
import TellCore

/// Regressionen aus dem Astra-Review (D-013): nichts Herausgeschnittenes im Link, keine verwaisten Uploads,
/// Upload an das geprüfte Paket gebunden, keine Weiterleitungen, Kamera-Callback ohne Race, kein 0-Bild-Clip.
@Suite("Clip-Share: Härtung nach Review (Poster, Transkript, Rückbau, Redirects, Races)", .serialized)
struct ClipShareHardeningTests {
    static let config = ClipUploaderTests.config

    static func rgb(ofJPEG data: Data) throws -> (r: Int, g: Int, b: Int) {
        let src = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = try #require(CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // Mitte des Bildes auf 1×1 Pixel
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: -CGFloat(image.width) / 2 + 0.5, y: -CGFloat(image.height) / 2 + 0.5,
                                   width: CGFloat(image.width), height: CGFloat(image.height)))
        return (Int(px[0]), Int(px[1]), Int(px[2]))
    }

    // MARK: P1 #1 Poster

    @Test("Trim-Start: Poster kommt aus dem getrimmten share.mp4, nie das rohe thumbnail.jpg mit herausgeschnittenem Bild")
    func posterFromTrimmedExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tellclips-poster-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ClipStore(root: root, keys: InMemoryJournalKey())
        var m = ClipManifest(duration: 2, pixelWidth: 320, pixelHeight: 180, source: .display(displayID: 1),
                             audio: ClipAudio(microphone: false, systemAudio: false), profile: .privat, state: .ready, transcript: .none,
                             title: "Poster")
        m.trim = ClipTrim(start: 1, end: 2, duration: 2)
        let dir = root.appendingPathComponent("\(m.id.uuidString).\(ClipPackage.pathExtension)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pkg = try store.register(m, in: dir)
        let red = CGColor(srgbRed: 0.9, green: 0.05, blue: 0.05, alpha: 1), blue = CGColor(srgbRed: 0.05, green: 0.1, blue: 0.9, alpha: 1)
        // erste Sekunde rot (wird herausgeschnitten), danach blau
        try await ClipUploaderTests.writeMP4(pkg.videoURL, seconds: 2, width: 320, height: 180) { $0 < 1 ? red : blue }
        // rohes Vorschaubild wie aus der Aufnahme (bei 0,8 s): rot
        let rawThumb = try #require(await ClipExporter.thumbnail(of: pkg.videoURL, at: 0.5))
        #expect(ClipThumbnail.writeJPEG(rawThumb, to: pkg.thumbnailURL))
        let rawRGB = try Self.rgb(ofJPEG: try Data(contentsOf: pkg.thumbnailURL))
        #expect(rawRGB.r > rawRGB.b + 80, "Ausgangslage: rohes Poster ist rot \(rawRGB)")

        try store.bindContentForTesting(pkg)
        let export = try await ClipExporter.export(pkg, autoZoom: false)
        let t = RecordingTransport()
        _ = try await ClipUploader(config: Self.config, transport: t).upload(pkg, export: export, store: store)
        let poster = try #require(t.sent.first { $0.teil == "poster" })
        #expect(poster.body != (try Data(contentsOf: pkg.thumbnailURL)))
        let c = try Self.rgb(ofJPEG: poster.body)
        #expect(c.b > c.r + 80, "Poster zeigt den Ausschnitt (blau), nicht die herausgeschnittene rote Sekunde: \(c)")
    }

    @Test("Poster lässt sich nicht aus share.mp4 ziehen: kein ?teil=poster, kein Ersatz aus thumbnail.jpg")
    func posterOmittedWhenExtractionFails() async throws {
        let f = try await ClipUploaderTests.fixture()
        try Data(repeating: 0xB2, count: 150_000).write(to: f.share)   // kein lesbares Video
        let t = RecordingTransport()
        let link = try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
        #expect(t.sent.map(\.teil) == [nil, "meta"])
        #expect(link.isLive)
    }

    // MARK: P1 #2 Transkript

    @Test("Transkript: Abschnitt über dem Trim-Rand (8…12 s, Start 10 s) fehlt in meta.json, 12…15 s wird zu 2…5 s")
    func transcriptBoundaryExcluded() async throws {
        let segs = [ClipTranscriptSegment(start: 8, end: 12, text: "geheimer Satz über den Rand"),
                    ClipTranscriptSegment(start: 12, end: 15, text: "Das bleibt drin."),
                    ClipTranscriptSegment(start: 18, end: 21, text: "Ende über den Rand")]
        let trim = ClipTrim(start: 10, end: 20, duration: 25)
        let inside = ClipTranscript.contained(segs, in: trim)
        #expect(inside == [ClipTranscriptSegment(start: 2, end: 5, text: "Das bleibt drin.")])

        var m = ClipManifest(duration: 25, pixelWidth: 1280, pixelHeight: 720, source: .display(displayID: 1), audio: ClipAudio(),
                             markers: [FrameMarker(time: 11, kind: .arrow, point: .zero, quote: "geheimer Satz über den Rand"),
                                       FrameMarker(time: 13, kind: .pin, point: .zero, quote: "Das bleibt drin.")],
                             profile: .privat, state: .ready, transcript: .ready)
        m.trim = trim
        let meta = ClipWorkerMeta.make(shared: m.trimmedForShare(), original: trim, segments: segs, lang: "de")
        let json = String(decoding: try meta.encoded(), as: UTF8.self)
        #expect(meta.transcript == [ClipWorkerMeta.Line(t: 2, text: "Das bleibt drin.")])
        #expect(meta.chapters.map(\.title) == ["Markierung 1", "Das bleibt drin."])
        #expect(!json.contains("geheim") && !json.contains("Ende über den Rand"))

        // auch über den echten Upload
        let f = try await ClipUploaderTests.fixture(transcript: [ClipTranscriptSegment(start: 0.5, end: 1.5, text: "geheimer Anfang"),
                                                                 ClipTranscriptSegment(start: 10.5, end: 11.5, text: "geheimes Ende"),
                                                                 ClipTranscriptSegment(start: 2, end: 3, text: "Mitte")])
        let t = RecordingTransport()
        _ = try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
        let body = String(decoding: try #require(t.sent.first { $0.teil == "meta" }).body, as: UTF8.self)
        #expect(!body.contains("geheim") && body.contains("Mitte"))
    }

    // MARK: P1 #3 Rückbau, link.json

    @Test("Antwort aufs Video-PUT geht verloren: DELETE räumt auf, danach nichts mehr zu widerrufen")
    func lostVideoResponseTriggersDelete() async throws {
        for code in [URLError.Code.timedOut, .networkConnectionLost] {
            let f = try await ClipUploaderTests.fixture()
            let t = RecordingTransport { n, r in n == 0 ? .failure(URLError(code)) : RecordingTransport.workerOK(n, r) }
            await #expect(throws: ClipShareError.self) {
                try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
            }
            #expect(t.sent.map(\.method) == ["PUT", "DELETE"])
            #expect(t.sent[1].path == t.sent[0].path)
            #expect(f.package.shareLink() == nil)
        }
    }

    @Test("Rückbau scheitert auch: ID bleibt als pending in link.json, Widerrufen räumt später ab")
    func failedRollbackKeepsRevocablePending() async throws {
        let f = try await ClipUploaderTests.fixture()
        let t = RecordingTransport { n, r in
            if r.httpMethod == "DELETE" { return .failure(URLError(.notConnectedToInternet)) }
            return n == 1 ? .failure(URLError(.timedOut)) : RecordingTransport.workerOK(n, r)   // Poster hängt
        }
        await #expect(throws: ClipShareError.timeout) {
            try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
        }
        #expect(t.sent.map(\.method) == ["PUT", "PUT", "DELETE"])
        let pending = try #require(f.package.shareLink())
        #expect(pending.state == .pending && !pending.isLive)
        #expect("/upload/\(pending.remoteID)" == t.sent[0].path)

        let ok = RecordingTransport()
        try await ClipUploader(config: Self.config, transport: ok).revoke(f.package, store: f.store)
        #expect(ok.sent.map(\.method) == ["DELETE"] && ok.sent[0].path == "/upload/\(pending.remoteID)")
        #expect(f.package.shareLink() == nil)
    }

    @Test("ID steht vor dem ersten PUT in link.json; Schreibfehler = sauberer Fehler statt Link ohne gespeicherte ID")
    func linkWriteFailures() async throws {
        // a) link.json vor dem Upload nicht schreibbar: kein einziger Request
        let f = try await ClipUploaderTests.fixture()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.package.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.package.url.path) }
        let t = RecordingTransport()
        do {
            _ = try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
            Issue.record("Upload ohne gespeicherte ID")
        } catch let e as ClipShareError {
            guard case .linkNotSaved = e else { Issue.record("falscher Fehler \(e)"); return }
            #expect(e.canRetry && e.description.contains("Kein Link ist aktiv"))
        }
        #expect(t.sent.isEmpty)
        #expect(f.package.shareLink() == nil)

        // b) pending wird vor dem ersten PUT gespeichert …
        let g = try await ClipUploaderTests.fixture()
        let seenPending = RecordingTransport { n, r in
            .success((g.package.shareLink()?.state == .pending ? 201 : 599, Data("{\"ok\":true}".utf8)))
        }
        _ = try await ClipUploader(config: Self.config, transport: seenPending).upload(g.package, store: g.store)
        #expect(g.package.shareLink()?.isLive == true)

        // … c) und scheitert erst das Schreiben von „live“: Link geht sofort wieder herunter, nie als live gemeldet
        let h = try await ClipUploaderTests.fixture()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: h.package.url.path) }
        let path = h.package.url.path
        let late = RecordingTransport()
        await #expect(throws: ClipShareError.self) {
            _ = try await ClipUploader(config: Self.config, transport: late).upload(h.package, store: h.store) { step in
                if step == .meta { try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path) }
            }
        }
        #expect(late.sent.map(\.method) == ["PUT", "PUT", "PUT", "DELETE"])
        #expect(h.package.shareLink()?.isLive != true)
    }

    // MARK: P1 #4 Bindung an das Paket, Redirects

    @Test("Profil im Speicher geschönt (privat), Manifest auf der Platte POINT: lokal abgelehnt, 0 Requests")
    func uploadBoundToPackageOnDisk() async throws {
        let f = try await ClipUploaderTests.fixture(profile: .point)
        var forged = f.package
        forged.manifest.profile = .privat
        let t = RecordingTransport()
        await #expect(throws: ClipShareError.privacyLocalOnly("Lokal bleibt auf diesem Mac.")) {
            try await ClipUploader(config: Self.config, transport: t).upload(forged, store: f.store)
        }
        // fremder Ordner ohne Manifest: ebenfalls kein Request
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("tellclips-forged-\(UUID().uuidString).tellclip")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let stray = ClipPackage(url: empty, manifest: forged.manifest)
        try FileManager.default.copyItem(at: f.share, to: stray.shareURL)
        await #expect(throws: ClipShareError.missingFile("manifest.json")) {
            try await ClipUploader(config: Self.config, transport: t).upload(stray, store: f.store)
        }
        #expect(t.sent.isEmpty)
    }

    @Test("HTTP-Weiterleitung (302 auf fremden Host): wird nie verfolgt, Body und Bearer bleiben beim Worker")
    func redirectsRejected() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RedirectURLProtocol.self]
        RedirectURLProtocol.reset()
        let f = try await ClipUploaderTests.fixture()
        let transport = URLSessionClipTransport(configuration: cfg)
        await #expect(throws: ClipShareError.badResponse) {
            try await ClipUploader(config: Self.config, transport: transport).upload(f.package, store: f.store)
        }
        let hosts = RedirectURLProtocol.seen.map(\.host)
        #expect(!hosts.isEmpty && hosts.allSatisfy { $0 == "clips.example.com" }, "\(hosts)")
        #expect(!RedirectURLProtocol.seen.contains { $0.host == "evil.example.net" })
        // auch direkt am Delegate: jede Weiterleitung wird mit nil beantwortet
        let blocker = ClipRedirectBlocker()
        let task = URLSession.shared.dataTask(with: URL(string: "https://clips.example.com")!)
        let decision = Decision()
        blocker.urlSession(URLSession.shared, task: task,
                           willPerformHTTPRedirection: HTTPURLResponse(url: URL(string: "https://clips.example.com")!, statusCode: 302,
                                                                       httpVersion: nil, headerFields: nil)!,
                           newRequest: URLRequest(url: URL(string: "https://evil.example.net")!)) { decision.set($0) }
        #expect(decision.called && decision.request == nil)
    }

    // MARK: #6 Offline-Widerruf

    @Test("Widerruf eines POINT/Kunde-Pakets (link.json untergeschoben): kein Request", arguments: [MeetingPrivacyProfile.point, .kunde])
    func offlineRevokeSendsNothing(_ profile: MeetingPrivacyProfile) async throws {
        let f = try await ClipUploaderTests.fixture(profile: profile)
        try f.store.saveLink(ClipShareLink(remoteID: ClipRemoteID.make(), url: URL(string: "https://clips.example.com/c/x"),
                                           workerHost: "clips.example.com", state: .live), for: f.package)
        let t = RecordingTransport()
        await #expect(throws: ClipShareError.self) {
            try await ClipUploader(config: Self.config, transport: t).revoke(f.package, store: f.store)
        }
        #expect(t.sent.isEmpty)
    }

    // MARK: P1 #5 onCameraLost

    static func session(_ st: ClipStore) throws -> ClipRecordingSession {
        try ClipRecordingSession(configuration: ClipEdgeCaseTests.config(microphone: false), store: st)
    }

    @Test("onCameraLost: nach dem Löschen kein Aufruf mehr; gleichzeitiges Setzen, Löschen und Ausfall ohne Race")
    func cameraLostCallbackSynchronized() async throws {
        let st = ClipEdgeCaseTests.store()
        defer { try? FileManager.default.removeItem(at: st.root) }
        // gelöscht vor dem Ausfall: nie aufgerufen
        let s = try Self.session(st)
        let calls = Counter()
        s.onCameraLost = { _ in calls.add() }
        s.start(atHost: 10)
        s.onCameraLost = nil
        s.cameraLost(host: 10.5)
        #expect(s.isCameraLost)   // Queue ist durch
        #expect(calls.value == 0)
        s.cancel()

        // Callback löscht sich selbst auf der Session-Queue: kein Deadlock, genau ein Aufruf
        let s2 = try Self.session(st)
        let calls2 = Counter()
        s2.onCameraLost = { [weak s2] _ in calls2.add(); s2?.onCameraLost = nil }
        s2.start(atHost: 10)
        s2.cameraLost(host: 10.2)
        #expect(s2.isCameraLost && calls2.value == 1 && s2.onCameraLost == nil)
        s2.cancel()

        // Belastung: Ausfall von mehreren Threads, während andere den Callback setzen und löschen
        for _ in 0..<5 {
            let s3 = try Self.session(st)
            let calls3 = Counter()
            s3.start(atHost: 10)
            DispatchQueue.concurrentPerform(iterations: 200) { i in
                switch i % 3 {
                case 0: s3.onCameraLost = { _ in calls3.add() }
                case 1: s3.onCameraLost = nil
                default: s3.cameraLost(host: 10 + Double(i) / 1000)
                }
            }
            #expect(s3.isCameraLost)
            #expect(calls3.value <= 1)   // einmal pro Aufnahme, nie doppelt
            s3.cancel()
        }
    }

    // MARK: #8 Null-Bild

    @Test("Stopp vor dem ersten Bild und Ersatzbild scheitert: typisierter Fehler, keine 0-Bild-MP4 im Verlauf")
    func zeroFrameFallbackFails() async throws {
        let st = ClipEdgeCaseTests.store()
        defer { try? FileManager.default.removeItem(at: st.root) }
        let s = try Self.session(st)
        s.failFallbackFrameForTesting = true
        s.start(atHost: 1)
        await #expect(throws: ClipRecordingSession.FinishError.noFrames) { _ = try await s.finish() }
        #expect(st.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: s.partialURL.appendingPathComponent(ClipPackage.videoName).path))
        let partial = try #require(st.load(s.partialURL))
        #expect(partial.manifest.state == .partial(reason: ClipRecordingSession.FinishError.noFrames.description))
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

final class Decision: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var req: URLRequest?
    func set(_ r: URLRequest?) { lock.withLock { done = true; req = r } }
    var called: Bool { lock.withLock { done } }
    var request: URLRequest? { lock.withLock { req } }
}

/// Worker hinter einem bösen Proxy: jede Antwort ist ein 302 auf einen fremden Host. Folgt die Sitzung, sieht dieser
/// Stub den Request auf `evil.example.net` (nie ein Socket).
final class RedirectURLProtocol: URLProtocol, @unchecked Sendable {
    struct Seen: Sendable { var host: String; var auth: String? }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var log: [Seen] = []
    static var seen: [Seen] { lock.withLock { log } }
    static func reset() { lock.withLock { log = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let r = request
        let host = r.url?.host ?? ""
        Self.lock.withLock { Self.log.append(Seen(host: host, auth: r.value(forHTTPHeaderField: "Authorization"))) }
        if host == "evil.example.net" {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: r.url!, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{\"ok\":true}".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var target = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)!
        target.host = "evil.example.net"
        let response = HTTPURLResponse(url: r.url!, statusCode: 302, httpVersion: "HTTP/1.1",
                                       headerFields: ["Location": target.url!.absoluteString])!
        var next = r
        next.url = target.url
        client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
