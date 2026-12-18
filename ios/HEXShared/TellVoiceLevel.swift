import Foundation

/// One level curve for every Tell meter on iPhone: the keyboard's capture page, the app's own
/// recorder, the recording bars, the 52 pt mini bar and the glass apple.
///
/// Build 39 lit the bars to the top at ordinary speaking volume: the keyboard measured block
/// peaks (10 to 15 dB above RMS for speech), a running auto-level stretched every take to its own
/// maximum, and the bars added 1.45× gain. Now every source reports RMS in dBFS and this curve
/// maps it on a dB scale, with a soft knee above −14 dBFS, so normal speech moves in the middle
/// and only real emphasis reaches the top:
///
/// - noise floor (≤ −50 dBFS, RMS ≤ 0.003): calm idle, 0.08 to 0.10
/// - conversation (−26 to −14 dBFS, RMS 0.05 to 0.20): 0.32 to 0.68
/// - emphasis (−8 to 0 dBFS, RMS ≥ 0.40): 0.84 to 1.0
nonisolated enum TellVoiceLevel {
    /// Fast attack for syllable onsets.
    static let attack: Double = 0.045
    /// Soft release, so syllables breathe instead of snapping back.
    static let release: Double = 0.140

    /// Knee points in dBFS → level. Slopes per dB: 0.001, 0.0075, 0.011, 0.030, then the
    /// soft knee 0.027 and 0.020. Between the points a monotone cubic keeps the curve smooth.
    static let knees: [(db: Double, level: Double)] = [
        (-70, 0.08), (-50, 0.10), (-38, 0.19), (-26, 0.32), (-14, 0.68), (-8, 0.84), (0, 1.0)
    ]

    /// RMS (linear, 0...1) in dBFS, floored at −120.
    static func dBFS(rms: Double) -> Double {
        guard rms.isFinite, rms > 0 else { return -120 }
        return max(-120, 20 * log10(rms))
    }

    /// RMS of 16-bit PCM in linear full scale. 0 for an empty buffer.
    static func rms(int16 data: Data) -> Double {
        let count = data.count / MemoryLayout<Int16>.size
        guard count > 0 else { return 0 }
        var sum = 0.0
        data.withUnsafeBytes { raw in
            for sample in raw.bindMemory(to: Int16.self).prefix(count) {
                let value = Double(Int16(littleEndian: sample)) / 32768
                sum += value * value
            }
        }
        return (sum / Double(count)).squareRoot()
    }

    /// The display level for a loudness in dBFS (RMS), 0.08...1.
    static func normalized(dBFS db: Double) -> Double {
        let points = knees
        guard db.isFinite else { return points[0].level }
        if db <= points[0].db { return points[0].level }
        if db >= points[points.count - 1].db { return points[points.count - 1].level }
        let index = (1..<points.count).first { db <= points[$0].db }! - 1
        let tangents = Self.tangents
        let (x0, y0) = points[index], (x1, y1) = points[index + 1]
        let h = x1 - x0
        let t = (db - x0) / h
        let t2 = t * t, t3 = t2 * t
        let value = (2 * t3 - 3 * t2 + 1) * y0 + (t3 - 2 * t2 + t) * h * tangents[index]
            + (-2 * t3 + 3 * t2) * y1 + (t3 - t2) * h * tangents[index + 1]
        return min(1, max(points[0].level, value))
    }

    static func normalized(dBFS db: Float) -> Float {
        Float(normalized(dBFS: Double(db)))
    }

    static func normalized(rms: Double) -> Double {
        normalized(dBFS: dBFS(rms: rms))
    }

    /// Fritsch–Carlson tangents: monotone between the knee points, no overshoot.
    private static let tangents: [Double] = {
        let p = knees
        let slopes = (0..<p.count - 1).map { (p[$0 + 1].level - p[$0].level) / (p[$0 + 1].db - p[$0].db) }
        var m = [slopes[0]] + (1..<p.count - 1).map { i in
            slopes[i - 1] * slopes[i] <= 0 ? 0 : (slopes[i - 1] + slopes[i]) / 2
        } + [slopes[slopes.count - 1]]
        for i in 0..<slopes.count where slopes[i] > 0 {
            let a = m[i] / slopes[i], b = m[i + 1] / slopes[i]
            let s = a * a + b * b
            if s > 9 {
                let tau = 3 / s.squareRoot()
                m[i] = tau * a * slopes[i]
                m[i + 1] = tau * b * slopes[i]
            }
        }
        return m
    }()

    /// Attack/release follower on the display clock: quick to rise, soft to fall.
    nonisolated struct Follower: Equatable, Sendable {
        var value: Double

        init(value: Double = 0) { self.value = value }

        @discardableResult
        mutating func step(toward target: Double, dt: Double) -> Double {
            guard dt > 0 else { return value }
            let tau = target > value ? TellVoiceLevel.attack : TellVoiceLevel.release
            value += (target - value) * (1 - exp(-dt / tau))
            return value
        }
    }
}
