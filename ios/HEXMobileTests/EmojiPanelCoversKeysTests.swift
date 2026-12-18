import UIKit
import XCTest
@testable import Tell

/// Build 46 (P0): `layoutSubviews` showed the key plane on every pass, so the QWERTZ keys drew
/// through the open emoji panel right after `openEmojiPanel` laid out. While the panel shows,
/// no layout pass may bring the plane, the strip, the Hex key or the globe back; only the
/// emoji search types on the plane.
@MainActor
final class EmojiPanelCoversKeysTests: XCTestCase {
    private func makeKeyboard(width: CGFloat = 402) -> FullKeyboardView {
        let model = KeyboardViewModel()
        model.needsGlobeKey = true
        let view = FullKeyboardView(model: model, target: FixtureTextTarget(text: "Hallo "))
        view.hexPlacementOverride = .stripTrailing
        view.emojiOverride = true
        view.frame = CGRect(x: 0, y: 0, width: width, height: view.preferredHeight)
        view.layoutIfNeeded()
        return view
    }

    private func assertCovered(_ view: FullKeyboardView, _ context: String, line: UInt = #line) {
        XCTAssertNotNil(view.emojiPanel, context, line: line)
        XCTAssertFalse(view.emojiPanel?.isHidden ?? true, "panel \(context)", line: line)
        XCTAssertTrue(view.plane.isHidden, "plane \(context)", line: line)
        XCTAssertTrue(view.stripView.isHidden, "strip \(context)", line: line)
        XCTAssertTrue(view.hexKey.isHidden, "hex \(context)", line: line)
        XCTAssertTrue(view.globeButton.isHidden, "globe \(context)", line: line)
    }

    private func relayout(_ view: FullKeyboardView, times: Int = 3) {
        for _ in 0..<times {
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }

    func testOpenPanelKeepsKeysHiddenThroughLayoutSearchAndClose() {
        let view = makeKeyboard()
        XCTAssertFalse(view.plane.isHidden)
        XCTAssertFalse(view.globeButton.isHidden, "fixture needs a globe key")

        view.openEmojiPanel()
        assertCovered(view, "right after open")
        relayout(view)
        assertCovered(view, "after repeated layout")

        // Bounds changes: rotation-like width, a taller first pass, and back.
        for size in [CGSize(width: 874, height: 300), CGSize(width: 402, height: 900),
                     CGSize(width: 375, height: view.preferredHeight), CGSize(width: 402, height: view.preferredHeight)] {
            view.frame = CGRect(origin: .zero, size: size)
            relayout(view)
            assertCovered(view, "at \(size)")
        }
        // Refresh paths that run while the panel shows must not bring anything back either.
        view.refreshStrip()
        view.setRecordingCollapsed(false)
        relayout(view)
        assertCovered(view, "after refreshStrip/setRecordingCollapsed")

        view.beginEmojiSearch()
        view.layoutIfNeeded()
        XCTAssertTrue(view.routedTarget.isSearching)
        XCTAssertFalse(view.plane.isHidden, "search types on the keys")
        relayout(view)
        XCTAssertFalse(view.plane.isHidden, "search keeps the keys through layout")

        view.endEmojiSearch()
        view.layoutIfNeeded()
        assertCovered(view, "after search")
        relayout(view)
        assertCovered(view, "after search and layout")

        view.closeEmojiPanel()
        view.layoutIfNeeded()
        XCTAssertNil(view.emojiPanel)
        XCTAssertFalse(view.plane.isHidden)
        XCTAssertFalse(view.stripView.isHidden)
        XCTAssertFalse(view.hexKey.isHidden)
        XCTAssertFalse(view.globeButton.isHidden)
    }

    /// Visual control: the production keyboard with its emoji panel open in dark mode, after
    /// layout. Kept as an attachment and, when `TELL_PROOF_DIR` is set, written as a JPEG there.
    func testDarkEmojiPanelRenderShowsNoKeys() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.overrideUserInterfaceStyle = .dark
        let root = UIViewController()
        root.view.backgroundColor = .black
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let view = makeKeyboard()
        view.appearanceOverride = true
        root.view.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: view.preferredHeight)
        view.layoutIfNeeded()
        view.openEmojiPanel()
        relayout(view)
        assertCovered(view, "dark render")

        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image, quality: .original)
        attachment.name = "ios-b46-emoji-panel-fixed"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["TELL_PROOF_DIR"] ?? ProcessInfo.processInfo.environment["SIMULATOR_TELL_PROOF_DIR"],
           let data = image.jpegData(compressionQuality: 0.92) {
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ios-b46-emoji-panel-fixed.jpg"))
        }
    }
}
