import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import SuperWispr

@MainActor
final class FirstSentenceTests: XCTestCase {
    func testOnboardingContractInIsolatedProfile() async throws {
        guard ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]?.contains("/.build/echo-probe.") == true else {
            throw XCTSkip("Nur im isolierten Testprofil")
        }
        var checks = 0
        await OnboardingContracts.run { _, passed, _ in
            checks += 1
            XCTAssertTrue(passed, "Onboarding-Prüfung \(checks)")
        }
        XCTAssertGreaterThanOrEqual(checks, 10)
    }

    func testTypedTextIsNotProofOfDictation() async {
        var field = OnboardingTestField()
        field.text = "Test"
        XCTAssertNil(field.ms)
        field.begin(1)
        field.text += " X"
        field.confirm(1, inserted: " Y", latency: 23)
        XCTAssertNil(field.ms)
        field.begin(2)
        field.text += " Y"
        field.confirm(1, inserted: " Y", latency: 23)
        XCTAssertNil(field.ms)
        field.confirm(2, inserted: " Y", latency: 42)
        XCTAssertEqual(field.ms, 42)
        field.text += "!"
        XCTAssertNil(field.ms)
    }

    func testResetDuringRecognitionDoesNotRevealThePreviousResult() async throws {
        let input = try testInput()
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let (resume, unlock) = AsyncStream<Void>.makeStream()
        let trial = FirstSentence { _, _ in
            signal.yield()
            for await _ in resume { break }
            return LocalSTT.Output(text: "Probe", ms: 1)
        }
        var stops = 0
        connect(trial, input)
        trial.stopMeter = { id in
            XCTAssertTrue(input.recordingGeneration == id)
            _ = input.cancel()
            stops += 1
        }
        trial.start()
        try feed(input, amplitude: 0.1)
        trial.finish(ready: false)
        XCTAssertFalse(input.isRecording)
        let job = try XCTUnwrap(trial.process())
        for await _ in entered { break }
        trial.reset()
        try input.begin(spool: nil, usePreRoll: false, startEngine: false)
        trial.start()
        unlock.yield()
        await job.value
        XCTAssertTrue(trial.phase == .listening && input.isRecording)
        try feed(input, amplitude: 0.1)
        XCTAssertFalse(input.snapshotSamples().isEmpty)
        trial.reset()
        XCTAssertTrue(trial.phase == .idle && !input.isRecording && stops == 2)
        XCTAssertTrue(input.snapshotSamples().isEmpty && input.availablePreRollMs == 0)
        XCTAssertNil(trial.process())
    }

    func testWelcomeOffscreen() async throws {
        guard let out = ProcessInfo.processInfo.environment["TELL_OUTPUT"],
              let home = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"],
              home.contains("/.build/echo-probe.") else { throw XCTSkip("Nur im isolierten Renderprofil") }
        let dir = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for dark in [false, true] {
            let cases: [(String, FirstSentence.Phase)] = [
                ("done", .idle), ("warming", .idle), ("start", .idle), ("mic", .idle), ("speaking", .listening), ("queued", .waiting),
                ("error", .failed), ("silent", .silent), ("result", .result(FirstSentence.clean(OnboardingCopy.sampleSpoken))),
                ("long", .result(String(repeating: "Ein Satz mit vielen Wörtern. ", count: 15)))
            ]
            for (stage, phase) in cases {
                let state = AppState()
                let done = stage == "done" || stage == "warming"
                let levels = (0..<DS.Onboard.meterBars).map { 0.4 + 0.35 * sin(Float($0) * 0.51) }
                let p = OnboardingPreview(levels: levels,
                                          trial: phase, airPods: nil,
                                          device: "Testmikrofon", warmup: phase.hasResult || stage == "done" || stage == "error" ? .ready : .preparing(0.6), trigger: .rightOption)
                let view = OnboardingView(model: PermissionsModel(previewMic: stage != "start", accessibility: done),
                                          state: state, flow: OnboardingModel(step: done ? .done : .welcome, preview: p),
                                          onDone: {}, onRelaunch: {})
                let renderer = ImageRenderer(content: view.environment(\.colorScheme, dark ? .dark : .light))
                let image = try XCTUnwrap(renderer.nsImage)
                XCTAssertEqual(image.size, OnboardingView.size)
                let tiff = try XCTUnwrap(image.tiffRepresentation)
                let data = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
                try data.write(to: dir.appendingPathComponent("\(stage)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    private func testInput() throws -> AudioCapture {
        let input = AudioCapture(observeDevices: false)
        input.simulateRunning = true
        try input.begin(spool: nil, usePreRoll: false, startEngine: false)
        return input
    }

    private func feed(_ input: AudioCapture, amplitude: Float) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        pcm.frameLength = pcm.frameCapacity
        let channel = try XCTUnwrap(pcm.floatChannelData?[0])
        for i in 0..<4800 { channel[i] = amplitude * sin(Float(i) * 0.1) }
        input.ingest(pcm)
    }

    private func connect(_ trial: FirstSentence, _ input: AudioCapture) {
        trial.startMeter = { input.recordingGeneration.map { (input, $0) } }
    }

    func testMeterIsNotASpokenSentenceAndLoadingDoesNotLoseIt() async throws {
        let input = try testInput()
        let trial = FirstSentence { pcm, terms in
            XCTAssertTrue(terms.isEmpty && (1500...1700).contains(pcm.count))
            XCTAssertTrue((pcm.map { abs(Int($0)) }.max() ?? 0) < 5000)
            return LocalSTT.Output(text: "Ich bringe ähm die Unterlagen morgen mit.", ms: 1)
        }
        connect(trial, input)
        try feed(input, amplitude: 0.9)
        XCTAssertEqual(trial.phase, .idle)
        XCTAssertNil(trial.process())
        trial.start()
        XCTAssertTrue(input.snapshotSamples().isEmpty && input.availablePreRollMs == 0)
        try feed(input, amplitude: 0.1)
        trial.finish(ready: false)
        XCTAssertEqual(trial.phase, .waiting)
        XCTAssertTrue(input.snapshotSamples().isEmpty && input.availablePreRollMs == 0)
        try feed(input, amplitude: 0.9)
        let job = try XCTUnwrap(trial.process())
        XCTAssertNil(trial.process())
        await job.value
        XCTAssertTrue(trial.phase == .result("Ich bringe die Unterlagen morgen mit."))
        XCTAssertNil(trial.process())
        trial.reset()
        XCTAssertEqual(trial.phase, .idle)
        XCTAssertTrue(input.isRecording && !input.isRunning)
    }

    func testRetryUsesSameAudioAndLeavingInvalidatesLateResult() async throws {
        actor Stub {
            var calls = 0
            var previous: [Int16] = []
            func transcribe(_ pcm: [Int16]) throws -> LocalSTT.Output {
                calls += 1
                if calls == 1 { previous = pcm; throw FakeError() }
                XCTAssertTrue(previous == pcm)
                return LocalSTT.Output(text: "Testwort", ms: 1)
            }
        }
        let input = try testInput(), stub = Stub()
        let trial = FirstSentence { pcm, _ in try await stub.transcribe(pcm) }
        connect(trial, input)
        trial.start()
        try feed(input, amplitude: 0.1)
        trial.finish(ready: false)
        let job = try XCTUnwrap(trial.process())
        await job.value
        XCTAssertEqual(trial.phase, .failed)
        let retry = try XCTUnwrap(trial.process())
        await retry.value
        XCTAssertTrue(trial.phase == .result("Testwort"))
        trial.start()
        try feed(input, amplitude: 0.1)
        trial.finish(ready: false)
        let late = try XCTUnwrap(trial.process())
        trial.reset()
        await late.value
        XCTAssertEqual(trial.phase, .idle)
        XCTAssertNil(trial.process())
    }

    func testNewCaptureAndSilentTrialStaySeparate() async throws {
        let input = try testInput()
        let trial = FirstSentence { _, _ in XCTFail(); throw FakeError() }
        connect(trial, input)
        trial.start()
        trial.finish(ready: true)
        XCTAssertEqual(trial.phase, .silent)
        trial.start()
        _ = input.cancel()
        try input.begin(spool: nil, usePreRoll: false, startEngine: false)
        try feed(input, amplitude: 0.2)
        let next = input.snapshotSamples()
        trial.finish(ready: true)
        XCTAssertEqual(trial.phase, .unavailable)
        XCTAssertTrue(!next.isEmpty && next == input.snapshotSamples())
        XCTAssertNil(trial.process())
    }

    func testExampleComesFromProductionRuleAndPreservesNegation() async {
        let daily = LocalPolisher(engine: .auto, model: nil)
        for sentence in [OnboardingCopy.sampleSpoken, "Wir treffen uns am Dienstag, nein, am Mittwoch."] {
            let actual = await daily.polish(sentence, mode: .default, rawMode: !LocalPolisher.autoUsesModelPolish)
            XCTAssertTrue(actual.text == FirstSentence.clean(sentence))
        }
        XCTAssertTrue(FirstSentence.clean(OnboardingCopy.sampleSpoken) == "Ich bringe die Unterlagen morgen mit.")
        XCTAssertTrue(FirstSentence.clean("Wir treffen uns nicht am Mittwoch.") == "Wir treffen uns nicht am Mittwoch.")
        XCTAssertTrue(OnboardingCopy.all.allSatisfy { !OnboardingCopy.hasDash($0) && !OnboardingCopy.isWall($0) })
    }
}
