import Foundation

/// Eine monotone Zeitachse für Bild, Kamera und alle Tonquellen: Host-Zeit (Sekunden, `CMClockGetHostTimeClock`)
/// minus Startzeit. Alles vor dem Start fällt weg.
public struct ClipClock: Sendable, Equatable {
    public private(set) var origin: Double?

    public init() {}

    public mutating func start(at host: Double) {
        guard origin == nil else { return }
        origin = host
    }

    public var isRunning: Bool { origin != nil }

    /// Clip-Zeit, `nil` vor dem Start
    public func time(forHost host: Double) -> Double? {
        guard let origin, host.isFinite else { return nil }
        let t = host - origin
        return t >= 0 ? t : nil
    }
}

/// Bildtakt für den Writer: feste Rate (CFR), streng steigende Zeitstempel. Hängt der Encoder, fallen Bilder weg,
/// die Tonzeit bleibt unberührt.
public struct ClipFrameGate: Sendable, Equatable {
    public let fps: Int
    public private(set) var lastIndex: Int64 = -1
    public private(set) var dropped = 0

    public init(fps: Int) { self.fps = max(1, fps) }

    public var interval: Double { 1 / Double(fps) }

    /// Bildnummer für Zeit t, oder `nil`, wenn für diesen Slot schon ein Bild geschrieben wurde
    public mutating func admit(_ t: Double) -> Int64? {
        guard t.isFinite, t >= 0 else { return nil }
        let idx = Int64((t * Double(fps)).rounded(.down))
        guard idx > lastIndex else { return nil }
        if lastIndex >= 0, idx > lastIndex + 1 { dropped += Int(idx - lastIndex - 1) }
        lastIndex = idx
        return idx
    }

    public func time(ofFrame index: Int64) -> Double { Double(index) / Double(fps) }
}
