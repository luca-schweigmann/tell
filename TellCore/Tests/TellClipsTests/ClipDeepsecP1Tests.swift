import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import TellClips
import TellCore

/// Regressionstests für die deepsec-P1-Befunde (je Befund mindestens ein Test)
@Suite("deepsec P1: Trim, Exportdatei, link.json, UUID-Kollision, Inhalts-Siegel", .serialized)
struct ClipDeepsecP1Tests {
    static let config = ClipWorkerConfig(base: "https://clips.example.com/", token: "geheim-123")!

    /// Echte kleine Aufnahme (H.264, 2 s, eine Markierung bei 0,6 s)
    static func recorded(_ store: ClipStore, profile: MeetingPrivacyProfile = .privat, seconds: Double = 2) async throws -> ClipPackage {
        var s = ClipSynth.Script()
        s.seconds = seconds
        s.width = 320
        s.height = 180
        s.camera = nil
        s.flashes = []
        s.profile = profile
        s.title = "Aufnahme"
        s.marks = [(0.6, [.arrow(start: CGPoint(x: 0.3, y: 0.3), end: CGPoint(x: 0.55, y: 0.42))])]
        return try await ClipSynth.record(s, store: store)
    }

    static func sha(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    static func duration(ofMP4 data: Data) async throws -> Double {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tell-dur-\(UUID().uuidString).mp4")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await AVURLAsset(url: url).load(.duration).seconds
    }

    // MARK: 1 · ClipsController.swift:514 – Transkription überschreibt nie den gesicherten Trim

    @Test("Transkription endet nach dem Kürzen: Trim, Titel, Look und Profil bleiben, nur Status und Zitate kommen dazu")
    func transcriptionKeepsSavedTrim() async throws {
        let store = ClipPipelineTests.tempStore()
        let atStop = try await Self.recorded(store)   // Stand bei Aufnahmeende, den die Hintergrund-Transkription hält
        #expect(atStop.manifest.markers.first?.quote == nil)

        // Nutzer kürzt und benennt um, während die Transkription noch läuft
        var trim = ClipTrim(duration: atStop.manifest.duration)
        trim.setStart(0.4)
        trim.setEnd(1.5)
        try store.modify(atStop) { m in
            m.trim = trim
            m.title = "Gekürzt"
            m.studioStyle = .obsidian
        }

        let segments = [ClipTranscriptSegment(start: 0.4, end: 1.0, text: "Hier ist der Knopf.")]
        let final = try store.applyTranscript(segments, to: atStop)
        let disk = try #require(store.load(atStop.url))
        for m in [final.manifest, disk.manifest] {
            #expect(m.trim == trim, "gesicherter Trim bleibt")
            #expect(m.title == "Gekürzt" && m.studioStyle == .obsidian && m.profile == .privat)
            #expect(m.transcript == .ready)
            #expect(m.markers.first?.quote == "Hier ist der Knopf.")
        }
        #expect(disk.sealedProfile == .privat)
        #expect(ClipProfileSeal.denial(disk, for: .mcp) == nil, "legales Transkript-Update ist neu gesiegelt")

        // ohne Modell: nur der Status, Trim bleibt ebenfalls
        let other = try await Self.recorded(store)
        try store.modify(other) { $0.trim = trim }
        let unavailable = try store.setTranscriptState(.unavailable, for: other)
        #expect(unavailable.manifest.trim == trim && unavailable.manifest.transcript == .unavailable)
        #expect(store.load(other.url)?.manifest.trim == trim)

        // `modify` kann ID und Profil nie ändern
        let m = try store.modify(other) { $0.profile = .point; $0.id = UUID() }
        #expect(m.manifest.profile == .privat && m.id == other.id)
    }

    // MARK: 2 · ClipUploader.swift:476 – eigene Exportdatei je Freigabe

    @Test("Paralleler Export mit längerem Schnitt überschreibt nie die Datei des Link-Uploads; Exportdatei danach weg")
    func ownExportFilePerShare() async throws {
        let store = ClipPipelineTests.tempStore()
        let pkg = try await Self.recorded(store, seconds: 2)
        var short = pkg
        short.manifest.trim = ClipTrim(start: 0.2, end: 0.8, duration: pkg.manifest.duration)
        let forLink = try await ClipExporter.export(short)
        // Teilen-Menü exportiert gleichzeitig den ganzen Clip
        let forSheet = try await ClipExporter.export(pkg)
        #expect(forLink.url != forSheet.url)
        for r in [forLink, forSheet] {
            #expect(ClipExporter.isShareFile(r.url, of: pkg), "\(r.url.lastPathComponent)")
            #expect(r.url.lastPathComponent.hasPrefix("share-") && r.url.pathExtension == "mp4")
        }
        #expect(!FileManager.default.fileExists(atPath: pkg.url.appendingPathComponent("share.mp4").path))
        #expect(try Self.sha(forLink.url) == forLink.sha256, "Link-Datei unverändert nach dem zweiten Export")

        let t = RecordingTransport()
        _ = try await ClipUploader(config: Self.config, transport: t).upload(short, export: forLink, store: store)
        let video = try #require(t.sent.first { $0.method == "PUT" && $0.teil == nil })
        let sent = try await Self.duration(ofMP4: video.body)
        #expect(abs(sent - 0.6) < 0.1, "hochgeladen wurde der kurze Schnitt (\(sent) s), nicht der lange")
        #expect(!FileManager.default.fileExists(atPath: forLink.url.path), "Exportdatei nach dem Upload aufgeräumt")
        #expect(FileManager.default.fileExists(atPath: forSheet.url.path), "fremde Exportdatei bleibt")

        // nach dem Export veränderte Datei oder Datei außerhalb des Pakets: kein Request
        let tampered = try await ClipExporter.export(short)
        try Data(try Data(contentsOf: forSheet.url)).write(to: tampered.url)
        let none = RecordingTransport()
        await #expect(throws: ClipShareError.exportMismatch) {
            _ = try await ClipUploader(config: Self.config, transport: none).upload(short, export: tampered, store: store)
        }
        var outside = forSheet
        outside.url = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: forSheet.url, to: outside.url)
        defer { try? FileManager.default.removeItem(at: outside.url) }
        await #expect(throws: ClipShareError.exportMismatch) {
            _ = try await ClipUploader(config: Self.config, transport: none).upload(short, export: outside, store: store)
        }
        #expect(none.sent.isEmpty)
        #expect(FileManager.default.fileExists(atPath: outside.url.path), "Datei außerhalb des Pakets wird nie gelöscht")

        // alte Exportdateien (auch das frühere share.mp4) räumt der nächste Export ab, frische bleiben
        let legacy = pkg.url.appendingPathComponent("share.mp4")
        try Data([1, 2, 3]).write(to: legacy)
        let named = forSheet.url.deletingPathExtension()   // dieselbe Datei unter lesbarem Namen
        try FileManager.default.createDirectory(at: named, withIntermediateDirectories: true)
        ClipExporter.pruneStaleShares(in: pkg.url, now: Date().addingTimeInterval(7 * 3600))
        #expect(!FileManager.default.fileExists(atPath: named.path))
        #expect(!FileManager.default.fileExists(atPath: legacy.path) && !FileManager.default.fileExists(atPath: forSheet.url.path))
    }

    // MARK: 3 · ClipUploader.swift:517 – Widerruf fail-closed, link.json authentisiert

    @Test("Unlesbare, beschädigte oder manipulierte link.json: Widerruf und Upload scheitern sauber vor jedem DELETE/PUT")
    func revokeFailClosedAndAuthenticatedLink() async throws {
        let f = try await ClipUploaderTests.fixture()
        let up = ClipUploader(config: Self.config, transport: RecordingTransport())
        let live = try await up.upload(f.package, store: f.store)
        #expect(f.package.shareLink() == live)
        let original = try Data(contentsOf: f.package.linkURL)

        func expectRejected(_ data: Data, _ why: String) async throws {
            try data.write(to: f.package.linkURL)
            let t = RecordingTransport()
            do {
                try await ClipUploader(config: Self.config, transport: t).revoke(f.package, store: f.store)
                Issue.record("\(why): Widerruf meldet Erfolg")
            } catch let e as ClipShareError {
                guard case .linkUnreadable = e else { Issue.record("\(why): falscher Fehler \(e)"); return }
                #expect(!e.canRetry)
            }
            do {
                _ = try await ClipUploader(config: Self.config, transport: t).upload(f.package, store: f.store)
                Issue.record("\(why): Upload überschreibt link.json")
            } catch let e as ClipShareError {
                guard case .linkUnreadable = e else { Issue.record("\(why): falscher Fehler \(e)"); return }
            }
            #expect(t.sent.isEmpty, "\(why): kein Request")
            #expect(try Data(contentsOf: f.package.linkURL) == data, "\(why): link.json bleibt stehen")
            #expect(f.package.shareLink() == nil)
        }

        try await expectRejected(Data("{kaputt".utf8), "beschädigt")
        // frühere Form ohne HMAC
        try await expectRejected(try ClipStore.encoder.encode(live), "ohne HMAC")
        // andere Worker-ID bzw. anderer Host bei gleichem Tag
        var json = try #require(try JSONSerialization.jsonObject(with: original) as? [String: Any])
        var link = try #require(json["link"] as? [String: Any])
        link["remoteID"] = ClipRemoteID.make()
        json["link"] = link
        try await expectRejected(try JSONSerialization.data(withJSONObject: json), "andere remoteID")
        link["remoteID"] = live.remoteID
        link["workerHost"] = "clips.example.com:8443"
        json["link"] = link
        try await expectRejected(try JSONSerialization.data(withJSONObject: json), "anderer Worker")
        // gültige link.json eines anderen Clips (andere Clip-ID im HMAC)
        let g = try await ClipUploaderTests.fixture()
        _ = try await up.upload(g.package, store: g.store)
        try await expectRejected(try Data(contentsOf: g.package.linkURL), "aus anderem Paket")

        // nicht lesbar (Rechte 000)
        try original.write(to: f.package.linkURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: f.package.linkURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.package.linkURL.path) }
        let t = RecordingTransport()
        await #expect(throws: ClipShareError.linkUnreadable("nicht lesbar")) {
            try await ClipUploader(config: Self.config, transport: t).revoke(f.package, store: f.store)
        }
        #expect(t.sent.isEmpty)

        // unverändert: Widerruf geht durch, danach ist wirklich kein Link mehr da
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.package.linkURL.path)
        let ok = RecordingTransport()
        try await ClipUploader(config: Self.config, transport: ok).revoke(f.package, store: f.store)
        #expect(ok.sent.map(\.method) == ["DELETE"] && ok.sent[0].path == "/upload/\(live.remoteID)")
        #expect(!FileManager.default.fileExists(atPath: f.package.linkURL.path))
        try await ClipUploader(config: Self.config, transport: ok).revoke(f.package, store: f.store)   // ohne link.json: nichts zu tun
        #expect(ok.sent.count == 1)
    }

    // MARK: 4 · ClipStore.swift:146 – UUID-Kollision löscht nie einen fertigen Clip

    @Test("recoverPartials/finalize bei gleicher UUID: fertiger Clip bleibt unverändert, Teilaufnahme bekommt neue UUID",
          arguments: [MeetingPrivacyProfile.privat, .point])
    func uuidCollisionKeepsBoth(_ profile: MeetingPrivacyProfile) async throws {
        let store = ClipPipelineTests.tempStore()
        let done = try await Self.recorded(store, profile: profile)
        let doneHash = try Self.sha(done.videoURL)
        let doneManifest = try Data(contentsOf: done.manifestURL)

        // Teilaufnahme mit derselben UUID (Absturz, Kopie, Zufall)
        let partial = try store.makePartial(id: done.id, profile: profile)
        let other = try await Self.recorded(ClipPipelineTests.tempStore(), profile: profile, seconds: 1)
        try FileManager.default.copyItem(at: other.videoURL, to: partial.appendingPathComponent(ClipPackage.videoName))
        var m = done.manifest
        m.state = .recording
        m.title = "Teilaufnahme"
        try store.writeManifest(m, in: partial)

        let recovered = try #require(store.recoverPartials().first)
        #expect(recovered.id != done.id)
        #expect(try Self.sha(done.videoURL) == doneHash, "fertiges Video unverändert")
        #expect(try Data(contentsOf: done.manifestURL) == doneManifest, "fertiges Manifest unverändert")
        #expect(try Self.sha(recovered.videoURL) == (try Self.sha(other.videoURL)), "Teilaufnahme erhalten")
        #expect(recovered.manifest.title == "Teilaufnahme" && recovered.url.lastPathComponent == "\(recovered.id.uuidString).tellclip")
        #expect(recovered.sealedProfile == profile, "Siegel zieht mit auf die neue UUID")
        #expect(store.load(done.url)?.sealedProfile == profile)
        #expect(Set(store.list().map(\.id)) == [done.id, recovered.id])
        if profile == .point {
            #expect(recovered.lockMarked && !recovered.allows(.cloudLink), "Sperrmarke gilt auch für die neue UUID")
        } else {
            #expect(ClipProfileSeal.denial(recovered, for: .mcp) == nil)
        }

        // direkter finalize-Aufruf mit belegter UUID: ebenfalls nie ersetzt
        let again = try store.makePartial(id: done.id, profile: profile)
        try FileManager.default.copyItem(at: other.videoURL, to: again.appendingPathComponent(ClipPackage.videoName))
        let fin = try store.finalize(partial: again, manifest: m)
        #expect(fin.id != done.id && fin.id != recovered.id)
        #expect(try Self.sha(done.videoURL) == doneHash)
        #expect(store.list().count == 3)
    }

    // MARK: 6 · ClipStore.swift:279 – Inhalts-Hashes am Profil-Siegel

    @Test("Untergeschobenes clip.mp4 oder transcript.json: MCP-Bild, An Coding-Agent und Upload fail-closed; legales Update ok")
    func contentHashesBoundToSeal() async throws {
        let store = ClipPipelineTests.tempStore()
        let p = try await Self.recorded(store)
        try store.saveTranscript([ClipTranscriptSegment(start: 0.2, end: 1, text: "Hier oben.")], for: p)
        let clip = try #require(store.load(p.url))
        #expect(ClipProfileSeal.denial(clip, for: .mcp) == nil)
        _ = try await ClipFrameGrab.image(clip, at: 0.5, destination: .mcp)
        let goodVideo = try Data(contentsOf: clip.videoURL)
        let goodTranscript = try Data(contentsOf: clip.transcriptURL)

        func expectLocked(_ why: String) async throws {
            let c = try #require(store.load(p.url))
            #expect(ClipProfileSeal.denial(c, for: .mcp) == ClipProfileSeal.foreignContent, "\(why)")
            await #expect(throws: ClipFrameGrab.GrabError.self, "\(why): MCP-Bild") {
                _ = try await ClipFrameGrab.image(c, at: 0.5, destination: .mcp)
            }
            await #expect(throws: ClipFrameGrab.GrabError.self, "\(why): An Coding-Agent") { _ = try await ClipAgentHandoff.make(c) }
            let t = RecordingTransport()
            await #expect(throws: ClipShareError.privacyLocalOnly(ClipProfileSeal.foreignContent), "\(why): Upload") {
                _ = try await ClipUploader(config: Self.config, transport: t)
                    .upload(c, export: ClipExporter.adoptForTesting(c.videoURL, in: c), store: store)
            }
            #expect(t.sent.isEmpty, "\(why): kein Request")
            // lokal abspielen bleibt
            #expect(ClipProfileSeal.denial(c, for: .localPlayback) == nil)
        }

        // fremdes Video (gültige MP4 aus einem anderen Clip)
        let foreign = try await Self.recorded(ClipPipelineTests.tempStore(), seconds: 1)
        try Data(contentsOf: foreign.videoURL).write(to: clip.videoURL)
        try await expectLocked("fremdes Video")
        try goodVideo.write(to: clip.videoURL)
        #expect(ClipProfileSeal.denial(try #require(store.load(p.url)), for: .mcp) == nil)

        // verändertes Transkript
        try Data("[{\"start\":0.2,\"end\":1,\"text\":\"untergeschoben\"}]".utf8).write(to: clip.transcriptURL)
        try await expectLocked("fremdes Transkript")
        // gesiegelte Datei fehlt
        try FileManager.default.removeItem(at: clip.transcriptURL)
        try await expectLocked("Transkript gelöscht")
        try goodTranscript.write(to: clip.transcriptURL)

        // Transkript in einen Clip gelegt, der beim Siegeln keins hatte
        let bare = try await Self.recorded(store)
        #expect(ClipProfileSeal.denial(bare, for: .mcp) == nil)
        try Data("[{\"start\":0.2,\"end\":1,\"text\":\"untergeschoben\"}]".utf8).write(to: bare.transcriptURL)
        #expect(ClipProfileSeal.denial(bare, for: .mcp) == ClipProfileSeal.foreignContent)
        #expect(ClipProfileSeal.denial(bare, for: .mcp, files: [ClipPackage.transcriptName]) == ClipProfileSeal.foreignContent)

        // legales Transkript-Update siegelt neu
        try store.applyTranscript([ClipTranscriptSegment(start: 0.2, end: 1, text: "Neu erkannt.")], to: bare)
        let updated = try #require(store.load(bare.url))
        #expect(updated.sealedProfile == .privat && ClipProfileSeal.denial(updated, for: .mcp) == nil)
        _ = try await ClipAgentHandoff.make(updated)
    }
}
