import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import TellClips
import TellCore

/// Echte Pipeline ohne Bildschirm/Kamera/Mikrofon: ClipSynth → Session → Metal-Compositor → AVAssetWriter → MP4,
/// danach mit AVAssetReader zurückgelesen und gemessen.
@Suite("Clip-Pipeline (AVAssetWriter, H.264/AAC)", .serialized)
struct ClipPipelineTests {
    static func tempStore() -> ClipStore {
        ClipStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("tellclips-pipe-\(UUID().uuidString)", isDirectory: true), keys: InMemoryJournalKey())
    }

    static func script(seconds: Double = 3.5) -> ClipSynth.Script {
        var s = ClipSynth.Script()
        s.seconds = seconds
        s.flashes = [1.0, 3.3]   // nicht während der Vollbild-Kamera (1,6 … 3,2 s)
        let canvas = CGSize(width: s.width, height: s.height)
        let bubble = CameraBoxLayout.cornered(size: .medium, canvas: canvas)
        var full = bubble
        full.fullscreen = true
        s.camera = bubble
        s.cameraChanges = [(1.6, full), (2.8, bubble)]
        s.marks = [(0.4, [.arrow(start: CGPoint(x: 0.62, y: 0.40), end: CGPoint(x: 0.46, y: 0.62))])]
        s.clicks = [(1.2, CGPoint(x: 0.46, y: 0.62))]
        return s
    }

    /// Helligkeit (0…255) aller Frames und Zeit des Einsatzes jedes Pieps
    static func measure(_ url: URL) async throws -> (frames: [(t: Double, y: Double)], beeps: [Double], video: AVAssetTrack, audio: AVAssetTrack?) {
        let asset = AVURLAsset(url: url)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let reader = try AVAssetReader(asset: asset)
        let vOut = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(vOut)
        var aOut: AVAssetReaderTrackOutput?
        if let audio {
            let o = AVAssetReaderTrackOutput(track: audio, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
                                                                            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false,
                                                                            AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2])
            reader.add(o)
            aOut = o
        }
        #expect(reader.startReading())
        var frames: [(Double, Double)] = []
        while let sb = vOut.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            frames.append((CMSampleBufferGetPresentationTimeStamp(sb).seconds, centerLuma(pb)))
        }
        var beeps: [Double] = []
        var last = -1.0
        while let o = aOut, let sb = o.copyNextSampleBuffer() {
            let t0 = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            let n = CMSampleBufferGetNumSamples(sb)
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var f = [Float](repeating: 0, count: n * 2)
            _ = f.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            for i in 0..<n where abs(f[i * 2]) > 0.4 {
                let t = t0 + Double(i) / 48_000
                if t - last > 0.3 { beeps.append(t) }
                last = t
            }
        }
        return (frames, beeps, video, audio)
    }

    /// mittlere Helligkeit eines Streifens oben rechts (weg von Kamera-Bubble unten links und von der Markierung)
    static func centerLuma(_ pb: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        let p = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0, n = 0.0
        for y in stride(from: h / 10, to: h / 4, by: 4) {
            for x in stride(from: w * 3 / 4, to: w - 8, by: 4) {
                let o = y * row + x * 4
                sum += 0.0722 * Double(p[o]) + 0.7152 * Double(p[o + 1]) + 0.2126 * Double(p[o + 2])
                n += 1
            }
        }
        return sum / max(1, n)
    }

    static func pixel(_ url: URL, at seconds: Double, _ nx: CGFloat, _ ny: CGFloat) async throws -> (r: Int, g: Int, b: Int) {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        let image = try await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: -nx * CGFloat(w), y: -(1 - ny) * CGFloat(h), width: CGFloat(w), height: CGFloat(h)))
        return (Int(px[0]), Int(px[1]), Int(px[2]))
    }

    /// grober Fingerabdruck eines Frames (32 × 18 Pixel RGBA)
    static func signature(_ url: URL, at seconds: Double) async throws -> [UInt8] {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        let image = try await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        var px = [UInt8](repeating: 0, count: 32 * 18 * 4)
        let ctx = CGContext(data: &px, width: 32, height: 18, bitsPerComponent: 8, bytesPerRow: 32 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 18))
        return px
    }

    static func onsets(_ frames: [(t: Double, y: Double)]) -> [Double] {
        var out: [Double] = []
        // Blitz = Streifen wird reinweiß (der Bildschirm dort liegt bei ~235, Kamera-Übergänge darunter)
        for i in 1..<frames.count where frames[i].y > 248 && frames[i - 1].y <= 248 { out.append(frames[i].t) }
        return out
    }

    @Test("Echte MP4: H.264 + AAC, Dauer und Bildzahl exakt, Bild und Ton synchron (< 1 Bild), Faststart")
    func recordsSyncedMP4() async throws {
        let store = Self.tempStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let pkg = try await ClipSynth.record(Self.script(), store: store)
        let m = pkg.manifest
        #expect(m.state == .ready && abs(m.duration - 3.5) < 1e-6 && m.trim.isFull)
        let result = try await Self.measure(pkg.videoURL)
        let codec = try await result.video.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType)
        #expect(codec == kCMVideoCodecType_H264)
        let audio = try #require(result.audio)
        let aCodec = try await audio.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType)
        #expect(aCodec == kAudioFormatMPEG4AAC)
        #expect(result.frames.count == 105)
        let dims = try await result.video.load(.naturalSize)
        #expect(dims == CGSize(width: 1280, height: 720))
        let duration = try await AVURLAsset(url: pkg.videoURL).load(.duration).seconds
        #expect(abs(duration - 3.5) < 0.03)
        // Sync: jeder Blitz im Bild hat seinen Pieps im Ton, Versatz unter einem Bild (33 ms)
        let flashes = Self.onsets(result.frames)
        #expect(flashes.count == 2)
        #expect(result.beeps.count == 2)
        for (f, b) in zip(flashes, result.beeps) {
            #expect(abs(f - b) < 1.0 / 30, "Blitz \(f) s, Pieps \(b) s")
        }
        // Index vorn (moov vor mdat): Browser können sofort spulen
        let head = try FileHandle(forReadingFrom: pkg.videoURL).read(upToCount: 64) ?? Data()
        let s = String(decoding: head, as: UTF8.self)
        #expect(s.contains("ftyp") && (s.contains("moov") || !s.contains("mdat")))
        // Paket vollständig, keine Sicherheitskopien
        let names = try FileManager.default.contentsOfDirectory(atPath: pkg.url.path)
        #expect(Set(names).isSuperset(of: [ClipPackage.videoName, ClipPackage.thumbnailName, ClipPackage.voiceName, ClipPackage.manifestName]))
        #expect(!names.contains { $0.contains(".sb-") })
        let wav = try Data(contentsOf: pkg.voiceURL)
        #expect(WavWriter.readHeader(wav)?.sampleRate == 16_000)
        #expect(ClipThumbnail.load(pkg.thumbnailURL)?.width == 640)
    }

    @Test("Zeichnung im Bild, Frame-Marker gespeichert, Kamera mitten in der Aufnahme Vollbild und zurück")
    func drawingAndCameraAreBurnedIn() async throws {
        let store = Self.tempStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let pkg = try await ClipSynth.record(Self.script(), store: store)
        let m = pkg.manifest
        #expect(m.markers.count == 1 && m.markers[0].kind == .arrow)
        #expect(abs(m.markers[0].time - 0.4) < 1e-6 && m.markers[0].point == CGPoint(x: 0.46, y: 0.62))
        #expect(m.clicks.count == 1 && abs(m.clicks[0].time - 1.2) < 0.02)
        #expect((m.camera?.changes.count ?? 0) == 3)
        #expect(m.cursor.count > 10)
        // Pfeilschaft-Mitte: Vermilion
        let shaft = try await Self.pixel(pkg.videoURL, at: 1.0, 0.54, 0.51)
        #expect(shaft.r > 180 && shaft.g < 150 && shaft.b < 130, "Pfeil \(shaft)")
        // vor dem Pfeil dort kein Vermilion
        let before = try await Self.pixel(pkg.videoURL, at: 0.2, 0.54, 0.51)
        #expect(!(before.r > 180 && before.g < 150 && before.b < 130), "vorher \(before)")
        // Bildmitte: erst Bildschirm (hell), im Vollbild Kamera (Gesicht, warm), danach wieder Bildschirm
        let screenMid = try await Self.pixel(pkg.videoURL, at: 1.3, 0.5, 0.45)
        let camMid = try await Self.pixel(pkg.videoURL, at: 2.3, 0.5, 0.45)
        let backMid = try await Self.pixel(pkg.videoURL, at: 3.45, 0.5, 0.45)
        #expect(screenMid.g > 200 && screenMid.b > 200, "Bildschirm \(screenMid)")
        #expect(camMid.r > camMid.b + 40, "Kamera-Vollbild \(camMid)")
        #expect(backMid.g > 200 && backMid.b > 200, "zurück \(backMid)")
    }

    @Test("Trim-Export: framegenau, Ton samplegenau, synchron; Auto-Zoom nur mit Schalter")
    func trimmedExport() async throws {
        let store = Self.tempStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        var pkg = try await ClipSynth.record(Self.script(), store: store)
        pkg.manifest.trim = ClipTrim(start: 0.5, end: 3.5, duration: pkg.manifest.duration)
        try store.update(pkg)
        let plain = try await ClipExporter.export(pkg, autoZoom: false)
        #expect(!plain.zoomed && plain.videoFrames == 90)
        let r = try await Self.measure(plain.url)
        #expect(r.frames.count == 90)
        let flashes = Self.onsets(r.frames)
        #expect(flashes.count == 2 && abs(flashes[0] - 0.5) < 0.02 && abs(flashes[1] - 2.8) < 0.02, "\(flashes)")
        #expect(r.beeps.count == 2)
        for (f, b) in zip(flashes, r.beeps) { #expect(abs(f - b) < 1.0 / 30) }
        let d = try await AVURLAsset(url: plain.url).load(.duration).seconds
        #expect(abs(d - 3.0) < 0.03)
        // Zoom: Klick bei 1,2 s auf (0,46 | 0,62) → im Export bei 0,7 s + Fahrt deutlich vergrößert.
        // Beide Exporte schreiben share.mp4: den ungezoomten vorher beiseitelegen
        let plainCopy = store.root.appendingPathComponent("plain.mp4")
        try FileManager.default.copyItem(at: plain.url, to: plainCopy)
        let zoomed = try await ClipExporter.export(pkg, autoZoom: true)
        #expect(zoomed.zoomed)
        let a = try await Self.signature(plainCopy, at: 1.0), b = try await Self.signature(zoomed.url, at: 1.0)
        let diff = zip(a, b).map { abs(Int($0) - Int($1)) }.reduce(0, +) / a.count
        #expect(diff > 6, "Zoom verändert das Bild: mittlere Abweichung \(diff)")
        // vor dem Klick (Fahrt beginnt 0,35 s vorher) sind beide gleich
        let a0 = try await Self.signature(plainCopy, at: 0.05), b0 = try await Self.signature(zoomed.url, at: 0.05)
        let diff0 = zip(a0, b0).map { abs(Int($0) - Int($1)) }.reduce(0, +) / a0.count
        #expect(diff0 < 3)
        // geteilte Daten folgen dem Schnitt
        let share = pkg.manifest.trimmedForShare()
        #expect(share.markers.isEmpty)                         // Pfeil bei 0,4 s liegt vor dem Schnitt
        #expect(share.drawing.marks(at: 0).count == 1)        // bleibt aber sichtbar, weil er bei 0,5 s noch steht
        #expect(share.clicks.count == 1 && abs(share.clicks[0].time - 0.7) < 0.02)
    }

    @Test("Nur Kamera und POINT: Vollbild-Kamera, Clip lokal, kein Upload möglich")
    func cameraOnlyPoint() async throws {
        let store = Self.tempStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        var s = Self.script(seconds: 1.5)
        s.source = .cameraOnly
        s.cameraChanges = []
        s.marks = []
        s.profile = .point
        s.systemAudio = false
        let pkg = try await ClipSynth.record(s, store: store)
        #expect(pkg.manifest.allowCloudUpload == false)
        #expect(pkg.manifest.camera?.initial.fullscreen == true)
        #expect(pkg.manifest.policy.allows(.shareSheet) == false)
        let mid = try await Self.pixel(pkg.videoURL, at: 0.7, 0.5, 0.5)
        #expect(mid.r > mid.b + 40, "Kamera \(mid)")
        let json = try String(contentsOf: pkg.manifestURL, encoding: .utf8)
        #expect(json.contains("\"allowCloudUpload\" : false") && json.contains("\"profile\" : \"point\""))
    }
}
