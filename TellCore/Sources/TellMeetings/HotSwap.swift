import Foundation

/// Geräteereignis einer Spur während der Aufnahme (Reliability P0 #2). Kommt aus `DualTrackCapture` (CoreAudio/AVAudioEngine)
/// oder im Test aus einer Attrappe. Zeiten sind Meeting-Sekunden auf der gemeinsamen monotonen Uhr.
public struct CaptureRouteEvent: Sendable, Equatable {
    public enum Track: String, Sendable { case microphone, system }
    public enum Phase: Sendable, Equatable {
        /// Gerät weg oder gewechselt; `t` = Ende des letzten Audios dieser Spur vor dem Wechsel
        case lost
        /// erstes Audio vom neuen Gerät ist da; `t` = Beginn dieses Audios
        case restored
        /// Neuverbindung gescheitert (wird weiter versucht)
        case retrying(String)
    }
    public var track: Track
    public var phase: Phase
    public var t: Double
    /// Gerätename, wenn bekannt („MacBook Pro-Mikrofon“, „AirPods“)
    public var device: String?

    public init(track: Track, phase: Phase, t: Double, device: String? = nil) {
        self.track = track; self.phase = phase; self.t = t; self.device = device
    }
}

/// Macht aus Geräteereignissen Zeitachsen-Marker: genau eine Lücke von „letztes Audio alt“ bis „erstes Audio neu“
/// und einen Routenwechsel mit altem und neuem Gerät. Die andere Spur ist davon nie betroffen.
public struct HotSwapTracker: Sendable {
    struct Open: Sendable { var t: Double; var device: String? }
    private var open: [CaptureRouteEvent.Track: Open] = [:]
    private var devices: [CaptureRouteEvent.Track: String] = [:]
    /// Lücken kürzer als das gelten nicht als Lücke (Puffergrenze), nur der Gerätewechsel wird notiert
    public var minGap: Double = 0.05

    public init() {}

    public func isInterrupted(_ track: CaptureRouteEvent.Track) -> Bool { open[track] != nil }

    public static func name(_ t: CaptureRouteEvent.Track) -> String { t == .microphone ? "Mikrofon" : "Systemton" }

    /// Gerät der Spur beim Start (für „alt → neu“)
    public mutating func started(_ track: CaptureRouteEvent.Track, device: String?) { if let device { devices[track] = device } }

    /// Ereignis verarbeiten; Rückgabe: neue Marker für das Meeting
    public mutating func handle(_ e: CaptureRouteEvent) -> [TimelineMarker] {
        let name = Self.name(e.track)
        switch e.phase {
        case .lost:
            // erstes „weg“ zählt; ein zweites während der Unterbrechung verschiebt den Lückenbeginn nicht
            if open[e.track] == nil { open[e.track] = Open(t: e.t, device: devices[e.track] ?? e.device) }
            return []
        case .retrying:
            return []
        case .restored:
            var out: [TimelineMarker] = []
            let old = open.removeValue(forKey: e.track)
            let from = old?.device ?? devices[e.track]
            if let d = e.device { devices[e.track] = d }
            if let old, e.t - old.t >= minGap {
                out.append(TimelineMarker(kind: .gap, t: old.t,
                                          detail: "\(name) fehlt von \(MeetingTime.label(old.t)) bis \(MeetingTime.label(e.t)) (Gerätewechsel)"))
            }
            let to = e.device ?? "Standardgerät"
            out.append(TimelineMarker(kind: .routeChange, t: e.t, detail: from.map { "\(name): \($0) → \(to)" } ?? "\(name): \(to)"))
            return out
        }
    }
}

extension MeetingTime {
    /// „04:12“ / „1:04:12“ → Sekunden
    public static func seconds(_ label: String) -> Double? {
        let p = label.split(separator: ":").compactMap { Double($0) }
        guard p.count == label.split(separator: ":").count, (2...3).contains(p.count) else { return nil }
        return p.count == 2 ? p[0] * 60 + p[1] : p[0] * 3_600 + p[1] * 60 + p[2]
    }
}
