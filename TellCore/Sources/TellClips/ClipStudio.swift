import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
import Foundation

// MARK: - Studio-Finish beim Export
//
// Optionaler Look für `share.mp4` und Einzelbilder: der Clip sitzt mit runden Ecken, weichem Schatten und ruhigem Rand
// auf einer Fläche, darüber ein Halo, der der geglätteten Mausbahn folgt, und ein Ring bei jedem Klick.
// `.original` bleibt exakt der bisherige Export (Parität). Alles in CoreImage/CoreGraphics, ohne Abhängigkeiten,
// jedes Bild ist eine reine Funktion der Quellzeit t: Export, Einzelbild und Tests sehen dasselbe.

/// Look beim Teilen. Das Original (`clip.mp4`) bleibt immer unverändert.
public enum ClipStudioStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case original
    /// dunkle Fläche (`#1B1D24` → `#0B0C10`, wie die Pille), feine helle Kante
    case obsidian
    /// warme helle Fläche (Elfenbein `#F4EFE6` → `#DCD2C3`), feine dunkle Kante
    case warmStone

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .original: "Original"
        case .obsidian: "Obsidian"
        case .warmStone: "Warmer Stein"
        }
    }

    public var isStudio: Bool { self != .original }

    struct Palette {
        var top: CIColor
        var bottom: CIColor
        var shadow: CIColor
        var rim: CIColor
    }

    static func rgb(_ hex: Int, _ alpha: CGFloat = 1) -> CIColor {
        CIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    var palette: Palette? {
        switch self {
        case .original: nil
        case .obsidian: Palette(top: Self.rgb(0x1B1D24), bottom: Self.rgb(0x0B0C10), shadow: CIColor(red: 0, green: 0, blue: 0, alpha: 0.62),
                                rim: CIColor(red: 1, green: 1, blue: 1, alpha: 0.10))
        case .warmStone: Palette(top: Self.rgb(0xF4EFE6), bottom: Self.rgb(0xDCD2C3), shadow: Self.rgb(0x2B2117, 0.30),
                                 rim: CIColor(red: 0, green: 0, blue: 0, alpha: 0.08))
        }
    }
}

/// Geometrie des Studio-Looks auf einer Fläche der Größe `canvas` (Pixel, Ursprung oben links).
/// Ganze Pixel für eine gestochen scharfe Kante, Rand und Radius wachsen mit der Ausgabegröße.
public struct ClipStudioLayout: Sendable, Equatable {
    /// Rand rundherum, Anteil der kurzen Seite
    public static let paddingFraction: CGFloat = 0.065
    /// Eckradius, Anteil der Bildbreite
    public static let radiusFraction: CGFloat = 0.016
    public static let shadowBlurFraction: CGFloat = 0.028
    public static let shadowOffsetFraction: CGFloat = 0.014

    public let canvas: CGSize
    /// Platz des Videobilds (oben links)
    public let frame: CGRect
    public let cornerRadius: CGFloat
    public let shadowBlur: CGFloat
    public let shadowOffset: CGFloat

    public init(canvas: CGSize, content: CGSize? = nil) {
        self.canvas = canvas
        let short = min(canvas.width, canvas.height)
        let pad = (short * Self.paddingFraction).rounded()
        let box = CGRect(origin: .zero, size: canvas).insetBy(dx: pad, dy: pad)
        let fit = ClipGeometry.aspectFit(content ?? canvas, into: box)
        frame = CGRect(x: fit.minX.rounded(), y: fit.minY.rounded(), width: fit.width.rounded(), height: fit.height.rounded())
        cornerRadius = max(4, (frame.width * Self.radiusFraction).rounded())
        shadowBlur = short * Self.shadowBlurFraction
        shadowOffset = short * Self.shadowOffsetFraction
    }

    /// Normierter Punkt im Videobild (0…1, oben links) → Pixel auf der Fläche (oben links)
    public func canvasPoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: frame.minX + p.x * frame.width, y: frame.minY + p.y * frame.height)
    }
}

/// Ring bei jedem Klick: wächst mit Ease-out, blendet aus. Reine Funktion der Zeit.
public enum ClipClickRipple {
    public static let duration: Double = 0.55
    /// Radien als Anteil der Bildhöhe (bei 720 p: 7 px → 40 px)
    public static let startRadius: CGFloat = 0.01
    public static let endRadius: CGFloat = 0.055

    public struct State: Sendable, Equatable {
        /// normiert auf die Aufnahmefläche (oben links)
        public var center: CGPoint
        /// Anteil der Bildhöhe
        public var radius: CGFloat
        public var opacity: CGFloat
    }

    /// Sichtbare Ringe zur Zeit t (Quellzeit). Klicks außerhalb der Aufnahmefläche zeigen nichts.
    public static func states(at t: Double, clicks: [ClickEvent]) -> [State] {
        clicks.compactMap { c in
            let age = t - c.time
            guard c.isInsideCanvas, age >= 0, age < duration else { return nil }
            let p = age / duration
            let grow = 1 - pow(1 - p, 3)
            return State(center: c.point, radius: startRadius + (endRadius - startRadius) * CGFloat(grow),
                         opacity: CGFloat(pow(1 - p, 1.6)))
        }
    }
}

/// Geglättete Mausbahn für den Export: dieselbe kritisch gedämpfte Feder wie live (`ClipSmoothCursor`), auf einem festen
/// 120-Hz-Raster vorab gerechnet. Weil der Export die Zukunft kennt, wird um die Nachlaufzeit der Feder (2/ω) vorgegriffen:
/// bei gleichmäßiger Bewegung sitzt der Halo genau auf dem echten Zeiger, Zittern und Sprünge sind trotzdem weg.
public struct ClipCursorPath: Sendable, Equatable {
    public static let rate: Double = 120
    public static var lead: Double { 2 / ClipSmoothCursor.omega }

    let points: [CGPoint]
    let raw: [CursorSample]

    /// Obergrenze der Bahn (4 h): beschädigte Dauer oder Zeitstempel (NaN, ∞, 1e12) ergeben nie einen Integer-Trap oder
    /// ein Riesen-Array (4 h × 120 Hz ≈ 1,7 Mio. Punkte)
    public static let maxDuration: Double = 4 * 3600

    /// Endliche, nicht negative Sekunde, höchstens `maxDuration`; alles andere wird 0
    static func clampedTime(_ t: Double) -> Double { t.isFinite ? min(max(0, t), maxDuration) : 0 }

    public init?(_ cursor: [CursorSample], duration: Double) {
        let samples = cursor.filter { $0.time.isFinite && $0.time <= Self.maxDuration && $0.point.x.isFinite && $0.point.y.isFinite }
            .sorted { $0.time < $1.time }
        guard !samples.isEmpty else { return nil }
        let end = max(Self.clampedTime(duration), Self.clampedTime(samples.last?.time ?? 0)) + Self.lead
        let n = max(2, Int((end * Self.rate).rounded(.up)) + 1)
        let times = (0..<n).map { Double($0) / Self.rate }
        points = ClipSmoothCursor.smoothed(samples, at: times)
        raw = samples
    }

    /// Geglätteter Punkt (normiert) zur Quellzeit t
    public func point(at t: Double) -> CGPoint {
        let x = Self.clampedTime(t + Self.lead) * Self.rate
        let i = min(points.count - 1, Int(x.rounded(.down)))
        let j = min(points.count - 1, i + 1)
        let k = CGFloat(x - Double(i))
        let a = points[i], b = points[j]
        return CGPoint(x: a.x + (b.x - a.x) * min(1, k), y: a.y + (b.y - a.y) * min(1, k))
    }

    /// Zeiger zur Zeit t auf der Aufnahmefläche? (letzte echte Probe ≤ t; vor der ersten Probe: nein)
    public func isInside(at t: Double) -> Bool {
        guard let last = raw.last(where: { $0.time <= t }) else { return false }
        return (0...1).contains(last.point.x) && (0...1).contains(last.point.y)
    }
}

/// Setzt einen Videoframe in den Studio-Look: optional Export-Zoom, dann Cursor-Halo und Klick-Ringe (nach dem Zoom,
/// damit sie konstant groß bleiben), dann runde Ecken, Schatten und Fläche. Nicht threadsicher (eine Export-Schleife).
public final class ClipStudioRenderer {
    /// Halo-Radius als Anteil der Bildhöhe (bei 720 p rund 19 px)
    public static let haloRadius: CGFloat = 0.026

    public let style: ClipStudioStyle
    public let canvas: CGSize
    public let layout: ClipStudioLayout
    public let context: CIContext
    let clicks: [ClickEvent]
    let cursor: ClipCursorPath?
    let zoom: ClipAutoZoomPlan?
    let camera: ClipCameraTrack?
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private var backdropCache: CIImage?

    public init(style: ClipStudioStyle, width: Int, height: Int, clicks: [ClickEvent] = [], cursor: [CursorSample] = [],
                duration: Double, zoom: ClipAutoZoomPlan? = nil, camera: ClipCameraTrack? = nil, context: CIContext? = nil) {
        self.style = style
        canvas = CGSize(width: width, height: height)
        layout = ClipStudioLayout(canvas: canvas)
        self.clicks = clicks
        self.cursor = ClipCursorPath(cursor, duration: duration)
        self.zoom = zoom?.isEmpty == false ? zoom : nil
        self.camera = camera
        self.context = context ?? CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
                                                      .cacheIntermediates: false, .name: "tell.clip.studio"])
    }

    var full: CGRect { CGRect(origin: .zero, size: canvas) }

    /// CoreImage hat den Ursprung unten links
    func ciRect(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: canvas.height - r.maxY, width: r.width, height: r.height) }

    /// Ausgabebild zur Quellzeit t (Zeitachse von `clip.mp4`, vor dem Trim)
    public func compose(_ source: CIImage, at t: Double) -> CIImage {
        var content = fitted(source)
        var crop: CGRect?
        if let zoom {
            let r = zoom.cropRect(at: t, canvas: canvas)
            if r != full, r.width > 1, r.height > 1 {
                crop = r
                content = Self.zoom(content, crop: ciRect(r), canvas: canvas)
            }
        }
        guard let palette = style.palette else { return content.cropped(to: full) }
        if let overlay = overlays(at: t, crop: crop) { content = overlay.composited(over: content) }
        return frame(content.cropped(to: full), palette: palette)
    }

    public func render(_ buffer: CVPixelBuffer, at t: Double, into out: CVPixelBuffer) {
        context.render(compose(CIImage(cvPixelBuffer: buffer), at: t), to: out, bounds: full, colorSpace: colorSpace)
    }

    public func cgImage(_ source: CIImage, at t: Double) -> CGImage? {
        context.createCGImage(compose(source, at: t), from: full, format: .RGBA8, colorSpace: colorSpace)
    }

    /// Quelle füllt die Fläche (gleiches Seitenverhältnis wie die Aufnahme; sonst eingepasst), Ursprung auf 0
    private func fitted(_ img: CIImage) -> CIImage {
        let e = img.extent
        if e.origin == .zero, e.size == canvas { return img }
        let fit = ClipGeometry.aspectFit(e.size, into: full)
        let k = fit.width / max(1, e.width)
        return img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: k, y: k))
            .transformed(by: CGAffineTransform(translationX: fit.minX, y: fit.minY))
    }

    static func zoom(_ image: CIImage, crop r: CGRect, canvas: CGSize) -> CIImage {
        let k = canvas.width / r.width
        return image.cropped(to: r)
            .transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
            .transformed(by: CGAffineTransform(scaleX: k, y: k))
            .clampedToExtent()
            .cropped(to: CGRect(origin: .zero, size: canvas))
    }

    /// Normierter Punkt der Aufnahme → CoreImage-Pixel im (ggf. gezoomten) Bild
    func contentPoint(_ p: CGPoint, crop: CGRect?) -> CGPoint {
        var x = p.x * canvas.width, y = p.y * canvas.height
        if let crop {
            x = (x - crop.minX) * canvas.width / crop.width
            y = (y - crop.minY) * canvas.height / crop.height
        }
        return CGPoint(x: x, y: canvas.height - y)
    }

    /// Kamera im Vollbild: keine Zeiger-Effekte über dem Gesicht
    func cameraCovers(at t: Double) -> Bool {
        guard let camera, camera.isVisible(at: t) else { return false }
        return camera.state(at: t, canvas: canvas).fullscreenAmount > 0.5
    }

    func overlays(at t: Double, crop: CGRect?) -> CIImage? {
        guard !cameraCovers(at: t) else { return nil }
        let unit = canvas.height
        let s = max(1, canvas.height / 720)
        var out: CIImage?
        func add(_ img: CIImage?) {
            guard let img else { return }
            out = out.map { img.composited(over: $0) } ?? img
        }
        if let cursor, cursor.isInside(at: t) {
            let c = contentPoint(cursor.point(at: t), crop: crop)
            add(spot(at: c, radius: Self.haloRadius * unit, pad: 4 * s) { ctx, p, r in Self.paintHalo(ctx, p, r, s) })
        }
        for ripple in ClipClickRipple.states(at: t, clicks: clicks) {
            let c = contentPoint(ripple.center, crop: crop)
            add(spot(at: c, radius: ripple.radius * unit, pad: 8 * s) { ctx, p, r in Self.paintRipple(ctx, p, r, ripple.opacity, s) })
        }
        return out
    }

    /// Kleine CG-Fläche um `center` (CoreImage-Pixel), statt jedes Bild ganz neu zu bemalen
    private func spot(at center: CGPoint, radius: CGFloat, pad: CGFloat, _ draw: (CGContext, CGPoint, CGFloat) -> Void) -> CIImage? {
        let side = Int((radius + pad).rounded(.up)) * 2 + 2
        guard side > 2, let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setShouldAntialias(true)
        let local = CGPoint(x: CGFloat(side) / 2, y: CGFloat(side) / 2)
        draw(ctx, local, radius)
        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: center.x - local.x, y: center.y - local.y))
    }

    /// Weicher Halo: helle Füllung, dunkler und heller Rand, damit er auf weißen wie auf dunklen Flächen lesbar ist
    static func paintHalo(_ ctx: CGContext, _ c: CGPoint, _ r: CGFloat, _ s: CGFloat) {
        let box = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
        ctx.fillEllipse(in: box)
        ctx.setStrokeColor(CGColor(srgbRed: 0.04, green: 0.05, blue: 0.06, alpha: 0.22))
        ctx.setLineWidth(2 * s)
        ctx.strokeEllipse(in: box.insetBy(dx: -s, dy: -s))
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.75))
        ctx.setLineWidth(1.2 * s)
        ctx.strokeEllipse(in: box)
    }

    /// Klick-Ring in den Schichten des Zeigestifts (Schein, weißer Rand, Vermilion-Kern), Deckkraft nach Alter
    static func paintRipple(_ ctx: CGContext, _ c: CGPoint, _ r: CGFloat, _ opacity: CGFloat, _ s: CGFloat) {
        let box = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        let layers: [(CGColor, CGFloat)] = [
            (CGColor(srgbRed: 0.98, green: 0.31, blue: 0.16, alpha: 0.22 * opacity), 8),
            (CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92 * opacity), 4.4),
            (CGColor(srgbRed: 0.98, green: 0.31, blue: 0.16, alpha: 0.98 * opacity), 2.6),
        ]
        for (color, width) in layers {
            ctx.setStrokeColor(color)
            ctx.setLineWidth(width * s)
            ctx.strokeEllipse(in: box)
        }
    }

    /// Fläche + Schatten (einmal je Renderer)
    private func backdrop(_ p: ClipStudioStyle.Palette) -> CIImage {
        if let backdropCache { return backdropCache }
        let g = CIFilter.linearGradient()
        g.point0 = CGPoint(x: 0, y: canvas.height)
        g.point1 = CGPoint(x: 0, y: 0)
        g.color0 = p.top
        g.color1 = p.bottom
        var bg = (g.outputImage ?? CIImage(color: p.bottom)).cropped(to: full)
        let shadow = CIFilter.roundedRectangleGenerator()
        shadow.extent = ciRect(layout.frame).offsetBy(dx: 0, dy: -layout.shadowOffset)
        shadow.radius = Float(layout.cornerRadius)
        shadow.color = p.shadow
        if let s = shadow.outputImage?.applyingGaussianBlur(sigma: Double(layout.shadowBlur)) {
            bg = s.composited(over: bg).cropped(to: full)
        }
        backdropCache = bg
        return bg
    }

    private func frame(_ content: CIImage, palette: ClipStudioStyle.Palette) -> CIImage {
        let dest = ciRect(layout.frame)
        // Rand vor dem Verkleinern fortsetzen: sonst mischt der Filter an der Kante Transparenz ein (heller/dunkler Saum)
        let placed = content.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: dest.width / canvas.width, y: dest.height / canvas.height), highQualityDownsample: true)
            .transformed(by: CGAffineTransform(translationX: dest.minX, y: dest.minY))
            .cropped(to: dest)
        let mask = CIFilter.roundedRectangleGenerator()
        mask.extent = dest
        mask.radius = Float(layout.cornerRadius)
        mask.color = .white
        let blend = CIFilter.blendWithMask()
        blend.inputImage = placed
        blend.backgroundImage = backdrop(palette)
        blend.maskImage = mask.outputImage
        var out = blend.outputImage ?? placed.composited(over: backdrop(palette))
        let rim = CIFilter.roundedRectangleStrokeGenerator()
        rim.extent = dest.insetBy(dx: 0.5, dy: 0.5)
        rim.radius = Float(max(0, layout.cornerRadius - 0.5))
        rim.width = Float(max(1, canvas.height / 720))
        rim.color = palette.rim
        if let r = rim.outputImage { out = r.composited(over: out) }
        return out.cropped(to: full)
    }
}
