import XCTest
@testable import Tell

/// Release to inserted text in the keyboard's own dictation: what the probe log says, and
/// which phases keep the keyboard's 30 Hz poll on the main thread.
final class KeyboardReleaseLatencyTests: XCTestCase {
    func testOnlyPhasesWithAMovingLevelPollAt30Hz() {
        let result = KeyboardResult(id: "r", transcript: "Hallo.")
        let fast: [KeyboardLocalCapturePhase] = [
            .armed(jobID: "j"),
            .starting(jobID: "j"),
            .recording(jobID: "j", startedAt: 1),
        ]
        let slow: [KeyboardLocalCapturePhase] = [
            .idle,
            .transcribing(jobID: "j"),
            .finished(jobID: "j", result: result),
            .failed(message: "x", until: 2),
        ]
        for phase in fast { XCTAssertTrue(phase.showsLevels, "\(phase)") }
        for phase in slow { XCTAssertFalse(phase.showsLevels, "\(phase)") }
        // Transcribing is still active, so the watchdog and Done/cancel keep working.
        XCTAssertTrue(KeyboardLocalCapturePhase.transcribing(jobID: "j").isActive)
    }

    func testReleaseLineBreaksTheTimeDownAndKeepsTheQAPrefix() throws {
        var timing = KeyboardReleaseTiming(jobID: "j", releasedAt: 100)
        timing.stoppedAt = 100.040
        timing.textAt = 100.290
        let line = timing.line(insertedAt: 100.333, characters: 42)
        XCTAssertEqual(line, "inserted 333 ms after release (42 chars; stop 40, text 250, insert 43 ms)")
        // `QAProbeTail` reads exactly this part.
        let match = try XCTUnwrap(line.firstMatch(of: #/inserted [0-9]+ ms after release/#))
        XCTAssertEqual(String(match.output), "inserted 333 ms after release")
    }

    func testAMissingStepSaysSoInsteadOfAWrongNumber() {
        let timing = KeyboardReleaseTiming(jobID: "j", releasedAt: 100)
        XCTAssertEqual(
            timing.line(insertedAt: 100.5, characters: 3),
            "inserted 500 ms after release (3 chars; stop ?, text ?, insert ? ms)"
        )
    }

    // MARK: - Single-pass live finalization

    private actor ProbeCalls {
        var live = 0
        var file = 0
        func hitLive() { live += 1 }
        func hitFile() { file += 1 }
        var counts: (live: Int, file: Int) { (live, file) }
    }

    func testSinglePassSuccessDeliversWithoutTheFilePass() async throws {
        XCTAssertEqual(LiveSinglePass.timeout, .milliseconds(400))
        let calls = ProbeCalls()
        let outcome = try await LiveSinglePass.run(
            live: { await calls.hitLive(); return .success("Hallo Welt.") },
            file: { await calls.hitFile(); return "file pass" }
        )
        XCTAssertEqual(outcome.source, .liveSinglePass)
        XCTAssertEqual(outcome.value, "Hallo Welt.")
        let counts = await calls.counts
        XCTAssertEqual(counts.live, 1)
        XCTAssertEqual(counts.file, 0, "the WAV must not be decoded a second time")
        XCTAssertEqual(outcome.source.logValue, "live-single-pass")
    }

    func testSinglePassTimeoutFallsBackToFilePass() async throws {
        let calls = ProbeCalls()
        let started = Date()
        let outcome = try await LiveSinglePass.run(
            timeout: .milliseconds(60),
            live: {
                try? await Task.sleep(for: .seconds(2))
                await calls.hitLive()
                return .success("late")
            },
            file: { await calls.hitFile(); return "file pass" }
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 1.0, "the hard timeout returns even if live hangs")
        XCTAssertEqual(outcome.source, .fileFallback(.timeout))
        XCTAssertEqual(outcome.value, "file pass")
        XCTAssertEqual(outcome.source.logValue, "file-fallback (timeout)")
        let counts = await calls.counts
        XCTAssertEqual(counts.file, 1)
    }

    func testStreamGapAndMemoryWarningAlwaysFallBackToFilePass() async throws {
        XCTAssertEqual(LiveSinglePass.Failure.liveFailure(for: "recogniser fell behind"), .streamGap)
        XCTAssertEqual(LiveSinglePass.Failure.liveFailure(for: "results failed: x"), .error)
        for failure in [LiveSinglePass.Failure.streamGap, .memoryWarning] {
            var state = LiveSinglePassState()
            state.invalidate(failure)
            state.invalidate(.empty)
            XCTAssertEqual(state.invalidation, failure, "the first invalidation wins")
            let calls = ProbeCalls()
            let outcome = try await LiveSinglePass.run(
                invalidated: state.invalidation,
                live: { await calls.hitLive(); return .success("live") },
                file: { await calls.hitFile(); return "file pass" }
            )
            XCTAssertEqual(outcome.source, .fileFallback(failure))
            XCTAssertEqual(outcome.value, "file pass")
            let counts = await calls.counts
            XCTAssertEqual(counts.live, 0, "an invalidated stream is never finished live")
            XCTAssertEqual(counts.file, 1)
        }
    }

    func testEmptyLiveResultWithAudioFallsBackToFilePass() async throws {
        let calls = ProbeCalls()
        let outcome: LiveSinglePass.Outcome<String> = try await LiveSinglePass.run(
            live: { await calls.hitLive(); return .failure(.empty) },
            file: { await calls.hitFile(); return "file pass" }
        )
        XCTAssertEqual(outcome.source, .fileFallback(.empty))
        XCTAssertEqual(outcome.value, "file pass")
        let counts = await calls.counts
        XCTAssertEqual(counts.live, 1)
        XCTAssertEqual(counts.file, 1)
    }

    // MARK: - Apple Speech AnalysisContext

    func testAnalysisContextCombinesCursorContextWithUserTermsWithoutDuplicates() {
        let terms = AppleSpeechContext.contextualStrings(
            contextBeforeInput: "Heute schreiben wir über Mikrobiologie und Nordwind im Labor",
            vocabulary: ["Nordwind", "Mikroskop"],
            corrections: [DictationCorrection(heard: "mikro biologie", meant: "Mikrobiologie")]
        )
        XCTAssertEqual(
            terms.filter { VocabularySpelling.normalizedKey($0) == "nordwind" }.count, 1,
            "a term in both the field and the vocabulary appears once"
        )
        XCTAssertEqual(
            terms.filter { VocabularySpelling.normalizedKey($0) == "mikrobiologie" }.count, 1
        )
        XCTAssertTrue(terms.contains("Mikroskop"))
        XCTAssertTrue(terms.contains("Labor"))
        XCTAssertLessThanOrEqual(terms.count, 100)
        let keys = terms.map { VocabularySpelling.normalizedKey($0) }
        XCTAssertEqual(Set(keys).count, terms.count, "no duplicate spelling keys")
        XCTAssertEqual(Set(keys).count, keys.count)
    }

    func testAnalysisContextCapsAtTop100AndKeepsTermsNearestTheCursor() {
        let field = (1...150).map { "begriff\($0)" }.joined(separator: " ")
        let terms = AppleSpeechContext.contextualStrings(
            contextBeforeInput: field,
            hints: ["Eigener Begriff"]
        )
        XCTAssertEqual(terms.count, 100)
        XCTAssertEqual(terms.first, "Eigener Begriff", "user terms keep priority")
        XCTAssertTrue(terms.contains("begriff150"), "nearest cursor first")
        XCTAssertTrue(terms.contains("begriff52"))
        XCTAssertFalse(terms.contains("begriff51"))
        XCTAssertFalse(terms.contains("begriff1"))
    }
}

// MARK: - Touch-down speech prewarm

@MainActor
private final class FakePrewarmSource: LiveDictationPrewarmSource {
    private(set) var stops = 0
    var isStopped = false

    func stop() {
        stops += 1
        isStopped = true
    }
}

/// The parallel prewarm owns Apple's live analyzer from touch-down until either the capture
/// sink takes it on `.started` or the touch/capture is abandoned. Every abandonment path must
/// stop it exactly once, and a source that already gave up before audio must select the file
/// pass instead of a second live attempt.
@MainActor
final class LiveDictationPrewarmTests: XCTestCase {
    func testTakeHandsTheRunningPrewarmToTheSinkOnce() {
        let fake = FakePrewarmSource()
        let prewarm = LiveDictationPrewarm()
        prewarm.install(fake, for: "job-1")
        XCTAssertTrue(prewarm.hasPrewarm)
        XCTAssertEqual(prewarm.jobID, "job-1")

        guard case .prepared(let source) = prewarm.take(for: "job-1") else {
            return XCTFail("the running prewarm is handed to the AudioSink")
        }
        XCTAssertTrue((source as AnyObject) === fake)
        XCTAssertEqual(fake.stops, 0, "taking it over never stops the running analyzer")
        XCTAssertFalse(prewarm.hasPrewarm)

        guard case .none = prewarm.take(for: "job-1") else {
            return XCTFail("a second take has nothing left to hand over")
        }
        XCTAssertEqual(fake.stops, 0)
    }

    func testAbandoningTheTouchCancelsThePrewarmExactlyOnce() {
        let fake = FakePrewarmSource()
        let prewarm = LiveDictationPrewarm()
        prewarm.install(fake, for: "job-1")

        prewarm.cancel(for: "job-1")
        XCTAssertEqual(fake.stops, 1, "a slide off the key stops and frees the analyzer at once")
        XCTAssertTrue(fake.isStopped)
        XCTAssertFalse(prewarm.hasPrewarm)

        prewarm.cancel(for: "job-1")
        prewarm.cancel()
        XCTAssertEqual(fake.stops, 1, "repeated cleanup never stops it twice")
        guard case .none = prewarm.take(for: "job-1") else {
            return XCTFail("a cancelled prewarm can never reach a sink")
        }
    }

    func testCancellingAnotherJobLeavesTheCurrentPrewarmUntouched() {
        let fake = FakePrewarmSource()
        let prewarm = LiveDictationPrewarm()
        prewarm.install(fake, for: "current")

        prewarm.cancel(for: "older")
        XCTAssertEqual(fake.stops, 0)
        XCTAssertTrue(prewarm.hasPrewarm)
        guard case .prepared(let source) = prewarm.take(for: "current") else {
            return XCTFail("the current job keeps its prewarm")
        }
        XCTAssertTrue((source as AnyObject) === fake)
    }

    func testAReplacementPrewarmStopsThePreviousSource() {
        let first = FakePrewarmSource()
        let second = FakePrewarmSource()
        let prewarm = LiveDictationPrewarm()
        prewarm.install(first, for: "first")
        prewarm.install(second, for: "second")

        XCTAssertEqual(first.stops, 1, "a new dictation never leaves the old analyzer behind")
        XCTAssertEqual(second.stops, 0)
        XCTAssertEqual(prewarm.jobID, "second")
        guard case .prepared(let source) = prewarm.take(for: "second") else {
            return XCTFail("the new source is handed over")
        }
        XCTAssertTrue((source as AnyObject) === second)
    }

    func testAPrewarmThatFailedBeforeAudioIsUnavailableAndFallsBackToFilePass() {
        let failed = FakePrewarmSource()
        failed.isStopped = true
        let prewarm = LiveDictationPrewarm()
        prewarm.install(failed, for: "job-1")

        guard case .unavailable = prewarm.take(for: "job-1") else {
            return XCTFail("a not-ready/failed prewarm must not be used as a live sink")
        }
        XCTAssertEqual(failed.stops, 1, "the failed analyzer is still cleaned up")
        XCTAssertFalse(prewarm.hasPrewarm)
        guard case .none = prewarm.take(for: "job-1") else {
            return XCTFail("no second live attempt is made")
        }
    }

    func testPrewarmMatchesTheResampler16kInputRate() {
        XCTAssertEqual(KeyboardStreamingResampler.targetSampleRate, 16_000)
        let pcm = Data([0x01, 0x00, 0xFF, 0x7F])
        var resampler = KeyboardStreamingResampler(sourceRate: KeyboardStreamingResampler.targetSampleRate)
        XCTAssertEqual(resampler.append(pcm), pcm, "the 16 kHz worklet output is the live analyzer's input unchanged")
        XCTAssertEqual(resampler.finish().count, 0)
    }
}
