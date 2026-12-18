import UIKit
import XCTest
@testable import Tell

/// Build 45: the keyboard's recording capsule and 52 pt mini bar, rendered as pixels. The wave
/// must show Signal Vermilion in `.starting` already, not grey, in light and dark.
/// Each render is also written to `tmp/tell-wave-render/` for the visual proof.
@MainActor
final class TellWaveRenderTests: XCTestCase {
    private enum Host: String { case capsule, miniBar = "mini-bar" }

    private struct Render {
        let image: UIImage
        /// The wave's frame in the image, in points.
        let wave: CGRect
    }

    func testCapsuleAndMiniBarShowVermilionWhileStartingAndRecording() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tell-wave-render", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for host in [Host.capsule, .miniBar] {
            for dark in [false, true] {
                for phase in [DotScopePhase.starting, .recording] {
                    let render = try render(host, dark: dark, phase: phase)
                    let name = "\(host.rawValue)-\(dark ? "dark" : "light")-\(phase == .starting ? "starting" : "recording")"
                    try XCTUnwrap(render.image.pngData()).write(to: folder.appendingPathComponent("\(name).png"))
                    let attachment = XCTAttachment(image: render.image)
                    attachment.name = name
                    attachment.lifetime = .keepAlways
                    add(attachment)
                    XCTAssertGreaterThanOrEqual(vermilionPixels(in: render.image, within: render.wave), 40,
                                                "\(name): the wave carries Signal Vermilion")
                }
            }
        }
        print("TELL_WAVE_RENDER_DIR=\(folder.path)")
    }

    private func render(_ host: Host, dark: Bool, phase: DotScopePhase) throws -> Render {
        let size = CGSize(width: 390, height: host == .capsule ? TellRecordingCapsule.height : 52)
        let palette = FullKeyboardPalette(isDark: dark)
        let container = UIView(frame: CGRect(origin: .zero, size: size))
        container.backgroundColor = palette.backdrop
        container.overrideUserInterfaceStyle = dark ? .dark : .light
        let content: UIView
        switch host {
        case .capsule:
            let panel = HexKeyRecordingPanel(loudness: { -20 })
            panel.palette = palette
            panel.update(phase: phase)
            panel.setControls(shown: true)
            content = panel
        case .miniBar:
            let bar = RecordingMiniBar(loudness: { -20 })
            bar.palette = palette
            bar.update(phase: phase)
            content = bar
        }
        content.frame = container.bounds
        container.addSubview(content)
        container.layoutIfNeeded()
        let wave = try XCTUnwrap(Self.waves(in: content).first)
        // Speech at about −20 dBFS with syllables, then the frame as it stands.
        let dt: Float = 1 / 60
        for frame in 0..<75 {
            let syllable = 0.5 + 0.5 * sin(2 * Float.pi * 4 * Float(frame) * dt)
            wave.debugStep(dt: dt, loudnessDB: -28 + 14 * syllable)
        }
        wave.layer.displayIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            container.layer.render(in: context.cgContext)
        }
        let waveFrame = wave.convert(wave.bounds, to: container)
        if let bar = content as? RecordingMiniBar { bar.tearDown() }
        if let panel = content as? HexKeyRecordingPanel { panel.tearDown() }
        return Render(image: image, wave: waveFrame)
    }

    private static func waves(in view: UIView) -> [TellVoiceWaveView] {
        view.subviews.flatMap { ($0 as? TellVoiceWaveView).map { [$0] } ?? waves(in: $0) }
    }

    /// Pixels close to #D63A24 / #FF5232 inside the wave's own frame (the red Done button and
    /// pulse lie outside it): red well above green and blue.
    private func vermilionPixels(in image: UIImage, within frame: CGRect) -> Int {
        guard let cg = image.cgImage else { return 0 }
        let width = cg.width, height = cg.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0 }
        let scale = CGFloat(width) / image.size.width
        let minX = max(0, Int(frame.minX * scale)), maxX = min(width, Int(frame.maxX * scale))
        let minY = max(0, Int(frame.minY * scale)), maxY = min(height, Int(frame.maxY * scale))
        guard minX < maxX, minY < maxY else { return 0 }
        var count = 0
        for y in minY..<maxY {
            for x in minX..<maxX {
                let i = (y * width + x) * 4
                let r = Int(data[i]), g = Int(data[i + 1]), b = Int(data[i + 2])
                if r > 170, r - g > 90, r - b > 90 { count += 1 }
            }
        }
        return count
    }
}
