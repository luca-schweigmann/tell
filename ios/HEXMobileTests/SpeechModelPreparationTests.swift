import AVFAudio
import Speech
import UIKit
import XCTest
@testable import Tell

@MainActor
final class SpeechModelPreparationTests: DictationControllerTestCase {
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
