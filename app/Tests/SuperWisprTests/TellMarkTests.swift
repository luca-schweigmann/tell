import CoreGraphics
import XCTest
@testable import SuperWispr

final class TellMarkTests: XCTestCase {
    func testArrowHeadIsSolidThroughTwentyPointsAtEveryScale() {
        for size in [14, 16, 18, 20, 21, 24, 32] {
            let unit = CGFloat(size) / 18
            let insideCut = CGPoint(x: 28.5 * CGFloat(size) / 32, y: 2.95 * CGFloat(size) / 32)
            XCTAssertTrue(TellMark.window(unit: unit).contains(insideCut))
            XCTAssertEqual(TellMark.arrow(unit: unit).contains(insideCut, using: .evenOdd), size <= 20, "size \(size)")
        }
    }

    func testGlintIsTransparentInMonoAndIvoryInRed() throws {
        for n in [16, 32] {
            for mono in [true, false] {
                let c = try XCTUnwrap(CGContext(data: nil, width: 320, height: 320, bitsPerComponent: 8,
                    bytesPerRow: 1280, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                c.scaleBy(x: 320 / CGFloat(n), y: 320 / CGFloat(n))
                let ink = CGColor(gray: 0, alpha: 1)
                TellMark.draw(in: c, unit: CGFloat(n) / 18, ink: ink, apple: mono ? ink : TellMark.red)
                let bytes = try XCTUnwrap(c.data).assumingMemoryBound(to: UInt8.self)
                let start = (319 - 125) * 1280 + 96 * 4
                XCTAssertEqual(Array(UnsafeBufferPointer(start: bytes + start, count: 4)),
                               mono ? [0, 0, 0, 0] : [244, 239, 230, 255])
            }
        }
    }
}
