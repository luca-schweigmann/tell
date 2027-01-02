import Foundation
import XCTest
@testable import Tell

/// Model-based test of the 3-step onboarding against the real `OnboardingStateMachine`,
/// `KeyboardGuide` and `OnboardingKeyboardActions`, in iOS's real unprivileged mode: the app
/// only learns Full Access once Tell's keyboard ran with it in a text field, never through a
/// faked App Group write. A small world model plays iOS (Settings switches, the keyboard list,
/// which keyboard sits under the field, time) and mirrors `OnboardingView`'s glue (scene phase,
/// the keyboard step's auto-advance, the practice step's polling).
@MainActor
final class OnboardingStateMachineMBTTests: XCTestCase {
    static let randomPaths = 220
    static let stepsPerPath = 60
    static let baseSeed: UInt64 = 0x4F4E_424F_4152_4421 // "ONBOARD!"

    // MARK: - World

    /// `thirdParty` is Gboard, SwiftKey or any other extension: for iOS's input mode it looks like Tell.
    private enum ActiveKeyboard: String { case apple, tell, thirdParty }

    private struct World {
        /// iOS lets the app read `AppleKeyboards`; when not, `keyboardAdded` is nil.
        var listReadable = true
        var tellListed = false
        var fullAccessGranted = false
        /// The newest report Tell's keyboard could write: only with Full Access.
        var appFullAccess = KeyboardFullAccess.unconfirmed
        var inSettings = false
        var fieldFocused = false
        var active = ActiveKeyboard.apple
        var now: TimeInterval = 1_000
        var silentSince: TimeInterval?
        var receipts = 0
        var lastReceipt: String?
        var dictatedSincePractice = false
        var finished = false

        /// `KeyboardSetupMonitor.isAdded`.
        var keyboardAdded: Bool? {
            KeyboardSetupMonitor.isAdded(
                keyboards: listReadable ? (tellListed ? [KeyboardSetupMonitor.keyboardBundleID] : ["de_DE@sw=QWERTZ"]) : nil,
                fullAccessOn: appFullAccess == .on
            )
        }

        /// Tell's own keyboard is the one under the focused field.
        var tellUnderField: Bool { fieldFocused && tellListed && active == .tell }
        /// Tell reports to the app (`isKeyboardShown`) only with Full Access.
        var tellReports: Bool { tellUnderField && fullAccessGranted }
        /// What the input mode shows the app: some extension, never which one.
        var extensionUnderField: Bool { tellUnderField || (fieldFocused && active == .thirdParty) }
        /// Tell itself reported since this practice check began.
        var tellReportedSinceCheck = false
    }

    private enum Action: String, CaseIterable {
        case speakContinue, openSettings, toggleTell, toggleFullAccess, returnToApp, relaunch
        case tapContinueToTry, practiceSettingsLink, focusField, switchKeyboard, tick
        case typeManually, dictate, replayOldReceipt, later
    }

    // MARK: - Harness

    private func freshDefaults() -> (UserDefaults, String) {
        let suite = "tell.mbt.onboarding.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    /// The keyboard step's 300 ms auto-advance in `OnboardingKeyboardScreen`, already elapsed.
    private func keyboardStepGlue(_ machine: OnboardingStateMachine, _ world: inout World) {
        guard machine.step == .keyboard, !world.finished else { return }
        if machine.canAutoAdvanceFromKeyboard(keyboardAdded: world.keyboardAdded == true, fullAccess: world.appFullAccess) {
            machine.advanceFromKeyboardConfirmed()
            enteredPractice(machine, &world)
        }
    }

    private func enteredPractice(_ machine: OnboardingStateMachine, _ world: inout World) {
        world.dictatedSincePractice = false
        world.silentSince = nil
        world.tellReportedSinceCheck = false
        machine.beginPracticeCheck()
        machine.notePracticeBaselineResult(world.lastReceipt)
        // The practice step focuses its field by itself (`focusFieldSoon`).
        world.fieldFocused = true
        practicePoll(machine, &world)
    }

    /// `OnboardingPracticeScreen`'s 150/250 ms watchers, one pass.
    private func practicePoll(_ machine: OnboardingStateMachine, _ world: inout World) {
        guard machine.step == .practice, !world.finished else { return }
        if world.tellReports {
            world.appFullAccess = .on
            world.tellReportedSinceCheck = true
        }
        machine.updatePracticeEnvironment(fullAccess: world.appFullAccess, keyboardShown: world.tellReports)
        if world.extensionUnderField, !world.tellReports {
            world.silentSince = world.silentSince ?? world.now
        } else {
            world.silentSince = nil
        }
        machine.notePracticeKeyboardMode(
            extensionActive: world.extensionUnderField,
            tellReported: world.tellReports || world.appFullAccess == .on,
            now: world.now
        )
        // The view's `fullAccessGrace` watcher: only Tell's own keyboard can time out.
        if let since = world.silentSince, world.now - since >= 1.5 {
            machine.notePracticeFullAccessTimedOut(tellKeyboardShown: world.tellReports)
        }
    }

    /// Every way to iOS Settings the current screen offers.
    private func settingsPaths(_ machine: OnboardingStateMachine, _ world: World) -> [String] {
        switch machine.step {
        case .speak:
            return []
        case .keyboard:
            let guide = KeyboardGuide.resolve(added: world.keyboardAdded, access: world.appFullAccess)
            let actions = OnboardingKeyboardActions.resolve(guide: guide, openedSettings: machine.openedSettingsOnKeyboardScreen)
            var paths: [String] = []
            if actions.primary == .openSettings { paths.append("primary") }
            if actions.secondary == .openSettings { paths.append("secondary") }
            paths += (0..<3).filter(guide.rowOpensSettings).map { "row\($0 + 1)" }
            return paths
        case .practice:
            var paths: [String] = []
            if machine.practiceShowsSettingsLink { paths.append("link") }
            if machine.practiceShowsSettingsButton { paths.append("primary") }
            return paths
        }
    }

    private func isHit(_ machine: OnboardingStateMachine) -> Bool {
        if case .hit = machine.practiceGuidance { return true }
        return false
    }

    /// Runs one action; nil when it doesn't apply in this state.
    private func perform(
        _ action: Action,
        machine: inout OnboardingStateMachine,
        world: inout World,
        defaults: UserDefaults,
        rng: inout XorShift64
    ) -> String? {
        switch action {
        case .speakContinue:
            guard machine.step == .speak, !world.inSettings else { return nil }
            machine.advanceFromSpeak(microphoneGranted: true, keyboardReady: world.keyboardAdded == true && world.appFullAccess == .on)
            if machine.step == .practice { enteredPractice(machine, &world) }
        case .openSettings:
            guard machine.step == .keyboard, !world.inSettings, !settingsPaths(machine, world).isEmpty else { return nil }
            machine.markOpenedSettingsFromKeyboard()
            world.inSettings = true
            world.fieldFocused = false
        case .practiceSettingsLink:
            guard machine.step == .practice, !world.inSettings, !settingsPaths(machine, world).isEmpty else { return nil }
            world.inSettings = true
            world.fieldFocused = false
        case .toggleTell:
            guard world.inSettings else { return nil }
            world.tellListed.toggle()
            if !world.tellListed { world.fullAccessGranted = false }
        case .toggleFullAccess:
            guard world.inSettings, world.tellListed else { return nil }
            world.fullAccessGranted.toggle()
        case .returnToApp:
            guard world.inSettings else { return nil }
            world.inSettings = false
            // `KeyboardSetupMonitor.cameToForeground`: an "off" from before now no longer counts.
            if world.appFullAccess == .off { world.appFullAccess = .unconfirmed }
            if machine.step == .keyboard {
                let opened = machine.openedSettingsOnKeyboardScreen
                machine.returnedFromSettingsOnKeyboard(keyboardAdded: world.keyboardAdded == true)
                keyboardStepGlue(machine, &world)
                return "returnToApp(opened: \(opened), added: \(String(describing: world.keyboardAdded)))"
            } else if machine.step == .practice {
                machine.beginPracticeCheck()
                world.silentSince = nil
                world.tellReportedSinceCheck = false
                world.fieldFocused = true
                practicePoll(machine, &world)
            }
        case .relaunch:
            // iOS ended Tell (often while it waited behind Settings); the page and the
            // short-lived Settings flag come back from UserDefaults.
            let step = machine.step
            machine = OnboardingStateMachine(initialStep: step, microphoneGranted: true, fullAccess: world.appFullAccess, defaults: defaults)
            world.inSettings = false
            if world.appFullAccess == .off { world.appFullAccess = .unconfirmed }
            if step == .keyboard {
                let opened = machine.openedSettingsOnKeyboardScreen
                if opened {
                    machine.returnedFromSettingsOnKeyboard(keyboardAdded: world.keyboardAdded == true)
                }
                keyboardStepGlue(machine, &world)
                return "relaunch(opened: \(opened), added: \(String(describing: world.keyboardAdded)))"
            } else if step == .practice {
                enteredPractice(machine, &world)
            }
        case .tapContinueToTry:
            guard machine.step == .keyboard, !world.inSettings else { return nil }
            let guide = KeyboardGuide.resolve(added: world.keyboardAdded, access: world.appFullAccess)
            let actions = OnboardingKeyboardActions.resolve(guide: guide, openedSettings: machine.openedSettingsOnKeyboardScreen)
            guard actions.primary == .continueToTry || actions.secondary == .continueToTry else { return nil }
            machine.advanceFromKeyboardConfirmed()
            enteredPractice(machine, &world)
        case .focusField:
            guard machine.step == .practice, !world.inSettings else { return nil }
            world.fieldFocused.toggle()
            practicePoll(machine, &world)
        case .switchKeyboard:
            guard machine.step == .practice, !world.inSettings else { return nil }
            let others: [ActiveKeyboard] = world.tellListed ? [.apple, .tell, .tell, .thirdParty] : [.apple, .thirdParty]
            world.active = rng.pick(others.filter { $0 != world.active })
            practicePoll(machine, &world)
            return "switchKeyboard(\(world.active))"
        case .tick:
            let dt = rng.pick([0.15, 0.25, 0.3, 0.5])
            world.now += dt
            practicePoll(machine, &world)
            keyboardStepGlue(machine, &world)
            return "tick(\(dt))"
        case .typeManually:
            guard machine.step == .practice, world.fieldFocused, !world.inSettings else { return nil }
            let old = machine.practiceText
            let new = old + (old.isEmpty ? "" : " ") + rng.pick(["eins", "zwei drei", "Hallo", "Kaffee"])
            machine.practiceText = new
            machine.handlePracticeTextChange(from: old, to: new, tellKeyboardShown: world.tellReports)
            practicePoll(machine, &world)
        case .dictate:
            // Only Tell's keyboard with Full Access can dictate and write a receipt.
            guard machine.step == .practice, world.tellReports, !world.inSettings else { return nil }
            world.receipts += 1
            let id = "receipt-\(world.receipts)"
            world.lastReceipt = id
            let old = machine.practiceText
            machine.practiceText = old + " Soll ich dir einen Kaffee mitbringen?"
            machine.handlePracticeTextChange(from: old, to: machine.practiceText, tellKeyboardShown: true)
            machine.notePracticeDictationInserted(resultID: id)
            world.dictatedSincePractice = true
            practicePoll(machine, &world)
        case .replayOldReceipt:
            // The keyboard's last insert, seen again (relaunch, poll): never a new hit.
            guard machine.step == .practice, let id = world.lastReceipt else { return nil }
            machine.notePracticeDictationInserted(resultID: id)
        case .later:
            guard machine.step != .speak, rng.chance(25) else { return nil }
            machine.later()
            world.finished = true
        }
        return action.rawValue
    }

    /// The hard invariants, checked after every step.
    private func violations(_ machine: OnboardingStateMachine, _ world: World, lastAction: String) -> [String] {
        guard !world.finished, !world.inSettings else { return [] }
        var broken: [String] = []
        if lastAction.contains("(opened: true, added: Optional(true))"), machine.step != .practice {
            broken.append("back from Settings with Tell listed stayed on step \(machine.step) (grey ③)")
        }
        if machine.step == .keyboard || machine.step == .practice,
           world.appFullAccess != .on, !isHit(machine), settingsPaths(machine, world).isEmpty {
            broken.append("Full Access \(world.appFullAccess) on \(machine.step) without a way to Settings")
        }
        if machine.step == .practice, isHit(machine), !world.dictatedSincePractice {
            broken.append("„Treffer.“ without a real keyboard dictation")
        }
        if machine.step == .practice, world.appFullAccess != .on, !isHit(machine),
           let since = world.silentSince, world.now - since >= OnboardingStateMachine.extensionWithoutReportGrace,
           machine.practiceGuidance != .unknownKeyboard {
            broken.append("silent \(world.active) keyboard for \(world.now - since) s shows \(machine.practiceGuidance)")
        }
        if machine.step == .practice, machine.practiceGuidance == .enableFullAccess,
           !world.tellReportedSinceCheck, world.appFullAccess != .off {
            broken.append("„Tell ist aktiv“ without a report from Tell, \(world.active) keyboard")
        }
        let sheet = SetupNextStep.resolve(added: world.keyboardAdded, access: world.appFullAccess, microphone: true, model: true)
        if world.keyboardAdded != true || world.appFullAccess != .on, !sheet.offersSettings {
            broken.append("setup sheet on \(sheet) without a way to Settings")
        }
        return broken
    }

    // MARK: - Random paths

    // fängt: Neuinstallation bleibt nach „Einstellungen öffnen“ → Tell + Vollzugriff an → zurück auf
    // Screen 2 mit grauer ③ hängen; ein Zustand ohne Weg in die Einstellungen; Tippen als „Treffer.“;
    // stumme Tell-Tastatur ohne Weg in die Einstellungen; Gboard oder SwiftKey als „Tell ist aktiv“;
    // Einrichtungs-Sheet ohne „Einstellungen öffnen“.
    func testRandomOnboardingPathsInUnprivilegedIOSKeepAllInvariants() {
        var counts: [Action: Int] = [:]
        var returnsWithTellListed = 0
        var hits = 0
        var silentThirdParty = 0
        var failures = 0
        for index in 0..<Self.randomPaths {
            let seed = XorShift64.seed(base: Self.baseSeed, index: index)
            var rng = XorShift64(seed: seed)
            var trace = MBTTrace(suite: "OnboardingStateMachineMBT", seed: seed)
            let (defaults, suite) = freshDefaults()
            defer { UserDefaults().removePersistentDomain(forName: suite) }
            var world = World()
            world.listReadable = rng.chance(85)
            // Some paths start with Tell already listed from an earlier install.
            world.tellListed = rng.chance(20)
            var machine = OnboardingStateMachine(initialStep: .speak, microphoneGranted: true, defaults: defaults)
            path: for _ in 0..<Self.stepsPerPath {
                guard !world.finished else { break path }
                var action = rng.pick(Action.allCases)
                // Bias towards the real flow so most paths reach Settings and the practice.
                if rng.chance(35) {
                    if world.inSettings {
                        action = rng.pick([.toggleTell, .toggleFullAccess, .returnToApp, .returnToApp, .relaunch])
                    } else if machine.step == .keyboard {
                        // „Weiter zum Ausprobieren“ only shows for a listed, unconfirmed Tell before
                        // any Settings visit (the return now advances by itself), so ask for it often.
                        action = rng.pick([.openSettings, .openSettings, .tapContinueToTry])
                    } else if machine.step == .practice, world.tellReports {
                        action = rng.pick([.dictate, .dictate, .replayOldReceipt, .typeManually, .tick])
                    } else if machine.step == .practice, world.silentSince != nil {
                        // Stay long enough under a silent keyboard for the grace to run out.
                        action = rng.pick([.tick, .tick, .tick, .practiceSettingsLink, .switchKeyboard, .typeManually])
                    } else if machine.step == .practice {
                        action = rng.pick([.switchKeyboard, .tick, .practiceSettingsLink, .focusField, .typeManually])
                    }
                }
                guard let label = perform(action, machine: &machine, world: &world, defaults: defaults, rng: &rng) else { continue }
                counts[action, default: 0] += 1
                trace.record(label)
                if label.contains("(opened: true, added: Optional(true))") { returnsWithTellListed += 1 }
                if let broken = violations(machine, world, lastAction: label).first {
                    XCTFail(trace.failure(broken))
                    failures += 1
                    break path
                }
                if isHit(machine) { hits += 1 }
                if world.active == .thirdParty, machine.practiceGuidance == .unknownKeyboard { silentThirdParty += 1 }
            }
        }
        XCTAssertGreaterThan(returnsWithTellListed, 60, "the Settings round trip must really be exercised")
        XCTAssertGreaterThan(hits, 20, "real dictations must reach „Treffer.“")
        XCTAssertGreaterThan(silentThirdParty, 20, "Gboard & Co. must really sit silent under the field")
        for action in Action.allCases {
            XCTAssertGreaterThan(counts[action, default: 0], 10, "\(action) too rare")
        }
        print("OnboardingStateMachineMBT: \(Self.randomPaths) paths, \(returnsWithTellListed) Settings returns with Tell listed, \(hits) hit steps, \(failures) failing")
    }

    // MARK: - Exhaustive state space

    private enum PracticeInput: String, CaseIterable { case none, typed, receipt }

    // fängt: irgendeine Kombination aus keyboardAdded × fullAccess × Settings-Besuch × Extension ×
    // Tastatur sichtbar × Eingabe, in der Screen 2 hängen bleibt, ein Einstellungen-Weg fehlt, Tippen
    // „Treffer.“ auslöst oder die stumme Extension nicht zu `.unknownKeyboard` führt.
    func testExhaustiveKeyboardAndPracticeStateSpace() {
        var combinations = 0
        let (defaults, suite) = freshDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        for added in [Bool?.none, false, true] {
            for access in [KeyboardFullAccess.unconfirmed, .off, .on] {
                for opened in [false, true] {
                    for extensionActive in [false, true] {
                        for shown in [false, true] {
                            for input in PracticeInput.allCases {
                                combinations += 1
                                let label = "added \(String(describing: added)) access \(access) opened \(opened) ext \(extensionActive) shown \(shown) input \(input)"
                                defaults.removePersistentDomain(forName: suite)
                                checkKeyboardStep(added: added, access: access, opened: opened, defaults: defaults, label: label)
                                checkPracticeStep(access: access, extensionActive: extensionActive, shown: shown,
                                                  input: input, defaults: defaults, label: label)
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(combinations, 3 * 3 * 2 * 2 * 2 * 3)
        print("OnboardingStateMachineMBT exhaustive: \(combinations) combinations")
    }

    private func checkKeyboardStep(added: Bool?, access: KeyboardFullAccess, opened: Bool, defaults: UserDefaults, label: String) {
        let machine = OnboardingStateMachine(initialStep: .keyboard, microphoneGranted: true, fullAccess: access, defaults: defaults)
        let guide = KeyboardGuide.resolve(added: added, access: access)
        let sheet = SetupNextStep.resolve(added: added, access: access, microphone: true, model: true)
        XCTAssertEqual(sheet.offersSettings, added != true || access != .on, "setup sheet: \(label)")
        let before = OnboardingKeyboardActions.resolve(guide: guide, openedSettings: false)
        if access != .on {
            let rows = (0..<3).filter(guide.rowOpensSettings)
            XCTAssertTrue(before.primary == .openSettings || before.secondary == .openSettings || !rows.isEmpty,
                          "no way to Settings on step 2 before the visit: \(label)")
        }
        // Before any Settings visit only confirmed Full Access moves on by itself.
        XCTAssertEqual(machine.canAutoAdvanceFromKeyboard(keyboardAdded: added == true, fullAccess: access),
                       added == true && access == .on, "auto-advance before a Settings visit: \(label)")
        guard opened else { return }
        machine.markOpenedSettingsFromKeyboard()
        let during = OnboardingKeyboardActions.resolve(guide: guide, openedSettings: true)
        if access != .on {
            XCTAssertTrue(during.primary == .openSettings || during.secondary == .openSettings
                          || (0..<3).contains(where: guide.rowOpensSettings),
                          "no way back to Settings after the visit: \(label)")
        }
        machine.returnedFromSettingsOnKeyboard(keyboardAdded: added == true)
        let advances = machine.canAutoAdvanceFromKeyboard(keyboardAdded: added == true, fullAccess: access)
        XCTAssertEqual(advances, added == true, "return from Settings: \(label)")
        XCTAssertEqual(machine.keyboardReturnedWithoutAdding, added != true, "keyboard list hint: \(label)")
        if advances {
            machine.advanceFromKeyboardConfirmed()
            XCTAssertEqual(machine.step, .practice, label)
            XCTAssertFalse(OnboardingProgress.openedSettingsOnKeyboard(defaults: defaults), "flag cleared: \(label)")
        }
    }

    private func checkPracticeStep(
        access: KeyboardFullAccess, extensionActive: Bool, shown: Bool, input: PracticeInput,
        defaults: UserDefaults, label: String
    ) {
        let t0: TimeInterval = 5_000
        let machine = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true, fullAccess: access,
                                             practiceStartedAt: t0, defaults: defaults)
        machine.updatePracticeEnvironment(fullAccess: access, keyboardShown: shown)
        machine.notePracticeBaselineResult("baseline-\(label)")
        switch input {
        case .none:
            break
        case .typed:
            for (old, new) in [("", "eins"), ("eins", "eins zwei"), ("eins zwei", "eins zwei drei"), ("eins zwei drei", "eins zwei drei vier")] {
                machine.practiceText = new
                machine.handlePracticeTextChange(from: old, to: new, tellKeyboardShown: shown)
            }
            // An old receipt seen again never turns typing into a hit.
            machine.notePracticeDictationInserted(resultID: "baseline-\(label)")
        case .receipt:
            machine.practiceText = "Soll ich dir einen Kaffee mitbringen?"
            machine.handlePracticeTextChange(from: "", to: machine.practiceText, tellKeyboardShown: shown)
            machine.notePracticeDictationInserted(resultID: "fresh-\(label)")
        }
        // The silent-extension watcher, over more than its grace.
        for step in 0...4 {
            machine.notePracticeKeyboardMode(extensionActive: extensionActive, tellReported: shown || access == .on,
                                             now: t0 + Double(step) * 0.15)
        }
        let guidance = machine.practiceGuidance
        let hit: Bool = if case .hit = guidance { true } else { false }
        if input != .receipt {
            XCTAssertFalse(hit, "typing or an old receipt became „Treffer.“: \(label)")
        } else {
            XCTAssertTrue(hit, "a fresh receipt with a changed field is the hit: \(label)")
        }
        if access != .on, !hit {
            XCTAssertTrue(machine.practiceShowsSettingsLink || machine.practiceShowsSettingsButton,
                          "no way to Settings on step 3: \(label) → \(guidance)")
        }
        if extensionActive, !shown, access == .unconfirmed, !hit {
            XCTAssertEqual(guidance, .unknownKeyboard, "silent extension: \(label)")
        }
        if guidance == .enableFullAccess {
            XCTAssertEqual(access, .off, "„Tell ist aktiv“ needs a report from Tell: \(label)")
        }
        if access == .off, !hit {
            XCTAssertEqual(guidance, .enableFullAccess, "reported off: \(label)")
        }
    }
}
