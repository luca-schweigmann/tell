import AppKit
import CoreGraphics
import Foundation

/// Die Dateien eines App-Shots, ohne UI: je Bild ZUERST verpixeln und sofort zurückschreiben (Rohpixel verschwinden von
/// der Platte), DANN Markierungen oder Mausring, zuletzt Detail-Lupe (ein Bild) bzw. Vergleichsbild (2–4).
/// Fail-closed: Lässt sich ein zu schwärzendes Bild nicht lesen oder schreiben, wird es gelöscht und nie verschickt.
enum AppShotPipeline {
    static let maxFrames = 4
    /// So viele Pixel darf die Aufnahme neben ihrer Bezugsfläche liegen, bevor ein Blur nicht mehr zuordenbar ist.
    private static let boundsSlackPixels: CGFloat = 4

    struct Frame: Sendable {
        var url: URL
        var bounds: CGRect?
        var drawing: AppShotDrawing
        var mouseCG: CGPoint? = nil
    }

    struct Output: Sendable {
        /// Das Bild für Zwischenablage und T3 (Einzelbild ggf. mit Lupe, sonst Vergleichsbild)
        var imageURL: URL?
        var pngData: Data?
        /// Nur bei Mehrbild: die einzelnen geschwärzten PNGs
        var framePaths: [String] = []
        var zoomPath: String?
        /// Alles, was auf der Platte liegt (zum Verwerfen)
        var files: [URL] = []
    }

    static func labels(count: Int) -> [String] {
        guard count > 1 else { return Array(repeating: "", count: max(0, count)) }
        return (1...count).map { n in
            n == 1 ? "1 · Vorher" : (n == count ? "\(n) · Nachher" : "\(n)")
        }
    }

    /// Passt die Aufnahme zur Bezugsfläche (gleicher Maßstab in beide Richtungen)? Sonst nil, denn dann säße ein Blur
    /// an der falschen Stelle.
    static func trustedBounds(_ bounds: CGRect?, width: Int, height: Int) -> CGRect? {
        guard let bounds, bounds.width >= 1, bounds.height >= 1, width > 0, height > 0 else { return nil }
        let scale = CGFloat(height) / bounds.height
        return abs(CGFloat(width) - bounds.width * scale) <= boundsSlackPixels ? bounds : nil
    }

    private struct Prepared {
        var url: URL
        var data: Data
        var annotated: CGImage?
        var blurredBase: CGImage?
        var bounds: CGRect?
        var drawing: AppShotDrawing
    }

    private static func load(_ data: Data) -> CGImage? { NSBitmapImageRep(data: data)?.cgImage }

    private static func prepare(_ frame: Frame, drawCursor: Bool) -> Prepared? {
        let hasBlur = !frame.drawing.blurRects.isEmpty
        func drop() -> Prepared? {
            try? FileManager.default.removeItem(at: frame.url)
            return nil
        }
        guard let raw = try? Data(contentsOf: frame.url) else { return drop() }
        guard let image = load(raw) else {
            if hasBlur { return drop() }
            return Prepared(url: frame.url, data: raw, bounds: nil, drawing: frame.drawing)
        }
        var out = Prepared(url: frame.url, data: raw, annotated: image, blurredBase: image,
                           bounds: frame.bounds, drawing: frame.drawing)
        // 1) Verpixeln. Passt die Bezugsfläche nicht, wird das ganze Bild schwarz (`.zero`).
        if hasBlur {
            out.bounds = trustedBounds(frame.bounds, width: image.width, height: image.height)
            let blurred = AppShotComposer.applyPixelBlur(to: image, blurRects: frame.drawing.blurRects,
                                                         captureBounds: out.bounds ?? .zero)
            guard let data = AppShotComposer.encodePNG(blurred, to: frame.url) else { return drop() }
            out.data = data; out.annotated = blurred; out.blurredBase = blurred
        }
        // 2) Markierungen obenauf; ohne jede Markierung ggf. der Mausring
        if frame.drawing.hasVisibleMarks, out.bounds != nil, let base = out.blurredBase {
            let marked = frame.drawing.renderMarks(onto: base, captureBounds: out.bounds)
            if let data = AppShotComposer.encodePNG(marked, to: frame.url) {
                out.data = data; out.annotated = marked
            }
        } else if frame.drawing.isEmpty, drawCursor,
                  let data = T3Bridge.annotateCursor(pngURL: frame.url, captureBounds: frame.bounds, mouseCG: frame.mouseCG) {
            out.data = data
            out.annotated = load(data) ?? out.annotated
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: frame.url.path)
        return out
    }

    private static func sibling(_ url: URL, _ suffix: String) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-\(suffix).png")
    }

    /// Blockiert (Bildarbeit): abseits des Main-Threads aufrufen. Reihenfolge der Bilder = Aufnahmereihenfolge.
    static func process(frames: [Frame], autoZoom: Bool, drawCursor: Bool) -> Output {
        for extra in frames.dropFirst(maxFrames) { try? FileManager.default.removeItem(at: extra.url) }
        let ready = frames.prefix(maxFrames).compactMap { prepare($0, drawCursor: drawCursor) }
        guard let last = ready.last else { return Output() }
        var out = Output(imageURL: last.url, pngData: last.data, files: ready.map(\.url))

        if ready.count == 1 {
            let focus = last.drawing.focusRects
            guard autoZoom, !focus.isEmpty, let bounds = last.bounds,
                  let annotated = last.annotated, let base = last.blurredBase else { return out }
            let zoomURL = sibling(last.url, "zoom")
            let zoom = AppShotComposer.makeDetailZoom(from: annotated, rawImage: base, focusRects: focus,
                                                      captureBounds: bounds, saveZoomTo: zoomURL)
            if let saved = zoom.zoomURL { out.files.append(saved); out.zoomPath = saved.path }
            if zoom.composite.height > annotated.height, let data = AppShotComposer.encodePNG(zoom.composite, to: last.url) {
                out.pngData = data
            }
            return out
        }

        out.framePaths = ready.map(\.url.path)
        let images = ready.compactMap(\.annotated)
        guard images.count == ready.count,
              let composite = AppShotComposer.composeMultiFrame(Array(zip(labels(count: images.count), images)).map { ($0.0, $0.1) })
        else { return out }   // Rückfall: das letzte Bild, die einzelnen stehen im Kontextpaket
        let multiURL = sibling(ready[0].url, "multi")
        if let data = AppShotComposer.encodePNG(composite, to: multiURL) {
            out.imageURL = multiURL
            out.pngData = data
            out.files.append(multiURL)
        }
        return out
    }

    static func discard(_ output: Output) {
        for url in output.files { try? FileManager.default.removeItem(at: url) }
    }
}
