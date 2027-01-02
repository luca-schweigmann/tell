import Foundation

/// Pausen auf der Zeitachse eines Meetings. Die Achse ist die Uhrzeit seit `startedAt` und läuft in der Pause weiter,
/// damit `startedAt + t` für jedes Segment, jede Notiz und jede Marke stimmt. Einzige Quelle sind die Marken im Meeting.
public struct MeetingPauses: Sendable, Equatable {
    public struct Interval: Sendable, Equatable {
        public let start: Double
        /// nil = die Pause läuft noch
        public fileprivate(set) var end: Double?
    }

    public private(set) var intervals: [Interval] = []

    public init(markers: [TimelineMarker]) {
        for mark in markers.filter({ $0.isPause || $0.isResume }).sorted(by: { $0.t < $1.t }) {
            if mark.isPause, !isOpen {
                intervals.append(Interval(start: mark.t))
            } else if mark.isResume, isOpen {
                intervals[intervals.count - 1].end = mark.t
            }
        }
    }

    public var isOpen: Bool { intervals.last.map { $0.end == nil } ?? false }

    /// So viele Sekunden hat Tell bis zur Meeting-Sekunde `t` aufgenommen, ohne die Pausen.
    public func recorded(until t: Double) -> Double {
        max(0, intervals.reduce(t) { $0 - max(0, min($1.end ?? t, t) - $1.start) })
    }
}

extension TimelineMarker {
    // Kein eigener `Kind`: Ältere Versionen und Geräte im Sync könnten das ganze Meeting sonst nicht mehr lesen.
    static func pause(at t: Double) -> TimelineMarker { TimelineMarker(kind: .trackStopped, t: t, detail: "Pausiert") }
    static func resume(at t: Double) -> TimelineMarker { TimelineMarker(kind: .trackStarted, t: t, detail: "Fortgesetzt") }

    public var isPause: Bool { self == .pause(at: t) }
    public var isResume: Bool { self == .resume(at: t) }
}

extension Meeting {
    public var pauses: MeetingPauses { MeetingPauses(markers: markers) }

    /// Aufgenommene Dauer bis zum Ende, ohne die Pausen. Ohne Ende zählt, was schon auf der Achse steht.
    public var recordedDuration: Double {
        recorded(until: (endedAt ?? startedAt).timeIntervalSince(startedAt))
    }

    /// Aufgenommene Sekunden bis zur Uhrzeit `t`. Steht eine zurückgestellte Systemuhr vor dem letzten Text oder der
    /// letzten Pausenmarke, zählen diese.
    public func recorded(until t: Double) -> Double {
        let content = segments.map(\.t1) + markers.filter { $0.isPause || $0.isResume }.map(\.t)
        return pauses.recorded(until: content.reduce(t, max))
    }

    /// Pause eintragen, frühestens am Ende von allem, was schon auf der Achse steht. nil = Es ist schon pausiert.
    @discardableResult
    public mutating func pause(at t: Double) -> Double? {
        guard !pauses.isOpen else { return nil }
        let at = afterContent(t)
        // Ein Geräteausfall endet hier. Nach der Pause beginnt eine Aufnahme mit den Geräten von dann.
        for track in [CaptureRouteEvent.Track.microphone, .system] {
            for gap in markers where gap.kind == .gap && gap.detail.hasPrefix(HotSwapTracker.name(track) + " fehlt ab ") {
                HotSwapTracker.recordGap(track, start: gap.t, end: at, in: &markers)
            }
        }
        markers.append(.pause(at: at))
        return at
    }

    /// Pause beenden. Die Rückgabe ist die Meeting-Sekunde, ab der die neue Aufnahme zählt. nil = Es ist nicht pausiert.
    /// Auch eine zurückgestellte Systemuhr legt neuen Text nie vor alten.
    public mutating func resume(at t: Double) -> Double? {
        guard pauses.isOpen else { return nil }
        let at = afterContent(t)
        markers.append(.resume(at: at))
        return at
    }

    /// `t`, aber nie vor einem Segment oder einer Notiz und mindestens ein Sample nach der letzten Pausenmarke
    private func afterContent(_ t: Double) -> Double {
        let mark = markers.filter { $0.isPause || $0.isResume }.map { $0.t + 1 / AudioTimeline.rate }
        return (segments.map(\.t1) + notes.map { $0.editedAtOffset ?? $0.typedAtOffset } + mark).reduce(t, max)
    }
}
