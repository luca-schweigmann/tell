import Foundation
import TellCore

/// `tell.db` ↔ TellSync (D-017 · S4): Wörterbuch, Snippets, Textdokumente und Standard-Meetings (Titel, Start, Profil,
/// Transkript, Metadaten; Notizen mit Absatz-Merge). Läuft komplett im Sync-Kontext: `tell-protected.db` ist hier
/// unerreichbar (TellDatabase verweigert sie), und eine geschützte Datenbank wird gar nicht erst angenommen.
public enum SyncDatabaseBridge {
    public enum Failure: Error, Equatable {
        case protectedDatabase
        /// Ein Datenbankeintrag trägt ein unbekanntes/unlesbares Profil; ein Snapshot würde ihn sonst still verlieren.
        case unreadableSnapshotElement(String)
    }

    /// `tell.db` im Sync-Kontext öffnen (es gibt bewusst keinen Weg zur geschützten Datei).
    public static func openStandard(in directory: URL) throws -> TellDatabase {
        try TellDatabase.$syncEngineContext.withValue(true) { try TellDatabase.open(.standard, in: directory) }
    }

    /// Sync-fähiger Stand aus `tell.db`: Glossar, Snippets, Textdokumente, Standard-Meetings mit Notizen
    public static func snapshot(of db: TellDatabase) throws -> SyncSnapshot {
        guard db.kind == .standard else { throw Failure.protectedDatabase }
        return try TellDatabase.$syncEngineContext.withValue(true) {
            let snippets = try db.snippets().map { SyncSnippet(id: $0.id, trigger: $0.trigger, text: $0.text, updated: $0.updated) }
            var docs: [SyncTextDocument] = []
            for i in try db.items(kind: "document", limit: 100_000) {
                let p: MeetingPrivacyProfile?
                if let raw = i.profile {
                    guard let parsed = MeetingPrivacyProfile(rawValue: raw) else {
                        throw Failure.unreadableSnapshotElement("document:\(i.id)")
                    }
                    p = parsed
                } else {
                    p = nil
                }
                guard SyncReplica.isSyncable(p) else { continue }
                docs.append(SyncTextDocument(id: i.id, title: i.title, text: i.body, profile: p))
            }
            let m = try meetings(of: db)
            return SyncSnapshot(glossary: try db.glossary(), snippets: snippets, notes: m.notes, documents: docs, meetings: m.meetings)
        }
    }

    // MARK: Meetings

    /// Was ein Abgleich an Standard-Meetings in `tell.db` geändert hat (die App spiegelt es in ihr Journal)
    public struct MeetingChanges: Sendable, Equatable {
        public var upserted: [String] = []
        public var deleted: [String] = []
        public var isEmpty: Bool { upserted.isEmpty && deleted.isEmpty }
        public init(upserted: [String] = [], deleted: [String] = []) { self.upserted = upserted; self.deleted = deleted }
    }

    /// Standard-Meetings und ihre Notizen aus `tell.db` (Profile außerhalb des Syncs fallen heraus)
    public static func meetings(of db: TellDatabase) throws -> (meetings: [SyncMeeting], notes: [SyncMeetingNote]) {
        guard db.kind == .standard else { throw Failure.protectedDatabase }
        return try TellDatabase.$syncEngineContext.withValue(true) {
            var meetings: [SyncMeeting] = [], notes: [SyncMeetingNote] = []
            for r in try db.meetings() {
                guard let e = try entry(r) else { continue }
                meetings.append(e.meeting)
                notes += e.notes
            }
            return (meetings, notes)
        }
    }

    /// Ein Meeting so, wie der Sync es sieht. nil = Profil nimmt nicht am Sync teil (POINT/Kunde).
    struct Entry: Equatable {
        var meeting: SyncMeeting
        var notes: [SyncMeetingNote]
    }

    static func entry(_ r: TellDatabase.MeetingRecord) throws -> Entry? {
        guard let p = MeetingPrivacyProfile(rawValue: r.profile) else {
            throw Failure.unreadableSnapshotElement("meeting:\(r.id)")
        }
        guard SyncReplica.isSyncable(p) else { return nil }
        let segments = r.segments.map { SyncMeeting.Segment(index: $0.index, start: $0.start, end: $0.end, speaker: $0.speaker, text: $0.text) }
        return Entry(meeting: SyncMeeting(id: r.id, title: r.title, started: r.started, profile: p, segments: segments, meta: r.meta),
                     notes: r.notes.map { SyncMeetingNote(id: r.id + "/" + $0.id, meetingID: r.id, title: r.title, text: $0.text, profile: p) })
    }

    static func entries(_ s: SyncSnapshot) -> [String: Entry] {
        let notes = Dictionary(grouping: s.notes, by: \.meetingID)
        return Dictionary(s.meetings.filter { SyncReplica.isSyncable($0.profile) }.map { m in
            (m.id, Entry(meeting: m, notes: (notes[m.id] ?? []).filter { $0.profile == m.profile }.sorted { $0.id < $1.id }))
        }, uniquingKeysWith: { a, _ in a })
    }

    static func record(_ e: Entry) -> TellDatabase.MeetingRecord {
        let prefix = e.meeting.id + "/"
        return TellDatabase.MeetingRecord(
            id: e.meeting.id, title: e.meeting.title, started: e.meeting.started, profile: e.meeting.profile.rawValue, meta: e.meeting.meta,
            segments: e.meeting.segments.map { TellDatabase.Segment(index: $0.index, start: $0.start, end: $0.end, speaker: $0.speaker, text: $0.text) },
            notes: e.notes.filter { $0.id.hasPrefix(prefix) }.map { .init(id: String($0.id.dropFirst(prefix.count)), text: $0.text) })
    }

    /// Zusammengeführte Meetings einspielen. Mit `baseline` (der Stand, der in diese Runde ging) bleibt jedes Meeting
    /// unberührt, das lokal seitdem geändert wurde; es geht in der nächsten Runde mit. Notizen ohne Meeting-Eintrag
    /// werden nicht geschrieben. Muss innerhalb von `applyingRemote` laufen, wenn kein Echo entstehen soll.
    @discardableResult
    public static func applyMeetings(_ s: SyncSnapshot, to db: TellDatabase, baseline: SyncSnapshot? = nil,
                                     now: Double = Date().timeIntervalSince1970) throws -> MeetingChanges {
        guard db.kind == .standard else { throw Failure.protectedDatabase }
        return try TellDatabase.$syncEngineContext.withValue(true) {
            let merged = entries(s)
            var current: [String: Entry] = [:]
            var rawProfiles: [String: MeetingPrivacyProfile] = [:]
            for r in try db.meetings() {
                if let p = MeetingPrivacyProfile(rawValue: r.profile) { rawProfiles[r.id] = p }
                if let e = try entry(r) { current[r.id] = e }
            }
            let base = baseline.map(entries)
            var changes = MeetingChanges()
            // eine fremde ID, die einen Pfad bilden könnte, wird nie eingespielt (Journal, Audio und Export bauen Pfade daraus)
            for id in Set(merged.keys).union(base?.keys ?? current.keys).sorted() where MeetingID.isSafe(id) {
                if let base, current[id] != base[id] { continue }
                guard current[id] != merged[id] else { continue }
                if let e = merged[id] {
                    // Ein lokales POINT/Kunde oder ein strengeres Profil wird von einem älteren/offeneren Remote-Stand
                    // nie herabgestuft oder wieder angelegt.
                    guard let local = rawProfiles[id] else {
                        if try db.saveMeeting(record(e), updated: now) { changes.upserted.append(id) }
                        continue
                    }
                    guard SyncReplica.isSyncable(local), local.strictness <= e.meeting.profile.strictness else { continue }
                    if try db.saveMeeting(record(e), updated: now) { changes.upserted.append(id) }
                } else {
                    if let local = rawProfiles[id], !SyncReplica.isSyncable(local) { continue }
                    if try db.deleteMeeting(id) {
                        changes.deleted.append(id)
                    }
                }
            }
            return changes
        }
    }

    /// Zusammengeführten Stand einspielen (eine Transaktion, kein Echo in der Outbox)
    @discardableResult
    public static func apply(_ s: SyncSnapshot, to db: TellDatabase, baseline: SyncSnapshot? = nil,
                             now: Double = Date().timeIntervalSince1970) throws -> MeetingChanges {
        guard db.kind == .standard else { throw Failure.protectedDatabase }
        return try TellDatabase.$syncEngineContext.withValue(true) {
            try db.applyingRemote {
                let current = try db.glossary()
                let termIDs = Set(s.glossary.terms.map(LocalGlossaryStore.heardKey))
                for t in current.terms where !termIDs.contains(LocalGlossaryStore.heardKey(t)) {
                    try db.deleteGlossary(id: "term:" + LocalGlossaryStore.heardKey(t))
                }
                for t in s.glossary.terms where !current.terms.contains(t) { try db.upsertGlossaryTerm(t, updated: now) }
                for (heard, _) in current.aliases where s.glossary.aliases[heard] == nil { try db.deleteGlossary(id: "alias:" + heard) }
                for (heard, fixed) in s.glossary.aliases where current.aliases[heard] != fixed {
                    try db.upsertGlossaryAlias(heard: heard, fixed: fixed, updated: now)
                }

                let snippetIDs = Set(s.snippets.map(\.id))
                for old in try db.snippets() where !snippetIDs.contains(old.id) { try db.deleteSnippet(id: old.id) }
                let currentSnippets = Dictionary(try db.snippets().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                for sn in s.snippets {
                    if let c = currentSnippets[sn.id], c.trigger == sn.trigger, c.text == sn.text, c.updated == sn.updated { continue }
                    try db.upsertSnippet(id: sn.id, trigger: sn.trigger, text: sn.text, updated: sn.updated)
                }

                let docIDs = Set(s.documents.map(\.id))
                for old in try db.items(kind: "document", limit: 100_000) where !docIDs.contains(old.id) {
                    // Ein lokal verschärftes Profil (POINT/Kunde) wird nie durch einen fehlenden Remote-Eintrag gelöscht.
                    if let raw = old.profile, let local = MeetingPrivacyProfile(rawValue: raw), !SyncReplica.isSyncable(local) {
                        continue
                    }
                    if let raw = old.profile, MeetingPrivacyProfile(rawValue: raw) == nil {
                        throw Failure.unreadableSnapshotElement("document:\(old.id)")
                    }
                    try db.deleteItem(old.id)
                }
                for d in s.documents {
                    // Ein Remote-Stand darf nie ein Lokal-Profil (POINT/Kunde) in tell.db anlegen oder aktivieren.
                    if let p = d.profile, !SyncReplica.isSyncable(p) { continue }
                    let existing = try db.item(d.id)
                    if let e = existing, let raw = e.profile, MeetingPrivacyProfile(rawValue: raw) == nil {
                        throw Failure.unreadableSnapshotElement("document:\(d.id)")
                    }
                    if let e = existing, let raw = e.profile, let local = MeetingPrivacyProfile(rawValue: raw) {
                        // lokales strengeres/geschütztes Profil nie durch einen offeneren Remote-Stand ersetzen
                        if !SyncReplica.isSyncable(local) { continue }
                        let incoming = d.profile?.strictness ?? 0
                        if local.strictness > incoming { continue }
                    }
                    if let e = existing, e.kind == "document", e.title == d.title, e.body == d.text, e.profile == d.profile?.rawValue { continue }
                    let created = existing?.created ?? now
                    try db.upsert(TellDatabase.Item(id: d.id, kind: "document", created: created, updated: now,
                                                    profile: d.profile?.rawValue, title: d.title, body: d.text))
                }
                return try applyMeetings(s, to: db, baseline: baseline, now: now)
            }
        }
    }

    /// Ein Durchgang `tell.db` → Replikat → Transporte → `tell.db`. Bestätigt die Outbox erst nach Erfolg.
    @discardableResult
    public static func sync(db: TellDatabase, store: TellSyncStore, remotes: [(id: String, transport: any SyncTransport)],
                            gate: SyncTransferGate = SyncTransferGate()) async throws -> TellSyncStore.Round {
        guard db.kind == .standard else { throw Failure.protectedDatabase }
        let pending = try db.pendingChanges(limit: 1_000_000)
        let local = try snapshot(of: db)
        let result = try await store.sync(local: local, remotes: remotes, includesMeetings: true, includesDocuments: true,
                                          gate: gate) { merged in try apply(merged, to: db, baseline: local) }
        // Übergroße Einträge gelten nicht als synchronisiert: die Outbox bleibt, bis sie versendbar sind
        if let last = pending.last, result.round.report.oversized.isEmpty { try db.acknowledgeChanges(through: last.seq) }
        return result.round
    }
}
