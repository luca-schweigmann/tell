import Foundation
import XCTest
@testable import Tell

/// Build 44: the real path of someone who added Tell but never turned on Full Access. Screen 2
/// must always lead to Settings, and screen 3 must offer them while a keyboard sits silent.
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

    // fängt: Gboard oder SwiftKey unter dem Feld wird nach 0,45 s als „Tell ist aktiv“ gemeldet.
    func testSilentThirdPartyKeyboardOffersGlobeAndSettingsAfterTheGrace() throws {
        let machine = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true,
                                             fullAccess: .unconfirmed, defaults: try makeDefaults())
        let t0: TimeInterval = 1_000
        XCTAssertEqual(machine.practiceGuidance, .switchWithGlobe)
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: t0)
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: t0 + 0.3)
        XCTAssertEqual(machine.practiceGuidance, .switchWithGlobe, "no hint inside the grace")
        XCTAssertTrue(machine.practiceShowsSettingsLink, "the quiet link is there from the start")
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false,
                                         now: t0 + OnboardingStateMachine.extensionWithoutReportGrace)
        XCTAssertEqual(machine.practiceGuidance, .unknownKeyboard, "silence never proves the keyboard is Tell")
        XCTAssertTrue(machine.practiceShowsSettingsButton, "„Open Settings“ shows beside the globe hint")
        XCTAssertFalse(machine.practiceShowsSettingsLink, "the big button replaces the quiet link")

        // Only Tell's own report may claim „Tell ist aktiv“.
        machine.notePracticeFullAccessTimedOut(tellKeyboardShown: true)
        XCTAssertEqual(machine.practiceGuidance, .enableFullAccess)
    }

    func testAppleKeyboardOrAReportingTellNeverTriggersTheHint() throws {
        let machine = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true,
                                             fullAccess: .unconfirmed, defaults: try makeDefaults())
        for step in 0..<10 {
            let now = 2_000 + TimeInterval(step) * 0.2
            machine.notePracticeKeyboardMode(extensionActive: false, tellReported: false, now: now)
        }
        XCTAssertEqual(machine.practiceGuidance, .switchWithGlobe)
        for step in 0..<10 {
            let now = 3_000 + TimeInterval(step) * 0.2
            machine.notePracticeKeyboardMode(extensionActive: true, tellReported: true, now: now)
        }
        XCTAssertEqual(machine.practiceGuidance, .switchWithGlobe)
    }

    func testSwitchingAwayRestartsTheGrace() throws {
        let machine = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true,
                                             fullAccess: .unconfirmed, defaults: try makeDefaults())
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: 10)
        machine.notePracticeKeyboardMode(extensionActive: false, tellReported: false, now: 10.3)
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: 10.5)
        XCTAssertEqual(machine.practiceGuidance, .switchWithGlobe)
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: 11.0)
        XCTAssertEqual(machine.practiceGuidance, .unknownKeyboard)
        // Back on Apple's keyboard the globe hint alone is right again.
        machine.notePracticeKeyboardMode(extensionActive: false, tellReported: false, now: 11.2)
        XCTAssertEqual(machine.practiceGuidance, .switchWithGlobe)
    }

    func testFullAccessOnHidesEveryFullAccessPrompt() throws {
        let machine = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true,
                                             fullAccess: .on, defaults: try makeDefaults())
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: 0)
        machine.notePracticeKeyboardMode(extensionActive: true, tellReported: false, now: 5)
        XCTAssertEqual(machine.practiceGuidance, .switchWithGlobe)
        XCTAssertFalse(machine.practiceShowsSettingsButton)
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

/// Step 1 against the real `DictationController`: the microphone opens only for a tap and only with
/// the speech model ready, and a start that fails twice the same way fails twice on screen.
@MainActor
final class OnboardingFirstSpeakTests: DictationControllerTestCase {
    private func makeController(_ audio: FakeAudioManager, _ transcriber: ControlledTranscriber = .init()) -> DictationController {
        audio.hasRecordPermission = true
        return DictationController(
            audio: audio,
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
    }

    // fängt: Mikrofon-Freigabe bei ladendem Modell startet sofort eine Aufnahme ohne Erkennung.
    func testPermissionWhileTheModelLoadsStartsNoRecording() async throws {
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        let controller = makeController(audio, transcriber)
        let gate = await transcriber.holdPreparation()
        controller.prepareModel()
        XCTAssertEqual(controller.phase, .preparingModel)
        let machine = OnboardingStateMachine(defaults: defaults)
        XCTAssertEqual(machine.firstSpeak, .needsMic)

        machine.syncMicrophoneStatus(granted: true, denied: false)
        XCTAssertNil(machine.startFirstSpeak(controller))
        XCTAssertEqual(machine.firstSpeak, .ready)
        XCTAssertTrue(OnboardingStateMachine.waitsForModel(controller.phase), "the waiting view with „Weiter“")

        gate.finish()
        try await waitUntil { controller.phase == .ready }
        machine.followDictation(controller.phase, transcript: controller.transcript, microphoneDenied: false)
        XCTAssertEqual(machine.firstSpeak, .ready, "„Sprechen“ waits for a tap")
        XCTAssertFalse(OnboardingStateMachine.waitsForModel(controller.phase))
        XCTAssertTrue(audio.captureMicrophones.isEmpty, "the microphone never opens by itself")

        XCTAssertNotNil(machine.startFirstSpeak(controller))
        XCTAssertEqual(machine.firstSpeak, .listening)
        XCTAssertEqual(audio.captureMicrophones.count, 1)
        controller.cancelCurrentJob()
    }

    // fängt: Sprachwechsel lädt ein neues Modell, das alte gilt noch als bereit, und „Nochmal sprechen“ nimmt auf.
    func testLanguageChangeWhileTheNextModelLoadsStartsNoRecording() async throws {
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        let controller = makeController(audio, transcriber)
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }
        let machine = OnboardingStateMachine(microphoneGranted: true, defaults: defaults)
        machine.completeFirstSpeak(transcript: "Bin in fünf Minuten da.")

        let gate = await transcriber.holdPreparation()
        controller.setDictationLanguage("en-US")
        XCTAssertEqual(controller.phase, .preparingModel)
        XCTAssertTrue(controller.isModelReady, "the old model still counts as loaded")
        XCTAssertNil(machine.startFirstSpeak(controller))
        XCTAssertEqual(machine.firstSpeak, .ready)
        XCTAssertEqual(machine.sentence, "Bin in fünf Minuten da.")
        XCTAssertTrue(audio.captureMicrophones.isEmpty)

        gate.finish()
        try await waitUntil { controller.phase == .ready }
        XCTAssertNotNil(machine.startFirstSpeak(controller))
        XCTAssertEqual(machine.firstSpeak, .listening)
        controller.cancelCurrentJob()
    }

    // fängt: Der zweite gleiche Startfehler ändert die Phase nicht, und Schritt 1 hängt für immer im Zuhören.
    func testTheSameStartFailureTwiceFailsTwice() async throws {
        let audio = FakeAudioManager()
        let controller = makeController(audio)
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }
        let machine = OnboardingStateMachine(microphoneGranted: true, defaults: defaults)
        audio.captureShouldThrow = true

        XCTAssertNotNil(machine.startFirstSpeak(controller))
        let firstFailure = controller.phase
        XCTAssertEqual(machine.firstSpeak, .failed)
        XCTAssertNotNil(machine.startFirstSpeak(controller))
        XCTAssertEqual(controller.phase, firstFailure, "no phase change, so no observer ever fires")
        XCTAssertEqual(machine.firstSpeak, .failed, "never stuck listening")
        XCTAssertEqual(audio.captureMicrophones.count, 2, "both taps really tried")

        audio.captureShouldThrow = false
        XCTAssertNotNil(machine.startFirstSpeak(controller))
        XCTAssertEqual(machine.firstSpeak, .listening)
        controller.cancelCurrentJob()
    }

    func testEveryPhaseMapsToOneStep() {
        let ended: [DictationController.Phase] = [.ready, .modelRequired, .preparingModel, .failed("x")]
        for phase in ended {
            // A phase that ends nothing (no capture of ours) leaves the step alone.
            let idle = OnboardingStateMachine(microphoneGranted: true, defaults: defaults)
            idle.followDictation(phase, transcript: "", microphoneDenied: false)
            XCTAssertEqual(idle.firstSpeak, .ready, "\(phase)")
            for transcribing in [false, true] {
                func ending(_ transcript: String, denied: Bool = false) -> FirstSpeakPhase {
                    let machine = OnboardingStateMachine(microphoneGranted: true, defaults: defaults)
                    if transcribing { machine.beginTranscribing() } else { machine.beginListening() }
                    machine.followDictation(phase, transcript: transcript, microphoneDenied: denied)
                    return machine.firstSpeak
                }
                XCTAssertEqual(ending(""), phase == .failed("x") ? .failed : .silent, "\(phase)")
                XCTAssertEqual(ending("Hallo"), .result("Hallo"), "\(phase)")
                XCTAssertEqual(ending("", denied: true), .micDenied, "\(phase)")
            }
        }
        let machine = OnboardingStateMachine(microphoneGranted: true, defaults: defaults)
        machine.followDictation(.requestingPermission, transcript: "", microphoneDenied: false)
        XCTAssertEqual(machine.firstSpeak, .ready)
        machine.followDictation(.recording, transcript: "", microphoneDenied: false)
        XCTAssertEqual(machine.firstSpeak, .listening)
        machine.followDictation(.transcribing, transcript: "", microphoneDenied: false)
        XCTAssertEqual(machine.firstSpeak, .transcribing)
    }
}
