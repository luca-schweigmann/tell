import AVFAudio
import Speech
import UIKit
import XCTest
@testable import Tell

/// Cohere's place in a load beside the usual engine: stays in `prepare` until `gate` finishes.
private actor GatedModel: LocalTranscribing {
    nonisolated let engine: DictationEngine = .cohereNano
    let languageName = "German"
    nonisolated let preparing = XCTestExpectation(description: "Preparing")
    nonisolated let gate: AsyncStream<Void>.Continuation
    private let opened: AsyncStream<Void>

    init() {
        let stream = AsyncStream<Void>.makeStream()
        opened = stream.stream
        gate = stream.continuation
    }

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {
        preparing.fulfill()
        for await _ in opened {}
    }

    func transcribe(_ audioURL: URL) async throws -> String { "" }
}

@MainActor
final class SpeechModelPreparationTests: DictationControllerTestCase {
    /// Best accuracy, Apple, Best accuracy again while the first load still runs: the second
    /// choice counts, its status stays, and the two never load at once.
    func testSwitchingBackToCohereDuringItsOldLoadStillLoadsIt() async throws {
        let usual = ControlledTranscriber()
        let first = GatedModel(), second = GatedModel(), ignored = GatedModel()
        ignored.preparing.isInverted = true
        let controller = DictationController(
            audio: FakeAudioManager(),
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: usual,
            transcriberFactory: { usual },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
        controller.loadCohereNanoBeside(language: "de", candidate: first)
        await fulfillment(of: [first.preparing], timeout: 5)
        controller.loadCohereNanoBeside(language: "de", candidate: ignored)
        XCTAssertEqual(controller.cohereNanoBesideLoad?.generation, controller.modelPrepGeneration, "one load at a time")

        // What `cohereNanoChanged` does for Apple while Cohere only loads beside it.
        controller.modelPrepGeneration &+= 1
        controller.loadCohereNanoBeside(language: "de", candidate: second)
        XCTAssertEqual(controller.cohereNanoBesideLoad?.generation, controller.modelPrepGeneration, "the switch back counts")

        first.gate.finish()
        await fulfillment(of: [second.preparing], timeout: 5)
        XCTAssertTrue(controller.transcriber === usual, "the replaced load changes nothing")
        XCTAssertEqual(controller.cohereDownload.state, .loading, "nor does it clear the new load's status")
        XCTAssertNotNil(controller.cohereNanoBesideLoad)

        second.gate.finish()
        try await waitUntil { controller.cohereNanoBesideLoad == nil }
        XCTAssertTrue(controller.transcriber === second)
        XCTAssertEqual(controller.engine, .cohereNano)
        XCTAssertEqual(controller.cohereDownload.state, .idle)
        await fulfillment(of: [ignored.preparing], timeout: 0.1)
    }

    /// After „Später“ History showed Set up twice: in the row on top and on the button below.
    func testHistoryOffersSetupExactlyOnce() async throws {
        let row = HistorySetup.showsSetupRow
        XCTAssertFalse(row(4, false, true), "no model: the button below says Set up")
        XCTAssertTrue(row(3, false, false), "the button dictates or shows progress: the row keeps setup in reach")
        XCTAssertFalse(row(1, true, false), "Ready now is on: its switch stays")
        XCTAssertFalse(row(0, false, false), "nothing left to set up")

        let model = ControlledTranscriber()
        let controller = DictationController(
            audio: FakeAudioManager(),
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: model,
            transcriberFactory: { model },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
        XCTAssertTrue(controller.primaryActionPreparesModel)
        let steps = KeyboardSetupMonitor().stepsLeft(modelReady: controller.setupModelReady(keyboard: KeyboardSpeechPreparation()))
        XCTAssertFalse(row(steps, controller.keyboardSessionEnabled, controller.primaryActionPreparesModel),
                       "the toolbar has no second setup button")

        var opened = 0
        controller.performPrimaryAction { opened += 1 }
        XCTAssertEqual(opened, 1, "the button also leads to the keyboard and the microphone")
        try await waitUntil { controller.preparationTask == nil }
        XCTAssertEqual(controller.phase, .ready, "and gets the model")
    }

    func testAPreparationThatSaysNothingEndsInPlainWordsWithTryAgain() async throws {
        let stuck = SilentTranscriber()
        let working = ControlledTranscriber()
        var factory: [any LocalTranscribing] = [stuck, working]
        let controller = DictationController(
            audio: FakeAudioManager(),
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: working,
            transcriberFactory: { factory.removeFirst() },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
        controller.preparationLimits = (.milliseconds(600), .milliseconds(600))
        controller.prepareModel()
        XCTAssertEqual(controller.phase, .preparingModel)
        XCTAssertEqual(controller.modelPreparation.detail, "Checking the speech model")
        try await waitUntil(seconds: 2) { controller.phase != .preparingModel }
        XCTAssertEqual(controller.phase, .failed("The speech model isn't ready. Try again."), "never a spinner for good")

        // The preparation Hex gave up on is cancelled, so it can't publish after the failure.
        await fulfillment(of: [stuck.cancelled], timeout: 1)
        let cancelled = await stuck.preparationCancelled
        XCTAssertTrue(cancelled)

        // Try again (Set up) starts a new preparation, which gets ready.
        controller.performPrimaryAction()
        try await waitUntil { controller.preparationTask == nil }
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertTrue(factory.isEmpty)
    }

    func testBackToAppleDeletesCohereAndNothingElse() async throws {
        let files = FileManager.default
        try XCTSkipIf(files.fileExists(atPath: CohereNanoModel.directory.path), "a real download is here")
        let settings = CohereNanoSettings()
        let wasEnabled = settings.isEnabled
        let other = SpeechModelStore.root.appendingPathComponent("other-\(UUID().uuidString)")
        defer {
            try? files.removeItem(at: CohereNanoModel.directory)
            try? files.removeItem(at: other)
            settings.isEnabled = wasEnabled
        }
        // Full size, no content: they take no room.
        for file in CohereNanoModel.files {
            let url = CohereNanoModel.directory.appendingPathComponent(file.path)
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(file.size))
            try handle.close()
        }
        try Data([1]).write(to: other)
        XCTAssertTrue(CohereNanoModel.hasCachedModel())
        let controller = DictationController(
            audio: FakeAudioManager(),
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: ControlledTranscriber(),
            transcriberFactory: { ControlledTranscriber() },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
        settings.isEnabled = true
        controller.setCohereNano(enabled: false, deletingModel: true)
        try await waitUntil { !files.fileExists(atPath: CohereNanoModel.directory.path) }
        XCTAssertTrue(files.fileExists(atPath: other.path), "only Cohere's own folder")
        XCTAssertFalse(settings.isEnabled)
        try await waitUntil { controller.preparationTask == nil }
    }

    func testADownloadCutOffInTheBackgroundStartsAgainOnReturn() async throws {
        let failing = UnpreparableTranscriber(error: ParakeetTranscriber.TranscriberError.downloadFailed)
        let working = ControlledTranscriber()
        var made = 0
        let controller = DictationController(
            audio: FakeAudioManager(),
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: working,
            transcriberFactory: {
                made += 1
                return made == 1 ? failing : working
            },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
        controller.appMovedToBackground()
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }
        guard case .failed = controller.phase else { return XCTFail("\(controller.phase)") }

        controller.appBecameActive()
        try await waitUntil { controller.preparationTask == nil }
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(made, 2)

        controller.appBecameActive()
        try await waitUntil { controller.preparationTask == nil }
        XCTAssertEqual(made, 2, "once")
    }

    /// A model switch changed while Tell was away (the keyboard, a sync, a profile) decides on
    /// return, and only when it matters: the engine it turned off is replaced once.
    func testComingBackFollowsAModelSwitchChangedMeanwhile() async throws {
        var switches = DictationController.EngineSettings(multilingual: false, cohereNano: true)
        var made = 0
        let audio = FakeAudioManager()
        let controller = DictationController(
            audio: audio,
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: ControlledTranscriber(),
            transcriberFactory: {
                made += 1
                return made == 1 ? CohereStandIn() : ControlledTranscriber()
            },
            autoPrepareOnInit: false,
            recordings: .forTest(),
            engineSettings: { switches }
        )
        controller.setWarmDuration(.off)
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }
        XCTAssertEqual(controller.engine, .cohereNano)

        controller.appMovedToBackground()
        controller.appBecameActive()
        XCTAssertNil(controller.preparationTask, "nothing changed")
        XCTAssertEqual(made, 1)

        controller.appMovedToBackground()
        switches.cohereNano = false
        controller.appBecameActive()
        try await waitUntil { controller.preparationTask == nil }
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(controller.engine, .appleSpeech, "the engine switched off no longer dictates")
        XCTAssertEqual(made, 2)

        // Switched on: it gets ready beside the engine that dictates, which stays ready.
        controller.appMovedToBackground()
        switches.multilingual = true
        controller.appBecameActive()
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertNil(controller.preparationTask)
        XCTAssertEqual(made, 2)
        XCTAssertFalse(audio.isKeepaliveRunning, "following a switch never touches the audio session")
    }

    func testComingBackFollowsTheLanguageTheKeyboardSwitchedTo() async throws {
        let languages = LanguageSettings(defaults: defaults)
        languages.dictationLanguage = "en-US"
        var made = 0
        let controller = DictationController(
            audio: FakeAudioManager(),
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: ControlledTranscriber(),
            transcriberFactory: {
                made += 1
                return ControlledTranscriber()
            },
            autoPrepareOnInit: false,
            languageSettings: languages,
            recordings: .forTest()
        )
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }
        controller.appMovedToBackground()
        languages.dictationLanguage = "de-DE"
        controller.appBecameActive()
        try await waitUntil { controller.preparationTask == nil }
        XCTAssertEqual(controller.dictationLanguage, "de-DE")
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(made, 2)
        controller.appBecameActive()
        XCTAssertNil(controller.preparationTask, "once")
    }

    func testAParakeetLoadThatEndedHexIsNotRepeatedAtLaunch() {
        let loads = ParakeetLoadGuard(defaults: defaults)
        loads.noteLaunch()
        XCTAssertFalse(loads.lastLoadWasInterrupted)

        // iOS ends Hex while Core ML compiles (or ends it in the background, or it is swiped
        // away): one ended load is no evidence, and the next launch loads it again.
        loads.begin()
        let nextLaunch = ParakeetLoadGuard(defaults: defaults)
        nextLaunch.noteLaunch()
        XCTAssertFalse(nextLaunch.lastLoadWasInterrupted, "Hex ended once mid-load: tried again")

        // The same again: two in a row set it aside.
        nextLaunch.begin()
        nextLaunch.noteLaunch()
        XCTAssertTrue(nextLaunch.lastLoadWasInterrupted)

        nextLaunch.begin()
        nextLaunch.end(loaded: false)
        nextLaunch.noteLaunch()
        XCTAssertTrue(nextLaunch.lastLoadWasInterrupted, "a failed load keeps it")
        nextLaunch.begin()
        nextLaunch.end(loaded: true)
        XCTAssertFalse(nextLaunch.lastLoadWasInterrupted, "a load that worked clears it")
    }

    /// One interrupted load before an update and one after it set the downloaded model aside.
    func testAnUpdateStartsTheInterruptedLoadCountAgain() {
        func guardOn(_ build: String) -> ParakeetLoadGuard {
            ParakeetLoadGuard(model: ParakeetUltraTranscriber.loadGuardModel, defaults: defaults, build: build)
        }
        let before = guardOn("148")
        before.noteLaunch()
        before.begin()
        // The update ends build 148 mid-load; build 149 launches.
        let after = guardOn("149")
        after.noteLaunch()
        XCTAssertFalse(after.lastLoadWasInterrupted, "a load the update ended is no strike")
        after.begin()
        after.noteLaunch()
        XCTAssertFalse(after.lastLoadWasInterrupted, "one strike on this build tries again")
        after.begin()
        after.noteLaunch()
        XCTAssertTrue(after.lastLoadWasInterrupted, "two in a row on one build still set it aside")

        // Strikes counted before an update never carry over, even from a build that kept no record.
        let legacy = guardOn("150")
        defaults.removeObject(forKey: "\(ParakeetUltraTranscriber.loadGuardModel).loadCountBuild")
        defaults.set(1, forKey: "\(ParakeetUltraTranscriber.loadGuardModel).loadInterruptions")
        defaults.set(Date().timeIntervalSince1970, forKey: "\(ParakeetUltraTranscriber.loadGuardModel).loadStartedAt")
        legacy.noteLaunch()
        XCTAssertFalse(legacy.lastLoadWasInterrupted)
        legacy.begin()
        legacy.noteLaunch()
        XCTAssertFalse(legacy.lastLoadWasInterrupted, "the old build's strike was forgotten")
    }

    func testASetAsideParakeetLoadTriesAgainNextDayOrNextBuild() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var now = start
        func guardAt(build: String = "126") -> ParakeetLoadGuard {
            ParakeetLoadGuard(defaults: defaults, build: build, now: { now })
        }
        guardAt().setAside()
        XCTAssertTrue(guardAt().lastLoadWasInterrupted)
        XCTAssertFalse(guardAt(build: "127").lastLoadWasInterrupted, "a new build tries again")
        now = start.addingTimeInterval(ParakeetLoadGuard.setAsideDuration + 1)
        XCTAssertFalse(guardAt().lastLoadWasInterrupted, "a day later it tries again")

        // An older build's lasting flag gives the load another try.
        defaults.set(true, forKey: "parakeet.loadInterrupted")
        let upgraded = guardAt()
        upgraded.noteLaunch()
        XCTAssertFalse(upgraded.lastLoadWasInterrupted)
        XCTAssertNil(defaults.object(forKey: "parakeet.loadInterrupted"))
    }
}

private actor CohereStandIn: LocalTranscribing {
    nonisolated let engine: DictationEngine = .cohereNano
    let languageName = "English"
    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {}
    func transcribe(_ audioURL: URL) async throws -> String { "" }
}
