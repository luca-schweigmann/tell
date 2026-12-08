import AVFoundation
import Foundation
import TellClips
import TellCore

/// Selftest Tell Clips Beta: Share-Link-Protokoll gegen einen Mitschreiber (kein Netz), POINT/Kunde ohne einen Request,
/// Fehlerpfade lassen den Clip unberührt, Null-Bild-Stopp und Unterbrechung ergeben abspielbare Clips.
@MainActor
enum ClipsSelfTest {
    final class Counting: ClipHTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [URLRequest] = []
        let fail: URLError.Code?
        init(fail: URLError.Code? = nil) { self.fail = fail }
        var requests: [URLRequest] { lock.withLock { log } }
        func send(_ request: URLRequest, body: ClipHTTPBody) async throws -> (Data, HTTPURLResponse) {
            lock.withLock { log.append(request) }
            if let fail { throw URLError(fail) }
            let id = request.url!.lastPathComponent
            let status = request.httpMethod == "DELETE" ? 200 : 201
            let body = Data("{\"ok\":true,\"url\":\"https://\(request.url!.host!)/c/\(id)\"}".utf8)
            return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// Antwortet wie ein echter Worker auf den Verbindungstest (400 invalid_id nach geprüftem Token)
    final class Probe: ClipHTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [URLRequest] = []
        var requests: [URLRequest] { lock.withLock { log } }
        func send(_ request: URLRequest, body: ClipHTTPBody) async throws -> (Data, HTTPURLResponse) {
            lock.withLock { log.append(request) }
            return (Data("{\"ok\":false,\"error\":\"invalid_id\"}".utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
        }
    }

    static func run(report: (String, Bool, String) -> Void) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-selftest-clips-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ClipStore(root: root, keys: InMemoryJournalKey())   // Selftest fasst den echten Schlüsselbund nie an
        let config = ClipWorkerConfig(base: "https://clips.example.com", token: "selftest")!

        func package(_ profile: MeetingPrivacyProfile) async throws -> ClipPackage {
            let m = ClipManifest(duration: 0.2, pixelWidth: 160, pixelHeight: 90, source: .display(displayID: 1), audio: ClipAudio(),
                                 profile: profile, state: .ready, title: "Selftest")
            let dir = root.appendingPathComponent("\(m.id.uuidString).tellclip", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // echtes kleines clip.mp4 vor dem Siegeln (das Siegel bindet seinen Hash); geteilt wird ein Export daraus
            let w = try ClipWriter(url: dir.appendingPathComponent(ClipPackage.videoName), width: 160, height: 90, fps: 30, audio: false, realtime: false)
            for i in 0..<6 { if let pb = w.makePixelBuffer() { w.appendVideo(pb, at: Double(i) / 30) } }
            try await w.finish(endTime: 0.2)
            let p = try store.register(m, in: dir)
            try Data(repeating: 2, count: 512).write(to: p.thumbnailURL)
            return p
        }

        do {
            var blocked = 0
            let t = Counting()
            for profile in [MeetingPrivacyProfile.point, .kunde] {
                let p = try await package(profile)
                do { _ = try await ClipUploader(config: config, transport: t).upload(p, export: try await ClipExporter.export(p), store: store) }
                catch let e as ClipShareError {
                    if case .privacyLocalOnly = e { blocked += 1 }
                }
            }
            report("Clips: Firma und Kunde lokal abgelehnt, 0 Requests", blocked == 2 && t.requests.isEmpty, "Requests \(t.requests.count)")

            let p = try await package(.privat)
            let ok = Counting()
            let up = ClipUploader(config: config, transport: ok)
            let export = try await ClipExporter.export(p)
            let link = try await up.upload(p, export: export, store: store)
            try await up.revoke(p, store: store)
            let shape = ok.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")\($0.url?.query.map { "?" + $0 } ?? "")" }
            let id = link.remoteID
            report("Clips: Link = PUT Video, PUT ?teil=poster, PUT ?teil=meta, Widerruf = DELETE",
                   shape == ["PUT /upload/\(id)", "PUT /upload/\(id)?teil=poster", "PUT /upload/\(id)?teil=meta", "DELETE /upload/\(id)"]
                   && ok.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer selftest" }
                   && p.shareLink() == nil && !FileManager.default.fileExists(atPath: export.url.path), shape.joined(separator: ", "))

            let q = try await package(.genai)
            let before = try Data(contentsOf: q.videoURL)
            var offline = false
            let qExport = try await ClipExporter.export(q)
            do { _ = try await ClipUploader(config: config, transport: Counting(fail: .notConnectedToInternet)).upload(q, export: qExport, store: store) }
            catch let e as ClipShareError { offline = e == .offline && e.canRetry }
            let after = try Data(contentsOf: q.videoURL)
            report("Clips: offline = Hinweis mit Retry, Clip unverändert, kein Link live",
                   offline && after == before && q.shareLink()?.isLive != true && !FileManager.default.fileExists(atPath: qExport.url.path), "")

            // D-011 und MCP: POINT/Kunde ergeben weder Bild noch Übergabe, bevor die Videodatei geöffnet wird
            var locked = 0
            for profile in [MeetingPrivacyProfile.point, .kunde] {
                let p = try await package(profile)
                do { _ = try await ClipAgentHandoff.make(p) } catch let e as ClipFrameGrab.GrabError { if case .localOnly = e { locked += 1 } }
                do { _ = try await ClipFrameGrab.image(p, at: 0, destination: .mcp) } catch let e as ClipFrameGrab.GrabError { if case .localOnly = e { locked += 1 } }
            }
            report("Clips: An Coding-Agent und MCP-Bild für Firma und Kunde gesperrt", locked == 4, "gesperrt \(locked)/4")

            // Astra P1 #1: Manifest auf der Platte auf privat umgeschrieben, Profil-Siegel belegt POINT: bleibt gesperrt
            let victim = try await package(.point)
            var rewritten = victim.manifest
            rewritten.profile = .privat
            try store.writeManifest(rewritten, in: victim.url)
            var forgedLocked = 0
            if let forged = store.load(victim.url) {
                do { _ = try await ClipAgentHandoff.make(forged) } catch let e as ClipFrameGrab.GrabError { if case .localOnly = e { forgedLocked += 1 } }
                do { _ = try await ClipFrameGrab.image(forged, at: 0, destination: .mcp) } catch let e as ClipFrameGrab.GrabError { if case .localOnly = e { forgedLocked += 1 } }
                if !forged.allows(.mcp), !forged.allows(.cloudLink) { forgedLocked += 1 }
            }
            report("Clips: umgeschriebenes Manifest (Firma → privat) bleibt über das Profil-Siegel gesperrt", forgedLocked == 3,
                   "gesperrt \(forgedLocked)/3")

            // Verbindung testen: genau ein nicht verändernder Request, Ergebnis aus der Worker-Antwort
            let probe = Probe()
            let status = await ClipUploader(config: config, transport: probe).testConnection()
            let sent = probe.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }
            report("Clips: Verbindung testen = PUT /upload/tell.probe mit Bearer, Antwort invalid_id = Verbindung steht",
                   status.isOK && sent == ["PUT /upload/tell.probe"]
                   && probe.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer selftest", sent.joined(separator: ", "))
        } catch {
            report("Clips: Share-Link-Selftest", false, "\(error)")
        }

        do {
            let cfg = ClipRecordingSession.Configuration(width: 320, height: 180, source: .display(displayID: 1), audio: ClipAudio(microphone: false),
                                                         camera: nil, profile: .privat, pointScale: 1, realtime: false)
            let s = try ClipRecordingSession(configuration: cfg, store: store)
            s.start(atHost: 1)
            let pkg = try await s.finish(interruption: .sourceGone)
            let frames = try await AVURLAsset(url: pkg.videoURL).loadTracks(withMediaType: .video).first?.load(.timeRange).duration.seconds ?? 0
            report("Clips: Stopp ohne Bild + Quelle weg = abspielbare Teilaufnahme im Verlauf",
                   frames > 0 && pkg.manifest.state == .partial(reason: ClipInterruption.sourceGone.reason) && store.list().contains { $0.id == pkg.id },
                   ClipInterruption.sourceGone.notice)
        } catch {
            report("Clips: Null-Bild-Stopp", false, "\(error)")
        }
    }
}
