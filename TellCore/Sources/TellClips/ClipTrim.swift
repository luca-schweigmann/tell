import Foundation

/// Zwei Griffe: sichtbarer Start und sichtbares Ende. Zeiten in Sekunden ab Clip-Beginn.
/// Alles, was den Clip verlässt (Datei, Marker, Zitate, Klicks), wird auf diesen Ausschnitt begrenzt und neu bezogen.
public struct ClipTrim: Codable, Sendable, Equatable {
    /// kürzester Ausschnitt, den die Griffe zulassen
    public static let minimumLength: Double = 0.5

    public private(set) var start: Double
    public private(set) var end: Double
    public let duration: Double

    public init(duration: Double) {
        let d = Self.sane(duration)
        self.duration = d
        self.start = 0
        self.end = d
    }

    public init(start: Double, end: Double, duration: Double) {
        self.init(duration: duration)
        setEnd(end)
        setStart(start)
    }

    private static func sane(_ x: Double) -> Double { x.isFinite ? max(0, x) : 0 }
    private var minLength: Double { min(Self.minimumLength, duration) }

    public var length: Double { end - start }
    public var isFull: Bool { start <= 0.0005 && end >= duration - 0.0005 }

    /// Startgriff: nie hinter das Ende minus Mindestlänge
    public mutating func setStart(_ t: Double) {
        let t = Self.sane(t)
        start = min(t, end - minLength)
        start = max(0, start)
    }

    /// Endgriff: nie vor den Start plus Mindestlänge, nie hinter die Dauer
    public mutating func setEnd(_ t: Double) {
        let t = t.isFinite ? t : duration
        end = max(t, start + minLength)
        end = min(duration, end)
    }

    public mutating func reset() {
        start = 0
        end = duration
    }

    /// halboffen [start, end): ein Ereignis genau am Ende gehört nicht mehr dazu
    public func contains(_ t: Double) -> Bool { t >= start && t < end }

    /// Zeit im gekürzten Clip, `nil` wenn sie herausgeschnitten ist
    public func retime(_ t: Double) -> Double? { contains(t) ? t - start : nil }

    /// Griffposition 0…1 auf der Leiste
    public func fraction(of t: Double) -> Double { duration > 0 ? min(1, max(0, t / duration)) : 0 }
    public func time(atFraction f: Double) -> Double { min(1, max(0, f.isFinite ? f : 0)) * duration }

    public enum Handle: Sendable, Equatable { case start, end }

    /// Welcher Griff einem Klick auf der Leiste am nächsten liegt (bei Gleichstand der, der sich bewegen kann)
    public func nearestHandle(toFraction f: Double) -> Handle {
        let t = time(atFraction: f)
        let ds = abs(t - start), de = abs(t - end)
        if ds == de { return t < start ? .start : .end }
        return ds < de ? .start : .end
    }
}

/// Alles mit einer Zeitmarke, das mit dem Trim wandert
public protocol ClipTimed: Sendable {
    var time: Double { get set }
}

extension Array where Element: ClipTimed {
    /// Nur was im Ausschnitt liegt, Zeiten relativ zum neuen Start
    public func trimmed(to trim: ClipTrim) -> [Element] {
        compactMap { item in
            guard let t = trim.retime(item.time) else { return nil }
            var copy = item
            copy.time = t
            return copy
        }
    }
}
