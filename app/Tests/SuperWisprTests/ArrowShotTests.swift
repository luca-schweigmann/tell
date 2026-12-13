import AppKit
import Metal
import QuartzCore
import XCTest
@testable import SuperWispr

/// Pfeil ins Textfeld: endet genau auf der Schreibmarke, glaubt keine unsinnigen Positionen.
/// Mit `TELL_ARROW_FRAMES=<Ordner>` schreibt `testRenderFrames` die Einzelbilder der echten Ebenen (transparent, 2×).
@MainActor
final class ArrowShotTests: XCTestCase {
    func testLandsExactlyOnCaretFromEveryDirection() {
        let caret = CGRect(x: 500, y: 400, width: 0, height: 22)
        for start in [CGPoint(x: 700, y: 60), CGPoint(x: 100, y: 60), CGPoint(x: 500, y: 900), CGPoint(x: 1800, y: 410)] {
            let flight = ArrowFlight(from: start, caret: caret)
            let box = flight.outline(flight.rest).boundingBox
            XCTAssertEqual(box.midX, 500, accuracy: 0.5); XCTAssertEqual(box.midY, 411, accuracy: 0.5)
            XCTAssertEqual(box.height, 22, accuracy: 0.5); XCTAssertLessThan(box.width, 3)
            // Pfad-Animation braucht in jedem Bild gleich viele Punkte
            XCTAssertEqual(Set((0...78).map { flight.pose(at: Double($0) / 120).profile.count }).count, 1)
        }
    }

    func testRejectsImplausibleCarets() {
        let field = CGRect(x: 100, y: 100, width: 400, height: 200)
        XCTAssertNotNil(CaretLocator.plausible(caret: CGRect(x: 120, y: 110, width: 0, height: 18), field: field))
        XCTAssertNil(CaretLocator.plausible(caret: .zero, field: nil))
        XCTAssertNil(CaretLocator.plausible(caret: CGRect(x: 900, y: 110, width: 0, height: 18), field: field))
        XCTAssertNil(CaretLocator.plausible(caret: CGRect(x: 120, y: 110, width: 0, height: 600), field: field))
        XCTAssertNil(CaretLocator.fallback(field: field, isEmpty: false))
    }

    func testRenderFrames() throws {
        guard let out = ProcessInfo.processInfo.environment["TELL_ARROW_FRAMES"] else { throw XCTSkip("nur für die Bildprüfung") }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), scale: CGFloat = 2
        let size = CGSize(width: 600, height: 600)
        let root = CALayer(); root.frame = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
        let canvas = CALayer(); canvas.anchorPoint = .zero; canvas.bounds = CGRect(origin: .zero, size: size)
        canvas.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale)); root.addSublayer(canvas)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(size.width * scale), height: Int(size.height * scale), mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: d)), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = CARenderer(mtlTexture: texture, options: [kCARendererMetalCommandQueue: queue])
        renderer.layer = root; renderer.bounds = root.bounds
        // Szene: Pille unten (343, 56), Schreibmarke (118, 387), Text bis +324
        let caret = CGRect(x: 118, y: 372.5, width: 0, height: 29), begin: TimeInterval = 100, text: TimeInterval = 0.40
        let mark = ArrowShot.compose(in: canvas, from: CGPoint(x: 343, y: 61), to: caret, at: begin)
        ArrowShot.sweep(mark, in: canvas, caret: caret, by: 324, at: begin + text)
        CATransaction.flush()
        for i in 0..<480 {
            let t = Double(i) / 480
            let pass = MTLRenderPassDescriptor(); pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            let clear = try XCTUnwrap(queue.makeCommandBuffer()); clear.makeRenderCommandEncoder(descriptor: pass)?.endEncoding(); clear.commit(); await_(clear)
            renderer.beginFrame(atTime: begin + t, timeStamp: nil); renderer.addUpdate(renderer.bounds); renderer.render(); renderer.endFrame()
            // Metal-Textur steht auf dem Kopf: Zeilen unten umdrehen
            let sync = try XCTUnwrap(queue.makeCommandBuffer()); sync.commit(); await_(sync)
            var bytes = [UInt8](repeating: 0, count: d.width * d.height * 4)
            for y in 0..<d.height {
                bytes.withUnsafeMutableBytes { texture.getBytes($0.baseAddress! + (d.height - 1 - y) * d.width * 4, bytesPerRow: d.width * 4, from: MTLRegionMake2D(0, y, d.width, 1), mipmapLevel: 0) }
            }
            let ctx = CGContext(data: &bytes, width: d.width, height: d.height, bitsPerComponent: 8, bytesPerRow: d.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            let png = try XCTUnwrap(ctx?.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) })
            try png.write(to: URL(fileURLWithPath: out).appendingPathComponent(String(format: "%04d.png", i)))
        }
    }

    private func await_(_ buffer: MTLCommandBuffer) { buffer.waitUntilCompleted() }
}
