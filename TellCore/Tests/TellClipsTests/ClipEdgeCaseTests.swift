import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import TellClips
import TellCore

/// Randfälle der Aufnahme ohne Bildschirm, Kamera oder Mikrofon: synthetische Puffer treiben die echte Session
/// (Compositor, Mixer, AVAssetWriter). Kein Fenster, kein Berechtigungsdialog.
@Suite("Clip-Aufnahme: Randfälle (Abbruch, Kamera weg, Null-Bild, Zeitstempel)", .serialized)
struct ClipEdgeCaseTests {
    static func store() -> ClipStore {
        ClipStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("tellclips-edge-\(UUID().uuidString)", isDirectory: true), keys: InMemoryJournalKey())
    }

    static func config(source: ClipSource = .display(displayID: 1), camera: CameraBoxLayout? = CameraBoxLayout(),
                       microphone: Bool = true, stall: Double? = nil) -> ClipRecordingSession.Configuration {
        ClipRecordingSession.Configuration(width: 640, height: 360, fps: 30, source: source,
                                           audio: ClipAudio(microphone: microphone, systemAudio: false), camera: camera,
                                           profile: .privat, pointScale: 1, realtime: false, cameraStallTimeout: stall)
    }

    static func videoInfo(_ url: URL) async throws -> (frames: Int, duration: Double, lastPTS: Double) {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(out)
        #expect(reader.startReading())
        var n = 0, last = -1.0
        while let sb = out.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sb) > 0 { n += 1; last = CMSampleBufferGetPresentationTimeStamp(sb).seconds }
        }
        return (n, try await asset.load(.duration).seconds, last)
    }

    /// Bildschirm hell, Kamera tiefrot: so ist im Bild eindeutig zu sehen, ob die Kamera noch da ist
    static func buffers() throws -> (screen: CVPixelBuffer, camera: CVPixelBuffer) {
        let screen = try ClipSynth.makeBuffer(width: 640, height: 360)
        ClipSynth.fill(screen) { ctx, w, h in
            ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.92, blue: 0.92, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        let cam = try ClipSynth.makeBuffer(width: 320, height: 240)
        ClipSynth.fill(cam) { ctx, w, h in
            ctx.setFillColor(CGColor(srgbRed: 0.85, green: 0.05, blue: 0.05, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (screen, cam)
    }

    /// `seconds` Aufnahme bei 30 fps; `cameraUntil` = bis dahin kommen Kamerabilder, danach keine mehr
    static func drive(_ s: ClipRecordingSession, host0: Double, seconds: Double, cameraUntil: Double = .infinity,
                      screen: CVPixelBuffer, camera: CVPixelBuffer, mic: Bool = true) {
        let frames = Int((seconds * 30).rounded())
        for i in 0..<frames {
            let t = Double(i) / 30
            s.screen(screen)
            if t < cameraUntil { s.camera(camera, host: host0 + t) }
            if mic { s.audio(.microphone, samples: [Float](repeating: 0.01, count: 1600 * 2), host: host0 + t) }
            s.tick(host: host0 + t + 0.0001)
        }
    }

    @Test("Stopp vor dem ersten Bild (Doppelklick): gültige MP4 mit genau einem Bild, kein Writer-Absturz")
    func zeroFrameStop() async throws {
        let st = Self.store()
        let s = try ClipRecordingSession(configuration: Self.config(), store: st)
        let b = try Self.buffers()
        s.screen(b.screen)
        s.start(atHost: 500)
        let pkg = try await s.finish()
        #expect(pkg.manifest.state == .ready)
        #expect(pkg.manifest.duration > 0 && pkg.manifest.duration < 0.05)
        let info = try await Self.videoInfo(pkg.videoURL)
        #expect(info.frames == 1)
        #expect(st.list().map(\.id) == [pkg.id])
        #expect(!FileManager.default.fileExists(atPath: s.partialURL.path))
    }

    @Test("Stopp, bevor die Uhr überhaupt läuft (kein Bild, keine Uhr, kein Ton): trotzdem ein abspielbarer Clip")
    func neverStarted() async throws {
        let st = Self.store()
        let s = try ClipRecordingSession(configuration: Self.config(camera: nil), store: st)
        let pkg = try await s.finish()
        let info = try await Self.videoInfo(pkg.videoURL)
        #expect(info.frames == 1)
        #expect(pkg.manifest.isPlayable)
    }

    @Test("Ultrakurz (0,2 s): alle Bilder, Dauer stimmt, kein leerer Track")
    func ultraShort() async throws {
        let st = Self.store()
        let s = try ClipRecordingSession(configuration: Self.config(), store: st)
        let b = try Self.buffers()
        s.start(atHost: 100)
        Self.drive(s, host0: 100, seconds: 0.2, screen: b.screen, camera: b.camera)
        let pkg = try await s.finish()
        let info = try await Self.videoInfo(pkg.videoURL)
        #expect(info.frames == 6)
        #expect(abs(pkg.manifest.duration - 0.2) < 0.001)
        #expect(abs(info.duration - 0.2) < 0.02)
    }

    @Test("Monotone Zeitstempel: doppeltes, früheres und ungültiges Bild fallen weg, Writer bleibt heil")
    func monotonicVideoPTS() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tellclips-pts-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let w = try ClipWriter(url: url, width: 320, height: 180, fps: 30, audio: true, realtime: false)
        let pb = try ClipSynth.makeBuffer(width: 320, height: 180)
        #expect(w.appendVideo(pb, at: 0))
        #expect(w.appendVideo(pb, at: 1.0 / 30))
        #expect(!w.appendVideo(pb, at: 1.0 / 30))      // gleicher Zeitstempel
        #expect(!w.appendVideo(pb, at: 0.01))          // rückwärts
        #expect(!w.appendVideo(pb, at: .nan))
        #expect(!w.appendVideo(pb, at: -1))
        #expect(w.appendVideo(pb, at: 2.0 / 30))
        // Ton: überlappender Block wird vorn gekappt, ganz überlappter fällt weg, nie rückwärts
        w.appendAudio([Float](repeating: 0.1, count: 4800 * 2), startFrame: 0)
        w.appendAudio([Float](repeating: 0.1, count: 4800 * 2), startFrame: 2400)
        w.appendAudio([Float](repeating: 0.1, count: 1000 * 2), startFrame: 100)
        #expect(w.audioFrames == 4800 + 2400)
        #expect(w.rejectedTimestamps == 4)
        try await w.finish(endTime: 3.0 / 30)
        let info = try await Self.videoInfo(url)
        #expect(info.frames == 3)
    }

    @Test("Writer ganz ohne Bild: sauberer Fehler statt kaputter Datei")
    func writerWithoutFrames() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tellclips-empty-\(UUID().uuidString).mp4")
        let w = try ClipWriter(url: url, width: 320, height: 180, fps: 30, audio: false, realtime: false)
        await #expect(throws: ClipWriter.WriterError.self) { try await w.finish(endTime: 0) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Fenster zu / Display weg mitten in der Aufnahme: Teilaufnahme mit ruhigem Grund im Verlauf, Video bis dahin")
    func interruptedBySource() async throws {
        let st = Self.store()
        let s = try ClipRecordingSession(configuration: Self.config(), store: st)
        let b = try Self.buffers()
        s.start(atHost: 200)
        Self.drive(s, host0: 200, seconds: 1.5, screen: b.screen, camera: b.camera)
        let pkg = try await s.finish(interruption: .sourceGone)
        #expect(pkg.manifest.state == .partial(reason: "Fenster geschlossen oder Bildschirm getrennt"))
        #expect(pkg.manifest.isPlayable)
        #expect(st.list().map(\.id) == [pkg.id])
        let info = try await Self.videoInfo(pkg.videoURL)
        #expect(info.frames == 45)
        #expect(abs(info.duration - 1.5) < 0.05)
        #expect(FileManager.default.fileExists(atPath: pkg.voiceURL.path))
        #expect(FileManager.default.fileExists(atPath: pkg.thumbnailURL.path))
    }

    @Test("ScreenCaptureKit-Fehler werden ruhigen deutschen Sätzen zugeordnet")
    func interruptionMapping() {
        let d = ClipInterruption.streamErrorDomain
        #expect(ClipInterruption.from(streamError: NSError(domain: d, code: -3817)) == .stoppedBySystem)
        #expect(ClipInterruption.from(streamError: NSError(domain: d, code: -3821)) == .stoppedBySystem)
        #expect(ClipInterruption.from(streamError: NSError(domain: d, code: -3815)) == .sourceGone)
        #expect(ClipInterruption.from(streamError: NSError(domain: d, code: -3805)) == .sourceGone)
        if case .other = ClipInterruption.from(streamError: NSError(domain: "x", code: 1)) {} else { Issue.record("fremder Fehler") }
        for i in [ClipInterruption.sourceGone, .stoppedBySystem, .cameraGone, .other("x")] {
            #expect(i.notice.hasSuffix("Clip bis hierhin im Verlauf gesichert."))
            #expect(!i.reason.isEmpty)
        }
    }

    @Test("Kamera abgezogen mitten in der Aufnahme: Bildschirm läuft weiter, kein eingefrorenes Kamerabild, Zeitpunkt im Manifest")
    func cameraUnplugged() async throws {
        let st = Self.store()
        let canvas = CGSize(width: 640, height: 360)
        let layout = CameraBoxLayout.cornered(size: .large, canvas: canvas)
        let s = try ClipRecordingSession(configuration: Self.config(camera: layout, stall: 0.5), store: st)
        let lost = TimeBox()
        s.onCameraLost = { lost.set($0) }
        let b = try Self.buffers()
        s.start(atHost: 300)
        // Kamera liefert 1,0 s lang, dann nichts mehr (Kabel gezogen): nach 0,5 s ohne Bild gilt sie als weg
        Self.drive(s, host0: 300, seconds: 3, cameraUntil: 1.0, screen: b.screen, camera: b.camera)
        #expect(s.isCameraLost)
        let pkg = try await s.finish()
        #expect(pkg.manifest.state == .ready)
        let endedAt = try #require(pkg.manifest.camera?.endedAt)
        #expect(abs(endedAt - 1.5) < 0.04)   // erkannt 0,5 s nach dem letzten Bild
        #expect(abs((lost.value ?? -1) - endedAt) < 1e-9)
        let info = try await Self.videoInfo(pkg.videoURL)
        #expect(info.frames == 90)
        let bubble = layout.bubbleFrame(in: canvas)
        let nx = bubble.midX / canvas.width, ny = bubble.midY / canvas.height
        let before = try await ClipPipelineTests.pixel(pkg.videoURL, at: 0.5, nx, ny)
        let after = try await ClipPipelineTests.pixel(pkg.videoURL, at: 2.5, nx, ny)
        #expect(before.r > 150 && before.g < 80)                    // rot: Kamera im Bild
        #expect(after.r > 200 && after.g > 200 && after.b > 200)    // hell: Bildschirm, keine Kamera mehr
        #expect(pkg.manifest.trimmedForShare().camera?.endedAt == endedAt)
    }

    @Test("Kamera nie verfügbar (verweigert): ausdrücklich abgemeldet, Clip läuft nur mit Bildschirm")
    func cameraDeniedAtStart() async throws {
        let st = Self.store()
        let s = try ClipRecordingSession(configuration: Self.config(), store: st)
        let b = try Self.buffers()
        s.start(atHost: 400)
        s.cameraLost(host: 400)
        Self.drive(s, host0: 400, seconds: 1, screen: b.screen, camera: b.camera)
        let pkg = try await s.finish()
        #expect(pkg.manifest.camera?.endedAt == 0)
        #expect(pkg.manifest.camera?.isVisible(at: 0.5) == false)
        let px = try await ClipPipelineTests.pixel(pkg.videoURL, at: 0.5, 0.12, 0.82)
        #expect(px.r > 200 && px.g > 200)
    }

    @Test("Kamera-Vollbild schnell hin und her (auch zur selben Zeit): keine rückwärts laufende Spur, Aufnahme heil")
    func rapidFullscreenToggle() async throws {
        let st = Self.store()
        let s = try ClipRecordingSession(configuration: Self.config(), store: st)
        let b = try Self.buffers()
        s.start(atHost: 600)
        var full = CameraBoxLayout()
        for i in 0..<20 {
            full.fullscreen.toggle()
            // mehrere Wechsel auf derselben Host-Zeit und einer mit Zeit vor dem Start
            s.setCameraLayout(full, animated: true, host: 600 + Double(i / 3) * 0.05)
        }
        s.setCameraLayout(CameraBoxLayout(fullscreen: true), animated: true, host: 599)
        Self.drive(s, host0: 600, seconds: 1.2, screen: b.screen, camera: b.camera)
        let pkg = try await s.finish()
        let times = try #require(pkg.manifest.camera?.changes.map(\.time))
        #expect(zip(times, times.dropFirst()).allSatisfy { $0 <= $1 })
        let info = try await Self.videoInfo(pkg.videoURL)
        #expect(info.frames == 36)
    }
}

final class TimeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Double?
    func set(_ v: Double) { lock.withLock { t = v } }
    var value: Double? { lock.withLock { t } }
}
