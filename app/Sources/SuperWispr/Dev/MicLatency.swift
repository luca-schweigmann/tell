#if DEBUG || TELL_DEV
import Foundation

/// `SuperWispr --mic-latency <out.json>`: echtes Mikrofon (nur über die installierte App laufen lassen).
/// 5 Kaltstarts (Tastendruck -> erster Puffer) und, mit warmer Engine, wie viel Vorpuffer bereitliegt.
@MainActor
enum MicLatency {
    static func run(out: String) async -> Int32 {
        let cap = AudioCapture()
        final class Box: @unchecked Sendable { var ms: Double?; let lock = NSLock() }
        let box = Box()
        cap.onColdStart = { ms in box.lock.withLock { box.ms = ms } }
        var cold: [Double] = []
        do {
            for _ in 0..<5 {
                box.lock.withLock { box.ms = nil }
                try cap.begin(spool: nil, keyDown: mach_absolute_time(), usePreRoll: false)
                let deadline = Date().addingTimeInterval(3)
                while box.lock.withLock({ box.ms }) == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
                _ = cap.cancel()
                cap.stopEngine()
                if let ms = box.lock.withLock({ box.ms }) { cold.append(ms) }
                try? await Task.sleep(for: .milliseconds(400))
            }
            try cap.startEngine()
            try? await Task.sleep(for: .milliseconds(1500))
            let available = cap.availablePreRollMs
            let pre = try cap.begin(spool: nil, usePreRoll: true)
            _ = cap.cancel()
            cap.stopEngine()
            let sorted = cold.sorted()
            let res: [String: Any] = [
                "cold_start_ms": cold.map { ($0 * 10).rounded() / 10 },
                "cold_start_p50_ms": sorted.isEmpty ? NSNull() : sorted[sorted.count / 2],
                "warm_ring_available_ms": available,
                "warm_preroll_used_ms": pre * 1000 / 16_000,
                "bluetooth_input": AudioCapture.activeInputIsBluetooth(),
                "input_device": AudioDevices.current().device?.name ?? NSNull(),
            ]
            try JSONSerialization.data(withJSONObject: res, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: out))
            print("Mikrofon: Kaltstart \(cold.map { Int($0) }) ms, warm \(available) ms Ring, \(pre * 1000 / 16_000) ms Vorpuffer -> \(out)")
            return cold.count == 5 ? 0 : 1
        } catch {
            print("FEHLER: \(error.localizedDescription)")
            return 1
        }
    }
}
#endif
