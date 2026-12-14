import AVFoundation
import XCTest
@testable import SuperWispr

/// Kein Block vom Mikrofon geht beim Umrechnen auf 16 kHz verloren, egal wie ungleich CoreAudio liefert.
/// Synthetischer Ton, kein Gerät, kein Lautsprecher.
final class AudioBlockTests: XCTestCase {
    /// langsam steigender Ton: jede Lücke verschiebt den Rest und fällt im Vergleich auf
    private func tone(_ n: Int, rate: Double, from: Int = 0) -> [Float] {
        (from..<from + n).map { let t = Double($0) / rate; return Float(0.4 * sin(2 * .pi * (200 * t + 60 * t * t))) }
    }
    private func buffer(_ s: ArraySlice<Float>, rate: Double, channels: AVAudioChannelCount = 1) -> AVAudioPCMBuffer {
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(s.count))!
        b.frameLength = AVAudioFrameCount(s.count)
        for c in 0..<Int(channels) { for (i, v) in s.enumerated() { b.floatChannelData![c][i] = v } }
        return b
    }
    private func record(_ sizes: [Int], rate: Double, channels: AVAudioChannelCount = 1) throws -> [Int16] {
        let cap = AudioCapture()
        _ = try cap.begin(spool: nil, usePreRoll: false, startEngine: false)
        let all = tone(sizes.reduce(0, +), rate: rate)
        var at = 0
        for n in sizes { cap.ingest(buffer(all[at..<at + n], rate: rate, channels: channels)); at += n }
        return cap.cancel()
    }

    private func reference(_ sizes: [Int], rate: Double) -> [Int16] {
        let all = tone(sizes.reduce(0, +), rate: rate), src = buffer(all[...], rate: rate)
        let c = AVAudioConverter(from: src.format, to: AudioCapture.targetFormat)!
        let dst = AVAudioPCMBuffer(pcmFormat: AudioCapture.targetFormat, frameCapacity: AVAudioFrameCount(Double(all.count) * 16_000 / rate) + 1_024)!
        nonisolated(unsafe) var given = false
        nonisolated(unsafe) let input = src
        c.convert(to: dst, error: nil) { _, status in
            status.pointee = given ? .endOfStream : .haveData
            defer { given = true }
            return given ? nil : input
        }
        return Array(UnsafeBufferPointer(start: dst.int16ChannelData![0], count: Int(dst.frameLength)))
    }

    /// Stau: ein großer Block, dahinter kleine, am Ende ein winziger beim Loslassen. Gleich viel und derselbe Ton wie am Stück.
    func testBurstsAndAShortLastBlockLoseNothing() throws {
        for rate in [48_000.0, 44_100, 24_000, 16_000, 8_000, 96_000] {
            let sizes = (0..<30).flatMap { _ in [4_800] + Array(repeating: 480, count: 10) } + [4_800, 7]
            let got = try record(sizes, rate: rate), want = reference(sizes, rate: rate)
            XCTAssertEqual(Double(got.count), Double(want.count), accuracy: 2, "\(Int(rate)) Hz: \((want.count - got.count) / 16) ms fehlen")
            let off = zip(got, want).map { abs(Int($0) - Int($1)) }.max() ?? .max
            XCTAssertLessThan(off, 400, "\(Int(rate)) Hz: Ton verschoben")
        }
    }

    /// Mikrofonwechsel mitten im Satz, direkt hinter einem Stau: 48 kHz stereo → 24 kHz (AirPods) → 44,1 kHz
    func testChangingTheMicrophoneMidSentenceLosesNothing() throws {
        let cap = AudioCapture()
        _ = try cap.begin(spool: nil, usePreRoll: false, startEngine: false)
        var seconds = 0.0
        for (rate, channels) in [(48_000.0, 2), (24_000, 1), (44_100, 1)] as [(Double, AVAudioChannelCount)] {
            for n in [480, 480, 4_800, 480, 480, 4_800, 480, 33] {
                cap.ingest(buffer(tone(n, rate: rate)[...], rate: rate, channels: channels))
                seconds += Double(n) / rate
            }
        }
        XCTAssertEqual(Double(cap.cancel().count) / 16_000, seconds, accuracy: 0.001)
    }

    /// Video-Ton läuft durch denselben Umrechner
    func testVideoSoundLosesNothing() throws {
        let converter = ClipPCMConverter(), rate = 44_100.0
        var sent = 0, got = 0
        for n in (0..<20).flatMap({ _ in [4_410] + Array(repeating: 441, count: 6) }) {
            let b = buffer(tone(n, rate: rate, from: sent)[...], rate: rate)
            var sb: CMSampleBuffer?
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 44_100), presentationTimeStamp: CMTime(value: Int64(sent), timescale: 44_100), decodeTimeStamp: .invalid)
            CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: b.format.formatDescription,
                                 sampleCount: n, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb)
            let sample = try XCTUnwrap(sb)
            XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: b.audioBufferList), noErr)
            got += (converter.convert(sample)?.count ?? 0) / 2
            sent += n
        }
        // Der Filter hält bis zum nächsten Block wenige Millisekunden zurück
        XCTAssertEqual(Double(got) / 48_000, Double(sent) / rate, accuracy: 0.003)
    }

    /// Das Protokoll zählt ungleiche Blöcke, sonst schweigt es. Nur Größen, kein Ton.
    func testUnevenBlocksAreCounted() throws {
        for (sizes, want) in [([480, 480, 4_800, 480, 33], #"{"ts":1,"mic_blocks":5,"changes":3,"min":33,"max":4800,"mic":"unknown"}"#),
                              ([480, 480, 480], nil)] as [([Int], String?)] {
            let cap = AudioCapture(observeDevices: false), done = expectation(description: "Bericht")
            done.isInverted = want == nil
            cap.onUnevenBlocks = { XCTAssertEqual(LatencyLog.line($0, ts: 1), want); done.fulfill() }
            _ = try cap.begin(spool: nil, usePreRoll: false, startEngine: false)
            for n in sizes { cap.ingest(buffer(tone(n, rate: 48_000)[...], rate: 48_000)) }
            _ = cap.cancel()
            wait(for: [done], timeout: want == nil ? 0.2 : 5)
        }
    }
}
