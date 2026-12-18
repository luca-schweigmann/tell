import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

@Suite("Wave E1 · PauseCutter inkrementelles Frame-RMS (Parität)")
struct WaveE1PauseCutterTests {
    private static func speech(_ seconds: Double, amp: Double = 0.2, freq: Double = 0.07) -> [Int16] {
        (0..<Int(seconds * 16_000)).map { Int16(sin(Double($0) * freq) * amp * 32_767) }
    }

    private static func silence(_ seconds: Double) -> [Int16] {
        [Int16](repeating: 0, count: Int(seconds * 16_000))
    }

    @Test("Inkrementelles Frame-RMS im Ringpuffer ist bit-identisch zu PauseCutter.frameRMS auch bei ungeraden Append-Größen")
    func incrementalFrameRMSMatchesFullScan() {
        let c = PauseCutter()
        let buf = MemoryOnlyAudioBuffer(blockSeconds: 12)
        let signal = Self.speech(4.2, amp: 0.25) + Self.silence(0.6) + Self.speech(3.1, amp: 0.15, freq: 0.11)
        // Ungerade Stückgrößen (nicht durch 160 teilbar) testen den Frame-Übergang über mehrere Appends
        let chunkSizes = [73, 160, 251, 512, 19, 1_337, 480]
        var pos = 0, step = 0
        while pos < signal.count {
            let n = min(chunkSizes[step % chunkSizes.count], signal.count - pos)
            let slice = Array(signal[pos..<(pos + n)])
            buf.append(slice, t: Double(pos) / 16_000)
            pos += n
            step += 1
        }
        #expect(buf.snapshotFrameRMS() == c.frameRMS(signal))
        #expect(c.cut(frameRMS: buf.snapshotFrameRMS()) == c.cut(signal))
    }

    @Test("takeChunk(using:) liefert exakt dieselben Schnitte wie takeChunk(cut: cutter.cut) über Pause, Zwangsschnitt und Zeitsprung")
    func takeChunkUsingMatchesLegacyCut() throws {
        var c = PauseCutter()
        c.minChunk = 2.5
        c.maxChunk = 6

        let inc = MemoryOnlyAudioBuffer(blockSeconds: 12)
        let ref = MemoryOnlyAudioBuffer(blockSeconds: 12)

        // 1. Sprache + Pause + Sprache + 8 s Dauer-Sprache (Zwangsschnitt)
        let stream1 = Self.speech(3.4, amp: 0.25) + Self.silence(0.45) + Self.speech(8.2, amp: 0.18)
        let step = 320 // 20-ms-Callbacks wie CoreAudio
        var t = 10.0
        var i = 0
        var incOut: [(Int, Double)] = []
        var refOut: [(Int, Double)] = []

        while i < stream1.count {
            let end = min(stream1.count, i + step)
            let block = Array(stream1[i..<end])
            inc.append(block, t: t)
            ref.append(block, t: t)
            t += Double(block.count) / 16_000
            i = end
            // Alle 500 ms (25 * 20 ms) abfragen wie im Live-Timer
            if (i / step) % 25 == 0 {
                while let a = inc.takeChunk(using: c) { incOut.append((a.samples.count, a.t)) }
                while let b = ref.takeChunk(cut: c.cut) { refOut.append((b.samples.count, b.t)) }
            }
        }
        // Zeitsprung (Gerätewechsel): Abschnitt vor der Lücke wird ohne Pause herausgegeben
        let afterGap = Self.speech(1.0, amp: 0.2)
        inc.append(afterGap, t: t + 3.0)
        ref.append(afterGap, t: t + 3.0)
        while let a = inc.takeChunk(using: c) { incOut.append((a.samples.count, a.t)) }
        while let b = ref.takeChunk(cut: c.cut) { refOut.append((b.samples.count, b.t)) }

        #expect(incOut.count >= 3)
        #expect(incOut.count == refOut.count)
        for (a, b) in zip(incOut, refOut) {
            #expect(a.0 == b.0 && abs(a.1 - b.1) < 1e-9)
        }
        #expect(abs(inc.bufferedSeconds - ref.bufferedSeconds) < 1e-9)
    }

    @Test("RAM-Deckel-Verdrängung (auch ungerade) und purge halten Frame-RMS-Invariante exakt ein")
    func evictionAndPurgeKeepFrameRMSExact() {
        let c = PauseCutter()
        let buf = MemoryOnlyAudioBuffer(blockSeconds: 1) // Cap = 2 s = 32_000 Samples
        let first = Self.speech(2.0, amp: 0.2)
        let extra = Array(Self.speech(0.5, amp: 0.3).prefix(5_077)) // ungerader Überlauf -> nicht durch 160 teilbar
        buf.append(first, t: 0)
        buf.append(extra, t: 2.0)

        let combined = first + extra
        let expectedTail = Array(combined.suffix(32_000))
        #expect(buf.snapshotFrameRMS() == c.frameRMS(expectedTail))

        buf.purge()
        #expect(buf.snapshotFrameRMS().isEmpty && buf.bufferedSeconds == 0)
    }

    @Test("isSilent(frameCount:rmsAt:) stimmt mit isSilent(_:) überein")
    func isSilentParity() {
        let c = PauseCutter()
        for sample in [Self.silence(3), Self.speech(0.5) + Self.silence(2.5), Self.speech(3), [Int16]()] {
            let rms = c.frameRMS(sample)
            #expect(c.isSilent(sample) == c.isSilent(frameCount: rms.count) { rms[$0] })
        }
    }
}
