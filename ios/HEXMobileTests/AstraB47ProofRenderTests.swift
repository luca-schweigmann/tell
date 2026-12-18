import UIKit
import XCTest
@testable import Tell

/// Visual control for the Build 47 Astra audit: the production keyboard in its style menu,
/// emoji panel (a next section's name only just coming in at the right edge) and 52 pt mini
/// bar (red dot held at the pulse's low point), in Light and Dark. Each render also checks
/// what it shows. Kept as attachments and, when `TELL_PROOF_DIR` is set, written there as PNG.
@MainActor
final class AstraB47ProofRenderTests: XCTestCase {
    private func makeKeyboard(dark: Bool, in root: UIView) -> FullKeyboardView {
        let model = KeyboardViewModel()
        model.needsGlobeKey = true
        let view = FullKeyboardView(model: model, target: FixtureTextTarget(text: "Hallo "))
        view.hexPlacementOverride = .stripTrailing
        view.emojiOverride = true
        view.appearanceOverride = dark
        root.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
        view.layoutIfNeeded()
        let t: TimeInterval = 30_000
        model.configureFixture(snapshot: KeyboardSnapshot(state: .offline, heartbeat: t, expiresAt: t), now: t)
        drain()
        return view
    }

    private func drain() {
        for _ in 0..<4 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func window(dark: Bool) -> (UIWindow, UIView) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        let root = UIViewController()
        root.view.backgroundColor = dark ? UIColor(white: 0.07, alpha: 1) : UIColor(white: 0.82, alpha: 1)
        window.rootViewController = root
        window.makeKeyAndVisible()
        return (window, root.view)
    }

    private func save(_ view: UIView, _ name: String) throws {
        for _ in 0..<3 { view.setNeedsLayout(); view.layoutIfNeeded() }
        drain()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        // The keyboard draws on the host's background (it is clear itself), so the render
        // takes its area from the window's root view.
        let root = try XCTUnwrap(view.superview)
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            let origin = CGPoint(x: -view.frame.minX, y: -view.frame.minY)
            XCTAssertTrue(root.drawHierarchy(in: CGRect(origin: origin, size: root.bounds.size), afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image, quality: .original)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["TELL_PROOF_DIR"], let data = image.pngData() {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    func testStyleMenuRendersEveryRowWhole() throws {
        for dark in [false, true] {
            let (window, root) = window(dark: dark)
            defer { window.isHidden = true }
            let view = makeKeyboard(dark: dark, in: root)
            view.debugShowStyleMenu()
            view.layoutIfNeeded()
            let menu = try XCTUnwrap(view.debugStyleMenu)
            XCTAssertEqual(FullKeyboardSurfaceMBTTests.styleMenuViolations(view), [])
            XCTAssertFalse(menu.debugScrolls)
            try save(view, "b47-style-menu-\(dark ? "dark" : "light")")
        }
    }

    func testEmojiPanelRendersNoSliverOfTheNextName() throws {
        for dark in [false, true] {
            let (window, root) = window(dark: dark)
            defer { window.isHidden = true }
            let view = makeKeyboard(dark: dark, in: root)
            view.openEmojiPanel()
            view.layoutIfNeeded()
            let panel = try XCTUnwrap(view.emojiPanel)
            // Scroll until the next section's name has just come in at the right edge (the
            // audit's frame: a lone cut-off „S“), then render.
            var found = false
            var x: CGFloat = 0
            while x < 6_000, !found {
                panel.debugScrollGrid(toX: x)
                found = panel.debugHeaderNames.contains { $0.visibleWidth > 4 && $0.visibleWidth < 24 }
                if !found { x += 2 }
            }
            XCTAssertTrue(found, "a name's sliver came into view")
            for header in panel.debugHeaderNames where header.visibleWidth < min(44, header.nameWidth) {
                XCTAssertEqual(header.alpha, 0, "„\(header.name)“ hidden with \(header.visibleWidth) pt in view")
            }
            try save(view, "b47-emoji-panel-\(dark ? "dark" : "light")")
            view.closeEmojiPanel()
        }
    }

    func testMiniBarRendersTheRedDotAtItsLowPoint() throws {
        for dark in [false, true] {
            let (window, root) = window(dark: dark)
            defer { window.isHidden = true }
            let view = makeKeyboard(dark: dark, in: root)
            let model = view.model
            let t: TimeInterval = 30_010
            model.configureFixture(snapshot: KeyboardSnapshot(
                state: .recording, heartbeat: t, expiresAt: t + 60, recordingStartedAt: t - 7, jobID: "b47-proof"
            ), now: t)
            drain()
            view.setRecordingCollapsed(true)
            view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
            view.layoutIfNeeded()
            let bar = try XCTUnwrap(view.recordingMiniBar)
            XCTAssertFalse(bar.isHidden)
            if let pulse = bar.debugPulseOpacities {
                XCTAssertGreaterThanOrEqual(min(pulse.from, pulse.to), 0.55)
            }
            bar.debugHoldPulseAtLowPoint()
            try save(view, "b47-mini-bar-\(dark ? "dark" : "light")")
            view.setRecordingCollapsed(false)
        }
    }
}
