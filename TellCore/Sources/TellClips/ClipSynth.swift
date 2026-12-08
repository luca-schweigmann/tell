import CoreGraphics
import CoreVideo
import Foundation
import TellCore

/// Headless-Synthese für Tests, Belege und Offscreen-Renders: erzeugt Bildschirm-, Kamera- und Tonpuffer mit bekannten
/// Sync-Ereignissen (weißer Blitz im Bild exakt zur Zeit eines 1-kHz-Pieps im Mikrofon) und treibt eine echte
/// `ClipRecordingSession` (Compositor, Mixer, AVAssetWriter) ohne Bildschirm, Kamera oder Mikrofon.
public enum ClipSynth {
    public struct Script: Sendable {
        public var seconds: Double = 4
        public var width = 1280
        public var height = 720
        public var fps = 30
        public var camera: CameraBoxLayout? = CameraBoxLayout()
        public var systemAudio = true
        /// Zeitpunkte von Blitz + Pieps (Sync-Prüfung)
        public var flashes: [Double] = [1.0, 2.5]
        public var clicks: [(time: Double, point: CGPoint)] = []
        /// Zeichnungen: ab Zeit t gilt dieser Zustand
        public var marks: [(time: Double, marks: [ClipMark])] = []
        /// Kamera-Wechsel (z. B. auf Vollbild und zurück)
        public var cameraChanges: [(time: Double, layout: CameraBoxLayout)] = []
        public var source: ClipSource = .display(displayID: 1)
        public var profile: MeetingPrivacyProfile = .privat
        public var title: String? = nil
        public var autoZoomOnClick = false
        /// Ton-Puffergröße (Frames, 48 kHz) wie ein echtes Gerät
        public var audioChunk = 480
        /// Mikrofon kommt in Puffern dieser Größe ungleichmäßig an (Jitter, wie Bluetooth): jeder dritte Puffer doppelt so groß
        public var micJitter = true
        public init() {}
    }

    public static let flashDuration = 1.0 / 30
    public static let beepDuration = 0.05

    /// Komplette synthetische Aufnahme in `store`
    public static func record(_ script: Script, store: ClipStore) async throws -> ClipPackage {
        let config = ClipRecordingSession.Configuration(
            width: script.width, height: script.height, fps: script.fps, source: script.source,
            audio: ClipAudio(microphone: true, systemAudio: script.systemAudio), camera: script.camera, profile: script.profile,
            pointScale: 1.5, realtime: false, autoZoomOnClick: script.autoZoomOnClick, title: script.title)
        let session = try ClipRecordingSession(configuration: config, store: store)
        let host0 = 10_000.0
        session.start(atHost: host0)
        // drei Puffer im Wechsel: die GPU liest ein Bild, während das nächste gezeichnet wird
        let screens = try (0..<3).map { _ in try makeBuffer(width: script.width, height: script.height) }
        let flash = try makeBuffer(width: script.width, height: script.height)
        fill(flash) { ctx, w, h in
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        let cam = try makeBuffer(width: 640, height: 480)
        fill(cam) { ctx, w, h in drawCamera(ctx, w, h) }
        if script.camera != nil || script.source.kind == .camera { session.camera(cam) }

        let frames = Int((script.seconds * Double(script.fps)).rounded())
        let chunk = script.audioChunk
        let chunkDur = Double(chunk) / Double(ClipAudioMixer.sampleRate)
        var micT = 0.0, sysT = 0.0
        var pendingMarks = script.marks.sorted { $0.time < $1.time }
        var pendingClicks = script.clicks.sorted { $0.time < $1.time }
        var pendingCam = script.cameraChanges.sorted { $0.time < $1.time }
        for i in 0..<frames {
            let t = Double(i) / Double(script.fps)
            while let m = pendingMarks.first, m.time <= t { session.setMarks(m.marks, host: host0 + m.time); pendingMarks.removeFirst() }
            while let c = pendingClicks.first, c.time <= t { session.click(at: c.point, host: host0 + c.time); pendingClicks.removeFirst() }
            while let c = pendingCam.first, c.time <= t { session.setCameraLayout(c.layout, animated: true, host: host0 + c.time); pendingCam.removeFirst() }
            let flashing = script.flashes.contains { t >= $0 && t < $0 + flashDuration - 1e-9 }
            if flashing {
                session.screen(flash)
            } else {
                let screen = screens[i % screens.count]
                fill(screen) { ctx, w, h in drawScreen(ctx, w, h, t: t) }
                session.screen(screen)
            }
            session.cursor(at: CGPoint(x: 0.3 + 0.4 * t / script.seconds, y: 0.4), host: host0 + t)
            // Ton bis kurz hinter das Bild liefern: System pünktlich, Mikrofon mit Verzögerung (wie echte Geräte)
            while sysT < t + chunkDur, script.systemAudio {
                session.audio(.system, samples: tone(start: sysT, frames: chunk, freq: 660, amp: 0.04, beeps: []), host: host0 + sysT)
                sysT += chunkDur
            }
            while micT < t + chunkDur {
                let n = script.micJitter && Int(micT / chunkDur) % 3 == 0 ? chunk * 2 : chunk
                session.audio(.microphone, samples: tone(start: micT, frames: n, freq: 220, amp: 0.05, beeps: script.flashes), host: host0 + micT)
                micT += Double(n) / Double(ClipAudioMixer.sampleRate)
            }
            session.tick(host: host0 + t + 0.0001)
        }
        while micT < script.seconds {
            session.audio(.microphone, samples: tone(start: micT, frames: chunk, freq: 220, amp: 0.05, beeps: script.flashes), host: host0 + micT)
            micT += chunkDur
        }
        return try await session.finish()
    }

    /// Sinuston, an den `beeps`-Zeiten ein lauter 1-kHz-Pieps (scharfer Einsatz für die Sync-Messung)
    public static func tone(start: Double, frames: Int, freq: Double, amp: Float, beeps: [Double]) -> [Float] {
        var out = [Float](repeating: 0, count: frames * 2)
        let sr = Double(ClipAudioMixer.sampleRate)
        for f in 0..<frames {
            let t = start + Double(f) / sr
            var v = amp * Float(sin(2 * .pi * freq * t))
            if beeps.contains(where: { t >= $0 && t < $0 + beepDuration }) { v = 0.8 * Float(sin(2 * .pi * 1000 * t)) }
            out[f * 2] = v
            out[f * 2 + 1] = v
        }
        return out
    }

    public static func makeBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                                    kCVPixelBufferMetalCompatibilityKey as String: true,
                                    kCVPixelBufferCGImageCompatibilityKey as String: true,
                                    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true]
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard status == kCVReturnSuccess, let pb else { throw ClipWriter.WriterError.cannotStart("Pixelbuffer \(status)") }
        return pb
    }

    /// In einen BGRA-Puffer zeichnen (CGContext, Ursprung unten links)
    public static func fill(_ pb: CVPixelBuffer, _ draw: (CGContext, CGFloat, CGFloat) -> Void) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb),
              let ctx = CGContext(data: base, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb), bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        draw(ctx, CGFloat(CVPixelBufferGetWidth(pb)), CGFloat(CVPixelBufferGetHeight(pb)))
    }

    /// Erfundener „Bildschirm“: helles App-Fenster mit Seitenleiste, Zeilen und einem wandernden Balken
    public static func drawScreen(_ ctx: CGContext, _ w: CGFloat, _ h: CGFloat, t: Double) {
        ctx.setFillColor(CGColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(srgbRed: 0.86, green: 0.87, blue: 0.90, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w * 0.2, height: h))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: w * 0.24, y: h * 0.12, width: w * 0.72, height: h * 0.72))
        for row in 0..<7 {
            let y = h * 0.74 - CGFloat(row) * h * 0.085
            ctx.setFillColor(CGColor(srgbRed: 0.75, green: 0.77, blue: 0.81, alpha: 1))
            ctx.fill(CGRect(x: w * 0.28, y: y, width: w * (0.30 + 0.05 * CGFloat(row % 3)), height: h * 0.022))
            ctx.setFillColor(CGColor(srgbRed: 0.86, green: 0.87, blue: 0.90, alpha: 1))
            ctx.fill(CGRect(x: w * 0.72, y: y, width: w * 0.18, height: h * 0.022))
        }
        // Preis-Badge, der „zurückspringt“: das, worauf im Beispiel gezeigt wird
        let x = w * (0.30 + 0.5 * CGFloat(fmod(t / 4, 1)))
        ctx.setFillColor(CGColor(srgbRed: 0.33, green: 0.36, blue: 0.95, alpha: 1))
        ctx.fill(CGRect(x: x, y: h * 0.17, width: w * 0.1, height: h * 0.05))
    }

    /// Erfundene Kamera: warmer Hintergrund, Kopf und Schultern als ruhige Formen (keine echte Person)
    public static func drawCamera(_ ctx: CGContext, _ w: CGFloat, _ h: CGFloat) {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let colors = [CGColor(srgbRed: 0.36, green: 0.30, blue: 0.27, alpha: 1), CGColor(srgbRed: 0.18, green: 0.16, blue: 0.16, alpha: 1)] as CFArray
        if let g = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
        }
        ctx.setFillColor(CGColor(srgbRed: 0.24, green: 0.30, blue: 0.42, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: w * 0.18, y: -h * 0.35, width: w * 0.64, height: h * 0.7))
        ctx.setFillColor(CGColor(srgbRed: 0.86, green: 0.68, blue: 0.56, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: w * 0.36, y: h * 0.30, width: w * 0.28, height: h * 0.42))
        ctx.setFillColor(CGColor(srgbRed: 0.22, green: 0.16, blue: 0.13, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: w * 0.35, y: h * 0.56, width: w * 0.30, height: h * 0.2))
    }
}
