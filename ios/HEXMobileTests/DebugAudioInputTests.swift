import AVFAudio
import UIKit
import XCTest
@testable import Tell
import TellShared

/// Automated tests dictate from a file, in the keyboard's page and in the app, and never open the
/// microphone; and what Tell says when a recording is too quiet for any engine.
@MainActor
final class DebugAudioInputTests: XCTestCase {
    private var folder: URL!
    private var shared: URL?

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("digital-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        shared = DebugAudioInput.url
        DebugAudioInput.url = folder.appendingPathComponent("input.wav")
    }

    override func tearDown() async throws {
        DebugAudioInput.url = shared
        try? FileManager.default.removeItem(at: folder)
    }

    func testTheKeyboardsPageHearsTheFile() async throws {
        try write(syllables(seconds: 3, level: -20), to: XCTUnwrap(DebugAudioInput.url))
        let window = try host()
        let capture = KeyboardWebCapture(host: window)
        defer { capture.tearDown() }
        var pcm = Data(), device = ""
        let heard = expectation(description: "a second of the file"), stopped = expectation(description: "stopped")
        heard.assertForOverFulfill = false
        capture.bindCapture { event in
            switch event {
            case .started(_, let name, _): device = name
            case .samples(let data, _):
                pcm.append(data)
                if pcm.count > 96_000 { heard.fulfill() }
            case .failed(let message): XCTFail(message)
            case .stopped: stopped.fulfill()
            default: break
            }
        }
        capture.start(microphone: nil, builtInFallback: true, voiceIsolation: false)
        await fulfillment(of: [heard], timeout: 20)
        capture.stop()
        await fulfillment(of: [stopped], timeout: 5)
        XCTAssertFalse(device.localizedCaseInsensitiveContains("microphone"), device)
        let peak = pcm.withUnsafeBytes { $0.bindMemory(to: Int16.self).map { abs(Int($0)) }.max() ?? 0 }
        XCTAssertGreaterThan(peak, 2_000, "the file's tone, not silence")
    }

    /// A broken file ends the capture: never the microphone instead.
    func testAnUnreadableFileNeverFallsBackToTheMicrophone() async throws {
        try Data().write(to: XCTUnwrap(DebugAudioInput.url))
        let window = try host()
        let capture = KeyboardWebCapture(host: window)
        defer { capture.tearDown() }
        let failed = expectation(description: "failed")
        capture.bindCapture { event in
            switch event {
            case .started, .samples: XCTFail("captured something")
            case .failed: failed.fulfill()
            default: break
            }
        }
        capture.start(microphone: nil, builtInFallback: true, voiceIsolation: false)
        await fulfillment(of: [failed], timeout: 20)

        let audio = SystemAudioManager()
        XCTAssertThrowsError(try audio.beginCapture(
            at: folder.appendingPathComponent("out.wav"), maxDuration: 5, microphone: .automatic
        ))
    }

    func testTheAppRecordsTheFile() async throws {
        try write(syllables(seconds: 3, level: -20), to: XCTUnwrap(DebugAudioInput.url))
        let audio = SystemAudioManager()
        let url = folder.appendingPathComponent("out.wav")
        let capture = try audio.beginCapture(at: url, maxDuration: 5, microphone: .automatic)
        let heard = expectation(for: NSPredicate { _, _ in capture.currentTime > 1.5 }, evaluatedWith: nil)
        await fulfillment(of: [heard], timeout: 10)
        capture.stop()
        _ = await capture.finish()
        audio.deactivateSession()
        XCTAssertFalse(audio.isKeepaliveRunning)
        XCTAssertGreaterThan(try XCTUnwrap(RecordingLevel.loudest(in: url)), -30)
    }

    // MARK: - Too quiet

    func testOnlyARecordingBelowTheMeasuredLevelIsTooQuiet() async throws {
        func reason(_ samples: [Float]) async throws -> any Error {
            let url = folder.appendingPathComponent("\(UUID().uuidString).wav")
            try write(samples, to: url)
            return await SpeechCheck.emptyError(Nothing(), for: url)
        }
        let quiet = try await reason(syllables(seconds: 4, level: -62))
        XCTAssertTrue(quiet is SpeechCheck.TooQuiet, "\(quiet)")
        XCTAssertEqual(UserFacingError.message(for: quiet, context: .transcription), "Too quiet. Speak closer to the microphone.")
        XCTAssertFalse(EmptyCapture.deletesRecording(after: quiet, cancelledByUser: false), "the recording stays")
        XCTAssertFalse(EmptyCapture.endsQuietly(quiet), "and Tell says so")

        // Quiet but loud enough, and one clear word in a long quiet recording: the level isn't why.
        let usable = try await reason(syllables(seconds: 4, level: -50))
        XCTAssertTrue(usable is SpeechCheck.NotUnderstood, "\(usable)")
        let word = try await reason(syllables(seconds: 0.8, level: -35) + syllables(seconds: 10, level: -90))
        XCTAssertTrue(word is SpeechCheck.NotUnderstood, "\(word)")
        // Nothing said still ends without a message.
        let silent = try await reason([Float](repeating: 0, count: 96_000))
        XCTAssertTrue(silent is Nothing, "\(silent)")
    }

    func testUncertainQuietWordAndUnreadableAudioAreNotSilence() async throws {
        let url = folder.appendingPathComponent("short-word.wav")
        let unknown = await SpeechCheck.emptyError(Nothing(), for: url)
        XCTAssertFalse(EmptyCapture.deletesRecording(after: unknown, cancelledByUser: false))

        // 200 ms spread across two bands. Shorter than confident speech, longer than a click.
        var samples = [Float](repeating: 0, count: 48_000)
        for i in 12_000..<21_600 {
            let phase = Double(i) * 2 * Double.pi / 48_000
            samples[i] = 0.0007 * Float(sin(phase * 350) + sin(phase * 1250))
        }
        try write(samples, to: url)
        let evidence = try XCTUnwrap(InventedWords.Audibility(url: url))
        XCTAssertFalse(evidence.holdsNoSpeech)
        XCTAssertFalse(evidence.soundsLikeSpeech)
        let reason = await SpeechCheck.emptyError(Nothing(), for: url)
        XCTAssertTrue(reason is SpeechCheck.TooQuiet)
        XCTAssertFalse(EmptyCapture.deletesRecording(after: reason, cancelledByUser: false))
    }

    func testFaintBurstsNeedTwoSyllablesAndIgnoreSteadyRoomNoise() async throws {
        XCTAssertFalse(SpeechCheck.hasFaintBursts([7, 7, 7, 7, 7, 7, 0, 7, 7]))
        XCTAssertTrue(SpeechCheck.hasFaintBursts([7, 7, 7, 0, 7, 7, 7]))
        let url = folder.appendingPathComponent("room.wav")
        var state: UInt64 = 38431
        let room: [Float] = (0..<(7 * 48_000)).map { _ in
            state = state &* 6364136223846793005 &+ 1
            return (Float(state >> 40) / 8388608 - 1) * 0.00039
        }
        try write(room, to: url)
        let silence = await SpeechCheck.emptyError(Nothing(), for: url)
        XCTAssertTrue(silence is Nothing)
    }

    /// A loud steady room can stay above the "too quiet" level while two faint syllables
    /// remain below the normal speech threshold. The recording is still kept, never deleted.
    func testLoudRoomWithFaintBurstsIsNotSilence() async throws {
        let frame = 960
        var oneFrame = [Float](repeating: 0, count: frame)
        for (index, frequency) in stride(from: 150, through: 7_000, by: 50).enumerated() {
            let amplitude = 0.0008 * (1.0 + 0.3 * sin(Double(index) * 1.7))
            for sample in 0..<frame {
                let time = Double(sample) / 48_000.0
                let phase = 2.0 * Double.pi * Double(frequency) * time + Double(index) * 0.9
                oneFrame[sample] += Float(amplitude * sin(phase))
            }
        }
        var samples = (0..<(2 * 48_000)).map { oneFrame[$0 % frame] }
        for start in [24_000, 43_200] {
            for sample in 0..<(4 * frame) {
                let angle = 2.0 * Double.pi * Double(sample) / 48_000.0
                samples[start + sample] += Float(0.0017 * (sin(350.0 * angle) + sin(1_250.0 * angle)))
            }
        }
        let url = folder.appendingPathComponent("loud-room-faint-bursts.wav")
        try write(samples, to: url)
        let evidence = try XCTUnwrap(InventedWords.Audibility(url: url))
        XCTAssertTrue(evidence.holdsNoSpeech)
        XCTAssertTrue(SpeechCheck.hasFaintBursts(evidence.excess))
        let level = try XCTUnwrap(RecordingLevel.loudest(in: url))
        XCTAssertGreaterThanOrEqual(level, RecordingLevel.enough)
        let reason = await SpeechCheck.emptyError(Nothing(), for: url)
        XCTAssertTrue(reason is SpeechCheck.NotUnderstood, "\(reason)")
        XCTAssertFalse(EmptyCapture.deletesRecording(after: reason, cancelledByUser: false))
    }

    func testPunctuationAloneIsNoText() async throws {
        let url = folder.appendingPathComponent("quiet.wav")
        try write(syllables(seconds: 4, level: -62), to: url)
        for text in [".", " . ", "…", "?!", "。", "- ."] {
            let heard = await SpeechCheck.heard(text, in: url)
            XCTAssertEqual(heard, "", text)
        }
        // Anything said stays, however short; nothing written isn't punctuation.
        for text in ["Ja.", "5", "a", "50 %", "€", "好。", "👍"] {
            let heard = await SpeechCheck.heard(text, in: url)
            XCTAssertEqual(heard, text)
        }
        XCTAssertFalse(SpeechCheck.isOnlyPunctuation(""))
        XCTAssertFalse(SpeechCheck.isOnlyPunctuation("  "))
    }

    func testOnDeviceSpeechEmptyResultKeepsNonSilentAudioAndDeletesTrueSilence() async throws {
        let speechURL = folder.appendingPathComponent("legacy-speech.wav")
        try write(syllables(seconds: 2, level: -18), to: speechURL)
        do {
            _ = try await OnDeviceSpeechTranscriber.validateTranscript("   ", for: speechURL)
            XCTFail("expected error for empty transcript")
        } catch {
            XCTAssertTrue(error is SpeechCheck.NotUnderstood, "\(error)")
            XCTAssertFalse(EmptyCapture.deletesRecording(after: error, cancelledByUser: false))
        }

        let silentURL = folder.appendingPathComponent("legacy-silence.wav")
        try write([Float](repeating: 0, count: 2 * 48_000), to: silentURL)
        do {
            _ = try await OnDeviceSpeechTranscriber.validateTranscript("", for: silentURL)
            XCTFail("expected error for silent audio")
        } catch {
            XCTAssertTrue(EmptyCapture.meansNoSpeech(error), "\(error)")
            XCTAssertTrue(EmptyCapture.deletesRecording(after: error, cancelledByUser: false))
        }
    }

    func testMeetingRecorderMapsSilentChunkToEmptyStringAndKeepsForeignScript() async throws {
        let url = folder.appendingPathComponent("chunk-000.wav")
        let silentResult = await TellMeetingRecorder.transcribeChunk(url) { _ in
            throw Nothing()
        }
        XCTAssertEqual(silentResult, "", "recognized silence completes the meeting chunk instead of stalling")

        let foreignResult = await TellMeetingRecorder.transcribeChunk(url) { _ in
            throw SpeechCheck.ForeignScript(text: "こんにちは", description: "fremde Schrift")
        }
        XCTAssertEqual(foreignResult, "こんにちは")

        struct TransientFailure: Error {}
        let failedResult = await TellMeetingRecorder.transcribeChunk(url) { _ in
            throw TransientFailure()
        }
        XCTAssertNil(failedResult, "real transcription failures still return nil so the chunk retries")
    }

    private struct Nothing: NoSpeechError { var meansNoSpeech: Bool { true } }

    /// 0.2 s tones of two changing pitches with 0.1 s between, over a quiet room's noise.
    private func syllables(seconds: Double, level: Float) -> [Float] {
        let peak = powf(10, level / 20)
        return (0..<Int(seconds * 48_000)).map { i in
            let time = Double(i) / 48_000, beat = time.truncatingRemainder(dividingBy: 0.3)
            let pitch = 250 + 100 * Double(Int(time / 0.3) % 4)
            let tone = beat < 0.2 ? sin(2 * .pi * pitch * time) + sin(2 * .pi * pitch * 4.3 * time) : 0
            return Float(tone) * peak + .random(in: -0.0004...0.0004)
        }
    }

    private func write(_ samples: [Float], to url: URL) throws {
        try WavWriter.write(samples: samples.map { Int16(max(-1, min(1, $0)) * 32_767) }, to: url, sampleRate: 48_000)
    }

    private func host() throws -> UIView {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        return try XCTUnwrap(scene.windows.first)
    }
}
