import SwiftUI
import TellCore
import XCTest
@testable import SuperWispr

@MainActor
final class HistorySurfaceTests: XCTestCase {
    func testScrollEdgesFollowOnlyTheClippedContent() {
        func edges(_ y: CGFloat, _ height: CGFloat = 300) -> TellScrollEdges {
            .init(viewport: CGRect(x: 0, y: y, width: 400, height: 100), height: height)
        }
        XCTAssertEqual(edges(0, 80), .init())
        XCTAssertEqual(edges(-10).top, 0)
        XCTAssertEqual(edges(0).top, 0)
        XCTAssertEqual(edges(5).top, 5)
        XCTAssertEqual(edges(100).top, 18)
        XCTAssertEqual(edges(100).bottom, 18)
        XCTAssertEqual(edges(197).bottom, 3)
        XCTAssertEqual(edges(210).bottom, 0)
    }

    func testScrollMaskFadesAlphaOnlyWhereThereIsMoreContent() throws {
        func pixels(offset: CGFloat) throws -> NSBitmapImageRep {
            let edges = TellScrollEdges(viewport: CGRect(x: 0, y: offset, width: 10, height: 60), height: 120)
            let content = Color.red.frame(width: 10, height: 60).modifier(TellScrollFade(edges: edges))
            let renderer = ImageRenderer(content: content)
            return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        }
        let middle = try pixels(offset: 30)
        for y in [0, 4, 9, 13, 17, 25] {
            for row in [y, 59 - y] {
                let pixel = try XCTUnwrap(middle.colorAt(x: 5, y: row)?.usingColorSpace(.sRGB))
                XCTAssertEqual(pixel.alphaComponent, min(1, (CGFloat(y) + 0.5) / 18), accuracy: 0.04)
                XCTAssertEqual(pixel.redComponent, 1, accuracy: 0.02)
            }
        }
        XCTAssertEqual(try pixels(offset: 0).colorAt(x: 5, y: 0)?.alphaComponent, 1)
        XCTAssertEqual(try pixels(offset: 60).colorAt(x: 5, y: 59)?.alphaComponent, 1)
    }

    func testWaveformKeepsTheSameTimeBucketsOnReopen() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let levels = (0..<32).map { Int16($0 * 1000) }
        try WavWriter.write(samples: levels.flatMap { Array(repeating: $0, count: 4096) }, to: file)
        let first = try HistoryWaveform.peaks(url: file)
        XCTAssertEqual(first, levels.map { Float($0) / 32768 })
        XCTAssertEqual(try HistoryWaveform.peaks(url: file), first)
        try WavWriter.write(samples: [0], to: file)
        XCTAssertEqual(try HistoryWaveform.peaks(url: file), Array(repeating: 0, count: 32))
    }
}
