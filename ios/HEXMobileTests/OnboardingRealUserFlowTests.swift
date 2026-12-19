import Foundation
import XCTest
@testable import Tell

/// Build 44: the real path of someone who added Tell but never turned on Full Access. Screen 2
/// must always lead to Settings, and screen 3 must say so while Tell's keyboard sits silent.
@MainActor
final class OnboardingRealUserFlowTests: XCTestCase {
    // MARK: Screen 2

    func testKeyboardScreenAlwaysOffersSettingsUntilReady() {
        XCTAssertEqual(OnboardingKeyboardActions.resolve(guide: .add, openedSettings: false),
                       OnboardingKeyboardActions(primary: .openSettings, secondary: nil))
        XCTAssertEqual(OnboardingKeyboardActions.resolve(guide: .allow, openedSettings: true),
                       OnboardingKeyboardActions(primary: .openSettings, secondary: nil))
        // ① ② done, ③ unknown: Settings first, trying it out stays possible.
        XCTAssertEqual(OnboardingKeyboardActions.resolve(guide: .verify, openedSettings: false),
                       OnboardingKeyboardActions(primary: .openSettings, secondary: .continueToTry))
        // Back from Settings: trying it out leads, Settings stays one tap away.
        XCTAssertEqual(OnboardingKeyboardActions.resolve(guide: .verify, openedSettings: true),
                       OnboardingKeyboardActions(primary: .continueToTry, secondary: .openSettings))
        // Only a confirmed keyboard drops Settings.
        for opened in [false, true] {
            XCTAssertEqual(OnboardingKeyboardActions.resolve(guide: .ready, openedSettings: opened),
                           OnboardingKeyboardActions(primary: .continueToTry, secondary: nil))
        }
    }

    func testOpenStepsAreTappableAndDoneStepsAreNot() {
        // `.verify`: ① and ② are done, ③ "Allow Full Access" opens Settings.
        XCTAssertFalse(KeyboardGuide.verify.rowOpensSettings(0))
        XCTAssertFalse(KeyboardGuide.verify.rowOpensSettings(1))
        XCTAssertTrue(KeyboardGuide.verify.rowOpensSettings(2))
        XCTAssertTrue((0..<3).allSatisfy(KeyboardGuide.add.rowOpensSettings))
        XCTAssertFalse((0..<3).contains(where: KeyboardGuide.ready.rowOpensSettings))
    }

    // MARK: Screen 3

    func testSilentTellKeyboardShowsFullAccessHintAfterTheGrace() throws {
        let machine = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true,
                                             fullAccess: .unconfirmed, defaults: try makeDefaults())
        let t0: TimeInterval = 1_000
        XCTAssertNotEqual(machine.practiceGuidance, .enableFullAccess)
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: t0)
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: t0 + 0.3)
        XCTAssertNotEqual(machine.practiceGuidance, .enableFullAccess, "no hint inside the grace")
        XCTAssertTrue(machine.practiceShowsSettingsLink, "the quiet link is there from the start")
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false,
                                         now: t0 + OnboardingStateMachine.extensionWithoutReportGrace)
        XCTAssertEqual(machine.practiceGuidance, .enableFullAccess)
        XCTAssertFalse(machine.practiceShowsSettingsLink, "the big button replaces the quiet link")
    }

    func testAppleKeyboardOrAReportingTellNeverTriggersTheHint() throws {
        let machine = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true,
                                             fullAccess: .unconfirmed, defaults: try makeDefaults())
        for step in 0..<10 {
            let now = 2_000 + TimeInterval(step) * 0.2
            machine.notePracticeKeyboardMode(extensionActive: false, tellReported: false, now: now)
        }
        XCTAssertNotEqual(machine.practiceGuidance, .enableFullAccess)
        for step in 0..<10 {
            let now = 3_000 + TimeInterval(step) * 0.2
            machine.notePracticeKeyboardMode(extensionActive: true, tellReported: true, now: now)
        }
        XCTAssertNotEqual(machine.practiceGuidance, .enableFullAccess)
    }

    func testSwitchingAwayRestartsTheGrace() throws {
        let machine = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true,
                                             fullAccess: .unconfirmed, defaults: try makeDefaults())
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: 10)
        machine.notePracticeKeyboardMode(extensionActive: false, tellReported: false, now: 10.3)
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: 10.5)
        XCTAssertNotEqual(machine.practiceGuidance, .enableFullAccess)
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: 11.0)
        XCTAssertEqual(machine.practiceGuidance, .enableFullAccess)
    }

    func testFullAccessOnHidesEveryFullAccessPrompt() throws {
        let machine = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true,
                                             fullAccess: .on, defaults: try makeDefaults())
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: 0)
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: 5)
        XCTAssertNotEqual(machine.practiceGuidance, .enableFullAccess)
        XCTAssertFalse(machine.practiceShowsSettingsLink)
    }

    func testThirdPartyKeyboardIsToldApartByItsInputModeClass() {
        XCTAssertTrue(KeyboardExtensionProbe.isExtension(className: "UIKeyboardExtensionInputMode"))
        XCTAssertFalse(KeyboardExtensionProbe.isExtension(className: "UIKeyboardInputMode"))
        XCTAssertFalse(KeyboardExtensionProbe.isExtension(className: ""))
    }

    func testSetupActionsAndHintsStayShortInBothLanguages() throws {
        let actions = [
            OnboardingCopy.tryOnKeyboardKey, OnboardingCopy.openSettingsKey,
            OnboardingCopy.openKeyboardsStepKey, OnboardingCopy.turnOnTellStepKey,
            OnboardingCopy.allowFullAccessKey, OnboardingCopy.continueToTryKey,
        ]
        let hints = [
            OnboardingCopy.speakSubcopyKey, OnboardingCopy.fullAccessTrustKey,
            OnboardingCopy.practiceHintKey, OnboardingCopy.tellActiveAllowAccessKey,
            OnboardingCopy.keyboardsMissingBodyKey, OnboardingCopy.micDeniedBodyKey,
        ]
        for key in actions + hints {
            let german = try XCTUnwrap(OnboardingCopy.expectedGermanCopy[key])
            for text in [key, german] {
                XCTAssertLessThanOrEqual(text.count, actions.contains(key) ? 32 : 80, text)
                XCTAssertFalse(text.contains("\n"), text)
                XCTAssertTrue(text.allSatisfy { !"①②③".contains($0) }, text)
            }
        }
    }

    func testNewOnboardingCopyIsBilingualAndCalm() throws {
        let appBundle = Bundle(for: DictationController.self)
        let de = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let en = try XCTUnwrap(appBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        for key in [OnboardingCopy.tellActiveAllowAccessKey, OnboardingCopy.openFullAccessSettingsKey] {
            let german = de.localizedString(forKey: key, value: "__MISSING__", table: nil)
            XCTAssertEqual(german, OnboardingCopy.expectedGermanCopy[key])
            XCTAssertNotEqual(en.localizedString(forKey: key, value: "__MISSING__", table: nil), "__MISSING__")
            XCTAssertFalse(german.contains("—") || german.contains("–"))
        }
    }
}
