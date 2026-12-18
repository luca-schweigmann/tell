import Foundation

/// Deterministic PRNG for the model-based suites: same seed, same action sequence on every run
/// and every machine, so a failing trace can be replayed exactly from the printed seed.
struct XorShift64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        // Zero is XorShift's only fixed point.
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[Int(next() % UInt64(items.count))]
    }

    mutating func chance(_ percent: UInt64) -> Bool {
        next() % 100 < percent
    }

    /// The seed of sequence `index` in a suite run from `base`.
    static func seed(base: UInt64, index: Int) -> UInt64 {
        base &+ UInt64(index) &* 0x9E37_79B9_7F4A_7C15
    }
}

/// A replayable failure line: suite, seed, and the steps that led to the broken invariant.
struct MBTTrace {
    let suite: String
    let seed: UInt64
    private(set) var steps: [String] = []

    init(suite: String, seed: UInt64) {
        self.suite = suite
        self.seed = seed
    }

    mutating func record(_ step: String) { steps.append(step) }

    func failure(_ invariant: String) -> String {
        let hex = String(seed, radix: 16)
        return "\(suite) seed 0x\(hex) step \(steps.count): \(invariant)\n  trace: \(steps.enumerated().map { "\($0.offset + 1).\($0.element)" }.joined(separator: " → "))"
    }
}
