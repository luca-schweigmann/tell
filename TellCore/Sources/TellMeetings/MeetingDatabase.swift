import Foundation
import TellCore

/// Fertige Meetings in TellDatabase (D-017 · S4, D-019 E3). Das Profil entscheidet die Datei: Standard → `tell.db`
/// (TellSync holt es dort ab), Lokal (POINT, Kunde) → nur `tell-protected.db`, die keine Outbox hat und die die
/// Sync-Engine nie öffnet. Das verschlüsselte Journal (`MeetingArchive`) bleibt die absturzsichere Quelle während der
/// Aufnahme; hier steht der fertige Stand, verlustfrei: Was keine eigene Spalte hat, liegt als JSON in `meta`.
public final class MeetingDatabase: @unchecked Sendable {
    public let directory: URL
    private var open: [TellDatabase.Kind: TellDatabase] = [:]
    private let lock = NSLock()

    public init(directory: URL = TellHome.url.appendingPathComponent("data", isDirectory: true)) {
        self.directory = directory
    }

    /// Geöffnete Datei (einmal je Art, wird bei Bedarf angelegt)
    func database(_ kind: TellDatabase.Kind) throws -> TellDatabase {
        try lock.withLock {
            if let db = open[kind] { return db }
            let db = try TellDatabase.open(kind, in: directory)
            open[kind] = db
            return db
        }
    }

    /// Nur eine schon vorhandene Datei (Löschen und Lesen legen nichts an)
    func existing(_ kind: TellDatabase.Kind) throws -> TellDatabase? {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(kind.fileName).path) else { return nil }
        return try database(kind)
    }

    /// Fertiges Meeting in die Datei seines Profils schreiben (nur bei Änderung) und eine Kopie in der anderen Datei
    /// entfernen (Profil wurde strenger). Rückgabe: `tell.db` hat sich geändert, ein Abgleich lohnt.
    @discardableResult
    public func save(_ m: Meeting, now: Date = Date()) throws -> Bool {
        let kind = TellDatabase.route(profile: m.profile)
        let other: TellDatabase.Kind = kind == .standard ? .protected : .standard
        var removed = false
        if let db = try existing(other), try db.deleteMeeting(m.id) { try db.scrub(); removed = true }
        let written = try database(kind).saveMeeting(Self.record(m), updated: now.timeIntervalSince1970)
        return (kind == .standard && written) || (other == .standard && removed)
    }

    /// Aus beiden Dateien löschen und den gelöschten Text aus Index und WAL tilgen. Rückgabe: `tell.db` hat sich geändert.
    @discardableResult
    public func delete(_ id: String) throws -> Bool {
        if let p = try existing(.protected), try p.deleteMeeting(id) { try p.scrub() }
        return try removeStandardCopy(id)
    }

    /// Nur die `tell.db`-Kopie entfernen (Profil wurde strenger, die geschützte Fassung bleibt). Rückgabe: entfernt.
    @discardableResult
    public func removeStandardCopy(_ id: String) throws -> Bool {
        guard let s = try existing(.standard), try s.deleteMeeting(id) else { return false }
        try s.scrub()
        return true
    }

    /// Liegt in `tell.db` noch eine Kopie (für Agenten, Sync und Suche sichtbar)?
    public func hasStandardCopy(_ id: String) throws -> Bool {
        try existing(.standard)?.meeting(id) != nil
    }

    /// Liegt in `tell-protected.db` eine Fassung (POINT/Kunde)? Wirft, wenn die Datei da, aber nicht lesbar ist.
    public func hasProtectedCopy(_ id: String) throws -> Bool {
        try existing(.protected)?.meeting(id) != nil
    }

    /// Meeting aus einer der beiden Dateien (zuerst `tell.db`)
    public func meeting(_ id: String) throws -> Meeting? {
        for kind in TellDatabase.Kind.allCases {
            if let r = try existing(kind)?.meeting(id) { return Self.meeting(r) }
        }
        return nil
    }

    // MARK: Meeting ↔ Datensatz

    /// Alles, was keine eigene Spalte hat. Segment- und Notiz-Details liegen in der Reihenfolge von `item_segments`
    /// bzw. des Editors.
    struct Meta: Codable, Equatable {
        struct SegmentDetail: Codable, Equatable {
            var id: String
            var source: AudioSource
            var attribution: SpeakerAttribution
            var confidence: Float
            var flags: [TranscriptSegment.Flag]
        }
        struct NoteAnchor: Codable, Equatable {
            var id: String
            var typedAt: Double
            var editedAt: Double?
        }
        var schemaVersion: Int
        var endedAt: Date?
        var consent: ConsentRecord
        var owner: Attendee
        var attendees: [Attendee]
        var calendarEventTitle: String?
        var calendarEventId: String?
        var recurringSeriesId: String?
        var details: MeetingDetails?
        var markers: [TimelineMarker]
        var segments: [SegmentDetail]
        var notes: [NoteAnchor]
        var doneItems: [String]? = nil
        var resultNotice: MeetingResultNotice? = nil
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970; e.outputFormatting = [.sortedKeys]; return e
    }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970; return d }()

    public static func record(_ m: Meeting) -> TellDatabase.MeetingRecord {
        let meta = Meta(schemaVersion: m.schemaVersion, endedAt: m.endedAt, consent: m.consent, owner: m.owner, attendees: m.attendees,
                        calendarEventTitle: m.calendarEventTitle, calendarEventId: m.calendarEventId,
                        recurringSeriesId: m.recurringSeriesId, details: m.details, markers: m.markers,
                        segments: m.segments.map { .init(id: $0.id, source: $0.source, attribution: $0.attribution, confidence: $0.confidence, flags: $0.flags) },
                        notes: m.notes.map { .init(id: $0.id, typedAt: $0.typedAtOffset, editedAt: $0.editedAtOffset) },
                        doneItems: m.doneItems, resultNotice: m.resultNotice)
        return TellDatabase.MeetingRecord(
            id: m.id, title: m.title, started: m.startedAt.timeIntervalSince1970, profile: m.profile.rawValue,
            meta: (try? encoder.encode(meta)).map { String(decoding: $0, as: UTF8.self) },
            segments: m.segments.enumerated().map { i, s in
                TellDatabase.Segment(index: i, start: s.t0, end: s.t1, speaker: s.attribution.speakerId, text: s.text)
            },
            notes: m.notes.map { .init(id: $0.id, text: $0.text) })
    }

    /// Datensatz → Meeting. Fehlen Metadaten (anderer Client), gelten sichere Annahmen: nur Text, Sprecher unbestätigt.
    /// Notizen, die ein anderes Gerät ergänzt hat, kommen nach Lucas Reihenfolge, nach ID sortiert.
    public static func meeting(_ r: TellDatabase.MeetingRecord) -> Meeting? {
        guard let profile = MeetingPrivacyProfile(rawValue: r.profile) else { return nil }
        let meta = r.meta.flatMap { try? decoder.decode(Meta.self, from: Data($0.utf8)) }
        let owner = meta?.owner ?? Attendee(name: "Ich")
        let segments = r.segments.map { s -> TranscriptSegment in
            let d = meta?.segments.indices.contains(s.index) == true ? meta?.segments[s.index] : nil
            let attribution = d?.attribution
                ?? SpeakerAttribution(speakerId: s.speaker ?? "unknown", label: s.speaker ?? "Unbekannt", status: .unknown, evidence: "Sync")
            return TranscriptSegment(id: d?.id ?? String(format: "s%03d", s.index + 1), source: d?.source ?? .room, attribution: attribution,
                                     t0: s.start, t1: s.end, text: s.text, confidence: d?.confidence ?? 1, flags: d?.flags ?? [])
        }
        let texts = Dictionary(r.notes.map { ($0.id, $0.text) }, uniquingKeysWith: { a, _ in a })
        var notes: [MeetingNote] = (meta?.notes ?? []).compactMap { a in
            texts[a.id].map { MeetingNote(id: a.id, text: $0, typedAtOffset: a.typedAt, editedAtOffset: a.editedAt) }
        }
        let known = Set(notes.map(\.id))
        let lastTyped = notes.map(\.typedAtOffset).max() ?? 0
        notes += r.notes.filter { !known.contains($0.id) }.map { MeetingNote(id: $0.id, text: $0.text, typedAtOffset: lastTyped) }
        var m = Meeting(id: r.id, title: r.title, startedAt: Date(timeIntervalSince1970: r.started), endedAt: meta?.endedAt, profile: profile,
                        consent: meta?.consent ?? .memoryOnly, owner: owner, attendees: meta?.attendees ?? [owner],
                        calendarEventTitle: meta?.calendarEventTitle, segments: segments, notes: notes, markers: meta?.markers ?? [])
        if let v = meta?.schemaVersion { m.schemaVersion = v }
        m.calendarEventId = meta?.calendarEventId
        m.recurringSeriesId = meta?.recurringSeriesId
        m.details = meta?.details
        m.doneItems = meta?.doneItems
        m.resultNotice = meta?.resultNotice
        return m
    }
}
