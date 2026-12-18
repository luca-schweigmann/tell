import SwiftUI
import XCTest
@testable import SuperWispr

/// „Fertig“-Pille: der Treffer-Apfel stand in Elfenbein (#F4EFE6) auf der weißen Glass-Pille und war kaum zu sehen.
/// Jetzt muss er hell und dunkel klar in Signal-Vermilion stehen, der Pfeil in der Schriftfarbe.
final class DoneAppleContrastTests: XCTestCase {
    private struct Counts { var vermilion = 0; var ivory = 0; var ink = 0 }

    @MainActor
    private func counts(_ scheme: ColorScheme) throws -> Counts {
        let view = HUDPill(phase: .done(ms: 80), levels: HUDRenderer.sampleLevels(), vibrancy: false)
            .environment(\.pillClock, 2)
            .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 4
        let image = try XCTUnwrap(renderer.cgImage)
        let w = image.width, h = image.height
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        var c = Counts()
        for i in 0..<(w * h) {
            let r = Int(px[i * 4]), g = Int(px[i * 4 + 1]), b = Int(px[i * 4 + 2]), a = Int(px[i * 4 + 3])
            guard a > 200 else { continue }
            if r > 190 && g < 110 && b < 90 { c.vermilion += 1 }
            if r > 235 && g > 230 && b > 215 && r - b > 10 { c.ivory += 1 }
            if scheme == .light ? (r + g + b < 200) : (r + g + b > 690) { c.ink += 1 }
        }
        return c
    }

    @MainActor
    func testDoneAppleIsSignalVermilionInLightAndDark() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Liquid Glass requires macOS 26") }
        XCTAssertTrue(HUDPill(phase: .done(ms: 80), levels: []).usesStandardDictation)
        for scheme in [ColorScheme.light, .dark] {
            let c = try counts(scheme)
            // 18-pt-Apfel bei Skala 4: deutlich über 400 Vermilion-Pixel, kein Elfenbein-Apfel mehr
            XCTAssertGreaterThan(c.vermilion, 400, "\(scheme): Apfel nicht in Signal-Vermilion")
            XCTAssertGreaterThan(c.ink, 40, "\(scheme): Pfeil ohne Kontrast zur Pille")
            if scheme == .light { XCTAssertLessThan(c.ivory, 200, "Elfenbein-Apfel auf heller Pille (vorher ~1800 px)") }
        }
    }
}
