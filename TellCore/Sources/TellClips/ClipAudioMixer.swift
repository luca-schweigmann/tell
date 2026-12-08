import Foundation

/// Mischt Mikrofon und Systemton auf eine lückenlose Zeitachse (48 kHz, Stereo, Float32 interleaved).
/// Jede Quelle wird nach ihrem Zeitstempel einsortiert, nicht nach Ankunft: Ein verspäteter Puffer landet an seiner Stelle,
/// ein doppelt gelieferter Bereich überschreibt sich selbst statt sich aufzuaddieren (keine Audio-Doppelung).
/// Ausgegeben wird bis `upTo - latency`, so haben beide Quellen Zeit anzukommen. Was danach für schon Ausgegebenes
/// eintrifft, wird verworfen und gezählt.
public struct ClipAudioMixer: Sendable {
    public enum Source: Int, Sendable, CaseIterable { case microphone = 0, system = 1 }

    public static let sampleRate = 48_000
    public static let channels = 2

    /// Wartezeit auf langsamere Quellen
    public let latency: Double
    /// Pegel je Quelle vor dem Summieren (Systemton etwas leiser, damit die Stimme vorn bleibt)
    public var gains: [Source: Float] = [.microphone: 1.0, .system: 0.8]

    /// nächstes auszugebendes Frame (absolute Frame-Nummer)
    public private(set) var emittedFrames: Int64 = 0
    public private(set) var lateFramesDropped: Int64 = 0

    private var buffers: [[Float]] = [[], []]

    public init(latency: Double = 0.2) { self.latency = latency }

    /// Puffer einer Quelle mit Startzeit (Clip-Sekunden). `samples` interleaved Stereo.
    public mutating func push(_ source: Source, samples: [Float], at time: Double) {
        guard time.isFinite, samples.count >= Self.channels else { return }
        let frames = samples.count / Self.channels
        var startFrame = Int64((time * Double(Self.sampleRate)).rounded())
        var skip = 0
        if startFrame < emittedFrames {
            skip = Int(min(Int64(frames), emittedFrames - startFrame))
            lateFramesDropped += Int64(skip)
            startFrame += Int64(skip)
        }
        guard skip < frames else { return }
        let s = source.rawValue
        let offset = Int(startFrame - emittedFrames)
        let needed = (offset + frames - skip) * Self.channels
        if buffers[s].count < needed {
            buffers[s].append(contentsOf: repeatElement(0, count: needed - buffers[s].count))
        }
        let gain = gains[source] ?? 1
        samples.withUnsafeBufferPointer { src in
            buffers[s].withUnsafeMutableBufferPointer { dst in
                for f in 0..<(frames - skip) {
                    let di = (offset + f) * Self.channels, si = (skip + f) * Self.channels
                    for ch in 0..<Self.channels { dst[di + ch] = src[si + ch] * gain }
                }
            }
        }
    }

    /// Gemischte Frames bis `upTo - latency` (Clip-Sekunden). Lücken sind Stille, nie Zeitverschiebung.
    public mutating func pull(upTo time: Double) -> (startFrame: Int64, samples: [Float]) {
        let target = Int64(((time - latency) * Double(Self.sampleRate)).rounded(.down))
        return pull(toFrame: target)
    }

    /// Rest ausgeben (Aufnahme-Ende): alles bis `time`, ohne Wartezeit
    public mutating func flush(upTo time: Double) -> (startFrame: Int64, samples: [Float]) {
        pull(toFrame: Int64((time * Double(Self.sampleRate)).rounded()))
    }

    private mutating func pull(toFrame target: Int64) -> (startFrame: Int64, samples: [Float]) {
        let start = emittedFrames
        guard target > start else { return (start, []) }
        let n = Int(target - start)
        var out = [Float](repeating: 0, count: n * Self.channels)
        for s in 0..<buffers.count {
            let available = min(n * Self.channels, buffers[s].count)
            guard available > 0 else { continue }
            buffers[s].withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    for i in 0..<available { dst[i] += src[i] }
                }
            }
            buffers[s].removeFirst(available)
        }
        // weich begrenzen statt hart klippen, wenn beide Quellen laut sind
        for i in 0..<out.count where abs(out[i]) > 0.95 {
            let x = out[i]
            out[i] = (x > 0 ? 1 : -1) * (0.95 + 0.05 * tanhf((abs(x) - 0.95) / 0.05))
        }
        emittedFrames = target
        return (start, out)
    }

    /// Sprecher-Spur für die lokale Erkennung: Mono 16 kHz Int16 aus Stereo 48 kHz (Mittelwert über 3 Frames)
    public static func voice16k(fromStereo48k samples: [Float]) -> [Int16] {
        let frames = samples.count / channels
        var out: [Int16] = []
        out.reserveCapacity(frames / 3)
        var f = 0
        while f + 2 < frames {
            var acc: Float = 0
            for k in 0..<3 { acc += (samples[(f + k) * 2] + samples[(f + k) * 2 + 1]) * 0.5 }
            let v = max(-1, min(1, acc / 3))
            out.append(Int16(v * 32_767))
            f += 3
        }
        return out
    }
}
