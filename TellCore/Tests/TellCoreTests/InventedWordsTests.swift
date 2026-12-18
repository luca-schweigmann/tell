import AVFAudio
import Foundation
import Testing
@testable import TellCore

/// Erfundene Wörter: verworfen wird nur, wo nichts zu hören ist, gemessen an erzeugtem Ton.
/// Nacheinander: Das Erzeugen des Tons lastet die Kerne aus und störte sonst die Zeitmessung in `PostprocessParityTests`.
@Suite("Erfundene Wörter", .serialized)
struct InventedWordsTests {
    private static let rate = 48_000.0

    /// Rauschen mit `level` dBFS, darin ab `at` ein 160 ms langer Vokal (Grundton 120 Hz mit Formanten) bzw. ein 5-ms-Klick.
    private func clip(_ seconds: Double, noise level: Float, vowel: (at: Double, level: Float)? = nil, click: Double? = nil, zeros: Double = 0) throws -> URL {
        var seed: UInt64 = 42
        func random() -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Float(seed >> 40) / Float(1 << 23) - 1
        }
        let n = Int(seconds * Self.rate)
        var samples = (0..<n).map { _ in random() * 1.732 * powf(10, level / 20) }
        for i in 0..<Int(zeros * Self.rate) { samples[i] = 0 }
        if let vowel {
            let gain = powf(10, vowel.level / 20)
            for i in 0..<Int(0.16 * Self.rate) {
                let t = Double(i) / Self.rate
                var v = 0.0
                for h in 1...30 {
                    let f = 120.0 * Double(h)
                    let formants = exp(-pow((f - 600) / 200, 2)) + 0.6 * exp(-pow((f - 1200) / 250, 2)) + 0.3 * exp(-pow((f - 2500) / 300, 2))
                    v += formants * sin(2 * .pi * f * t)
                }
                samples[Int(vowel.at * Self.rate) + i] += Float(v) * gain
            }
        }
        if let click {
            for i in 0..<240 { samples[Int(click * Self.rate) + i] += random() * 0.3 }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ])
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(n)))
        buffer.frameLength = AVAudioFrameCount(n)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
        try file.write(from: buffer)
        return url
    }

    private let phantom = InventedWords.Word(start: 0, end: 0.48, confidence: 0.62)

    @Test func nothingIsHeardInSilenceNoiseOrAClick() throws {
        for url in [try clip(2, noise: -120), try clip(2, noise: -50), try clip(4, noise: -30), try clip(2, noise: -60, click: 0.1),
                    try clip(2, noise: -55, zeros: 0.6)] {
            #expect(InventedWords.leading([phantom], in: .init(url: url)) == 1)
            #expect(InventedWords.isInvented("you", from: url))
            #expect(InventedWords.isInvented("", from: url))
        }
    }

    @Test func onlyTheWordBeforeTheSoundGoes() throws {
        let url = try clip(2, noise: -60, vowel: (0.9, -30))
        let spoken = InventedWords.Word(start: 0.6, end: 1.1, confidence: 0.5)
        #expect(InventedWords.leading([phantom, spoken], in: .init(url: url)) == 1)
        #expect(!InventedWords.isInvented("Ja.", from: url))
    }

    /// iPhone 13: „you Guten Tag, Tom. you“. Dasselbe Wort am Ende geht nur mit, wenn es auch vorn erfunden war und es dort still ist.
    @Test func theInventedWordAgainAtTheEndGoesToo() throws {
        let url = try clip(2, noise: -60, vowel: (0.9, -30))
        let first = InventedWords.Word(start: 0.12, end: 0.48, confidence: 0.64, text: "you")
        let spoken = InventedWords.Word(start: 0.6, end: 1.1, confidence: 0.8, text: " ja")
        func last(_ text: String, _ start: Double) -> InventedWords.Word { .init(start: start, end: 2, confidence: 0.46, text: text) }
        func goes(_ words: [InventedWords.Word]) -> Bool {
            InventedWords.repeatedAtEnd(words, leading: InventedWords.leading(words, in: .init(url: url)), in: .init(url: url))
        }
        #expect(goes([first, spoken, last(" you.", 1.5)]))
        #expect(!goes([first, spoken, last(" so.", 1.5)]), "ein anderes leises Wort")
        #expect(!goes([first, spoken, last(" you.", 0.9)]), "mit Ton")
        #expect(!goes([spoken, last(" ja.", 1.5)]), "vorn nichts erfunden")
    }

    @Test func quietShortAndNoisySpeechStays() throws {
        for url in [try clip(0.8, noise: -70, vowel: (0.25, -52)), try clip(1, noise: -120, vowel: (0.2, -45)), try clip(1, noise: -34, vowel: (0.2, -30))] {
            #expect(InventedWords.leading([phantom], in: .init(url: url)) == 0)
            #expect(!InventedWords.isInvented("Ja.", from: url))
        }
        #expect(!InventedWords.isInvented("Ja.", from: try clip(1, noise: -120, vowel: (0.84, -45))))
        // Sicher erkannt, nicht am Anfang oder mit Ton direkt danach (andere Sprachen): bleibt.
        let pause = try clip(2, noise: -60, vowel: (0.6, -30))
        #expect(InventedWords.leading([.init(start: 0, end: 0.48, confidence: 0.95)], in: .init(url: pause)) == 0)
        #expect(InventedWords.leading([.init(start: 0.35, end: 0.48, confidence: 0.5)], in: .init(url: pause)) == 0)
        #expect(InventedWords.leading([phantom], quietAfter: 0.3, in: .init(url: pause)) == 0)
        // Nicht lesbar: nichts verwerfen.
        #expect(!InventedWords.isInvented("Ja.", from: URL(fileURLWithPath: "/nonexistent.wav")))
    }

    /// Live-Vorschau: vorläufige Ergebnisse ohne Wortzeiten, gefüttert wie in der Tastatur.
    private func live(_ url: URL, _ results: [(heard: Double, text: String)], final: [InventedWords.Word]? = nil) throws -> [String] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let pcm = Data(bytes: buffer.int16ChannelData![0], count: Int(buffer.frameLength) * 2)
        var live = LiveInventedWords(sampleRate: Self.rate, quietAfter: 0), fed = 0
        return results.enumerated().map { index, result in
            let to = min(pcm.count, Int(result.heard * Self.rate) * 2)
            live.append(pcm.subdata(in: fed..<to))
            fed = to
            return live.shown(result.text, end: result.heard, words: index == results.count - 1 ? final : nil)
        }
    }

    @Test func thePreviewHidesTheInventedWordAndOnlyThat() throws {
        let late = try clip(3, noise: -60, vowel: (1.3, -30))
        #expect(try live(late, [(1, "you"), (2, "you Ja"), (2.5, "you Ja, gut")]) == ["", "Ja", "Ja, gut"])
        #expect(try live(late, [(1, "you"), (2, "Ja"), (2.5, "Ja, gut")]) == ["", "Ja", "Ja, gut"])
        let spoken = InventedWords.Word(start: 1.2, end: 1.6, confidence: 0.8, text: " Ja.")
        var invented = phantom
        invented.text = "you"
        #expect(try live(late, [(2, "you Ja"), (3, "you Ja.")], final: [invented, spoken]).last == " Ja.")
    }

    @Test func thePreviewShowsSpokenWordsAtOnce() throws {
        // Sofort gesprochen: schon das erste Ergebnis steht da, auch ein einzelnes „you“.
        let now = try clip(3, noise: -60, vowel: (0.2, -30))
        #expect(try live(now, [(1, "you"), (2, "you and me")]) == ["you", "you and me"])
    }
}
