import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import SuperWispr

/// Erster Start und App-Shot bleiben nie stecken: Tasten, Download, neuer Ladeversuch, Probe und Freigabe.
@MainActor
final class OnboardingRecoveryTests: XCTestCase {
    // MARK: App-Shot ohne Aufnahme

    private static let shotKey = 96   // F5
    private static let shotKeys = ["S": 1, "C": 8, "B": 11, "D": 2, "Y (US: Z)": 6, "Z (US: Y)": 16, "Leertaste": 49, "Tab": 48, "⌫": 51]

    private func startedShot(_ mode: ActivationMode) -> TriggerEngine {
        var config = TriggerConfig()
        config.t3Quick = DictationBinding(trigger: .key(keyCode: Self.shotKey, modifiers: 0), mode: mode)
        var engine = TriggerEngine(config: config)
        XCTAssertEqual(engine.handle(.keyDown(keyCode: Self.shotKey, flags: 0, isRepeat: false, t: 1)).actions, [.startT3])
        return engine
    }

    func testRefusedAppShotGivesEveryKeyBack() {
        for mode in [ActivationMode.toggle, .auto, .hold] {
            let running = startedShot(mode)
            for (name, key) in Self.shotKeys {
                var active = running
                active.settle(started: true)
                XCTAssertTrue(active.handle(.keyDown(keyCode: key, flags: 0, isRepeat: false, t: 2)).swallow,
                              "\(name) steuert den laufenden App-Shot (\(mode))")

                var refused = running
                refused.settle(started: false)
                XCTAssertEqual(refused.handle(.keyDown(keyCode: key, flags: 0, isRepeat: false, t: 2)), .init(),
                               "\(name) bleibt nach verweigertem Start verschluckt (\(mode))")
                XCTAssertEqual(refused.handle(.keyUp(keyCode: key, flags: 0, t: 2.1)), .init(), "\(name) loslassen (\(mode))")
            }
        }
    }

    func testRefusedStartLeavesTheTriggerUsable() {
        var engine = startedShot(.toggle)
        XCTAssertEqual(engine.phase, .toggled(engine.config.dictation.count))
        engine.settle(started: false)
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertFalse(engine.isRecording)
        XCTAssertEqual(engine.handle(.keyUp(keyCode: Self.shotKey, flags: 0, t: 1.1)).actions, [])
        XCTAssertEqual(engine.handle(.keyDown(keyCode: Self.shotKey, flags: 0, isRepeat: false, t: 3)).actions, [.startT3],
                       "der nächste Druck startet, statt eine nie begonnene Aufnahme zu stoppen")
    }

    /// Zufällige Folgen aus Diktat, App-Shot, Esc und Tippen, jeder zweite Start wird verweigert. Modell: Es läuft nur, was
    /// wirklich gestartet ist, und ohne Aufnahme gehört jede Taste der App davor.
    func testRandomRefusalsNeverHoldKeys() {
        for i in 0..<300 {
            let seed = 0x7E11_4007 &+ UInt64(i) &* 0x9E37_79B9_7F4A_7C15
            var g = Rng(state: seed)
            var config = TriggerConfig()
            config.primary = DictationBinding(trigger: .key(keyCode: 97, modifiers: 0), mode: g.pick([.toggle, .auto, .hold]))
            config.t3Quick = DictationBinding(trigger: .key(keyCode: Self.shotKey, modifiers: 0), mode: g.pick([.toggle, .auto, .hold]))
            var engine = TriggerEngine(config: config)
            var recording = false, t: TimeInterval = 0
            var trace: [String] = []
            for step in 0..<g.int(4...30) {
                let key = g.pick([97, Self.shotKey, 53] + Self.shotKeys.values.sorted())
                let typed = key != 97 && key != Self.shotKey
                t += TimeInterval(g.int(50...1000)) / 1000
                let before = recording
                for down in [true, false] {
                    let r = engine.handle(down ? .keyDown(keyCode: key, flags: 0, isRepeat: false, t: t) : .keyUp(keyCode: key, flags: 0, t: t + 0.04))
                    for action in r.actions {
                        switch action {
                        case .start, .startT3:
                            recording = g.pick([true, false])
                            engine.settle(started: recording)
                        case .stop, .discard, .cancel: recording = false
                        default: break
                        }
                    }
                    trace.append("\(key)\(down ? "↓" : "↑")\(recording ? "●" : "")")
                    let ctx = "Seed 0x\(String(seed, radix: 16)) Schritt \(step): \(trace.joined(separator: " "))"
                    XCTAssertEqual(engine.isRecording, recording, "Engine und Aufnahme uneins, \(ctx)")
                    if typed, !before { XCTAssertFalse(r.swallow, "Taste verschluckt ohne Aufnahme, \(ctx)") }
                }
            }
        }
    }

    // MARK: Download

    func testSlowConnectionMayFinishTheModel() {
        let config = CohereSTT.downloadConfiguration()
        let bytes = CohereSTT.metalManifest.map(\.bytes).max() ?? 0
        XCTAssertGreaterThan(bytes, 480_000_000)
        XCTAssertGreaterThan(config.timeoutIntervalForResource, Double(bytes) * 8 / 1_000_000, "485 MB bei 1 Mbit/s")
        XCTAssertEqual(config.timeoutIntervalForRequest, 30, "ohne Datenfluss bleibt es bei 30 s")
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCache)
    }

    func testProgressStartsOverWithTheNextModel() {
        let progress = ModelDownloadProgress()
        XCTAssertNil(progress.value)
        progress.report(0.8)
        progress.report(0.5)
        XCTAssertEqual(progress.value, 0.8, "je Modell nur vorwärts")
        progress.nextModel()
        XCTAssertNil(progress.value)
        progress.report(0.1)
        XCTAssertEqual(progress.value, 0.1)
    }

    /// Echter Weg: Metal bricht bei 80 % ab, CoreML übernimmt und meldet 10 %.
    func testFallbackDownloadShowsItsOwnProgress() async throws {
        let models = FileManager.default.temporaryDirectory.appendingPathComponent("tell-progress-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: models) }
        let seen = Seen()
        let total = CohereSTT.metalManifest.reduce(Int64(0)) { $0 + $1.bytes }
        do {
            try await CohereSTT.downloadPreferredModel(
                paths: CohereModelPaths(models: models), metal4: true,
                fetchFile: { _, _, received in received(total * 8 / 10); throw Offline() },
                fetch: { _, report in report(0.1); throw Offline() },
                progress: ModelDownloadProgress { seen.append($0.value) })
            XCTFail("beide Quellen sind offline")
        } catch is Offline {}
        let values = seen.values
        let change = try XCTUnwrap(values.firstIndex(of: nil), "kein Wechsel gemeldet: \(values)")
        XCTAssertEqual(values[..<change].compactMap { $0 }.max() ?? 0, 0.8, accuracy: 0.03)
        XCTAssertEqual(Array(values[(change + 1)...]), [0, 0.1])
    }

    // MARK: Neuer Ladeversuch

    func testOfflineStartRetriesOnceThenStopsWhenReady() async {
        let clock = TestClock()
        var planned: [Bool] = []
        let retry = ModelRetry(sleep: { try await clock.sleep($0) }, onPlanned: { planned.append($0) })
        var attempts = 0
        retry.failed { attempts += 1; retry.ready() }
        await clock.advance(59)
        XCTAssertEqual(attempts, 0)
        await clock.advance(1)
        XCTAssertEqual(attempts, 1)
        await clock.advance(3600)
        XCTAssertEqual(attempts, 1, "bereit: kein weiterer Versuch")
        XCTAssertEqual(planned, [true, false])
    }

    func testRepeatedFailuresWaitFiveMinutes() async {
        let clock = TestClock()
        let retry = ModelRetry(sleep: { try await clock.sleep($0) })
        var attempts: [Int] = []
        @MainActor func fail() { retry.failed { attempts.append(clock.now); fail() } }
        fail()
        for _ in 0..<11 { await clock.advance(60) }
        XCTAssertEqual(attempts, [60, 360, 660])
        retry.ready()
        await clock.advance(3600)
        XCTAssertEqual(attempts, [60, 360, 660])
        fail()
        await clock.advance(60)
        XCTAssertEqual(attempts.last, 660 + 3600 + 60, "nach einem Erfolg wieder nach 60 s")
        retry.ready()
        await clock.advance(3600)
    }

    func testOnlyOneAttemptIsEverPlanned() async {
        let clock = TestClock()
        let retry = ModelRetry(sleep: { try await clock.sleep($0) })
        var attempts = 0
        retry.failed { attempts += 1 }
        retry.failed { attempts += 1 }   // von Hand neu geladen, wieder gescheitert
        await clock.advance(3600)
        XCTAssertEqual(attempts, 1)
        retry.failed { attempts += 1 }
        retry.ready()                    // Modell kam auf anderem Weg
        await clock.advance(3600)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(OnboardingCopy.modelRetrying, "Keine Verbindung? Tell versucht es gleich erneut.")
        XCTAssertTrue(OnboardingCopy.all.contains(OnboardingCopy.modelRetrying))
    }

    // MARK: Schritt 1

    func testWelcomeAlwaysOffersAWayOn() {
        let phases: [FirstSentence.Phase] = [.idle, .listening, .waiting, .recognizing, .result("Probe"), .silent, .failed, .unavailable]
        let onward: Set<WelcomeActions.Action> = [.next, .skip, .finish]
        for phase in phases {
            for ready in [false, true] {
                let a = welcomeActions(phase: phase, ready: ready, mic: true)
                let shown = Set([a.primary, a.secondary].compactMap { $0 })
                let ctx = "\(phase), Modell bereit: \(ready)"
                if phase == .listening {
                    XCTAssertEqual(a, WelcomeActions(primary: .stop, secondary: .discard), ctx)
                } else if phase == .recognizing {
                    XCTAssertEqual(a, WelcomeActions(primary: .discard), ctx)
                } else {
                    XCTAssertFalse(shown.isDisjoint(with: onward), "Wartefalle: \(ctx)")
                }
                XCTAssertFalse(shown.contains(.allowMic), ctx)
                if !ready {
                    XCTAssertFalse(a.offersTrial || shown.contains(.start), "Probe ohne Modell: \(ctx)")
                }
                let blocked = welcomeActions(phase: phase, ready: ready, mic: false)
                XCTAssertFalse(blocked.offersTrial || blocked.primary == .start, "Probe ohne Mikrofon: \(ctx)")
            }
            XCTAssertEqual(phase == .waiting || phase == .failed,
                           welcomeActions(phase: phase, ready: false, mic: true) == WelcomeActions(primary: .discard, secondary: .skip), "\(phase)")
        }
        XCTAssertEqual(welcomeActions(phase: .idle, ready: false, mic: true), WelcomeActions(primary: .next))
        XCTAssertEqual(welcomeActions(phase: .idle, ready: true, mic: true), WelcomeActions(primary: .start, secondary: .skip, offersTrial: true))
        XCTAssertEqual(welcomeActions(phase: .idle, ready: true, mic: false), WelcomeActions(primary: .allowMic))
    }

    // MARK: Neustart mitten im Onboarding

    func testRestartContinuesAtTheOpenStep() {
        for open in OnboardingStep.allCases {
            let step = OnboardingStep.start(mic: true, accessibility: true, resume: open)
            XCTAssertEqual(step, open == .permissions ? .key : open, "\(open)")
            // Ein fehlendes Recht geht immer vor
            XCTAssertEqual(OnboardingStep.start(mic: false, accessibility: true, resume: open), .welcome)
            XCTAssertEqual(OnboardingStep.start(mic: true, accessibility: false, resume: open), .permissions)
            // „Tell neu starten“ in Schritt 3: danach ist alles erlaubt und die Taste aktiv
            XCTAssertTrue(OnboardingStep.opensAtLaunch(shown: true, allGranted: true, hotkeyActive: true, openStep: open))
        }
        XCTAssertFalse(OnboardingStep.opensAtLaunch(shown: true, allGranted: true, hotkeyActive: true, openStep: nil))
        XCTAssertTrue(OnboardingStep.opensAtLaunch(shown: false, allGranted: true, hotkeyActive: true, openStep: nil))
        XCTAssertTrue(OnboardingStep.opensAtLaunch(shown: true, allGranted: false, hotkeyActive: true, openStep: nil))
        XCTAssertTrue(OnboardingStep.opensAtLaunch(shown: true, allGranted: true, hotkeyActive: false, openStep: nil))
    }

    func testOpenStepSurvivesTheProcess() throws {
        let suite = "onboarding-step-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(Settings(defaults: defaults).onboardingOpenStep)
        for step in OnboardingStep.allCases {
            Settings(defaults: defaults).onboardingOpenStep = step
            XCTAssertEqual(Settings(defaults: defaults).onboardingOpenStep, step)
        }
        Settings(defaults: defaults).onboardingOpenStep = nil
        XCTAssertNil(Settings(defaults: defaults).onboardingOpenStep)
        defaults.set(99, forKey: "onboardingOpenStep")
        XCTAssertNil(Settings(defaults: defaults).onboardingOpenStep)
    }

    /// Schließen beendet das Onboarding, Neustart und Beenden behalten den Schritt. Ohne Fenster, direkt am Delegate.
    func testOnlyClosingByHandForgetsTheOpenStep() throws {
        let suite = "onboarding-close-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(settings: Settings(defaults: defaults))
        let controller = PermissionsWindowController()
        func close() { controller.windowWillClose(Notification(name: NSWindow.willCloseNotification)) }

        for step in OnboardingStep.allCases {
            controller.bind(state)
            state.settings.onboardingOpenStep = step
            close()
            XCTAssertNil(state.settings.onboardingOpenStep, "von Hand geschlossen: \(step)")

            state.settings.onboardingOpenStep = step
            controller.relaunch { close() }
            XCTAssertEqual(state.settings.onboardingOpenStep, step, "Tell neu starten")
            close()
            XCTAssertNil(state.settings.onboardingOpenStep, "Neustart abgebrochen, dann von Hand geschlossen: \(step)")

            state.settings.onboardingOpenStep = step
            controller.preserveOpenStepForTermination()
            close()
            XCTAssertEqual(state.settings.onboardingOpenStep, step, "Tell beenden")

            controller.bind(state)
            close()
            XCTAssertNil(state.settings.onboardingOpenStep, "wieder gezeigt, dann von Hand geschlossen: \(step)")
        }
    }

    // MARK: Bedienungshilfen

    func testSecondClickOnlyOpensTheList() {
        let model = PermissionsModel(previewMic: true, accessibility: false)
        var resets = 0, opened = 0
        model.registerAccessibility = { resets += 1; opened += 1 }   // wie `requestAccessibilityAndOpenSettings`
        model.openAccessibilityList = { opened += 1 }
        model.requestAccessibility()
        model.requestAccessibility()
        XCTAssertEqual(resets, 1)
        XCTAssertEqual(opened, 2)
    }
}

private struct Offline: Error {}

/// Fester Zufall (xorshift), damit ein roter Seed wiederholbar ist
private struct Rng {
    var state: UInt64
    mutating func next() -> UInt64 {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return state
    }
    mutating func int(_ r: ClosedRange<Int>) -> Int { r.lowerBound + Int(next() % UInt64(r.count)) }
    mutating func pick<T>(_ xs: [T]) -> T { xs[int(0...(xs.count - 1))] }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Double?] = []
    var values: [Double?] { lock.withLock { list } }
    func append(_ value: Double?) { lock.withLock { list.append(value) } }
}

/// Uhr zum Vorstellen: `advance` weckt fällige Schläfer und lässt deren Aufgaben zu Ende laufen.
@MainActor
private final class TestClock {
    private(set) var now = 0
    private var sleepers: [(due: Int, wake: CheckedContinuation<Void, Never>)] = []

    func sleep(_ duration: Duration) async throws {
        let due = now + Int(duration.components.seconds)
        await withCheckedContinuation { sleepers.append((due, $0)) }
        try Task.checkCancellation()
    }

    func advance(_ seconds: Int) async {
        await settle()
        now += seconds
        let due = sleepers.filter { $0.due <= now }
        sleepers.removeAll { $0.due <= now }
        due.forEach { $0.wake.resume() }
        await settle()
    }

    private func settle() async { for _ in 0..<50 { await Task.yield() } }
}
