import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Tell

/// The strip's Paste chip: one read per paste, and where to stop iOS's Allow Paste.
@MainActor
final class KeyboardClipboardTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "hex.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// Build 42: back from iOS Settings via the Allow Paste banner, the banner is gone at once;
    /// returning from anywhere else leaves it. iOS asking again brings it back.
    func testAllowPasteBannerClearsOnReturnFromSettingsOnly() {
        let tracker = KeyboardClipboardTracker(defaults: defaults)
        XCTAssertTrue(tracker.shouldPointToAllowPaste(readDuration: 0, refused: true))
        let monitor = KeyboardSetupMonitor(clipboard: tracker)
        XCTAssertTrue(monitor.needsAllowPasteSetting)

        monitor.cameToForeground()
        XCTAssertTrue(monitor.needsAllowPasteSetting, "without the banner's Settings trip it stays")

        monitor.markOpenedAllowPasteSettings()
        monitor.cameToForeground()
        XCTAssertFalse(monitor.needsAllowPasteSetting)
        XCTAssertFalse(tracker.needsAllowPasteSetting)
        XCTAssertFalse(monitor.awaitingAllowPasteReturn)

        _ = tracker.shouldPointToAllowPaste(readDuration: 0, refused: true)
        monitor.cameToForeground()
        XCTAssertTrue(monitor.needsAllowPasteSetting, "iOS asking again on a paste brings it back")
    }

    func testCodeFromMessagesNeedsApplesKeyboard() {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        let tracker = KeyboardClipboardTracker(defaults: defaults)
        func offer(appleKeyboard: Bool) -> KeyboardClipboardOffer? {
            tracker.offer(
                textContentType: .oneTimeCode, keyboardType: .numberPad, autocorrectionType: .default, fieldIsEmpty: true,
                hasFullAccess: true, appleKeyboardRoute: { _ in appleKeyboard ? .next : nil }, pasteboard: pasteboard
            )
        }
        XCTAssertEqual(offer(appleKeyboard: true), .code(canPaste: false))
        XCTAssertNil(offer(appleKeyboard: false), "Hex and Emoji only: the next keyboard gets no code (TestFlight build 56)")
        pasteboard.string = "482913"
        XCTAssertEqual(offer(appleKeyboard: true), .code(canPaste: true))
        XCTAssertEqual(offer(appleKeyboard: false), .paste, "a copied code still pastes")
        XCTAssertEqual(
            tracker.offer(
                textContentType: nil, keyboardType: .default, autocorrectionType: .default, fieldIsEmpty: true,
                hasFullAccess: true, appleKeyboardRoute: { _ in XCTFail("asked outside a code field"); return .next }, pasteboard: pasteboard
            ),
            .paste
        )
    }

    /// TestFlight build 147: a username field kept Hex, where nothing offers a saved login (iOS
    /// offers them only in Apple's keyboard's bar). An empty username or password field shows
    /// Passwords, which reaches Apple's keyboard by Code from Messages' route; never with only
    /// Hex and Emoji, never once something is typed, and never in an email field, which a
    /// keyboard can't tell from one outside a login form. Deciding reads only whether the field
    /// is empty, as Paste always did.
    func testPasswordsChipLeadsLoginFieldsToApplesKeyboard() {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        let tracker = KeyboardClipboardTracker(defaults: defaults)
        func offer(
            _ type: UITextContentType?, empty: Bool = true, route: KeyboardInputModes.Route? = .next, canSwitch: Bool = true
        ) -> KeyboardClipboardOffer? {
            tracker.offer(
                textContentType: type, keyboardType: .default, autocorrectionType: .no, fieldIsEmpty: empty,
                hasFullAccess: true, canSwitchKeyboard: canSwitch,
                appleKeyboardRoute: { numberPad in XCTAssertFalse(numberPad); return route }, pasteboard: pasteboard
            )
        }
        XCTAssertEqual(offer(.username), .passwords(canPaste: false))
        XCTAssertEqual(offer(.password), .passwords(canPaste: false))
        XCTAssertEqual(offer(.newPassword), .passwords(canPaste: false))
        XCTAssertEqual(offer(.username, route: .list), .passwords(canPaste: false, opensList: true), "Emoji or another keyboard on")
        XCTAssertEqual(offer(.username, canSwitch: false), .passwords(canPaste: false, opensList: true), "the Duo split")
        XCTAssertNil(offer(.username, route: nil), "only Hex: nothing to switch to")
        XCTAssertNil(offer(.username, empty: false))
        XCTAssertNil(offer(.emailAddress))
        XCTAssertNil(offer(nil))
        pasteboard.string = "ryan@example.com"
        XCTAssertEqual(offer(.username), .passwords(canPaste: true))
        XCTAssertEqual(offer(.username, route: nil), .paste)

        let strip = KeyboardStripView()
        strip.update(suggestions: [], showsUndo: false, statusText: nil, clipboard: .passwords(canPaste: false))
        let chip = strip.subviews.compactMap { $0 as? UIButton }.first { $0.configuration?.title == "Passwords" }
        XCTAssertEqual(chip?.isHidden, false)
        XCTAssertEqual(chip?.accessibilityHint, "Switches to the next keyboard, where iOS offers your saved passwords")
    }

    /// A copied file (an image file included) carries the file's URL too, which `hasStrings`
    /// counts: Paste would type the path. Only text and links paste.
    func testACopiedImageOrFileOffersNoPaste() {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        let tracker = KeyboardClipboardTracker(defaults: defaults)
        func offer() -> KeyboardClipboardOffer? {
            tracker.offer(
                textContentType: nil, keyboardType: .default, autocorrectionType: .default, fieldIsEmpty: true,
                hasFullAccess: true, appleKeyboardRoute: { _ in .next }, pasteboard: pasteboard
            )
        }
        let png = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let file = URL(fileURLWithPath: "/private/var/mobile/IMG_0001.png")

        pasteboard.image = UIImage(data: png)
        XCTAssertNil(offer())
        XCTAssertNil(KeyboardClipboardTracker.read(pasteboard))

        pasteboard.items = [[UTType.fileURL.identifier: file]]
        XCTAssertNil(offer(), "a copied file is not text to paste")
        XCTAssertNil(KeyboardClipboardTracker.read(pasteboard))

        pasteboard.items = [[UTType.png.identifier: png, UTType.fileURL.identifier: file.absoluteString]]
        XCTAssertNil(offer(), "a copied image with its file's URL")
        XCTAssertNil(KeyboardClipboardTracker.read(pasteboard))
    }
}
