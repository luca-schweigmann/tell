import Foundation
import UIKit
import XCTest
@testable import Tell

final class TellBuild12Tests: XCTestCase {
    @MainActor
    func testTellBundleIdentifiersAppGroupAndURLSchemes() {
        XCTAssertEqual(KeyboardBridge.appGroup, "group.app.usetell.tell")
        XCTAssertEqual(KeyboardSetupMonitor.keyboardBundleID, "app.usetell.Tell.keyboard")

        let tellDictation = KeyboardLaunchRequest(url: URL(string: "tell-dictation://keyboard/start?ts=100")!)
        XCTAssertNotNil(tellDictation)
        let shortTell = KeyboardLaunchRequest(url: URL(string: "tell://keyboard/home")!)
        XCTAssertEqual(shortTell, .home)
        XCTAssertEqual(KeyboardLaunchRequest.setup.url.absoluteString, "tell-dictation://keyboard/setup")
        XCTAssertNil(KeyboardLaunchRequest(url: URL(string: "hex-dictation://keyboard/home")!))
    }

    @MainActor
    func testGermanDefaultLayoutAndBundledModels() throws {
        // Fallback when no dictation language or iOS keyboard is configured is German (DE-QWERTZ).
        XCTAssertEqual(
            KeyboardLanguage.automatic(dictationLanguage: nil, inputModes: [], preferredLanguages: []),
            .german
        )

        let rows = KeyboardLanguage.german.letterRows(.own)
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows[0].contains("ü"), "DE-QWERTZ row 0 must include ü")
        XCTAssertTrue(rows[1].contains("ö"), "DE-QWERTZ row 1 must include ö")
        XCTAssertTrue(rows[1].contains("ä"), "DE-QWERTZ row 1 must include ä")
        XCTAssertTrue(rows[0].contains("z"), "DE-QWERTZ row 0 must place z on top row")

        // Lean DE + EN typing models bundled, German spatial autocorrect & swipe enabled by default.
        let suite = "app.usetell.tests.defaults.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)
        XCTAssertTrue(settings.germanSpatialAutocorrect)
        XCTAssertTrue(settings.swipeMoreLanguages)
        XCTAssertNotNil(TypingDecoderModel.bundled("de"))
        XCTAssertNotNil(GermanCapitals.bundled())
        XCTAssertNotNil(TypingDecoderModel.bundled("en"))
        XCTAssertNil(TypingDecoderModel.bundled("fr"), "Unused FR model must not bloat IPA")
        XCTAssertNil(TypingDecoderModel.bundled("pl"), "Unused PL model must not bloat IPA")
        XCTAssertNil(TypingDecoderModel.bundled("es"), "Unused ES model must not bloat IPA")
    }

    func testKeyPlaneRollShiftAndLayerTimingAndReducedMotion() {
        // Shift: ±3.5 pt, 140 ms, row-wave stagger
        let shiftUp = KeyPlaneRoll(kind: .shift(toUppercase: true), startTime: 10.0)
        XCTAssertEqual(shiftUp.travel, 3.5, accuracy: 0.001)
        XCTAssertEqual(shiftUp.duration, 0.140, accuracy: 0.001)

        let r0Start = shiftUp.sample(row: 0, at: 10.0, reduced: false)
        let r0Mid = shiftUp.sample(row: 0, at: 10.05, reduced: false)
        let r2Mid = shiftUp.sample(row: 2, at: 10.05, reduced: false)
        let r0End = shiftUp.sample(row: 0, at: 10.14, reduced: false)
        XCTAssertEqual(r0Start.offsetY, 3.5, accuracy: 0.001)
        XCTAssertGreaterThan(r0Mid.offsetY, 0)
        XCTAssertLessThan(r0Mid.offsetY, 3.5)
        // Row wave: row 2 lags row 0 so its remaining offset is larger at the same timestamp.
        XCTAssertGreaterThan(r2Mid.offsetY, r0Mid.offsetY)
        XCTAssertEqual(r0End.offsetY, 0, accuracy: 0.001)
        XCTAssertEqual(r0End.alpha, 1, accuracy: 0.001)
        XCTAssertTrue(shiftUp.isFinished(at: 10.0 + shiftUp.totalDuration, reduced: false))

        // Layer switch: ±6 pt, 180 ms, upward vs downward direction
        let toNumbers = KeyPlaneRoll(kind: .layer(upward: true), startTime: 20.0)
        let toLetters = KeyPlaneRoll(kind: .layer(upward: false), startTime: 20.0)
        XCTAssertEqual(toNumbers.travel, 6.0, accuracy: 0.001)
        XCTAssertEqual(toNumbers.duration, 0.180, accuracy: 0.001)
        XCTAssertEqual(toNumbers.sample(row: 0, at: 20.0, reduced: false).offsetY, 6.0, accuracy: 0.001)
        XCTAssertEqual(toLetters.sample(row: 0, at: 20.0, reduced: false).offsetY, -6.0, accuracy: 0.001)

        // Critically damped monotonicity: strictly non-decreasing, zero overshoot.
        var prev = -1.0
        for step in 0...40 {
            let u = Double(step) / 40.0
            let p = KeyPlaneRoll.criticallyDampedProgress(u)
            XCTAssertGreaterThanOrEqual(p, prev)
            XCTAssertLessThanOrEqual(p, 1.0)
            prev = p
        }

        // StripMotion.reduced: instant settle with zero offset.
        let reducedSample = toNumbers.sample(row: 0, at: 20.02, reduced: true)
        XCTAssertEqual(reducedSample.offsetY, 0, accuracy: 0.001)
        XCTAssertEqual(reducedSample.alpha, 1, accuracy: 0.001)
        XCTAssertTrue(toNumbers.isFinished(at: 20.0, reduced: true))
    }

    @MainActor
    func testTellMarkAndZeroHexBranding() {
        // Tell apple mark geometry exists and warmCore uses Tell Signal Vermilion (not Hex orange).
        XCTAssertFalse(TellMark.apple(unit: 1).isEmpty)
        XCTAssertFalse(TellMark.head(unit: 1).isEmpty)

        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        FullKeyboardPalette(isDark: true).warmCore.getRed(&r, green: &g, blue: &b, alpha: &a)
        XCTAssertGreaterThan(r, 0.85, "Dark warmCore should be Vermilion red")
        XCTAssertLessThan(g, 0.30, "Dark warmCore must not be Hex orange")

        // User-facing surfaces contain zero Hex branding.
        let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        XCTAssertEqual(displayName, "Tell")

        let micUsage = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String ?? ""
        XCTAssertTrue(micUsage.contains("Tell"))
        XCTAssertFalse(micUsage.localizedCaseInsensitiveContains("hex"))

        for page in SettingsPage.allCases {
            XCTAssertFalse(page.title.localizedCaseInsensitiveContains("hex"))
        }

        let key = HexKeyControl()
        XCTAssertTrue((key.accessibilityLabel ?? "").contains("Tell"))
        XCTAssertFalse((key.accessibilityLabel ?? "").localizedCaseInsensitiveContains("hex"))
    }
}
