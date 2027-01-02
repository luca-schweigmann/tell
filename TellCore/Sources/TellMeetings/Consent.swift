import Foundation
import TellCore

/// § 201 StGB: Schon die temporäre Speicherung von Audio kann eine „Aufnahme“ sein. Deshalb zwei bewusst gewählte Modi.
public enum RecordingMode: String, Codable, Sendable {
    /// Audio lebt nur im RAM in Blöcken (≤ 25 s), wird nach dem Transkribieren sofort überschrieben, nie auf Platte.
    /// Preis: Bei einem Absturz fehlt höchstens der laufende Block.
    case memoryOnlyTranscript
    /// Spool auf Platte (Crash-sicher), nur mit ausdrücklicher Einwilligung; Löschfrist aus dem Privacy-Profil.
    case consentAudio
    /// Bild und Ton (§ 201 StGB, KunstUrhG § 22): strengste Stufe. Wie `consentAudio` mit Ton-Spool, dazu ein lokales
    /// `video.mp4` vom Call-Fenster. Nur mit ausdrücklicher Einwilligung aller, Standard ist aus.
    case consentVideo

    /// Liegt Ton auf der Platte? (`consentAudio` und `consentVideo`)
    public var keepsAudio: Bool { self != .memoryOnlyTranscript }
    public var recordsVideo: Bool { self == .consentVideo }
}

public struct ConsentRecord: Codable, Sendable, Hashable {
    public enum Channel: String, Codable, Sendable { case verbal, chat, invitation, none }

    public var mode: RecordingMode
    /// Zeitpunkt der Einwilligung (bei `memoryOnlyTranscript` optional)
    public var givenAt: Date?
    public var by: Channel
    public var noticeText: String?

    public init(mode: RecordingMode, givenAt: Date? = nil, by: Channel = .none, noticeText: String? = nil) {
        self.mode = mode; self.givenAt = givenAt; self.by = by; self.noticeText = noticeText
    }

    public static let memoryOnly = ConsentRecord(mode: .memoryOnlyTranscript)

    /// `consentAudio` und `consentVideo` ohne Zeitpunkt und Kanal sind keine Einwilligung.
    public var isValid: Bool {
        switch mode {
        case .memoryOnlyTranscript: true
        case .consentAudio, .consentVideo: givenAt != nil && by != .none
        }
    }
}

/// Ein-Klick-Hinweis für den Call-Chat. Der Satz sagt, was wirklich passiert (lokal, kein Cloud-Dienst).
public enum ConsentNotice {
    public static func chatText(mode: RecordingMode, profile: MeetingPrivacyProfile,
                                videoRetentionDays: Int = MeetingVideo.defaultRetentionDays) -> String {
        let local = profile.capabilities.cloudLLM == .never
            ? "Alles bleibt auf meinem Rechner, nichts geht in eine Cloud."
            : "Das Transkript bleibt auf meinem Rechner."
        switch mode {
        case .memoryOnlyTranscript:
            return "Kurzer Hinweis: Ich schreibe mit einem lokalen Tool mit. Es wird kein Audio gespeichert, nur Text. \(local) Ist das ok für dich?"
        case .consentAudio:
            let hours = Int(profile.capabilities.audioRetention / 3600)
            return "Kurzer Hinweis: Ich würde das Gespräch gern mit einem lokalen Tool aufnehmen und mitschreiben. \(local) Nach \(hours) Stunden wird das Audio beim nächsten App-Start gelöscht. Ist das ok für dich?"
        case .consentVideo:
            // Video verlässt den Rechner nie: der Satz gilt für jedes Profil gleich
            return "Kurzer Hinweis: Ich würde das Gespräch gern lokal mit Bild und Ton aufnehmen und mitschreiben. Bild und Ton bleiben auf meinem Rechner, nichts geht in eine Cloud, und die Aufnahme wird nach \(videoRetentionDays) Tagen automatisch gelöscht. Ist das ok für dich?"
        }
    }
}

/// Erkannter Call (Mikrofon-Nutzung durch Zoom, Teams, Browser …) oder anstehender Kalendertermin. Nur ein Vorschlag,
/// startet nie etwas.
public struct MeetingSuggestion: Sendable, Equatable {
    /// Call-App, leer bei einem reinen Kalendertermin
    public var bundleID: String
    public var appName: String
    /// Kalendertermin zur selben Zeit: Titel und Teilnehmer für das neue Meeting
    public var event: CalendarEventCandidate?
    public init(bundleID: String, appName: String, event: CalendarEventCandidate? = nil) {
        self.bundleID = bundleID; self.appName = appName; self.event = event
    }
    public init(event: CalendarEventCandidate) { self.init(bundleID: "", appName: "", event: event) }

    /// Text des Hinweises: Termin vor Call-App („Termin: Jour fixe“, „Jour fixe in Zoom“, „Call in Zoom“)
    public var headline: String {
        if let e = event { return bundleID.isEmpty ? "Termin: \(e.title)" : "\(e.title) in \(appName)" }
        return "Call in \(appName)"
    }
}

/// Kalendertermin, lokal gelesen (EventKit auf dem Mac). Nur Titel, Zeit und Teilnehmernamen, nichts verlässt das Gerät.
public struct CalendarEventCandidate: Sendable, Equatable {
    /// stabile ID des Termins (je Wiederholung eigene ID)
    public var id: String
    public var title: String
    public var start: Date
    public var isAllDay: Bool
    /// Teilnehmer ohne den Besitzer des Geräts
    public var participants: [Attendee]
    public var recurringSeriesId: String?
    public var attendees: [String] { participants.map(\.name) }
    public init(id: String, title: String, start: Date, isAllDay: Bool = false, attendees: [String] = []) {
        self.id = id; self.title = title; self.start = start; self.isAllDay = isAllDay; self.participants = attendees.map { Attendee(name: $0) }
    }
}

/// Wann ein Termin einen sanften Hinweis bekommt: ab 60 s vor Beginn bis 5 min danach, nie ganztägig, nie ein
/// weggeklickter Termin. Startet nie eine Aufnahme (§ 201 StGB).
public enum CalendarDetectionPolicy {
    public static let leadTime: TimeInterval = 60
    public static let grace: TimeInterval = 5 * 60

    public static func evaluateUpcoming(events: [CalendarEventCandidate], now: Date, dismissed: Set<String>) -> CalendarEventCandidate? {
        events.filter { e in
            let until = e.start.timeIntervalSince(now)
            return !e.isAllDay && !dismissed.contains(e.id) && until <= leadTime && until >= -grace
        }.min { abs($0.start.timeIntervalSince(now)) < abs($1.start.timeIntervalSince(now)) }
    }
}

/// Lebenszyklus einer Meeting-Sitzung. Hart: Kein Weg führt ohne ausdrücklichen Start durch den Menschen zu `.recording`.
public struct MeetingSessionState: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        /// Call erkannt, Pille zeigt „Notizen starten?“; es läuft nichts
        case suggested(MeetingSuggestion)
        case recording(mode: RecordingMode)
        /// Mikrofon und Systemton sind aus, das Meeting bleibt offen. Modus und Einwilligung gelten nach der Pause weiter.
        case paused(mode: RecordingMode)
        case finished
    }

    public enum StartError: Error, Equatable {
        case consentMissing
        case alreadyRunning
    }

    public private(set) var phase: Phase = .idle
    public init() {}

    /// Call-Erkennung darf nur vorschlagen.
    public mutating func callDetected(_ s: MeetingSuggestion) {
        if case .idle = phase { phase = .suggested(s) }
    }

    public mutating func dismissSuggestion() {
        if case .suggested = phase { phase = .idle }
    }

    /// Einziger Weg zur Aufnahme: Klick des Menschen. `consentAudio` braucht eine gültige Einwilligung.
    public mutating func userStarted(consent: ConsentRecord) throws {
        guard !isActive else { throw StartError.alreadyRunning }
        guard consent.isValid else { throw StartError.consentMissing }
        phase = .recording(mode: consent.mode)
    }

    /// false = Es läuft keine Aufnahme, die sich anhalten lässt.
    @discardableResult
    public mutating func userPaused() -> Bool {
        guard case .recording(let mode) = phase else { return false }
        phase = .paused(mode: mode)
        return true
    }

    /// Setzt nur eine Aufnahme fort, die `userStarted` mit gültiger Einwilligung begonnen hat. false = nicht pausiert.
    @discardableResult
    public mutating func userResumed() -> Bool {
        guard case .paused(let mode) = phase else { return false }
        phase = .recording(mode: mode)
        return true
    }

    public mutating func userStopped() {
        if isActive { phase = .finished }
    }

    public var isRecording: Bool { if case .recording = phase { true } else { false } }
    public var isPaused: Bool { if case .paused = phase { true } else { false } }
    /// Aufnahme läuft oder ist pausiert, das Meeting ist noch nicht zu Ende.
    public var isActive: Bool { isRecording || isPaused }
}
