import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Testing
@testable import TellClips
import TellCore

/// Regressionen aus dem Astra-Review: Profil-Siegel gegen umgeschriebene Manifeste, kein Bild vor `trim.start`,
/// kein Originalpfad im Agent-Text, Export bricht ohne Puffer ab, kaputte Zeiten im Studio, 403 beim Verbindungstest.
@Suite("Astra-Review: Profil-Siegel, Trim-Grenze, Handoff ohne Originalpfad, Robustheit", .serialized)
struct ClipAstraFixesTests {
    static let worker = ClipWorkerConfig(base: "https://clips.example.com", token: "geheim-123")!

    /// `manifest.json` auf der Platte umschreiben (wie ein fremdes Programm), ohne neues Siegel
    static func tamper(_ p: ClipPackage, store: ClipStore, to profile: MeetingPrivacyProfile = .privat) throws -> ClipPackage {
        var m = p.manifest
        m.profile = profile
        try store.writeManifest(m, in: p.url)
        return try #require(store.load(p.url))
    }

    /// Kein Weg nach draußen: MCP-Bild, An Coding-Agent, Upload (0 Requests); Abspielen bleibt
    static func expectLocked(_ p: ClipPackage, store: ClipStore, _ label: String) async throws {
        for d in [ClipSharePolicy.Destination.mcp, .agentComposer, .cloudLink, .shareSheet, .iCloudDrive] {
            #expect(!p.allows(d), "\(label): \(d) offen")
        }
        for d in [ClipSharePolicy.Destination.mcp, .agentComposer] {
            do {
                _ = try await ClipFrameGrab.image(p, at: 0.5, destination: d)
                Issue.record("\(label): Bild nach \(d)")
            } catch let e as ClipFrameGrab.GrabError {
                guard case .localOnly = e else { Issue.record("\(label): \(e)"); continue }
            }
        }
        do {
            _ = try await ClipAgentHandoff.make(p)
            Issue.record("\(label): Handoff entstanden")
        } catch let e as ClipFrameGrab.GrabError {
            guard case .localOnly = e else { Issue.record("\(label): \(e)"); return }
        }
        let t = RecordingTransport()
        do {
            _ = try await ClipUploader(config: worker, transport: t).upload(p, store: store)
            Issue.record("\(label): Upload lief")
        } catch let e as ClipShareError {
            guard case .privacyLocalOnly = e else { Issue.record("\(label): \(e)"); return }
        }
        #expect(t.sent.isEmpty, "\(label): \(t.sent.count) Requests")
        #expect(p.allows(.localPlayback) && p.allows(.revealInFinder))
    }

    // MARK: P1 #1 Profil-Siegel

    @Test("Aufnahme siegelt das Profil; POINT/Kunde bekommen zusätzlich die Sperrmarke im Store-Index",
          arguments: MeetingPrivacyProfile.allCases)
    func recordingSeals(_ profile: MeetingPrivacyProfile) async throws {
        let store = ClipPipelineTests.tempStore()
        let p = try await ClipFixtures.recorded(profile: profile, store: store)
        let offline = ClipSharePolicy(profile: profile).isOfflineOnly
        #expect(p.sealedProfile == profile && p.lockMarked == offline)
        #expect(FileManager.default.fileExists(atPath: p.url.appendingPathComponent(ClipProfileSeal.sealName).path))
        #expect(ClipProfileSeal.isLockMarked(id: p.id, root: store.root) == offline)
        let listed = try #require(store.list().first)
        #expect(listed.id == p.id && listed.sealedProfile == profile && listed.lockMarked == offline, "list() liefert dieselbe Bindung")
        #expect(p.allows(.mcp) == !offline && p.allows(.agentComposer) == !offline)
        #expect(ClipProfileSeal.denial(p, for: .mcp) == nil || offline)
    }

    @Test("Manifest auf der Platte auf privat umgeschrieben: MCP-Bild, Handoff und Upload bleiben zu",
          arguments: [MeetingPrivacyProfile.point, .kunde])
    func tamperedManifest(_ profile: MeetingPrivacyProfile) async throws {
        let store = ClipPipelineTests.tempStore()
        let original = try await ClipFixtures.recorded(profile: profile, store: store)
        let p = try Self.tamper(original, store: store)
        #expect(p.manifest.profile == .privat && p.manifest.policy.allows(.mcp), "Ausgangslage: Manifest allein würde öffnen")
        #expect(p.sealedProfile == profile)
        try await Self.expectLocked(p, store: store, "\(profile) → privat")
        #expect(try await ClipFrameGrab.image(p, at: 0.5, destination: .localPlayback).width == 1280)
    }

    @Test("Siegel gelöscht, aus anderem Clip kopiert, mit fremdem Schlüssel oder neu gesiegelt: fail-closed")
    func forgedSeals() async throws {
        let store = ClipPipelineTests.tempStore()
        let point = try await ClipFixtures.recorded(profile: .point, store: store, title: "POINT intern")
        let privat = try await ClipFixtures.recorded(profile: .privat, store: store, title: "Privat")
        let sealURL = point.url.appendingPathComponent(ClipProfileSeal.sealName)
        let fm = FileManager.default

        // a) Manifest umgeschrieben, Siegel gelöscht
        _ = try Self.tamper(point, store: store)
        try fm.removeItem(at: sealURL)
        let noSeal = try #require(store.load(point.url))
        #expect(noSeal.sealedProfile == nil)
        try await Self.expectLocked(noSeal, store: store, "ohne Siegel")

        // b) Siegel des privaten Clips hineinkopiert (ID im Tag passt nicht)
        try fm.copyItem(at: privat.url.appendingPathComponent(ClipProfileSeal.sealName), to: sealURL)
        let copied = try #require(store.load(point.url))
        #expect(copied.sealedProfile == nil)
        try await Self.expectLocked(copied, store: store, "kopiertes Siegel")

        // c) privat gesiegelt mit einem fremden Schlüssel
        try fm.removeItem(at: sealURL)
        let elsewhere = ClipStore(root: fm.temporaryDirectory.appendingPathComponent("tellclips-foreign-\(UUID().uuidString)"),
                                  keys: InMemoryJournalKey())
        try ClipProfileSeal.write(id: point.id, profile: .privat, in: point.url, store: elsewhere)
        let foreign = try #require(store.load(point.url))
        #expect(foreign.sealedProfile == nil)
        try await Self.expectLocked(foreign, store: store, "fremder Schlüssel")

        // d) selbst ein gültiges privat-Siegel (richtiger Schlüssel) öffnet nicht, solange die Sperrmarke liegt
        try fm.removeItem(at: sealURL)
        let sameKey = ClipStore(root: fm.temporaryDirectory.appendingPathComponent("tellclips-samekey-\(UUID().uuidString)"), keys: store.keys)
        try ClipProfileSeal.write(id: point.id, profile: .privat, in: point.url, store: sameKey)
        let resealed = try #require(store.load(point.url))
        #expect(resealed.sealedProfile == .privat && resealed.lockMarked)
        try await Self.expectLocked(resealed, store: store, "neu gesiegelt, Sperrmarke da")

        // der echte private Clip bleibt offen
        #expect(try await ClipAgentHandoff.make(privat).png.count > 0)
    }

    @Test("Ohne Schlüssel oder ohne Store geladen: auch privat bleibt lokal (fail-closed), Abspielen geht")
    func missingKeyFailsClosed() async throws {
        let keys = InMemoryJournalKey()
        let store = ClipStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("tellclips-nokey-\(UUID().uuidString)"), keys: keys)
        let p = try await ClipFixtures.recorded(profile: .privat, store: store)
        #expect(p.allows(.mcp))
        keys.revoke()
        let reloaded = try #require(store.load(p.url))
        #expect(reloaded.sealedProfile == nil)
        try await Self.expectLocked(reloaded, store: store, "Schlüssel fehlt")
        #expect(try await ClipFrameGrab.image(reloaded, at: 0.5, destination: .localPlayback).width == 1280)
        // Paket von Hand gebaut, nie über ClipStore geladen
        let bare = ClipPackage(url: p.url, manifest: p.manifest)
        #expect(bare.sealedProfile == nil && !bare.allows(.mcp) && !bare.allows(.agentComposer))
        // Neu siegeln ohne Schlüssel: Fehler statt eines leeren Siegels
        #expect(throws: JournalCipher.Failure.keyUnavailable) { try store.register(p.manifest, in: p.url) }
    }

    @Test("Sperrmarke entsteht schon in .partial/ und bleibt nach dem Absturz-Recovery")
    func lockFromFirstSecond() throws {
        let store = ClipPipelineTests.tempStore()
        let m = ClipManifest(duration: 1, pixelWidth: 64, pixelHeight: 36, source: .display(displayID: 1), audio: ClipAudio(),
                             profile: .kunde, state: .recording)
        let dir = try store.makePartial(id: m.id, profile: .kunde)
        #expect(ClipProfileSeal.isLockMarked(id: m.id, root: store.root))
        try store.writeManifest(m, in: dir)
        try Data(repeating: 1, count: 64).write(to: dir.appendingPathComponent(ClipPackage.videoName))
        let recovered = try #require(store.recoverPartials().first)
        #expect(recovered.sealedProfile == .kunde && recovered.lockMarked && !recovered.allows(.mcp))
    }

    @Test("Fremdes Manifest mit gültigem Siegel macht das Paket ungültig")
    func copiedManifestAndSeal() async throws {
        let store = ClipPipelineTests.tempStore()
        let point = try await ClipFixtures.recorded(profile: .point, store: store)
        let privat = try await ClipFixtures.recorded(profile: .privat, store: store)
        try store.writeManifest(privat.manifest, in: point.url)
        let foreignSeal = try Data(contentsOf: privat.url.appendingPathComponent(ClipProfileSeal.sealName))
        try foreignSeal.write(to: point.url.appendingPathComponent(ClipProfileSeal.sealName), options: .atomic)

        #expect(store.package(id: point.id) == nil)
        #expect(store.list().map(\.id) == [privat.id])
        await #expect(throws: ClipFrameGrab.GrabError.self) {
            _ = try await ClipAgentHandoff.make(point)
        }
    }

    @Test("Wiederhergestellte Altaufnahme ohne Siegel bleibt lokal")
    func recoveryLeavesUnsealedPartialLocal() async throws {
        let store = ClipPipelineTests.tempStore()
        let m = ClipManifest(duration: 2, pixelWidth: 160, pixelHeight: 90, source: .display(displayID: 1),
                             audio: ClipAudio(), profile: .privat, state: .recording)
        let dir = store.partialRoot.appendingPathComponent("\(m.id.uuidString).tellclip", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try store.writeManifest(m, in: dir)
        try Data([1]).write(to: dir.appendingPathComponent(ClipPackage.videoName))

        let recovered = try #require(store.recoverPartials().first)
        #expect(recovered.id == m.id)
        #expect(FileManager.default.fileExists(atPath: recovered.videoURL.path))
        #expect(!FileManager.default.fileExists(atPath: recovered.url.appendingPathComponent(ClipProfileSeal.sealName).path))
        try await Self.expectLocked(recovered, store: store, "Altaufnahme ohne Siegel")
    }

    @Test("Gelöschtes oder beschädigtes Siegel sperrt bereits geladene Clips", arguments: [false, true])
    func staleSealFailsClosed(_ corrupt: Bool) async throws {
        let store = ClipPipelineTests.tempStore()
        let p = try await ClipFixtures.recorded(profile: .privat, store: store)
        #expect(ClipProfileSeal.denial(p, for: .mcp) == nil)
        let seal = p.url.appendingPathComponent(ClipProfileSeal.sealName)
        if corrupt {
            try Data("kaputt".utf8).write(to: seal, options: .atomic)
        } else {
            try FileManager.default.removeItem(at: seal)
        }

        for destination in [ClipSharePolicy.Destination.mcp, .agentComposer] {
            let reason = try #require(ClipProfileSeal.denial(p, for: destination))
            await #expect(throws: ClipFrameGrab.GrabError.localOnly(reason)) {
                _ = try await ClipFrameGrab.image(p, at: 0.5, destination: destination)
            }
        }
        let reason = try #require(ClipProfileSeal.denial(p, for: .agentComposer))
        await #expect(throws: ClipFrameGrab.GrabError.localOnly(reason)) {
            _ = try await ClipAgentHandoff.make(p, at: 0.5)
        }
        #expect(try await ClipFrameGrab.image(p, at: 0.5, destination: .localPlayback).width == 1280)
    }

    // MARK: P1 #2 nie ein Bild vor trim.start

    /// 10-fps-Video: Bilder bei 0,0 · 0,1 · … ; vor 1,0 s rot, ab 1,0 s blau
    static func redThenBlue(store: ClipStore, trimStart: Double) async throws -> ClipPackage {
        var m = ClipManifest(duration: 2, pixelWidth: 160, pixelHeight: 90, fps: 10, source: .display(displayID: 1),
                             audio: ClipAudio(microphone: false, systemAudio: false), profile: .privat, state: .ready, transcript: .none,
                             title: "Trimgrenze")
        m.trim = ClipTrim(start: trimStart, end: 2, duration: 2)
        let dir = store.root.appendingPathComponent("\(m.id.uuidString).\(ClipPackage.pathExtension)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = try store.register(m, in: dir)
        let w = try ClipWriter(url: p.videoURL, width: 160, height: 90, fps: 10, audio: false, realtime: false)
        let red = CGColor(srgbRed: 0.9, green: 0.05, blue: 0.05, alpha: 1), blue = CGColor(srgbRed: 0.05, green: 0.1, blue: 0.9, alpha: 1)
        for i in 0..<20 {
            let t = Double(i) / 10
            let pb = try ClipSynth.makeBuffer(width: 160, height: 90)
            ClipSynth.fill(pb) { ctx, w, h in
                ctx.setFillColor(t < 0.999 ? red : blue)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            }
            #expect(w.appendVideo(pb, at: t))
        }
        try await w.finish(endTime: 2)
        try store.bindContentForTesting(p)   // Video nach `register` geschrieben: Siegel wie beim Aufnahmeende binden
        return p
    }

    @Test("trim.start zwischen zwei Bildern: Sekunde 0 zeigt das erste Bild ab dem Schnitt", arguments: [0.95, 0.90005])
    func noFrameBeforeTrimStart(_ trimStart: Double) async throws {
        let store = ClipPipelineTests.tempStore()
        let p = try await Self.redThenBlue(store: store, trimStart: trimStart)
        #expect(p.manifest.trim.start == trimStart)
        for d in [ClipSharePolicy.Destination.mcp, .agentComposer] {
            let px = Pixels(try await ClipFrameGrab.image(p, at: 0, destination: d)).rgb(80, 45)
            #expect(px.b > px.r + 80, "\(d): Bild vor trim.start herausgegeben \(px)")
        }
        let h = try await ClipAgentHandoff.make(p, at: 0)
        let image = try #require(CGImageSourceCreateWithData(h.png as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let px = Pixels(image).rgb(80, 45)
        #expect(px.b > px.r + 80, "Handoff: \(px)")
        // Kontrolle: mitten im Ausschnitt weiter blau, Ende des Ausschnitts gültig
        #expect(Pixels(try await ClipFrameGrab.image(p, at: 0.5, destination: .mcp)).rgb(80, 45).b > 150)
        _ = try await ClipFrameGrab.image(p, at: p.manifest.trim.length, destination: .mcp)
    }

    @Test("Präsentationszeit-Prüfung: ab trim.start bis ausschließlich trim.end")
    func insideTrimBounds() {
        let trim = ClipTrim(start: 1, end: 2, duration: 3)
        #expect(ClipFrameGrab.isInsideTrim(1, trim) && ClipFrameGrab.isInsideTrim(2.0.nextDown, trim))
        #expect(!ClipFrameGrab.isInsideTrim(1.0.nextDown, trim) && !ClipFrameGrab.isInsideTrim(1 - 0.00005, trim))
        #expect(!ClipFrameGrab.isInsideTrim(2, trim) && !ClipFrameGrab.isInsideTrim(2.0333, trim))
        #expect(!ClipFrameGrab.isInsideTrim(.nan, trim) && !ClipFrameGrab.isInsideTrim(.infinity, trim))
    }

    // MARK: P1 #3 kein Originalpfad

    @Test("Handoff eines getrimmten Clips: kein Pfad zu clip.mp4, keine Quellsekunde, nur Bild, Zitat und tell://")
    func handoffWithoutOriginalPath() async throws {
        let store = ClipPipelineTests.tempStore()
        let p = try await ClipFixtures.recorded(profile: .privat, store: store)
        #expect(!p.manifest.trim.isFull)
        let h = try await ClipAgentHandoff.make(p)
        for needle in [p.videoURL.path, p.url.path, store.root.path, ClipPackage.videoName, ".tellclip", "Video:"] {
            #expect(!h.text.contains(needle), "\(needle) im Übergabetext")
        }
        let strings = Mirror(reflecting: h).children.compactMap { $0.value as? String }
        #expect(!strings.contains { $0.contains(p.url.path) || $0.hasPrefix("/") }, "kein Dateipfad im Handoff-Wert")
        #expect(h.text.contains("In Tell: tell://clip/\(p.id.uuidString)?t="))
    }

    // MARK: Robustheit

    @Test("Studio-Export ohne Ausgabepuffer: Abbruch mit Fehler statt eines ungestylten Bildes, keine halbe Datei")
    func exportFailsWithoutBuffer() async throws {
        let store = ClipPipelineTests.tempStore()
        let p = try await Self.redThenBlue(store: store, trimStart: 0)
        let studio = ClipExporter.Studio(style: .obsidian, clicks: [], cursor: [], camera: nil, duration: 2)
        let zoom = ClipAutoZoomPlan(clicks: [ClickEvent(time: 0.5, point: CGPoint(x: 0.5, y: 0.5))], duration: 2)
        #expect(!zoom.isEmpty)
        for (label, s, z) in [("Studio", studio, nil), ("Zoom", nil, zoom)] as [(String, ClipExporter.Studio?, ClipAutoZoomPlan?)] {
            let out = store.root.appendingPathComponent("broken-\(label).mp4")
            do {
                _ = try await ClipExporter.render(source: p.videoURL, to: out, trim: p.manifest.trim, width: 160, height: 90, fps: 10,
                                                  zoom: z, studio: s, makeBuffer: { _ in nil })
                Issue.record("\(label): Export ohne Puffer lief durch")
            } catch let e as ClipExporter.ExportError {
                guard case .pixelBuffer = e else { Issue.record("\(label): \(e)"); continue }
            }
            #expect(!FileManager.default.fileExists(atPath: out.path), "\(label): halbe Datei liegt noch")
        }
        // Kontrolle: mit Puffer läuft derselbe Studio-Export
        let ok = try await ClipExporter.render(source: p.videoURL, to: store.root.appendingPathComponent("ok.mp4"), trim: p.manifest.trim,
                                               width: 160, height: 90, fps: 10, zoom: nil, studio: studio)
        #expect(ok.videoFrames > 0 && ok.style == .obsidian)
    }

    @Test("Kaputte Dauer und Cursor-Zeiten (NaN, ∞, 1e12, negativ): kein Trap, keine Riesen-Allokation, endliche Punkte")
    func corruptStudioTimes() {
        let cap = Int((ClipCursorPath.maxDuration + ClipCursorPath.lead) * ClipCursorPath.rate) + 2
        let good = CursorSample(time: 0.5, point: CGPoint(x: 0.4, y: 0.6))
        for duration in [Double.nan, .infinity, -.infinity, 1e12, -5, 3] {
            for bad in [Double.nan, .infinity, -.infinity, 1e12, -1e12, -3] {
                let cursor = [good, CursorSample(time: bad, point: CGPoint(x: 0.9, y: 0.1))]
                guard let p = ClipCursorPath(cursor, duration: duration) else {
                    Issue.record("keine Bahn trotz gültiger Probe: duration \(duration), t \(bad)")
                    continue
                }
                #expect(p.points.count <= cap, "duration \(duration), t \(bad): \(p.points.count) Punkte")
                for t in [Double.nan, .infinity, -.infinity, 1e12, -1e12, 0, 0.5] {
                    let q = p.point(at: t)
                    #expect(q.x.isFinite && q.y.isFinite)
                }
            }
        }
        // nur kaputte Proben: keine Bahn statt eines Absturzes
        #expect(ClipCursorPath([CursorSample(time: .nan, point: .zero), CursorSample(time: 1e12, point: .zero)], duration: .nan) == nil)
        // Renderer übersteht dieselben Werte
        let r = ClipStudioRenderer(style: .obsidian, width: 64, height: 36, cursor: [good, CursorSample(time: 1e12, point: .zero)], duration: .infinity)
        #expect(r.canvas.width == 64)
    }
}
