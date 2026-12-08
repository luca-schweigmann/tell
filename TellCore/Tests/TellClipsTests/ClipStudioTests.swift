import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import Testing
@testable import TellClips
import TellCore

/// Pixel einer CGImage (oben links), 0…255
struct Pixels {
    let width: Int, height: Int
    let data: [UInt8]
    init(_ image: CGImage) {
        let width = image.width, height = image.height
        self.width = width
        self.height = height
        var d = [UInt8](repeating: 0, count: width * height * 4)
        d.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        data = d
    }
    func rgb(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        let i = (min(height - 1, max(0, y)) * width + min(width - 1, max(0, x))) * 4
        return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
    }
    func luma(_ x: Int, _ y: Int) -> Double {
        let p = rgb(x, y)
        return 0.2126 * Double(p.r) + 0.7152 * Double(p.g) + 0.0722 * Double(p.b)
    }
}

@Suite("Studio-Finish beim Export (ClipStudioRenderer)", .serialized)
struct ClipStudioTests {
    static var gray: CIImage {
        CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 1280, height: 720))
    }

    static func near(_ a: (r: Int, g: Int, b: Int), _ hex: Int, tolerance: Int = 10) -> Bool {
        abs(a.r - (hex >> 16 & 0xFF)) <= tolerance && abs(a.g - (hex >> 8 & 0xFF)) <= tolerance && abs(a.b - (hex & 0xFF)) <= tolerance
    }

    @Test("Layout: Bild mittig mit gleichem Rand, Seitenverhältnis bleibt, ganze Pixel, deterministisch")
    func layout() {
        let l = ClipStudioLayout(canvas: CGSize(width: 1280, height: 720))
        let pad = (720 * ClipStudioLayout.paddingFraction).rounded()
        #expect(l.frame.minY >= pad && l.frame.minX >= pad)
        #expect(abs(l.frame.minX - (1280 - l.frame.maxX)) <= 1 && abs(l.frame.minY - (720 - l.frame.maxY)) <= 1)
        #expect(abs(l.frame.width / l.frame.height - 16.0 / 9.0) < 0.005)
        #expect(l.frame == l.frame.integral)
        #expect(l.cornerRadius == (l.frame.width * ClipStudioLayout.radiusFraction).rounded())
        #expect(l == ClipStudioLayout(canvas: CGSize(width: 1280, height: 720)))
        // Hochformat (Fenster-Clip): passt ebenfalls mit Rand hinein
        let tall = ClipStudioLayout(canvas: CGSize(width: 720, height: 1280))
        #expect(CGRect(x: 0, y: 0, width: 720, height: 1280).insetBy(dx: 46, dy: 46).contains(tall.frame))
        #expect(l.canvasPoint(CGPoint(x: 0.5, y: 0.5)) == CGPoint(x: l.frame.midX, y: l.frame.midY))
    }

    @Test("Klick-Ring: wächst monoton, blendet aus, endet nach 0,55 s; nichts vor dem Klick oder außerhalb der Fläche")
    func ripple() {
        let clicks = [ClickEvent(time: 1, point: CGPoint(x: 0.5, y: 0.5)), ClickEvent(time: 1, point: CGPoint(x: 1.4, y: 0.5))]
        #expect(ClipClickRipple.states(at: 0.99, clicks: clicks).isEmpty)
        let start = ClipClickRipple.states(at: 1, clicks: clicks)
        #expect(start.count == 1 && start[0].radius == ClipClickRipple.startRadius && start[0].opacity == 1)
        var lastR: CGFloat = 0, lastO: CGFloat = 2
        for i in 0..<20 {
            let s = ClipClickRipple.states(at: 1 + Double(i) * 0.027, clicks: clicks)[0]
            #expect(s.radius >= lastR && s.opacity <= lastO)
            #expect(s.radius <= ClipClickRipple.endRadius)
            lastR = s.radius
            lastO = s.opacity
        }
        #expect(ClipClickRipple.states(at: 1 + ClipClickRipple.duration, clicks: clicks).isEmpty)
        #expect(ClipClickRipple.states(at: 1.2, clicks: clicks) == ClipClickRipple.states(at: 1.2, clicks: clicks))
    }

    @Test("Cursor-Bahn: Feder glättet Zittern, Vorgriff um 2/ω hebt den Nachlauf bei gleichmäßiger Bewegung auf")
    func cursorPath() throws {
        // gleichmäßig von 0,2 nach 0,8 in 2 s, 30 Hz
        let linear = (0...60).map { i in CursorSample(time: Double(i) / 30, point: CGPoint(x: 0.2 + 0.3 * Double(i) / 30, y: 0.5)) }
        let path = try #require(ClipCursorPath(linear, duration: 2))
        let causal = ClipSmoothCursor.smoothed(linear, at: (0...240).map { Double($0) / 120 })[120]
        let truth = 0.2 + 0.3 * 1.0
        #expect(abs(path.point(at: 1).x - truth) < 0.012, "\(path.point(at: 1).x)")
        #expect(abs(causal.x - truth) > 0.025, "ohne Vorgriff hinkt die Feder hinterher: \(causal.x)")
        // Zittern: ±0,02 abwechselnd um einen festen Punkt
        let jitter = (0...60).map { i in CursorSample(time: Double(i) / 30, point: CGPoint(x: 0.5 + (i % 2 == 0 ? 0.02 : -0.02), y: 0.5)) }
        let smooth = try #require(ClipCursorPath(jitter, duration: 2))
        let spread = (30...55).map { abs(smooth.point(at: Double($0) / 30).x - 0.5) }.max() ?? 1
        #expect(spread < 0.012, "\(spread)")
        #expect(!smooth.isInside(at: -0.1))
        #expect(ClipCursorPath([], duration: 2) == nil)
        let outside = try #require(ClipCursorPath([CursorSample(time: 0, point: CGPoint(x: 1.3, y: 0.5))], duration: 1))
        #expect(!outside.isInside(at: 0.5))
        #expect(path.point(at: 0.73) == path.point(at: 0.73))
    }

    @Test("Original = unverändert; Obsidian: Fläche, runde Ecke, Bild mittig, Schatten darunter; byte-gleich bei Wiederholung")
    func framing() throws {
        let original = ClipStudioRenderer(style: .original, width: 1280, height: 720, duration: 2)
        let o = Pixels(try #require(original.cgImage(Self.gray, at: 0.5)))
        #expect(abs(o.luma(2, 2) - 128) < 3 && abs(o.luma(640, 360) - 128) < 3)

        for style in [ClipStudioStyle.obsidian, .warmStone] {
            let r = ClipStudioRenderer(style: style, width: 1280, height: 720, duration: 2)
            let image = try #require(r.cgImage(Self.gray, at: 0.5))
            let px = Pixels(image)
            let f = r.layout.frame
            let top = style == .obsidian ? 0x1B1D24 : 0xF4EFE6
            #expect(Self.near(px.rgb(4, 2), top, tolerance: 6), "Fläche oben \(px.rgb(4, 2))")
            #expect(abs(px.luma(640, 360) - 128) < 3, "Bild mittig")
            // Ecke des Bilds liegt außerhalb der Rundung: dort ist Fläche, nicht Grau
            let corner = px.rgb(Int(f.minX) + 1, Int(f.minY) + 1)
            #expect(abs(Double(corner.g) - 128) > 20, "runde Ecke \(corner)")
            // Schatten: unter dem Bild dunkler als dieselbe Höhe am Rand
            let y = Int(f.maxY + r.layout.shadowOffset)
            #expect(px.luma(640, y) < px.luma(8, y) - 2, "Schatten \(px.luma(640, y)) vs \(px.luma(8, y))")
            let again = Pixels(try #require(r.cgImage(Self.gray, at: 0.5)))
            #expect(again.data == px.data, "deterministisch")
        }
    }

    @Test("Klick-Ring und Cursor-Halo im Bild, an der richtigen Stelle; weg nach Ablauf und bei Kamera im Vollbild")
    func overlaysInFrame() throws {
        let click = ClickEvent(time: 1, point: CGPoint(x: 0.5, y: 0.5))
        let cursor = [CursorSample(time: 0, point: CGPoint(x: 0.25, y: 0.3))]
        let r = ClipStudioRenderer(style: .obsidian, width: 1280, height: 720, clicks: [click], cursor: cursor, duration: 3)
        let f = r.layout.frame
        let t = 1.2
        let state = try #require(ClipClickRipple.states(at: t, clicks: [click]).first)
        let px = Pixels(try #require(r.cgImage(Self.gray, at: t)))
        let k = f.width / 1280
        let ringX = Int(f.midX + state.radius * 720 * k), ringY = Int(f.midY)
        let ring = px.rgb(ringX, ringY)
        #expect(ring.r > ring.g + 30, "Vermilion-Ring \(ring)")
        #expect(abs(px.luma(Int(f.midX), Int(f.midY)) - 128) < 4, "Mitte des Rings bleibt frei")
        let halo = r.layout.canvasPoint(CGPoint(x: 0.25, y: 0.3))
        #expect(px.luma(Int(halo.x), Int(halo.y)) > 136, "Halo hellt auf: \(px.luma(Int(halo.x), Int(halo.y)))")
        let later = Pixels(try #require(r.cgImage(Self.gray, at: 2.5)))
        #expect(abs(later.luma(ringX, ringY) - 128) < 4, "Ring nach Ablauf weg")

        let cam = ClipCameraTrack(initial: CameraBoxLayout(fullscreen: true))
        let covered = ClipStudioRenderer(style: .obsidian, width: 1280, height: 720, clicks: [click], cursor: cursor, duration: 3, camera: cam)
        let c = Pixels(try #require(covered.cgImage(Self.gray, at: t)))
        #expect(abs(c.luma(ringX, ringY) - 128) < 4 && abs(c.luma(Int(halo.x), Int(halo.y)) - 128) < 4, "Kamera im Vollbild: keine Zeiger-Effekte")
    }

    @Test("Manifest: studioStyle Standard original, Rundweg, alte und unbekannte Werte fallen auf original zurück")
    func manifestStyle() throws {
        var m = ClipManifest(pixelWidth: 1280, pixelHeight: 720, source: .display(displayID: 1), audio: ClipAudio(), profile: .privat)
        #expect(m.studioStyle == .original)
        m.studioStyle = .warmStone
        let data = try ClipStore.encoder.encode(m)
        #expect(try ClipStore.decoder.decode(ClipManifest.self, from: data).studioStyle == .warmStone)
        var obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        obj["studioStyle"] = nil
        #expect(try ClipStore.decoder.decode(ClipManifest.self, from: JSONSerialization.data(withJSONObject: obj)).studioStyle == .original)
        obj["studioStyle"] = "neonDisco"
        #expect(try ClipStore.decoder.decode(ClipManifest.self, from: JSONSerialization.data(withJSONObject: obj)).studioStyle == .original)
    }

    static func frame(_ url: URL, at t: Double) async throws -> Pixels {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        return Pixels(try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image)
    }

    @Test("Export: Studio-Look in share.mp4 (Größe, Bildzahl, Ton wie Original), Original-Export bleibt unverändert")
    func exportStudio() async throws {
        let store = ClipPipelineTests.tempStore()
        var s = ClipSynth.Script()
        s.seconds = 2
        s.camera = nil
        s.clicks = [(0.8, CGPoint(x: 0.6, y: 0.4))]
        s.flashes = []
        let pkg = try await ClipSynth.record(s, store: store)

        let plain = try await ClipExporter.export(pkg)
        #expect(plain.style == .original && !plain.zoomed)
        let p0 = try await Self.frame(plain.url, at: 0.5)
        #expect(p0.luma(4, 4) > 200, "Original: hell bis in die Ecke (Bildschirm)")
        let plainFrames = plain.videoFrames

        var styled = pkg
        styled.manifest.studioStyle = .obsidian
        let r = try await ClipExporter.export(styled)
        #expect(r.style == .obsidian && r.videoFrames == plainFrames && abs(r.duration - plain.duration) < 1e-9)
        let asset = AVURLAsset(url: r.url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        #expect(size == CGSize(width: 1280, height: 720))
        #expect(try await !asset.loadTracks(withMediaType: .audio).isEmpty, "Ton bleibt")
        let p1 = try await Self.frame(r.url, at: 0.5)
        #expect(Self.near(p1.rgb(4, 4), 0x1B1D24, tolerance: 14), "Obsidian-Fläche in der Ecke \(p1.rgb(4, 4))")
        #expect(p1.luma(640, 360) > 150, "Bildschirm in der Mitte")
        // Ausdrücklicher Parameter schlägt das Manifest
        let back = try await ClipExporter.export(styled, style: .original)
        #expect(back.style == .original)
        #expect(try await Self.frame(back.url, at: 0.5).luma(4, 4) > 200)
        // Original bleibt unberührt
        #expect(FileManager.default.fileExists(atPath: pkg.videoURL.path))
    }
}
