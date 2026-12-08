import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
import Foundation
import Metal

/// Setzt ein Ausgabebild zusammen: Bildschirm (Letterbox), eingebrannte Markierungen, optional Export-Zoom,
/// darüber die Kamera als Bubble oder Vollbild. CoreImage auf einem Metal-`CIContext` (GPU), gerendert direkt in
/// IOSurface-Pixelbuffer des Writers. Nicht threadsicher: gehört der seriellen Queue einer Aufnahme.
public final class ClipCompositor {
    public let width: Int
    public let height: Int
    public let context: CIContext
    public let usesMetal: Bool
    /// Pixel der Ausgabe pro Bildschirmpunkt (Strichstärke wie live)
    public var pointScale: CGFloat
    public var mirrorCamera = true

    /// Obsidian hinter Letterbox und Nur-Kamera (#0B0C10)
    public static var background: CIColor { CIColor(red: 0x0B / 255, green: 0x0C / 255, blue: 0x10 / 255) }

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private var overlayCache: (marks: [ClipMark], image: CIImage)?

    public var canvas: CGSize { CGSize(width: width, height: height) }

    public init(width: Int, height: Int, pointScale: CGFloat = 2) {
        self.width = width
        self.height = height
        self.pointScale = pointScale
        let options: [CIContextOption: Any] = [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
                                               .cacheIntermediates: false, .name: "tell.clip.compositor"]
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: options)
            usesMetal = true
        } else {
            context = CIContext(options: options)
            usesMetal = false
        }
    }

    public struct Frame {
        public var screen: CVPixelBuffer?
        public var camera: CVPixelBuffer?
        public var cameraState: CameraRenderState?
        public var marks: [ClipMark]
        /// Export-Zoom: Ausschnitt (Pixel, oben links), der auf die volle Fläche vergrößert wird. Kamera zoomt nicht mit.
        public var crop: CGRect?
        public init(screen: CVPixelBuffer? = nil, camera: CVPixelBuffer? = nil, cameraState: CameraRenderState? = nil,
                    marks: [ClipMark] = [], crop: CGRect? = nil) {
            self.screen = screen
            self.camera = camera
            self.cameraState = cameraState
            self.marks = marks
            self.crop = crop
        }
    }

    /// CoreImage hat den Ursprung unten links
    func ciRect(_ topLeft: CGRect) -> CGRect {
        CGRect(x: topLeft.minX, y: CGFloat(height) - topLeft.maxY, width: topLeft.width, height: topLeft.height)
    }

    public func compose(_ f: Frame) -> CIImage {
        let full = CGRect(origin: .zero, size: canvas)
        var content = CIImage(color: Self.background).cropped(to: full)
        if let screen = f.screen {
            let img = CIImage(cvPixelBuffer: screen)
            let fit = ClipGeometry.aspectFit(img.extent.size, into: full)
            let k = fit.width / max(1, img.extent.width)
            let placed = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
                .transformed(by: CGAffineTransform(translationX: fit.minX - img.extent.minX * k, y: fit.minY - img.extent.minY * k))
            content = placed.composited(over: content)
        }
        if let overlay = overlay(for: f.marks) { content = overlay.composited(over: content) }
        if let crop = f.crop, crop.width > 1, crop.height > 1, crop != full {
            content = zoom(content, crop: crop)
        }
        if let camera = f.camera, let state = f.cameraState {
            content = cameraLayer(camera, state).composited(over: content)
        }
        return content.cropped(to: full)
    }

    /// Ausschnitt auf die volle Fläche (Lanczos-artig weich über CoreImage-Sampling)
    public func zoom(_ image: CIImage, crop: CGRect) -> CIImage {
        let r = ciRect(crop)
        let k = CGFloat(width) / r.width
        return image.cropped(to: r)
            .transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
            .transformed(by: CGAffineTransform(scaleX: k, y: k))
            .clampedToExtent()
            .cropped(to: CGRect(origin: .zero, size: canvas))
    }

    private func overlay(for marks: [ClipMark]) -> CIImage? {
        guard !marks.isEmpty else { return nil }
        if let cache = overlayCache, cache.marks == marks { return cache.image }
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ClipMarkPainter.paint(marks, in: ctx, size: canvas, pointScale: pointScale)
        guard let cg = ctx.makeImage() else { return nil }
        let image = CIImage(cgImage: cg)
        overlayCache = (marks, image)
        return image
    }

    private func cameraLayer(_ buffer: CVPixelBuffer, _ state: CameraRenderState) -> CIImage {
        let dest = ciRect(state.frame.integral)
        var cam = CIImage(cvPixelBuffer: buffer)
        if mirrorCamera {
            cam = cam.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -cam.extent.width, y: 0))
        }
        let fill = ClipGeometry.aspectFill(cam.extent.size, into: dest)
        let k = fill.width / max(1, cam.extent.width)
        let placed = cam.transformed(by: CGAffineTransform(scaleX: k, y: k))
            .transformed(by: CGAffineTransform(translationX: fill.minX - cam.extent.minX * k, y: fill.minY - cam.extent.minY * k))
            .cropped(to: dest)
        let radius = min(state.cornerRadius, min(dest.width, dest.height) / 2)
        let maskGen = CIFilter.roundedRectangleGenerator()
        maskGen.extent = dest
        maskGen.radius = Float(radius)
        maskGen.color = .white
        guard let mask = maskGen.outputImage else { return placed }
        let blend = CIFilter.blendWithMask()
        blend.inputImage = placed
        blend.backgroundImage = CIImage.empty()
        blend.maskImage = mask
        var layer = blend.outputImage ?? placed
        let bubble = 1 - min(1, max(0, state.fullscreenAmount))
        if bubble > 0.01 {
            // feiner heller Rand + weicher Schatten: hebt die Bubble von hellen und dunklen Oberflächen ab
            let rim = CIFilter.roundedRectangleStrokeGenerator()
            rim.extent = dest.insetBy(dx: 0.5, dy: 0.5)
            rim.radius = Float(max(0, radius - 0.5))
            rim.width = Float(max(1.5, 1.25 * pointScale))
            rim.color = CIColor(red: 1, green: 1, blue: 1, alpha: 0.85 * bubble)
            if let r = rim.outputImage { layer = r.composited(over: layer) }
            let shadowGen = CIFilter.roundedRectangleGenerator()
            shadowGen.extent = dest.offsetBy(dx: 0, dy: -4 * pointScale)
            shadowGen.radius = Float(radius)
            shadowGen.color = CIColor(red: 0, green: 0, blue: 0, alpha: 0.38 * bubble)
            if let s = shadowGen.outputImage?.applyingGaussianBlur(sigma: Double(9 * pointScale)) {
                layer = layer.composited(over: s)
            }
        }
        return layer
    }

    /// Ausgabebild in einen (IOSurface-)Pixelbuffer rendern
    public func render(_ f: Frame, into buffer: CVPixelBuffer) {
        context.render(compose(f), to: buffer, bounds: CGRect(origin: .zero, size: canvas), colorSpace: colorSpace)
    }

    /// Vorschaubild (z. B. 480 px breit) für Verlauf und Paket
    public func thumbnail(_ f: Frame, maxWidth: CGFloat = 640) -> CGImage? {
        let image = compose(f)
        let k = min(1, maxWidth / CGFloat(width))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
        return context.createCGImage(scaled, from: scaled.extent.integral, format: .RGBA8, colorSpace: colorSpace)
    }
}
