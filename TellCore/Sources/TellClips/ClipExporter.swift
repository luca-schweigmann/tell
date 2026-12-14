import AVFoundation
import CoreImage
import CoreMedia
import Foundation

/// Teilbare Datei aus einem Clip: framegenau getrimmt (Neukodierung statt GOP-Schnitt), optional mit Auto-Zoom auf Klicks.
/// Ton wird samplegenau auf den Ausschnitt geschnitten. Das Original bleibt unverändert; geteilt wird nur eine eigene
/// Exportdatei je Freigabe (`share-<uuid>.mp4`): ein zweiter Export (anderer Schnitt, parallel) schreibt nie in eine
/// Datei, die gerade hochgeladen oder geteilt wird.
public enum ClipExporter {
    public enum ExportError: Error, CustomStringConvertible {
        case noVideo
        case reader(String)
        /// Studio-Look oder Zoom ohne Ausgabepuffer: Abbruch statt eines still ungestylten Bildes in `share.mp4`
        case pixelBuffer
        public var description: String {
            switch self {
            case .noVideo: "Clip hat keine Videospur"
            case .pixelBuffer: "Für den Export ließ sich kein Bildpuffer anlegen. Der Clip ist unverändert, bitte erneut exportieren."
            case .reader(let s): "Lesen fehlgeschlagen: \(s)"
            }
        }
    }

    public struct Result: Sendable, Equatable {
        public var url: URL
        public var duration: Double
        public var videoFrames: Int
        public var zoomed: Bool
        public var style: ClipStudioStyle = .original
        /// SHA-256 (hex) der fertigen Exportdatei: der Uploader schickt nur genau diese Bytes
        public var sha256: String?

        /// Exportdatei wieder entfernen (nach Upload oder Teilen)
        public func discard() { try? FileManager.default.removeItem(at: url) }
    }

    /// Studio-Look für den Export: Spuren aus dem ungetrimmten Manifest (Quellzeit wie `clip.mp4`)
    struct Studio {
        var style: ClipStudioStyle
        var clicks: [ClickEvent]
        var cursor: [CursorSample]
        var camera: ClipCameraTrack?
        var duration: Double
    }

    /// Exportiert in eine eigene Datei `share-<uuid>.mp4` im Paket (fertig erst nach dem Schreiben, 0600). `style` = Look
    /// (Standard: aus dem Manifest); `.original` ist exakt der bisherige Export. Die Datei gehört dem Aufrufer, bis er sie
    /// mit `Result.discard()` entfernt; der Uploader räumt sie nach dem Upload selbst auf.
    public static func export(_ package: ClipPackage, autoZoom: Bool? = nil, style: ClipStudioStyle? = nil) async throws -> Result {
        let m = package.manifest
        let zoom = (autoZoom ?? m.autoZoomOnClick) ? ClipAutoZoomPlan(clicks: m.clicks, duration: m.duration) : nil
        let look = style ?? m.studioStyle
        let studio = look.isStudio ? Studio(style: look, clicks: m.clicks, cursor: m.cursor, camera: m.camera, duration: m.duration) : nil
        pruneStaleShares(in: package.url)
        let token = UUID().uuidString.lowercased()
        let tmp = package.url.appendingPathComponent(".share-\(token).partial.mp4")
        let dest = package.url.appendingPathComponent("\(ClipPackage.sharePrefix)\(token).mp4")
        let result: Result
        do {
            result = try await render(source: package.videoURL, to: tmp, trim: m.trim, width: m.pixelWidth, height: m.pixelHeight,
                                      fps: m.fps, zoom: zoom?.isEmpty == false ? zoom : nil, studio: studio)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            try FileManager.default.moveItem(at: tmp, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        return Result(url: dest, duration: result.duration, videoFrames: result.videoFrames, zoomed: result.zoomed, style: look,
                      sha256: ClipProfileSeal.sha256(of: dest))
    }

    /// Ist `url` eine Exportdatei dieses Pakets (`share-<uuid>.mp4` direkt im Paketordner)?
    public static func isShareFile(_ url: URL, of package: ClipPackage) -> Bool {
        let name = url.lastPathComponent
        guard url.deletingLastPathComponent().standardizedFileURL.path == package.url.standardizedFileURL.path,
              name.hasPrefix(ClipPackage.sharePrefix), name.hasSuffix(".mp4") else { return false }
        let token = name.dropFirst(ClipPackage.sharePrefix.count).dropLast(4)
        return UUID(uuidString: String(token)) != nil
    }

    /// Alte Exportdateien (Teilen-Menü, abgebrochene Läufe, früheres `share.mp4`) entfernen. Nur was älter als `age` ist:
    /// eine Datei, die gerade hochgeladen oder geteilt wird, bleibt.
    public static func pruneStaleShares(in dir: URL, olderThan age: TimeInterval = 6 * 3600, now: Date = Date()) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for f in files {
            let n = f.lastPathComponent
            let isShare = n == ClipPackage.legacyShareName || (n.hasPrefix(ClipPackage.sharePrefix) && n.hasSuffix(".mp4"))
                || (n.hasPrefix(".share-") && n.hasSuffix(".mp4"))
                // Ordner `share-<uuid>/` mit derselben Datei unter lesbarem Namen (Teilen-Menü am Mac)
                || (n.hasPrefix(ClipPackage.sharePrefix) && UUID(uuidString: String(n.dropFirst(ClipPackage.sharePrefix.count))) != nil)
            guard isShare else { continue }
            let modified = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if n == ClipPackage.legacyShareName || now.timeIntervalSince(modified) > age { try? fm.removeItem(at: f) }
        }
    }

    /// `makeBuffer`: Ausgabepuffer für Studio-Look und Zoom (Standard: Pool des Writers; Tests simulieren einen Ausfall)
    static func render(source: URL, to url: URL, trim: ClipTrim, width: Int, height: Int, fps: Int, zoom: ClipAutoZoomPlan?,
                       studio: Studio? = nil, makeBuffer: ((ClipWriter) -> CVPixelBuffer?)? = nil) async throws -> Result {
        let asset = AVURLAsset(url: source)
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else { throw ExportError.noVideo }
        let aTrack = try await asset.loadTracks(withMediaType: .audio).first
        let reader = try AVAssetReader(asset: asset)
        let start = CMTime(seconds: trim.start, preferredTimescale: 600_000)
        reader.timeRange = CMTimeRange(start: start, end: CMTime(seconds: trim.end, preferredTimescale: 600_000))
        let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        vOut.alwaysCopiesSampleData = false
        reader.add(vOut)
        var aOut: AVAssetReaderTrackOutput?
        if let aTrack {
            let o = AVAssetReaderTrackOutput(track: aTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
                AVSampleRateKey: ClipAudioMixer.sampleRate, AVNumberOfChannelsKey: ClipAudioMixer.channels,
            ])
            reader.add(o)
            aOut = o
        }
        guard reader.startReading() else { throw ExportError.reader(reader.error?.localizedDescription ?? "unbekannt") }
        let writer = try ClipWriter(url: url, width: width, height: height, fps: fps, audio: aOut != nil, realtime: false)
        let compositor = ClipCompositor(width: width, height: height)
        let canvas = CGSize(width: width, height: height)
        let renderer = studio.map {
            ClipStudioRenderer(style: $0.style, width: width, height: height, clicks: $0.clicks, cursor: $0.cursor, duration: $0.duration,
                               zoom: zoom, camera: $0.camera, context: compositor.context)
        }
        let startFrame = Int64((trim.start * Double(ClipAudioMixer.sampleRate)).rounded())
        let endFrame = Int64((trim.end * Double(ClipAudioMixer.sampleRate)).rounded())

        let makeOutput = makeBuffer ?? { $0.makePixelBuffer() }
        var nextV = vOut.copyNextSampleBuffer()
        var nextA = aOut?.copyNextSampleBuffer()
        var lastVideo = -1.0
        while nextV != nil || nextA != nil {
            let vt = nextV.map { CMSampleBufferGetPresentationTimeStamp($0).seconds } ?? .infinity
            let at = nextA.map { CMSampleBufferGetPresentationTimeStamp($0).seconds } ?? .infinity
            if vt <= at, let sb = nextV {
                if let pb = CMSampleBufferGetImageBuffer(sb), trim.contains(vt) {
                    let t = vt - trim.start
                    if t > lastVideo {
                        let restyled = renderer != nil || zoom != nil
                        let out = restyled ? makeOutput(writer) : nil
                        if restyled, out == nil {
                            reader.cancelReading()
                            writer.cancel()
                            throw ExportError.pixelBuffer
                        }
                        if let renderer, let out {
                            renderer.render(pb, at: vt, into: out)
                            writer.appendVideo(out, at: t)
                        } else if let zoom, let out {
                            let crop = zoom.cropRect(at: vt, canvas: canvas)
                            let image = compositor.zoom(CIImage(cvPixelBuffer: pb), crop: crop)
                            compositor.context.render(image, to: out, bounds: CGRect(origin: .zero, size: canvas), colorSpace: compositor.colorSpace)
                            writer.appendVideo(out, at: t)
                        } else {
                            writer.appendVideo(pb, at: t)
                        }
                        lastVideo = t
                    }
                }
                nextV = vOut.copyNextSampleBuffer()
            } else if let sb = nextA {
                appendTrimmedAudio(sb, writer: writer, startFrame: startFrame, endFrame: endFrame)
                nextA = aOut?.copyNextSampleBuffer()
            }
        }
        if reader.status == .failed { throw ExportError.reader(reader.error?.localizedDescription ?? "unbekannt") }
        let duration = trim.length
        try await writer.finish(endTime: duration)
        return Result(url: url, duration: duration, videoFrames: writer.videoFrames, zoomed: zoom != nil, style: studio?.style ?? .original)
    }

    /// Ton samplegenau auf [start, end) schneiden und auf 0 beziehen
    private static func appendTrimmedAudio(_ sb: CMSampleBuffer, writer: ClipWriter, startFrame: Int64, endFrame: Int64) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let first = Int64((pts.seconds * Double(ClipAudioMixer.sampleRate)).rounded())
        let n = CMSampleBufferGetNumSamples(sb)
        guard n > 0, let block = CMSampleBufferGetDataBuffer(sb) else { return }
        var floats = [Float](repeating: 0, count: n * ClipAudioMixer.channels)
        let bytes = floats.count * MemoryLayout<Float>.size
        guard CMBlockBufferGetDataLength(block) >= bytes else { return }
        let status = floats.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: $0.baseAddress!) }
        guard status == noErr else { return }
        let lo = max(first, startFrame), hi = min(first + Int64(n), endFrame)
        guard hi > lo else { return }
        let a = Int(lo - first) * ClipAudioMixer.channels, b = Int(hi - first) * ClipAudioMixer.channels
        writer.appendAudio(Array(floats[a..<b]), startFrame: lo - startFrame)
    }

    /// Vorschaubild an einer Stelle (z. B. am neuen Trim-Start)
    public static func thumbnail(of video: URL, at seconds: Double, maxWidth: CGFloat = 640) async -> CGImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxWidth, height: maxWidth)
        gen.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
        gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
        return try? await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }
}
