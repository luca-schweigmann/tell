import Foundation

/// Lokal erkannter Abschnitt der Sprecher-Spur, Zeiten in Sekunden ab Clip-Beginn
public struct ClipTranscriptSegment: Codable, Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String
    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

/// Hook für die lokale Erkennung (Mac: FluidAudio/Parakeet). Bekommt nur die Mikrofonspur als 16-kHz-WAV, nie den Systemton.
public protocol ClipTranscriber: Sendable {
    func transcribe(voiceWAV: URL) async throws -> [ClipTranscriptSegment]
}

public enum ClipTranscript {
    /// Auf den Trim begrenzt: herausgeschnittene Abschnitte fehlen, angeschnittene werden gekappt, Zeiten neu bezogen
    public static func trimmed(_ segments: [ClipTranscriptSegment], to trim: ClipTrim) -> [ClipTranscriptSegment] {
        segments.compactMap { s in
            let a = max(s.start, trim.start), b = min(s.end, trim.end)
            guard b > a else { return nil }
            return ClipTranscriptSegment(start: a - trim.start, end: b - trim.start, text: s.text)
        }
    }

    /// Für alles Öffentliche (meta.json): nur Abschnitte, die ganz in [start, end] liegen, Zeiten ab Ausschnitt-Beginn.
    /// Ein Abschnitt über einen Trim-Rand fällt ganz weg, sonst stünden herausgeschnittene Worte im Link.
    public static func contained(_ segments: [ClipTranscriptSegment], in trim: ClipTrim) -> [ClipTranscriptSegment] {
        segments.compactMap { s in
            guard s.start.isFinite, s.end.isFinite, s.end > s.start, s.start >= trim.start, s.end <= trim.end else { return nil }
            return ClipTranscriptSegment(start: s.start - trim.start, end: s.end - trim.start, text: s.text)
        }
    }

    /// Zitat zum Marker: der Abschnitt, in dem er gesetzt wurde; sonst der nächstgelegene innerhalb von `window` Sekunden
    /// (bei Gleichstand der davor: man zeigt meist auf das, worüber man gerade gesprochen hat)
    public static func quote(at time: Double, in segments: [ClipTranscriptSegment], window: Double = 4) -> String? {
        if let hit = segments.first(where: { time >= $0.start && time <= $0.end }) { return hit.text }
        func distance(_ s: ClipTranscriptSegment) -> Double { s.end <= time ? time - s.end : s.start - time }
        let near = segments.filter { distance($0) <= window }
        return near.min { a, b in
            let da = distance(a), db = distance(b)
            return da == db ? a.end <= time : da < db
        }?.text
    }

    /// Marker mit Zitat füllen (bestehende Zitate bleiben)
    public static func annotate(_ markers: [FrameMarker], with segments: [ClipTranscriptSegment]) -> [FrameMarker] {
        markers.map { m in
            var m = m
            if m.quote == nil { m.quote = quote(at: m.time, in: segments) }
            return m
        }
    }
}
