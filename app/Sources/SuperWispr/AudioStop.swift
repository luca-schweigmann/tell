import Foundation

/// Der Nachlauf beginnt beim Loslassen. Verzögerungen im Event-Tap, auf dem
/// Main Actor und bei der Pegelprüfung laufen bereits bei offenem Mikrofon.
enum AudioStop {
    /// Gleicher RMS-Maßstab wie bei vollen Rahmen, konservativ ohne Rauschanhebung.
    static func partialIsQuiet(_ samples: [Int16], thresholdDB: Float) -> Bool {
        guard !samples.isEmpty else { return true }
        let power = samples.reduce(Float.zero) { $0 + Float($1) * Float($1) }
        return power <= Float(samples.count) * 32768 * 32768 * powf(10, thresholdDB / 10)
    }

    static func remainingMilliseconds(tail: Int, keyUp: TimeInterval, now: TimeInterval) -> Int {
        let elapsed = max(0, now - keyUp) * 1000
        return Int(max(0, Double(tail) - elapsed).rounded(.up))
    }
}
