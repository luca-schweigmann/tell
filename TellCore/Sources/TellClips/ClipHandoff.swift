import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import TellCore

// MARK: - Einzelbild + Zitat aus einem Clip (D-011 „An Coding-Agent“, MCP `tell_get_clip_frame`)
//
// Zeiten sind immer Sekunden ab Ausschnitt-Beginn (0 … trim.length): was herausgeschnitten ist, kommt weder als Bild
// noch als Zitat heraus. POINT/Kunde: nichts davon verlässt Tell (`ClipSharePolicy`), geprüft über Profil-Siegel, Sperrmarke
// und Manifest im Speicher und auf der Platte (`ClipProfileSeal`).

/// Was an einer Stelle des Ausschnitts passiert: nächste Markierung, Klick in der Nähe, wörtliches Zitat
public struct ClipMoment: Sendable, Equatable {
    /// Sekunde ab Ausschnitt-Beginn
    public var time: Double
    /// 1-basiert unter den Markierungen im Ausschnitt
    public var markerNumber: Int?
    public var marker: FrameMarker?
    /// nur aus Transkript-Abschnitten, die ganz im Ausschnitt liegen
    public var quote: String?

    /// Markierungen bis so weit entfernt gelten als „an dieser Stelle“
    public static let markerWindow: Double = 1.5

    /// `segments`: bereits gegen das Siegel geprüftes Transkript (dann wird `transcript.json` nicht noch einmal gelesen)
    public static func at(_ package: ClipPackage, time: Double, segments: [ClipTranscriptSegment]? = nil) -> ClipMoment {
        let m = package.manifest
        let shared = m.trimmedForShare()
        let t = min(max(0, time), max(0, shared.duration))
        let near = shared.markers.enumerated().filter { abs($0.element.time - t) <= markerWindow }
            .min { abs($0.element.time - t) < abs($1.element.time - t) }
        let inside = ClipTranscript.contained(segments ?? package.transcript(), in: m.trim)
        return ClipMoment(time: t, markerNumber: near.map { $0.offset + 1 }, marker: near?.element,
                          quote: ClipTranscript.quote(at: t, in: inside))
    }

    /// Schlüsselstelle eines Clips: erste Markierung im Ausschnitt, sonst erster Klick, sonst kurz nach dem Anfang
    public static func keyMoment(_ m: ClipManifest) -> Double {
        let shared = m.trimmedForShare()
        if let first = shared.markers.first { return first.time }
        if let click = shared.clicks.first(where: \.isInsideCanvas) { return click.time }
        return min(0.8, shared.duration / 2)
    }

    /// Adresse, die den Clip in Tell an dieser Stelle öffnet
    public static func reference(clip id: UUID, time: Double) -> String {
        "tell://clip/\(id.uuidString)?t=\(String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), max(0, time)))"
    }
}

/// Framegenaues Einzelbild aus `clip.mp4` (Markierungen sind dort schon eingebrannt), optional im Studio-Look.
public enum ClipFrameGrab {
    public enum GrabError: Error, Equatable, CustomStringConvertible {
        case localOnly(String)
        case notPlayable
        case outOfRange(time: Double, length: Double)
        case noFrame
        public var description: String {
            switch self {
            case .localOnly(let reason): "\(reason) Kein Bild nach außen."
            case .notPlayable: "Clip ist noch nicht abspielbar."
            case .outOfRange(let t, let length): "Stelle \(t) s liegt außerhalb des Ausschnitts (0 bis \(length) s)."
            case .noFrame: "An dieser Stelle ließ sich kein Bild lesen."
            }
        }
    }

    /// Vor jeder Inhaltsfreigabe: Siegel, Sperrmarke und Manifest im Speicher und auf der Platte (`ClipProfileSeal.denial`).
    /// Fehlt der Nachweis oder widerspricht er sich: `localOnly`, bevor die Videodatei geöffnet wird.
    public static func checkPolicy(_ package: ClipPackage, for destination: ClipSharePolicy.Destination) throws {
        if let reason = ClipProfileSeal.denial(package, for: destination) { throw GrabError.localOnly(reason) }
    }

    /// Liegt die Präsentationszeit eines Bildes im Ausschnitt? Nie vor `trim.start`, nie ab `trim.end`.
    static func isInsideTrim(_ pts: Double, _ trim: ClipTrim) -> Bool {
        pts.isFinite && pts >= trim.start && pts < trim.end
    }

    /// Bild an Sekunde `time` ab Ausschnitt-Beginn. `maxWidth` skaliert herunter (nie hoch).
    /// `destination` = wohin das Bild geht; gesperrte Profile enden hier, bevor die Videodatei geöffnet wird.
    public static func image(_ package: ClipPackage, at time: Double, style: ClipStudioStyle = .original, maxWidth: Int? = nil,
                             destination: ClipSharePolicy.Destination) async throws -> CGImage {
        try checkPolicy(package, for: destination)
        let m = package.manifest
        guard m.isPlayable else { throw GrabError.notPlayable }
        let length = m.trim.length
        guard time.isFinite, time >= 0, time <= length + 1e-6 else { throw GrabError.outOfRange(time: time, length: length) }
        // letztes Bild liegt eine halbe Bilddauer vor dem Ende des Ausschnitts
        let source = min(m.trim.start + time, max(m.trim.start, m.trim.end - 0.5 / Double(max(1, m.fps))))
        var frame = try await frameInsideTrim(package.videoURL, at: source, trim: m.trim)
        if style.isStudio {
            let r = ClipStudioRenderer(style: style, width: m.pixelWidth, height: m.pixelHeight, clicks: m.clicks, cursor: m.cursor,
                                       duration: m.duration, camera: m.camera)
            guard let styled = r.cgImage(CIImage(cgImage: frame), at: source) else { throw GrabError.noFrame }
            frame = styled
        }
        if let maxWidth, frame.width > maxWidth { frame = scaled(frame, width: maxWidth) ?? frame }
        try checkPolicy(package, for: destination)
        return frame
    }

    /// Bild, das bei `source` zu sehen ist, aber nur, wenn seine Präsentationszeit (`actualTime`) im Ausschnitt liegt.
    /// Liegt `trim.start` zwischen zwei Bildern, zeigt die Datei dort noch das herausgeschnittene Bild davor: dann gilt
    /// das erste Bild ab `trim.start` (wie im Export, der nach Präsentationszeit schneidet). Sonst `noFrame`, nie ein
    /// Bild von vor dem Schnitt.
    static func frameInsideTrim(_ url: URL, at source: Double, trim: ClipTrim) async throws -> CGImage {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        guard let first = try? await gen.image(at: CMTime(seconds: source, preferredTimescale: 600_000)) else { throw GrabError.noFrame }
        if isInsideTrim(first.actualTime.seconds, trim) { return first.image }
        guard first.actualTime.seconds < trim.start,
              let next = try await firstSampleTime(asset, from: trim.start), isInsideTrim(next.seconds, trim),
              let second = try? await gen.image(at: next), isInsideTrim(second.actualTime.seconds, trim) else { throw GrabError.noFrame }
        return second.image
    }

    /// Präsentationszeit des ersten Videobilds ab `time` (nur Zeitstempel, ohne zu dekodieren)
    static func firstSampleTime(_ asset: AVURLAsset, from time: Double) async throws -> CMTime? {
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        out.alwaysCopiesSampleData = false
        reader.add(out)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, time), preferredTimescale: 600_000), duration: .positiveInfinity)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }
        // kleinste Präsentationszeit ab `time` (Dekodier- und Präsentationsreihenfolge können abweichen)
        var best: CMTime?, seen = 0
        while seen < 16, let sb = out.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sb) > 0 else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            guard pts.isValid, pts.seconds >= time else { continue }
            seen += 1
            if best.map({ pts < $0 }) ?? true { best = pts }
        }
        return best
    }

    static func scaled(_ image: CGImage, width: Int) -> CGImage? {
        let w = max(1, width), h = max(1, Int((Double(image.height) * Double(w) / Double(image.width)).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    public static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) && data.length > 0 ? data as Data : nil
    }
}

/// 1-Klick „An Coding-Agent“ (D-011): Schlüsselbild + wörtliches Zitat + lokale Clip-Referenz als ein Paket für die
/// Zwischenablage. Für POINT/Kunde entsteht es nie (`ClipSharePolicy.agentComposer`). Kein Pfad zur Originaldatei:
/// `clip.mp4` ist ungeschnitten, ein Agent könnte damit herausgeschnittene Bilder und Ton öffnen.
public struct ClipAgentHandoff: Sendable, Equatable {
    public var clipID: UUID
    public var title: String
    public var moment: ClipMoment
    public var reference: String
    public var png: Data

    /// Bild und Text für die Stelle `time` (Standard: Schlüsselstelle). Wirft `GrabError.localOnly` für POINT/Kunde.
    public static func make(_ package: ClipPackage, at time: Double? = nil, maxWidth: Int = 1600) async throws -> ClipAgentHandoff {
        try ClipFrameGrab.checkPolicy(package, for: .agentComposer)
        let m = package.manifest
        let moment = ClipMoment.at(package, time: time ?? ClipMoment.keyMoment(m))
        let image = try await ClipFrameGrab.image(package, at: moment.time, maxWidth: maxWidth, destination: .agentComposer)
        guard let png = ClipFrameGrab.pngData(image) else { throw ClipFrameGrab.GrabError.noFrame }
        try ClipFrameGrab.checkPolicy(package, for: .agentComposer)
        return ClipAgentHandoff(clipID: m.id, title: m.displayTitle, moment: moment,
                                reference: ClipMoment.reference(clip: m.id, time: moment.time), png: png)
    }

    /// Text neben dem Bild: Titel und Stelle, Zitat wörtlich, Adresse in Tell
    public var text: String {
        var lines = ["Clip „\(title)“, Stelle \(ClipManifest.durationText(moment.time))"
                     + (moment.markerNumber.map { " (Markierung \($0))" } ?? "")]
        if let q = moment.quote?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty { lines.append("Gesagt: „\(q)“") }
        lines.append("In Tell: \(reference)")
        return lines.joined(separator: "\n")
    }
}
