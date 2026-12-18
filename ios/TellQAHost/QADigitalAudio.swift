import AVFAudio
import Observation

/// What Tell hears during a test, as a file in the App Group (`DebugAudioInput`): a synthetic
/// sentence rendered without a speaker. The host always offers it, so no test on it records the
/// room; `state` says when Tell really uses it.
///
/// `--qa-audio-level -68` sets how loud it is spoken (dBFS, -26 without), over the noise of a
/// quiet room.
@MainActor
@Observable
final class QADigitalAudio {
    static let sentence = "Morgen um neun treffen wir uns im Studio und planen die nächste Folge."

    private(set) var state = "wird erzeugt"
    private let synthesizer = AVSpeechSynthesizer()

    func run() async {
        #if DEBUG
        do {
            try await write()
        } catch {
            state = "Fehler: \(error.localizedDescription)"
            return
        }
        while !Task.isCancelled {
            let ready = [DebugAudioInput.Listener.keyboard, .app].filter(DebugAudioInput.isReady).map(\.rawValue)
            state = ready.isEmpty ? "wartet auf Tell" : "bereit: \(ready.joined(separator: ", "))"
            try? await Task.sleep(for: .milliseconds(250))
        }
        #else
        state = "nur in Debug-Builds"
        #endif
    }

    #if DEBUG
    private func write() async throws {
        guard let url = DebugAudioInput.url else { throw CocoaError(.fileNoSuchFile) }
        // Not through UserDefaults: it takes "-68" for the next argument's name.
        let arguments = ProcessInfo.processInfo.arguments
        let level = arguments.firstIndex(of: "--qa-audio-level").flatMap { Float(arguments[$0 + 1]) } ?? -26
        let testBursts = arguments.contains("--qa-quiet-bursts")
        let utterance = AVSpeechUtterance(string: Self.sentence)
        utterance.voice = AVSpeechSynthesisVoice(language: "de-DE")
        var spoken: [Float] = [], rate = 22_050.0
        if testBursts {
            // Two short, quiet two-band sounds. No words for the recognizer
            // to guess. Exercise the real empty-result path with the mic held.
            rate = 48_000
            spoken = (0..<48_000).map { i in
                guard i % 24_000 < 9_600 else { return 0 }
                let phase = Double(i) * 2 * Double.pi / rate
                return Float(sin(phase * 350) + sin(phase * 1250)) * 0.25
            }
        } else {
            for await (samples, sampleRate) in render(utterance) {
                spoken += samples
                rate = sampleRate
            }
        }
        let loud = spoken.filter { abs($0) > 0.01 }
        let rms = (loud.reduce(0) { $0 + $1 * $1 } / Float(max(1, loud.count))).squareRoot()
        guard rms > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let gain = powf(10, level / 20) / rms, noise = powf(10, -73 / 20) * Float(3).squareRoot()
        // Half a second before and room noise for as long as a test may keep recording.
        let total = Int(rate * 20), start = Int(rate / 2)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total))!
        buffer.frameLength = AVAudioFrameCount(total)
        for i in 0..<total {
            let voice = spoken.indices.contains(i - start) ? spoken[i - start] * gain : 0
            buffer.floatChannelData![0][i] = testBursts ? voice : voice + .random(in: -noise...noise)
        }
        // Written aside and moved, so Tell never reads half a file.
        let draft = url.deletingLastPathComponent().appendingPathComponent("qa-audio-input.draft.wav")
        do {
            let file = try AVAudioFile(forWriting: draft, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            ])
            try file.write(from: buffer)
        }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: draft, to: url)
    }

    private func render(_ utterance: AVSpeechUtterance) -> AsyncStream<([Float], Double)> {
        AsyncStream { continuation in
            synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else { return continuation.finish() }
                let count = Int(pcm.frameLength)
                var samples: [Float] = []
                if let data = pcm.floatChannelData?[0] {
                    samples = Array(UnsafeBufferPointer(start: data, count: count))
                } else if let data = pcm.int16ChannelData?[0] {
                    samples = (0..<count).map { Float(data[$0]) / 32_768 }
                }
                continuation.yield((samples, pcm.format.sampleRate))
            }
        }
    }
    #endif
}
