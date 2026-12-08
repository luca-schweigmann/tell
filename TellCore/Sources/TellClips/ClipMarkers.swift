import CoreGraphics
import Foundation

/// Gezeichnete Markierung im Video. Punkte normiert auf die Aufnahmefläche (0…1, Ursprung oben links),
/// damit sie bei Retina, zweitem Display und Export-Zoom an derselben Stelle sitzen.
public enum ClipMark: Codable, Sendable, Equatable {
    case stroke([CGPoint])
    case arrow(start: CGPoint, end: CGPoint)
    case pin(number: Int, point: CGPoint)
    case rect(CGRect)

    /// Ankerpunkt für den Frame-Marker: Pfeilspitze, Pin, Mitte von Strich oder Rahmen
    public var anchor: CGPoint {
        switch self {
        case .stroke(let pts):
            guard let box = ClipMark.boundingBox(pts) else { return .zero }
            return CGPoint(x: box.midX, y: box.midY)
        case .arrow(_, let end): return end
        case .pin(_, let p): return p
        case .rect(let r): return CGPoint(x: r.midX, y: r.midY)
        }
    }

    public var markerKind: FrameMarker.Kind {
        switch self {
        case .stroke: .pen
        case .arrow: .arrow
        case .pin: .pin
        case .rect: .rect
        }
    }

    static func boundingBox(_ pts: [CGPoint]) -> CGRect? {
        guard let first = pts.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in pts.dropFirst() {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// Sprungmarke für den späteren 1-Klick „Frame + Zitat an Coding-Agent“: wann und wohin Luca gezeigt hat.
public struct FrameMarker: Codable, Sendable, Equatable, ClipTimed {
    public enum Kind: String, Codable, Sendable { case pen, arrow, pin, rect }
    public var time: Double
    public var kind: Kind
    /// normiert auf die Aufnahmefläche, Ursprung oben links
    public var point: CGPoint
    /// Satz aus dem lokalen Transkript rund um den Zeitpunkt (nachgelagert gefüllt)
    public var quote: String?

    public init(time: Double, kind: Kind, point: CGPoint, quote: String? = nil) {
        self.time = time
        self.kind = kind
        self.point = point
        self.quote = quote
    }
}

/// Mausklick während der Aufnahme: Grundlage für Auto-Zoom auf Klick
public struct ClickEvent: Codable, Sendable, Equatable, ClipTimed {
    public enum Button: String, Codable, Sendable { case left, right }
    public var time: Double
    /// normiert auf die Aufnahmefläche, Ursprung oben links; außerhalb der Fläche liegt er außerhalb von 0…1
    public var point: CGPoint
    public var button: Button

    public init(time: Double, point: CGPoint, button: Button = .left) {
        self.time = time
        self.point = point
        self.button = button
    }

    public var isInsideCanvas: Bool { (0...1).contains(point.x) && (0...1).contains(point.y) }
}

/// Mausposition (normiert) für den geglätteten Cursor
public struct CursorSample: Codable, Sendable, Equatable, ClipTimed {
    public var time: Double
    public var point: CGPoint
    public init(time: Double, point: CGPoint) {
        self.time = time
        self.point = point
    }
}

/// Zeichnung über die Zeit: jeder Zustand, den Luca auf dem Bildschirm sah, mit dem Moment, ab dem er galt.
/// Video und Vorschau lesen daraus dasselbe: was zu Zeit t sichtbar war, steht zu Zeit t im Bild.
public struct ClipDrawingTrack: Codable, Sendable, Equatable {
    public struct Snapshot: Codable, Sendable, Equatable {
        public var time: Double
        public var marks: [ClipMark]
    }

    public private(set) var snapshots: [Snapshot] = []

    public init() {}

    /// Neuer Zustand ab `t`. Gleicher Zustand wird nicht doppelt gespeichert, Zeiten bleiben monoton.
    public mutating func record(_ marks: [ClipMark], at t: Double) {
        let t = max(t, snapshots.last?.time ?? 0)
        if let last = snapshots.last {
            if last.marks == marks { return }
            if last.time == t { snapshots[snapshots.count - 1].marks = marks; return }
        } else if marks.isEmpty {
            return
        }
        snapshots.append(Snapshot(time: t, marks: marks))
    }

    /// Sichtbare Markierungen zur Zeit t (letzter Zustand ≤ t)
    public func marks(at t: Double) -> [ClipMark] {
        var lo = 0, hi = snapshots.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if snapshots[mid].time <= t { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return found >= 0 ? snapshots[found].marks : []
    }

    /// Ein Frame-Marker je neu hinzugekommener Markierung, zum Zeitpunkt, an dem sie erschien
    public var markers: [FrameMarker] {
        var out: [FrameMarker] = []
        var previous: [ClipMark] = []
        for snap in snapshots {
            for mark in snap.marks where !previous.contains(mark) {
                out.append(FrameMarker(time: snap.time, kind: mark.markerKind, point: mark.anchor))
            }
            previous = snap.marks
        }
        return out
    }

    /// Auf den Trim begrenzt: Zustand am neuen Start bleibt erhalten (bei 0), spätere Zeiten neu bezogen
    public func trimmed(to trim: ClipTrim) -> ClipDrawingTrack {
        var out = ClipDrawingTrack()
        let atStart = marks(at: trim.start)
        if !atStart.isEmpty { out.snapshots.append(Snapshot(time: 0, marks: atStart)) }
        for snap in snapshots where snap.time > trim.start && trim.contains(snap.time) {
            out.record(snap.marks, at: snap.time - trim.start)
        }
        return out
    }
}
