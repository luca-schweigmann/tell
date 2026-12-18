import UIKit
import XCTest
@testable import Tell

/// The voice is the landing page's floating glass apple: its exact rib geometry, a breathing
/// rest, ribs that swell with the voice, a tight pose for the arrow, and a still apple for
/// Reduce Motion. The atlas ships in the app only, never in the keyboard extension.
@MainActor
final class TellGlassAppleTests: XCTestCase {
    func testRibsFollowTheLandingPageGeometry() {
        let yaw = 0.228
        for j in 0..<17 {
            let i = Double(j - 8), u = abs(i) / 8
            let top = 0.79 - 0.29 * exp(-pow(u / 0.35, 2)) - 0.44 * pow(u, 5)
            let bottom = -0.76 + 0.145 * exp(-pow(u / 0.32, 2)) + 0.65 * pow(u, 4)
            let projection = hypot(0.047 * cos(yaw), 0.52 * sqrt(max(0.01, 1 - 0.91 * u * u)) * sin(yaw))
            let rib = TellGlassApple.rib(j)
            XCTAssertEqual(rib.cell, j)
            XCTAssertEqual(rib.x, i * 0.108 * cos(yaw), accuracy: 1e-12)
            XCTAssertEqual(rib.y, -(top + bottom) * 0.5, accuracy: 1e-12)
            XCTAssertEqual(rib.rx, projection, accuracy: 1e-12)
            XCTAssertEqual(rib.ry, (top - bottom) * 0.5, accuracy: 1e-12)
        }
        // The centre rib is the tallest; the apple is symmetric about it.
        XCTAssertEqual(TellGlassApple.rib(0).x, -TellGlassApple.rib(16).x, accuracy: 1e-12)
        XCTAssertGreaterThan(TellGlassApple.rib(8).ry, TellGlassApple.rib(0).ry)
        XCTAssertEqual(TellGlassApple.stem, .init(cell: 17, cells: 2, x: -0.056, y: -0.74, rx: 0.081, ry: 0.31))
        XCTAssertEqual(TellGlassApple.leaf, .init(cell: 19, cells: 2, x: 0.148, y: -0.90, rx: 0.22, ry: 0.158))
    }

    func testStillAppleIsTheExactRestPose() {
        let still = TellGlassApple.pose(seconds: 12.3, moving: false)
        XCTAssertEqual(still.lenses.count, 19)
        XCTAssertEqual(still.lenses[0], TellGlassApple.stem)
        XCTAssertEqual(still.lenses[1], TellGlassApple.leaf)
        XCTAssertEqual(Array(still.lenses.dropFirst(2)), (0..<17).map { TellGlassApple.rib($0) })
        XCTAssertEqual(still.pitch, 0.165, accuracy: 1e-12)
        XCTAssertEqual(still.lift, 0)
        XCTAssertEqual(still.shadow, 1)
    }

    func testRestingAppleFloatsAndBreathesRibByRib() {
        let poses = stride(from: 0.0, through: 4.4, by: 0.1).map { TellGlassApple.pose(seconds: $0) }
        let lifts = poses.map(\.lift)
        XCTAssertGreaterThan(lifts.max()! - lifts.min()!, 1.8, "floats up and down by a full hover")
        XCTAssertNotEqual(poses[0].pitch, poses[10].pitch, "the tilt breathes")
        // Neighbouring ribs breathe out of phase: a wave runs through the glass.
        let a = poses[5].lenses[2 + 7].ry / TellGlassApple.rib(7).ry
        let b = poses[5].lenses[2 + 8].ry / TellGlassApple.rib(8).ry
        XCTAssertNotEqual(a, b, accuracy: 1e-4)
        for pose in poses {
            for (j, lens) in pose.lenses.dropFirst(2).enumerated() {
                let ratio = lens.ry / TellGlassApple.rib(j).ry
                XCTAssertLessThanOrEqual(abs(ratio - 1), TellGlassApple.swell + 1e-9, "only a gentle swell at rest")
            }
        }
    }

    func testRibsSwellWithTheVoiceAndTightenForTheArrow() {
        let rest = TellGlassApple.pose(seconds: 0, moving: false)
        let normal = TellGlassApple.pose(seconds: 0, levels: Array(repeating: 0.45, count: 17), moving: false)
        let loud = TellGlassApple.pose(seconds: 0, levels: Array(repeating: 1, count: 17), moving: false)
        let centre = 2 + 8
        XCTAssertGreaterThan(normal.lenses[centre].ry, rest.lenses[centre].ry)
        XCTAssertGreaterThan(loud.lenses[centre].ry, normal.lenses[centre].ry)
        XCTAssertLessThanOrEqual(loud.lenses[centre].ry / rest.lenses[centre].ry, 1 + TellGlassApple.voiceSwell + 1e-9,
                                 "even a shout stays a glass apple")
        // Only the speaking ribs move.
        var one = Array(repeating: 0.0, count: 17)
        one[3] = 1
        let single = TellGlassApple.pose(seconds: 0, levels: one, moving: false)
        XCTAssertGreaterThan(single.lenses[2 + 3].ry, rest.lenses[2 + 3].ry)
        XCTAssertEqual(single.lenses[2 + 12].ry, rest.lenses[2 + 12].ry, accuracy: 1e-12)

        let tight = TellGlassApple.pose(seconds: 0, tension: 1, moving: false)
        XCTAssertLessThan(abs(tight.lenses.last!.x), abs(rest.lenses.last!.x) * 0.7)
    }

    func testVoiceLevelIsZeroInSilenceAndTravelsOutFromTheCentre() {
        XCTAssertEqual(TellVoiceSilk.level(nil, at: 0), 0)
        XCTAssertEqual(TellVoiceSilk.level(-90, at: 0), 0, accuracy: 0.001)
        let talk = TellVoiceSilk.level(-20, at: 0)
        XCTAssertGreaterThan(talk, 0.3)
        XCTAssertLessThan(talk, 0.7)
        XCTAssertGreaterThan(TellVoiceSilk.level(-3, at: 0), 0.9)

        let voice = TellGlassVoice()
        XCTAssertEqual(voice.levels(at: 0, target: 0), [], "no voice, no work")
        var levels: [Double] = []
        for frame in 1...6 { levels = voice.levels(at: Double(frame) / 60, target: 1) }
        XCTAssertEqual(levels.count, 17)
        XCTAssertGreaterThan(levels[8], levels[0], "the centre answers first")
        XCTAssertEqual(levels[4], levels[12], accuracy: 1e-12)
        XCTAssertLessThan(levels[8], 1, "attack, not a jump")
    }

    func testAtlasShipsInTheAppOnlyWithRealAlpha() throws {
        let lenses = TellGlassAtlas.lenses
        XCTAssertEqual(Set(lenses.keys), Set(Array(0..<17) + [17, 19]))
        let atlas = try XCTUnwrap(UIImage(named: "TellGlassAppleAtlas")?.cgImage)
        XCTAssertEqual(atlas.width, 3360)
        XCTAssertEqual(atlas.height, 800)
        XCTAssertTrue([.first, .last, .premultipliedFirst, .premultipliedLast].contains(atlas.alphaInfo), "real alpha")
        let keyboard = try XCTUnwrap(Bundle.main.builtInPlugInsURL?.appendingPathComponent("TellKeyboard.appex"))
        if let extensionBundle = Bundle(url: keyboard) {
            XCTAssertNil(UIImage(named: "TellGlassAppleAtlas", in: extensionBundle, compatibleWith: nil),
                         "the keyboard stays slim")
        }
    }

    /// The dictation bar shows a horizontal glass voice wave, never the apple: rib lenses only
    /// (no stem cell 17, no leaf cell 19), in one row, mirrored about the middle line.
    func testDictationWaveIsGlassBarsWithoutStemOrLeaf() {
        let rest = TellGlassWave.bars(seconds: 1.3)
        XCTAssertTrue((13...17).contains(rest.count))
        XCTAssertTrue(rest.allSatisfy { (0..<TellGlassApple.ribCount).contains($0.cell) })
        XCTAssertFalse(rest.contains { $0.cell == 17 || $0.cell == 19 })
        XCTAssertEqual(rest.map(\.x), rest.map(\.x).sorted(), "one row, left to right")
        XCTAssertEqual(rest.first!.x, -1, accuracy: 1e-12)
        XCTAssertEqual(rest.last!.x, 1, accuracy: 1e-12)
        XCTAssertTrue(rest.allSatisfy { $0.width < 0.6 }, "slim bars with air between")
        for t in stride(from: 0.0, through: 3, by: 0.1) {
            for bar in TellGlassWave.bars(seconds: t) {
                XCTAssertGreaterThanOrEqual(bar.height, 0.18 - 1e-9, "resting bars stay calm and low")
                XCTAssertLessThanOrEqual(bar.height, 0.28 + 1e-9)
            }
        }
        let still = TellGlassWave.bars(seconds: 9, moving: false)
        XCTAssertEqual(still, TellGlassWave.bars(seconds: 2, moving: false), "Reduce Motion: static bars")
        XCTAssertEqual(TellGlassWave.envelope(7), 1, accuracy: 1e-12)
        XCTAssertEqual(TellGlassWave.envelope(0), 0.35, accuracy: 1e-12)
    }

    /// At conversation level the bars move in the middle of their range, never all pinned to the top;
    /// a shout reaches higher, and on release they gather to the middle for the arrow.
    func testDictationWaveStaysInTheMiddleRangeWhileTalking() {
        let talk = TellVoiceSilk.level(-20, at: 0)
        let voice = TellGlassVoice(count: TellGlassWave.barCount, travel: TellGlassWave.travel)
        var levels: [Double] = []
        for frame in 1...60 { levels = voice.levels(at: Double(frame) / 60, target: talk) }
        XCTAssertEqual(levels.count, TellGlassWave.barCount)
        for t in stride(from: 0.0, through: 2, by: 0.05) {
            let bars = TellGlassWave.bars(seconds: t, levels: levels)
            let heights = bars.map(\.height)
            XCTAssertLessThan(heights.max()!, 0.85, "conversation never hits the stop")
            XCTAssertGreaterThan(heights[7], 0.35, "the voice is clearly visible")
            XCTAssertGreaterThan(heights[7], heights[0], "the centre carries the voice")
            XCTAssertFalse(heights.allSatisfy { $0 >= 0.99 })
        }
        let loud = TellGlassWave.bars(seconds: 0, levels: Array(repeating: 1, count: 15), moving: false)
        XCTAssertGreaterThan(loud[7].height, 0.9)
        let gathered = TellGlassWave.bars(seconds: 0, levels: levels, tension: 1, moving: false)
        XCTAssertLessThan(abs(gathered.last!.x), 0.5)
        XCTAssertTrue(gathered.allSatisfy { $0.height <= 0.2 + 1e-9 })
    }
}
