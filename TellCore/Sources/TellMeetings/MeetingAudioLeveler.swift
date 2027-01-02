import Foundation
import TellCore

/// Nur die Kopie für die Erkennung (16 kHz mono). Ein leiser Sprecher bekommt auch dann
/// Verstärkung, wenn im selben 30-s-Stück jemand direkt neben dem Mikrofon spricht.
public enum MeetingAudioLeveler {
    public static let maxGainDB: Float = 22
    private static let block = 16_000
    private static let ramp = 800 // 50 ms

    /// Kopie für die Erkennung am Mac, nil nur bei Stille. Ein kurzes „Ja“ liegt unter der Mindestdauer
    /// von `prepare` und geht deshalb unverändert weiter, sobald es die feste Grenze von `PauseCutter` erreicht.
    public static func forRecognition(_ samples: [Int16]) -> [Int16]? {
        prepare(samples) ?? (PauseCutter().isSilent(samples) ? nil : samples)
    }

    /// nil bei Stille, Grundrauschen und einzelnen Impulsen. Pausen und Zeitachse bleiben erhalten.
    public static func prepare(_ samples: [Int16]) -> [Int16]? {
        var meter = SpeechGate.Accumulator()
        meter.append(samples)
        let frames = block / SpeechGate.frame
        var gains: [Float] = []
        var heard = false
        for start in stride(from: 0, to: meter.frameCount, by: frames) {
            let window = max(0, start - frames / 2)..<min(meter.frameCount, start + frames + frames / 2)
            let region = start..<min(meter.frameCount, start + frames)
            guard let level = meter.meetingLevel(in: region, context: window) else {
                gains.append(1)
                continue
            }
            heard = true
            let boost = min(maxGainDB, max(0, -28 - level))
            gains.append(powf(10, boost / 20))
        }
        guard heard else { return nil }
        guard gains.contains(where: { $0 > 1 }) else { return samples }

        var output = samples
        for i in gains.indices {
            let start = i * block
            let end = i == gains.count - 1 ? samples.count : start + block
            let previous = i > 0 ? gains[i - 1] : gains[i]
            let current = gains[i]
            if previous == 1 && current == 1 { continue }
            for j in start..<end {
                let mix = min(1, Float(j - start) / Float(ramp))
                let gain = previous + (current - previous) * mix
                let sample = Float(samples[j]) * gain
                // Weiches Knie bei −1,4 dBFS. Unterhalb bleibt die Wellenform linear.
                let excess = abs(sample) - 28_000
                let limited = excess > 0 ? copysignf(28_000 + 4_766 * tanhf(excess / 4_766), sample) : sample
                output[j] = Int16(limited.rounded())
            }
        }
        return output
    }
}
