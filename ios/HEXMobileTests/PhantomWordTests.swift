import AVFoundation
import Speech
import XCTest
@testable import Tell
import TellShared

/// Recordings without text: test stubs never among the person's, files without audio never offered.
final class UnsavedRecordingsTests: XCTestCase {
    func testTheAppsOwnRecordingsStayOutOfReachOfUnitTests() throws {
        let real = try DictationRecordings.durableBaseDirectory().standardizedFileURL.path
        XCTAssertFalse(try DictationRecordings.shared.resolvedDirectory().standardizedFileURL.path.hasPrefix(real))
        XCTAssertFalse(try DictationRecordings.shared.resolvedIncompleteDirectory().standardizedFileURL.path.hasPrefix(real))
        // Outside a test the same code uses the durable folder.
        XCTAssertTrue(try DictationRecordings.forProcess(environment: [:]).resolvedDirectory().standardizedFileURL.path.hasPrefix(real))
    }

    func testOnlyRecordingsWithAudioAreOfferedAndNoneIsDeleted() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recordings = DictationRecordings(directory: folder, incompleteDirectory: folder.appendingPathComponent("incomplete"))
        let stub = try recordings.makeURL(generation: 1), spoken = try recordings.makeURL(generation: 2)
        try Data("wav".utf8).write(to: stub)
        try WavWriter.write(samples: [Int16](repeating: 900, count: 16_000), to: spoken)
        for url in [stub, spoken] { try recordings.begin(url, startedAt: 1, keyboardJobID: nil) }
        XCTAssertEqual(recordings.reconcile(excluding: []).map(\.id), [spoken.lastPathComponent])
        XCTAssertTrue(FileManager.default.fileExists(atPath: stub.path))
    }
}

#if !targetEnvironment(simulator)
/// On an iPhone, with Apple's own German model and made-up audio only: what it writes for noise
/// and for a sentence after a pause, as it comes and as Tell inserts it.
@available(iOS 26.0, *)
final class PhantomWordHardwareTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("phantom-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    func testNoiseWritesNothingAndSentencesStayWhole() async throws {
        let language = SpeechLanguage(locale: Locale(identifier: "de-DE"), module: .speech)
        _ = try await AppleSpeechAssets.install(language, setsAside: false)
        var rows: [String] = []
        var inventedBefore = 0

        for (name, samples) in [
            ("digitale Stille", [Float](repeating: 0, count: 96_000)),
            ("Rauschen -60", noise(2, -60)), ("Rauschen -50", noise(1, -50)), ("Rauschen -50 lang", noise(8, -50)),
            ("Rauschen -40", noise(4, -40)), ("Rauschen -30", noise(2, -30)), ("Klick", clicked(noise(3, -60)))
        ] {
            let url = try write(samples, name)
            let raw = try await transcript(url, language, checked: false), text = try await transcript(url, language, checked: true)
            if !raw.isEmpty { inventedBefore += 1 }
            rows.append("\(name): vorher „\(raw)“ nachher „\(text)“")
            XCTAssertEqual(text, "", name)
        }
        for (sentence, first, level) in [
            ("Ja.", "ja", Float(-26)), ("Ja.", "ja", -44), ("Guten Tag, Tom.", "guten", -26), ("Guten Tag, Tom.", "guten", -44),
            ("Wir treffen uns um halb acht vor dem Kino.", "wir", -26), ("Wir treffen uns um halb acht vor dem Kino.", "wir", -44)
        ] {
            let voice = try await speech(sentence, level)
            // Quiet, after a pause and cut off early is where the model puts "you" before and after the sentence.
            for lead in level < -40 ? [0.3, 1.5, 1.5, 1.5] : [0.3, 1.5] {
                let lead = noise(lead, -62), tail = noise(0.4, -62)
                let name = "\(sentence) \(Int(level)) dB nach \(Double(lead.count) / 48_000) s"
                let url = try write(lead + zip(voice, noise(Double(voice.count) / 48_000 + 0.01, -62)).map { $0 + $1 } + tail, name)
                let raw = try await transcript(url, language, checked: false), text = try await transcript(url, language, checked: true)
                rows.append("\(name): vorher „\(raw)“ nachher „\(text)“")
                func words(_ text: String) -> [String] { text.lowercased().split { !$0.isLetter }.map(String.init) }
                XCTAssertNotEqual(words(text).first, "you", name)
                XCTAssertEqual(words(text).filter { $0 != "you" }, words(raw).filter { $0 != "you" }, "Every real word stays: \(name)")
                if level > -40 { XCTAssertEqual(words(text).first, first, name) }
            }
        }
        let long = try write(noise(30, -50), "30 s")
        let started = Date()
        for _ in 0..<10 { _ = InventedWords.isInvented("", from: long) }
        rows.append(String(format: "Prüfung von 30 s Audio: %.1f ms", Date().timeIntervalSince(started) * 100))
        rows.append("erfunden vorher \(inventedBefore)/7")
        let report = rows.joined(separator: "\n")
        print("PHANTOM-BERICHT\n\(report)\nPHANTOM-ENDE")
        let attachment = XCTAttachment(string: report)
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func transcript(_ url: URL, _ language: SpeechLanguage, checked: Bool) async throws -> String {
        let module = AppleSpeechModule(language)
        let analyzer = SpeechAnalyzer(modules: [module.module])
        try await analyzer.start(inputAudioFile: AVAudioFile(forReading: url), finishAfterFile: true)
        if checked { return try await module.finalText(of: url) }
        guard case .speech(let transcriber, _) = module else { return "" }
        var text = ""
        for try await result in transcriber.results where result.isFinal { text += String(result.text.characters) }
        return text
    }

    private func noise(_ seconds: Double, _ level: Float) -> [Float] {
        (0..<Int(seconds * 48_000)).map { _ in Float.random(in: -1...1) * 1.732 * powf(10, level / 20) }
    }

    private func clicked(_ samples: [Float]) -> [Float] {
        var samples = samples
        for i in 0..<240 { samples[4_800 + i] += Float.random(in: -0.3...0.3) }
        return samples
    }

    private func write(_ samples: [Float], _ name: String) throws -> URL {
        let url = folder.appendingPathComponent("\(UUID().uuidString).wav")
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000.0, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
        return url
    }

    /// `text` in the iPhone's German voice, at 48 kHz, without the silence around it, its loud part at `level` dBFS.
    private func speech(_ text: String, _ level: Float) async throws -> [Float] {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "de-DE")
        let synthesizer = AVSpeechSynthesizer()
        let collected = Collected()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            collected.done = done
            synthesizer.write(utterance) { buffer in collected.add(buffer) }
        }
        withExtendedLifetime(synthesizer) {}
        let source = collected.samples, ratio = collected.rate / 48_000
        var out = (0..<Int(Double(source.count) / ratio)).map { i -> Float in
            let at = Double(i) * ratio, j = min(source.count - 1, Int(at)), k = min(source.count - 1, j + 1)
            return source[j] + (source[k] - source[j]) * Float(at - Double(j))
        }
        let peak = out.map(abs).max() ?? 0
        let first = try XCTUnwrap(out.firstIndex { abs($0) > peak * 0.02 }), last = try XCTUnwrap(out.lastIndex { abs($0) > peak * 0.02 })
        out = Array(out[first...last])
        let loud = out.filter { abs($0) > peak * 0.1 }
        let rms = (loud.reduce(0) { $0 + $1 * $1 } / Float(max(1, loud.count))).squareRoot()
        return out.map { $0 / rms * powf(10, level / 20) }
    }

    private final class Collected: @unchecked Sendable {
        var samples: [Float] = []
        var rate = 22_050.0
        var done: CheckedContinuation<Void, Never>?

        func add(_ buffer: AVAudioBuffer) {
            guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                done?.resume()
                done = nil
                return
            }
            rate = pcm.format.sampleRate
            if let floats = pcm.floatChannelData?[0] {
                samples += UnsafeBufferPointer(start: floats, count: Int(pcm.frameLength))
            } else if let ints = pcm.int16ChannelData?[0] {
                samples += UnsafeBufferPointer(start: ints, count: Int(pcm.frameLength)).map { Float($0) / 32_768 }
            }
        }
    }
}
#endif
