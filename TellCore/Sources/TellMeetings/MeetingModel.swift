import Foundation
import TellCore

/// Herkunft eines Segments. Bezeichnet nur, *woher* das Audio kam, nie *wer* spricht: Das Mikrofon hört im Raum alle
/// Anwesenden plus Lautsprecher-Echo, ein Process Tap im Browser auch einen zweiten Tab.
public enum AudioSource: Codable, Sendable, Hashable {
    case microphone
    /// Systemausgabe über CoreAudio Process Tap; `process` = Bundle-ID des getappten Prozesses, nil = globaler Tap
    case system(process: String?)
    /// Raum-Aufnahme (iPhone in der Tischmitte)
    case room

    /// Granola-Wert für `speaker.source` (`microphone` / `speaker`)
    public var granolaSource: String {
        switch self {
        case .microphone, .room: "microphone"
        case .system: "speaker"
        }
    }
}

/// Wer spricht, mit Evidenz. Getrennt von der Quelle gespeichert und jederzeit korrigierbar.
public struct SpeakerAttribution: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable {
        /// Mikrofonspur, vermutlich der Besitzer des Geräts (nicht bewiesen: Raum, Echo)
        case ownerAssumed
        /// Kandidat aus Kalender/Stimmprofil, braucht Bestätigung
        case candidate
        /// Vom Menschen bestätigt
        case confirmed
        /// Keine Zuordnung
        case unknown
    }

    /// Stabile ID innerhalb des Meetings (z. B. `owner`, `system-A`)
    public var speakerId: String
    /// Anzeigename oder Platzhalter („Gegenüber“)
    public var label: String
    public var status: Status
    /// Woher die Zuordnung stammt („Mikrofonspur“, „einziger Kalendergast“, „Diarization Cluster A“)
    public var evidence: String

    public init(speakerId: String, label: String, status: Status, evidence: String) {
        self.speakerId = speakerId; self.label = label; self.status = status; self.evidence = evidence
    }

    public var needsReview: Bool { status == .candidate || status == .unknown || status == .ownerAssumed }
}

/// Ein erkannter Abschnitt auf der gemeinsamen, monotonen Meeting-Zeitachse (Sekunden ab Start).
public struct TranscriptSegment: Codable, Sendable, Identifiable, Hashable {
    public enum Flag: Codable, Sendable, Hashable {
        /// Vermutlich Lautsprecher-Echo des Segments `of` aus der anderen Spur. Wird nie gelöscht, nur markiert.
        case suspectedEcho(of: String)
    }

    public var id: String
    public var source: AudioSource
    public var attribution: SpeakerAttribution
    public var t0: Double
    public var t1: Double
    public var text: String
    public var confidence: Float
    public var flags: [Flag]

    public init(id: String, source: AudioSource, attribution: SpeakerAttribution, t0: Double, t1: Double, text: String,
                confidence: Float = 1, flags: [Flag] = []) {
        self.id = id; self.source = source; self.attribution = attribution; self.t0 = t0; self.t1 = t1
        self.text = text; self.confidence = confidence; self.flags = flags
    }

    public var isSuspectedEcho: Bool { flags.contains { if case .suspectedEcho = $0 { true } else { false } } }
}

/// Eine von Luca getippte Notizzeile. Wortlaut und Reihenfolge sind heilig.
public struct MeetingNote: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var text: String
    /// Meeting-Sekunde des ersten Tastendrucks dieser Zeile (Suchstart für den Anker)
    public var typedAtOffset: Double
    /// Meeting-Sekunde der letzten Bearbeitung (separat, damit spätere Korrekturen den Anker nicht verschieben)
    public var editedAtOffset: Double?

    public init(id: String, text: String, typedAtOffset: Double, editedAtOffset: Double? = nil) {
        self.id = id; self.text = text; self.typedAtOffset = typedAtOffset; self.editedAtOffset = editedAtOffset
    }
}

/// Zeitachsen-Ereignisse, die die Zuordnung beeinflussen (Routenwechsel, Drift, Lücke) und Lucas „Wichtiger Moment“.
public struct TimelineMarker: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case routeChange, driftCorrected, gap, trackStarted, trackStopped
        /// 1-Klick-Markierung im laufenden Meeting; `detail` = Stichwort (darf leer sein)
        case highlight
    }
    public var kind: Kind
    public var t: Double
    public var detail: String
    public init(kind: Kind, t: Double, detail: String) { self.kind = kind; self.t = t; self.detail = detail }
}

public struct Attendee: Codable, Sendable, Hashable {
    public var name: String
    public var email: String?
    public init(name: String, email: String? = nil) { self.name = name; self.email = email }
}

public struct MeetingResultNotice: Codable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case ready
        case partialRecovery = "partial_recovery"
        case failedRetryable = "failed_retryable"
    }

    public let phase: Phase
    public let changedAtMS: Int64
    public var acknowledged = false

    public init(meeting: Meeting, at date: Date) {
        changedAtMS = Int64(date.timeIntervalSince1970 * 1000)
        if meeting.segments.isEmpty { phase = .failedRetryable }
        else if meeting.markers.contains(where: { $0.kind == .gap && !$0.detail.hasSuffix(MeetingAudioRecovery.recoveredSuffix) }) {
            phase = .partialRecovery
        }
        else { phase = .ready }
    }
}

public struct Meeting: Codable, Sendable, Identifiable {
    public static let schemaVersion = 1

    public var schemaVersion: Int = Meeting.schemaVersion
    /// Stabile ID (Export: `tm_<id>`), bleibt über Revisionen gleich
    public var id: String
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?
    public var resultNotice: MeetingResultNotice?
    public var profile: MeetingPrivacyProfile
    public var consent: ConsentRecord
    public var owner: Attendee
    public var attendees: [Attendee]
    public var calendarEventTitle: String?
    public var segments: [TranscriptSegment]
    public var notes: [MeetingNote]
    public var markers: [TimelineMarker]
    /// Optionales lokales Meeting-Video (`MeetingVideo.fileName` im Audio-Ordner des Meetings), nur mit `consentVideo`
    public var videoFileName: String?
    /// Gewählte Aufbewahrung in Tagen (nil = Standard 30)
    public var videoRetentionDays: Int?
    /// Danach löscht `MeetingCleanup.sweepExpiredVideos` das Video, nie Transkript oder Notizen
    public var videoExpiresAt: Date?
    /// Abgehakte offene Punkte (`OpenItem.key`), nil = keiner
    public var doneItems: [String]?

    public init(id: String, title: String, startedAt: Date, endedAt: Date? = nil, profile: MeetingPrivacyProfile,
                consent: ConsentRecord, owner: Attendee, attendees: [Attendee] = [], calendarEventTitle: String? = nil,
                segments: [TranscriptSegment] = [], notes: [MeetingNote] = [], markers: [TimelineMarker] = []) {
        self.id = id; self.title = title; self.startedAt = startedAt; self.endedAt = endedAt; self.profile = profile
        self.consent = consent; self.owner = owner; self.attendees = attendees; self.calendarEventTitle = calendarEventTitle
        self.segments = segments; self.notes = notes; self.markers = markers
    }

    /// Profil nur strenger machen. Gibt false zurück (und ändert nichts), wenn der Wechsel lockern würde.
    @discardableResult
    public mutating func changeProfile(to new: MeetingPrivacyProfile) -> Bool {
        guard profile.canChange(to: new) else { return false }
        profile = new
        tightenVideoExpiry(now: Date())
        return true
    }

    public func segment(_ id: String) -> TranscriptSegment? { segments.first { $0.id == id } }
}
