import AppKit
import CoreGraphics
import os
import TellCore

/// Bildarbeit eines App-Shots, rein und abseits des Main-Threads. Reihenfolge ist Pflicht: erst verpixeln, dann alles andere
/// (Texterkennung, Markierungen, Ausschnitte). Rohpixel kommen nie auf die Platte und nie in die Ausgabe.
enum AppShotRender {
    struct File: Sendable, Equatable { var name: String; var data: Data }
    /// T3 Code nimmt je Bild höchstens 10 MiB an
    static let maxImageBytes = 9_500_000
    private static let boundsSlackPixels: CGFloat = 4

    /// Passt die Aufnahme zur Bezugsfläche? Sonst nil: ein Blur säße an der falschen Stelle.
    static func trustedBounds(_ bounds: CGRect?, width: Int, height: Int) -> CGRect? {
        guard let bounds, bounds.width >= 1, bounds.height >= 1, width > 0, height > 0 else { return nil }
        let scale = CGFloat(height) / bounds.height
        return abs(CGFloat(width) - bounds.width * scale) <= boundsSlackPixels ? bounds : nil
    }

    /// Verpixeltes Grundbild. Ohne passende Bezugsfläche wird ein Bild mit Schwärzung ganz schwarz.
    static func base(_ photo: AppShotPhoto, blurs: [CGRect]) -> CGImage {
        guard !blurs.isEmpty else { return photo.image }
        let b = trustedBounds(photo.bounds, width: photo.image.width, height: photo.image.height)
        return AppShotComposer.applyPixelBlur(to: photo.image, blurRects: blurs, captureBounds: b ?? .zero)
    }

    /// Eine verpixelte Stelle aus dem fertigen Grundbild, für die Zeichenfläche
    struct Patch: @unchecked Sendable {
        /// Schwärzung, zu der sie gehört
        var mark: CGRect
        /// Lage auf dem Bildschirm (auf ganze Pixel nach außen gerundet)
        var area: CGRect
        var image: CGImage
    }

    static func patches(_ photo: AppShotPhoto, blurs: [CGRect]) -> [Patch] {
        let done = base(photo, blurs: blurs), b = photo.bounds
        guard b.width > 0, b.height > 0 else { return [] }
        let sx = CGFloat(done.width) / b.width, sy = CGFloat(done.height) / b.height
        return blurs.compactMap { r in
            let px = CGRect(x: (r.minX - b.minX) * sx, y: (r.minY - b.minY) * sy, width: r.width * sx, height: r.height * sy)
                .integral.intersection(CGRect(x: 0, y: 0, width: done.width, height: done.height))
            guard !px.isEmpty, let cut = done.cropping(to: px) else { return nil }
            return Patch(mark: r, area: CGRect(x: b.minX + px.minX / sx, y: b.minY + px.minY / sy, width: px.width / sx, height: px.height / sy), image: cut)
        }
    }

    /// Miniatur sofort abdecken, bis die richtig verpixelte fertig ist
    static func plated(_ small: CGImage?, bounds b: CGRect, blurs: [CGRect]) -> CGImage? {
        guard let small, !blurs.isEmpty else { return small }
        guard b.width > 0, b.height > 0,
              let c = CGContext(data: nil, width: small.width, height: small.height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let w = CGFloat(small.width), h = CGFloat(small.height), sx = w / b.width, sy = h / b.height
        c.draw(small, in: CGRect(x: 0, y: 0, width: w, height: h))
        c.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1))
        for r in blurs { c.fill(CGRect(x: (r.minX - b.minX) * sx, y: h - (r.maxY - b.minY) * sy, width: r.width * sx, height: r.height * sy).integral) }
        return c.makeImage()
    }

    /// Fertige Dateien eines Bildes: das Bild in voller Auflösung und, wenn es sich lohnt, die markierten Stellen vergrößert.
    static func files(number: Int, base: CGImage, bounds: CGRect, drawing: AppShotDrawing, mouse: CGPoint?, zoom: Bool) -> [File] {
        let trusted = trustedBounds(bounds, width: base.width, height: base.height)
        var marked = base
        if let trusted {
            if drawing.hasVisibleMarks { marked = drawing.renderMarks(onto: base, captureBounds: trusted) }
            else if drawing.isEmpty, let mouse { marked = AppShotComposer.cursorRing(on: base, bounds: trusted, at: mouse) }
        }
        let scale = trusted.map { CGFloat(base.width) / $0.width } ?? 1
        var out: [File] = []
        if let f = encode(AppShotComposer.numbered(marked, number: number, scale: scale), name: "Bild-\(number)") { out.append(f) }
        if zoom, let trusted, let strip = AppShotComposer.detailStrip(from: marked, focusRects: drawing.focusRects, captureBounds: trusted),
           let f = encode(AppShotComposer.numbered(strip, number: number, scale: scale, suffix: "Ausschnitte"), name: "Bild-\(number)-Ausschnitte") {
            out.append(f)
        }
        return out
    }

    static func encode(_ image: CGImage, name: String) -> File? {
        let rep = NSBitmapImageRep(cgImage: image)
        if let png = rep.representation(using: .png, properties: [:]), png.count <= maxImageBytes { return File(name: name + ".png", data: png) }
        for q in [0.92, 0.8, 0.65] {
            if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: q]), jpg.count <= maxImageBytes {
                return File(name: name + ".jpg", data: jpg)
            }
        }
        return nil
    }
}

/// Die Dateien eines App-Shots liegen in einem eigenen Ordner (0700/0600), die neuesten 20 App-Shots bleiben.
enum AppShotFolder {
    static let keep = 20
    static let packetName = "App-Shot-Kontext.md"

    private static let privateName = "captures-private"
    /// Je privatem Ordner. Fehlt der Eintrag, können noch Reste eines Absturzes darin liegen.
    private enum PrivateRoot { case ready, closed }
    /// Die Sperre hält auch während des Schreibens und Löschens: Aufräumen und Schreiben überlappen sich nie.
    private static let privateRoots = OSAllocatedUnfairLock<[String: PrivateRoot]>(initialState: [:])

    static func root(_ policy: AppShotDelivery.ClipboardPolicy, home: URL = SuperWisprHome.url) -> URL {
        home.appendingPathComponent("data", isDirectory: true)
            .appendingPathComponent(policy == .privateShot ? privateName : "captures", isDirectory: true)
    }

    /// Beim Start: nach einem Absturz liefe keine Frist mehr ab. Kam ein neuer App-Shot zuvor, hat er schon aufgeräumt.
    static func removePrivateLeftovers(home: URL = SuperWisprHome.url) {
        privateRoots.withLock { clearLeftovers(root(.privateShot, home: home), &$0) }
    }

    /// Beim Beenden: wartet auf die Datei, die gerade geschrieben wird, und löscht alles. Danach entsteht nichts Privates mehr.
    static func closePrivate(home: URL = SuperWisprHome.url) {
        let root = root(.privateShot, home: home)
        privateRoots.withLock {
            $0[root.path] = .closed
            try? FileManager.default.removeItem(at: root)
        }
    }

    static func remove(_ folder: URL) {
        privateRoots.withLock { _ in try? FileManager.default.removeItem(at: folder) }
    }

    private static func clearLeftovers(_ root: URL, _ roots: inout [String: PrivateRoot]) {
        guard roots[root.path] == nil else { return }
        roots[root.path] = .ready
        try? FileManager.default.removeItem(at: root)
    }

    static func create(in root: URL, date: Date = Date()) -> URL? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let url = root.appendingPathComponent("appshot-\(f.string(from: date))-\(String(format: "%04X", UInt16.random(in: 0...UInt16.max)))", isDirectory: true)
        return privateRoots.withLock { roots in
            if root.lastPathComponent == privateName {
                clearLeftovers(root, &roots)
                guard roots[root.path] != .closed else { return nil }
            }
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
                BackupExclusion.apply(to: root)
            } catch { return nil }
            T3Bridge.prune(dir: root, keep: keep)
            return url
        }
    }

    static func write(_ file: AppShotRender.File, to dir: URL) -> URL? {
        let url = dir.appendingPathComponent(file.name)
        // Ist der Ordner inzwischen gelöscht, scheitert das Schreiben, statt ihn neu anzulegen.
        return privateRoots.withLock { _ in AppShotComposer.writePrivately(file.data, to: url) } ? url : nil
    }
}
