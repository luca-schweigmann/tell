import Foundation
import UIKit

/// What a warm session really costs on the iPhone, measured during every one (D-020): its
/// length, the battery level at its start and end (with battery monitoring on only while it
/// runs, then back as it was), the app's `phys_footprint` at start, peak and end, and the
/// dictations in it. At its end one line goes to `KeyboardProbeLog`, with `%/h` when the
/// iPhone stayed unplugged long enough for the battery's 1 % steps to say something.
///
/// The battery figure is the whole iPhone's drain while Tell was ready (screen, other apps,
/// radio), not the keepalive's share alone: comparing a session with the screen off against
/// one without Tell ready gives that share.
@MainActor
final class TellWarmTelemetry {
    struct Reading: Equatable, Sendable {
        /// 0…1, or negative when iOS doesn't say (the simulator).
        var battery: Float
        var charging: Bool
        var footprintMB: Double
    }

    /// The device seam: battery monitoring on or off (returns what it was), and one reading.
    @MainActor
    struct Device {
        var setBatteryMonitoring: (Bool) -> Bool
        var read: () -> Reading

        static var live: Device { Device(
            setBatteryMonitoring: { on in
                let was = UIDevice.current.isBatteryMonitoringEnabled
                UIDevice.current.isBatteryMonitoringEnabled = on
                return was
            },
            read: {
                let device = UIDevice.current
                return Reading(
                    battery: device.batteryLevel,
                    charging: device.batteryState == .charging || device.batteryState == .full,
                    footprintMB: KeyboardProbeLog.footprintMB()
                )
            }
        ) }
    }

    struct Summary: Codable, Equatable, Sendable {
        var startedAt: Date
        var endedAt: Date
        /// 0…1 at start and end; nil where iOS didn't say.
        var batteryStart: Float?
        var batteryEnd: Float?
        /// Unplugged at the start, at the end and at every sample between.
        var unplugged: Bool
        var ramStartMB: Double
        var ramPeakMB: Double
        var ramEndMB: Double
        var dictations: Int

        var minutes: Double { endedAt.timeIntervalSince(startedAt) / 60 }

        /// Battery percentage points per hour, unplugged sessions only.
        var percentPerHour: Double? {
            guard unplugged, let batteryStart, let batteryEnd else { return nil }
            return TellWarmTelemetry.percentPerHour(
                from: batteryStart, to: batteryEnd, seconds: endedAt.timeIntervalSince(startedAt)
            )
        }

        var line: String {
            func percent(_ level: Float?) -> String { level.map { "\(Int(($0 * 100).rounded())) %" } ?? "?" }
            let rate = percentPerHour.map { String(format: "%.1f %%/h", $0) }
                ?? (unplugged ? "too short for %/h" : "charging, no %/h")
            return String(
                format: "warm session: %.1f min, battery %@ → %@ (%@), RAM %.1f/%.1f/%.1f MB start/peak/end, %d dictations",
                minutes, percent(batteryStart), percent(batteryEnd), rate, ramStartMB, ramPeakMB, ramEndMB, dictations
            )
        }
    }

    /// Under this the battery's 1 % steps (5 % on older iPhones) say nothing per hour.
    nonisolated static let minimumSeconds: TimeInterval = 10 * 60
    /// RAM and plugged-in state are sampled at most this often while warm.
    static let sampleInterval: TimeInterval = 60
    nonisolated static let lastSummaryKey = "tell.warmTelemetry.last"

    nonisolated static func percentPerHour(from start: Float, to end: Float, seconds: TimeInterval) -> Double? {
        guard start >= 0, end >= 0, seconds >= minimumSeconds else { return nil }
        return Double(start - end) * 100 / (seconds / 3600)
    }

    private struct Running {
        var startedAt: Date
        var start: Reading
        var peakMB: Double
        var unplugged: Bool
        var dictations = 0
        var sampledAt: Date
        var monitoringWas: Bool
    }

    private let device: Device
    private let now: () -> Date
    private let store: UserDefaults
    private let log: (String) -> Void
    private var running: Running?

    init(
        device: Device? = nil,
        now: @escaping () -> Date = Date.init,
        store: UserDefaults = .standard,
        log: @escaping (String) -> Void = { KeyboardProbeLog.shared.write($0) }
    ) {
        self.device = device ?? .live
        self.now = now
        self.store = store
        self.log = log
    }

    var isRunning: Bool { running != nil }

    func begin() {
        guard running == nil else { return }
        let monitoringWas = device.setBatteryMonitoring(true)
        let reading = device.read()
        let at = now()
        running = Running(
            startedAt: at,
            start: reading,
            peakMB: reading.footprintMB,
            unplugged: !reading.charging,
            sampledAt: at,
            monitoringWas: monitoringWas
        )
        log(String(format: "warm session started: battery %@, RAM %.1f MB",
                   reading.battery >= 0 ? "\(Int((reading.battery * 100).rounded())) %" : "?", reading.footprintMB))
    }

    func noteDictation() {
        running?.dictations += 1
        sample(force: true)
    }

    /// From the warm session's loop: one reading per `sampleInterval`.
    func sample(force: Bool = false) {
        guard var current = running else { return }
        let at = now()
        guard force || at.timeIntervalSince(current.sampledAt) >= Self.sampleInterval else { return }
        let reading = device.read()
        current.peakMB = max(current.peakMB, reading.footprintMB)
        current.unplugged = current.unplugged && !reading.charging
        current.sampledAt = at
        running = current
    }

    @discardableResult
    func end() -> Summary? {
        guard let current = running else { return nil }
        running = nil
        let reading = device.read()
        _ = device.setBatteryMonitoring(current.monitoringWas)
        let summary = Summary(
            startedAt: current.startedAt,
            endedAt: now(),
            batteryStart: current.start.battery >= 0 ? current.start.battery : nil,
            batteryEnd: reading.battery >= 0 ? reading.battery : nil,
            unplugged: current.unplugged && !reading.charging,
            ramStartMB: current.start.footprintMB,
            ramPeakMB: max(current.peakMB, reading.footprintMB),
            ramEndMB: reading.footprintMB,
            dictations: current.dictations
        )
        log(summary.line)
        if let data = try? JSONEncoder().encode(summary) {
            store.set(data, forKey: Self.lastSummaryKey)
        }
        return summary
    }

    /// The last finished session's measurement, for Settings › Dictation.
    nonisolated static func lastSummary(in store: UserDefaults = .standard) -> Summary? {
        store.data(forKey: lastSummaryKey).flatMap { try? JSONDecoder().decode(Summary.self, from: $0) }
    }
}
