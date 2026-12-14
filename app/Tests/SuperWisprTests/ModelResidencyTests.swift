import Foundation
import XCTest
@testable import SuperWispr

private actor DormantModel: CohereResidency {
    var loadedBackend: CohereBackend? = .metal
    var sleeping = false
    var hasWordTimes: Bool { true }
    private(set) var reloads = 0
    private var blocked: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func warmUp() {}
    func sleepIfIdle() -> Bool {
        guard loadedBackend != nil else { return false }
        sleeping = true
        loadedBackend = nil
        return true
    }
    func resumeIfNeeded() {
        guard sleeping else { return }
        reloads += 1
        sleeping = false
        loadedBackend = .metal
    }
    func waitForJob() async {
        if blocked == nil { await withCheckedContinuation { started = $0 } }
    }
    func finishJob() {
        blocked?.resume()
        blocked = nil
    }
    func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval) async throws -> CohereResult {
        await withCheckedContinuation { continuation in
            blocked = continuation
            started?.resume()
            started = nil
        }
        return CohereResult(text: "Probe", ms: 1, backend: .metal)
    }
}

@MainActor
final class ModelResidencyTests: XCTestCase {
    func testActiveRecognitionProtectsBothModelsThenReleasesGateAndWakesOnce() async throws {
        let local = LocalSTT(fallbackCandidates: { [] })
        let model = DormantModel()
        await local.configure(engine: { CohereConfig(engine: .cohereNano) }, cohere: model)
        // Leerer Manager ohne Modellgewichte. Das echte Ladetor hält den zusätzlichen Verweis.
        let gate = await local.loadGate
        _ = try await gate.load(timeout: 5) {
            LocalSTT.Loaded(asr: .init(config: .default), dir: FileManager.default.temporaryDirectory, started: Date())
        }
        let job = Task { try await local.transcribe(samples: [0.2], gate: .off) }
        await model.waitForJob()
        let releasedDuringJob = await local.releaseFallbackIfIdle()
        let unloadedDuringJob = await local.unloadIfIdle(after: .zero)
        let retained = await gate.value != nil
        XCTAssertFalse(releasedDuringJob)
        XCTAssertFalse(unloadedDuringJob)
        XCTAssertTrue(retained)
        await model.finishJob()
        let result = try await job.value
        XCTAssertEqual(result.engine, CohereBackend.metal.statusName)

        let released = await local.releaseFallbackIfIdle()
        let cleared = await gate.value == nil
        let early = await local.unloadIfIdle()
        XCTAssertTrue(released)
        XCTAssertTrue(cleared)
        XCTAssertFalse(early)
        let idle = await local.unloadIfIdle(after: .zero)
        let sleeping = await local.readiness()
        XCTAssertTrue(idle)
        XCTAssertTrue(sleeping.sleeping)
        XCTAssertNil(sleeping.backend)
        let available = await local.isReady
        XCTAssertTrue(available)
        await local.resumeOnIntent(warm: false)
        await local.resumeOnIntent(warm: false)
        let resumed = await local.readiness()
        let reloads = await model.reloads
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(resumed.backend, .metal)
        XCTAssertFalse(resumed.sleeping)
    }

    /// Der Wecker startet am Ende der Aufnahme, die Erkennung endet danach. Wer nur die
    /// Restzeit wartet, entlädt beim ersten Versuch statt erst eine volle Frist später.
    func testWaitingOnlyTheRemainderUnloadsOnFirstTry() async throws {
        let local = LocalSTT(fallbackCandidates: { [] })
        let model = DormantModel()
        await local.configure(engine: { CohereConfig(engine: .cohereNano) }, cohere: model)
        let delay: Duration = .milliseconds(400)
        let timerStart = ContinuousClock.now
        let job = Task { try await local.transcribe(samples: [0.2], gate: .off) }
        await model.waitForJob()
        try await Task.sleep(for: .milliseconds(200))
        await model.finishJob()
        _ = try await job.value

        try await Task.sleep(until: timerStart + delay, clock: .continuous)
        try await Task.sleep(for: await local.idleRemaining(of: delay))
        let unloaded = await local.unloadIfIdle(after: delay)
        XCTAssertTrue(unloaded)
        let done = await local.idleRemaining(of: delay)
        XCTAssertEqual(done, .zero)
    }

    func testSelectedFallbackAndMissingCoherePreventRelease() async {
        let local = LocalSTT(fallbackCandidates: { [] })
        let model = DormantModel()
        await local.configure(engine: { .parakeet }, cohere: model)
        let released = await local.releaseFallbackIfIdle()
        let unloaded = await local.unloadIfIdle(after: .zero)
        XCTAssertFalse(released)
        XCTAssertFalse(unloaded)
        _ = await model.sleepIfIdle()
        await local.configure(engine: { CohereConfig(engine: .cohereNano) }, cohere: model)
        let missing = await local.releaseFallbackIfIdle()
        XCTAssertFalse(missing)
    }
}
