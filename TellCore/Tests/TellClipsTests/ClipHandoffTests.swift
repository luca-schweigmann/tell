import CoreGraphics
import Foundation
import Testing
@testable import TellClips
import TellCore

/// Synthetischer Clip mit Markierung, Klick, Trim und lokalem Transkript (echte H.264-Datei)
enum ClipFixtures {
    static func recorded(profile: MeetingPrivacyProfile, store: ClipStore, title: String = "Safari: Landingpage Review") async throws -> ClipPackage {
        var s = ClipSynth.Script()
        s.seconds = 3
        s.camera = nil
        s.flashes = []
        s.profile = profile
        s.title = title
        s.clicks = [(1.0, CGPoint(x: 0.62, y: 0.34))]
        s.marks = [(1.6, [.arrow(start: CGPoint(x: 0.3, y: 0.3), end: CGPoint(x: 0.55, y: 0.42))])]
        var p = try await ClipSynth.record(s, store: store)
        let segments = [ClipTranscriptSegment(start: 0, end: 0.4, text: "Das hier ist herausgeschnitten."),
                        ClipTranscriptSegment(start: 0.6, end: 1.4, text: "Schau auf den Kaufen-Knopf."),
                        ClipTranscriptSegment(start: 1.4, end: 2.6, text: "Der Preis springt hier zurück.")]
        try store.saveTranscript(segments, for: p)
        p.manifest.markers = ClipTranscript.annotate(p.manifest.markers, with: segments)
        p.manifest.transcript = .ready
        var trim = ClipTrim(duration: p.manifest.duration)
        trim.setStart(0.5)
        trim.setEnd(2.8)
        p.manifest.trim = trim
        try store.update(p)
        return p
    }
}

@Suite("Clip-Bild + Zitat (D-011 An Coding-Agent, MCP-Frame)", .serialized)
struct ClipHandoffTests {
    @Test("Schlüsselstelle = erste Markierung im Ausschnitt; Zitat nur aus vollständig enthaltenen Abschnitten")
    func moment() async throws {
        let store = ClipPipelineTests.tempStore()
        let p = try await ClipFixtures.recorded(profile: .privat, store: store)
        let key = ClipMoment.keyMoment(p.manifest)
        #expect(abs(key - (1.6 - 0.5)) < 0.05, "\(key)")
        let m = ClipMoment.at(p, time: key)
        #expect(m.markerNumber == 1 && m.marker?.kind == .arrow)
        #expect(m.quote == "Der Preis springt hier zurück.")
        // vor dem Ausschnitt-Beginn Gesagtes kommt nie heraus, auch nicht an Sekunde 0
        #expect(ClipMoment.at(p, time: 0).quote != "Das hier ist herausgeschnitten.")
        #expect(ClipMoment.reference(clip: p.id, time: 1.14) == "tell://clip/\(p.id.uuidString)?t=1.1")
    }

    @Test("Einzelbild framegenau aus clip.mp4 mit eingebrannter Markierung, skaliert, PNG; außerhalb des Ausschnitts = Fehler")
    func frameGrab() async throws {
        let store = ClipPipelineTests.tempStore()
        let p = try await ClipFixtures.recorded(profile: .privat, store: store)
        let image = try await ClipFrameGrab.image(p, at: 1.5, maxWidth: 640, destination: .mcp)
        #expect(image.width == 640 && image.height == 360)
        let full = Pixels(try await ClipFrameGrab.image(p, at: 1.5, destination: .mcp))
        // Pfeilspitze bei (0,55 | 0,42): Vermilion im Bild
        let tip = full.rgb(Int(0.53 * 1280), Int(0.41 * 720))
        #expect(tip.r > tip.g + 60, "Markierung eingebrannt \(tip)")
        let png = try #require(ClipFrameGrab.pngData(image))
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        await #expect(throws: ClipFrameGrab.GrabError.outOfRange(time: 9, length: p.manifest.trim.length)) {
            _ = try await ClipFrameGrab.image(p, at: 9, destination: .mcp)
        }
        let studio = try await ClipFrameGrab.image(p, at: 1.5, style: .obsidian, destination: .mcp)
        #expect(ClipStudioTests.near(Pixels(studio).rgb(4, 4), 0x1B1D24, tolerance: 8))
    }

    @Test("POINT und Kunde: kein Bild, kein Handoff, auch wenn nur das Manifest auf der Platte gesperrt ist", arguments: [MeetingPrivacyProfile.point, .kunde])
    func lockedProfiles(_ profile: MeetingPrivacyProfile) async throws {
        let store = ClipPipelineTests.tempStore()
        let p = try await ClipFixtures.recorded(profile: profile, store: store)
        for d in [ClipSharePolicy.Destination.mcp, .agentComposer, .shareSheet] {
            do {
                _ = try await ClipFrameGrab.image(p, at: 1, destination: d)
                Issue.record("Bild für \(profile) nach \(d)")
            } catch let e as ClipFrameGrab.GrabError {
                guard case .localOnly = e else { Issue.record("\(e)"); continue }
            }
        }
        await #expect(throws: ClipFrameGrab.GrabError.self) { _ = try await ClipAgentHandoff.make(p) }
        // im Speicher umgebaut (privat), auf der Platte weiter gesperrt: bleibt gesperrt
        var forged = p
        forged.manifest.profile = .privat
        do {
            _ = try await ClipAgentHandoff.make(forged)
            Issue.record("Handoff für umgebautes \(profile)-Paket")
        } catch let e as ClipFrameGrab.GrabError {
            guard case .localOnly = e else { Issue.record("\(e)"); return }
        }
        // lokales Abspielen bleibt erlaubt
        #expect(try await ClipFrameGrab.image(p, at: 1, destination: .localPlayback).width == 1280)
    }

    @Test("An Coding-Agent: PNG, Titel, Stelle, Markierung, wörtliches Zitat und tell://-Adresse, kein Originalpfad, ohne Gedankenstriche")
    func handoff() async throws {
        let store = ClipPipelineTests.tempStore()
        let p = try await ClipFixtures.recorded(profile: .privat, store: store)
        let h = try await ClipAgentHandoff.make(p)
        #expect(h.png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        let text = h.text
        #expect(text.contains("Clip „Safari: Landingpage Review“, Stelle 0:01 (Markierung 1)"), "\(text)")
        #expect(text.contains("Gesagt: „Der Preis springt hier zurück.“"))
        // P1 #3: nie der Pfad zum ungeschnittenen Original (herausgeschnittene Bilder und Ton blieben sonst offen)
        #expect(!text.contains(p.videoURL.path) && !text.contains(p.url.path) && !text.contains(ClipPackage.videoName))
        #expect(!text.contains("Video:") && !text.contains("bei 1.6 s"))
        #expect(text.contains("In Tell: tell://clip/\(p.id.uuidString)?t=1.1"))
        #expect(!text.contains("–") && !text.contains("—"))
        #expect(!text.contains("herausgeschnitten"))
    }
}

@Suite("Verbindung testen: eigener Clip-Worker (BYO R2)", .serialized)
struct ClipConnectionTests {
    static let config = ClipWorkerConfig(base: "https://clips.example.com", token: "geheim-123")!

    static func status(_ code: Int, _ body: String = "") async -> (ClipConnectionStatus, RecordingTransport) {
        let t = RecordingTransport { _, _ in .success((code, Data(body.utf8))) }
        return (await ClipUploader(config: config, transport: t).testConnection(), t)
    }

    @Test("Ein einziger Request: PUT /upload/tell.probe ohne Body, mit Bearer, ohne Privacy-Header; ID ist nie gültig")
    func probeShape() async throws {
        let (s, t) = await Self.status(400, #"{"ok":false,"error":"invalid_id"}"#)
        #expect(s == .ok(host: "clips.example.com") && s.isOK)
        #expect(t.sent.count == 1)
        let r = try #require(t.sent.first)
        #expect(r.method == "PUT" && r.path == "/upload/tell.probe" && r.body.isEmpty)
        #expect(r.header("Authorization") == "Bearer geheim-123")
        #expect(r.header("X-Tell-Privacy") == nil && r.teil == nil)
        #expect(!ClipRemoteID.isValid(ClipUploader.probeID), "Worker lehnt die ID vor jedem Bucket-Zugriff ab")
        #expect(r.request.timeoutInterval == ClipUploader.probeTimeout)
    }

    @Test("Antworten: falsches Token, fremde Adresse, Weiterleitung, Serverfehler, offline, Zeitüberschreitung")
    func outcomes() async {
        #expect(await Self.status(401, #"{"ok":false,"error":"unauthorized"}"#).0 == .unauthorized)
        // 403 kommt von einem Schutz vor dem Worker (Cloudflare Access, WAF), nicht vom Worker selbst
        let forbidden = await Self.status(403, "<html>Access denied</html>").0
        #expect(forbidden == .forbidden && !forbidden.tokenProblem)
        #expect(forbidden.message.contains("403") && forbidden.message.contains("Cloudflare Access")
                && !forbidden.message.contains("kein Tell-Clip-Worker"), "\(forbidden.message)")
        #expect(await Self.status(404).0 == .notAWorker(status: 404))
        #expect(await Self.status(405).0 == .notAWorker(status: 405))
        #expect(await Self.status(400, #"{"error":"bad"}"#).0 == .notAWorker(status: 400))
        #expect(await Self.status(201, #"{"ok":true}"#).0 == .notAWorker(status: 201))
        #expect(await Self.status(302).0 == .redirected)
        #expect(await Self.status(503).0 == .server(status: 503))
        for (code, want) in [(URLError.Code.notConnectedToInternet, ClipConnectionStatus.offline), (.cannotFindHost, .offline), (.timedOut, .timeout)] {
            let t = RecordingTransport { _, _ in .failure(URLError(code)) }
            #expect(await ClipUploader(config: Self.config, transport: t).testConnection() == want)
        }
        #expect(await ClipUploader(config: nil, transport: RecordingTransport()).testConnection() == .notConfigured)
    }

    @Test("Eingabe vor dem Sichern: http, leer und kaputte Adresse ohne Request; https geht genau an den Host")
    func addressValidation() async throws {
        let t = RecordingTransport { _, _ in .success((400, Data(#"{"error":"invalid_id"}"#.utf8))) }
        #expect(await ClipUploader.testConnection(address: "http://clips.example.com", token: "x", transport: t) == .insecure)
        #expect(await ClipUploader.testConnection(address: "", token: "x", transport: t) == .notConfigured)
        #expect(await ClipUploader.testConnection(address: "clips.example.com", token: "  ", transport: t) == .notConfigured)
        #expect(await ClipUploader.testConnection(address: "https://", token: "x", transport: t) == .invalidAddress)
        #expect(t.sent.isEmpty)
        #expect(await ClipUploader.testConnection(address: " Clips.Example.com/pfad?x=1 ", token: "tok", transport: t) == .ok(host: "clips.example.com"))
        #expect(t.sent.map { $0.request.url?.absoluteString } == ["https://clips.example.com/upload/tell.probe"])
    }

    @Test("Echte URLSession: 302 auf fremden Host wird nie verfolgt, Token bleibt beim Worker")
    func redirectNeverFollowed() async {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RedirectURLProtocol.self]
        RedirectURLProtocol.reset()
        let s = await ClipUploader(config: Self.config, transport: URLSessionClipTransport(configuration: cfg)).testConnection()
        #expect(s == .redirected)
        #expect(!RedirectURLProtocol.seen.contains { $0.host == "evil.example.net" })
    }

    @Test("Texte: ruhiges Deutsch ohne Gedankenstriche, Token nie im Text")
    func messages() {
        let all: [ClipConnectionStatus] = [.ok(host: "clips.example.com"), .notConfigured, .invalidAddress, .insecure, .unauthorized, .forbidden,
                                           .redirected, .notAWorker(status: 404), .server(status: 500), .offline, .timeout, .network("x")]
        for s in all {
            #expect(!s.message.isEmpty && !s.message.contains("–") && !s.message.contains("—") && !s.message.contains("geheim"))
        }
        #expect(ClipConnectionStatus.unauthorized.tokenProblem && !ClipConnectionStatus.offline.tokenProblem)
    }
}
