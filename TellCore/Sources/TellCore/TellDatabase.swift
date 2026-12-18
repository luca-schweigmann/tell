import Foundation
import SQLite3

// TellDatabase (D-017 · S4): ein Datenmodell statt sieben Formaten. Zwei physisch getrennte SQLite-Dateien:
// - `tell.db` (Standard, sync-fähig): WAL, `items` + `items_fts` (FTS5), Segmente, Notizen, Glossar, Snippets und
//   eine transaktionale `changes`-Outbox (Trigger, gleiche Transaktion wie die Änderung).
// - `tell-protected.db` (Lokal: POINT, Kunde, eigene Etiketten): gleiches Item-Modell, keine Outbox, 0600, aus
//   Backups ausgeschlossen, iOS NSFileProtectionComplete. Die Sync-Engine öffnet sie nie: Im Sync-Kontext
//   (`TellDatabase.$syncEngineContext`) verweigert `open` jede Datei namens `tell-protected.db` und jede Datei mit
//   der Kennung 'TELP'. Schema = `contract/schema.sql` / `contract/schema-protected.sql` (wörtlich eingebettet).

public final class TellDatabase: @unchecked Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case standard, protected

        public var fileName: String { self == .standard ? TellDatabase.standardFileName : TellDatabase.protectedFileName }
        var applicationID: Int32 { self == .standard ? 0x5445_4C4C : 0x5445_4C50 }
        var schema: String { self == .standard ? TellDatabaseSchema.standard : TellDatabaseSchema.protected }
    }

    public enum Failure: Error, Equatable {
        case open(String), sql(String), wrongFileName(String), wrongKind(String), protectedFromSync, protectedProfile(String)
    }

    public static let standardFileName = "tell.db"
    public static let protectedFileName = "tell-protected.db"

    /// Gesetzt, solange die Sync-Engine (TellSync) arbeitet. Dann ist `tell-protected.db` unerreichbar.
    @TaskLocal public static var syncEngineContext = false

    public let kind: Kind
    public let url: URL
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()

    /// Wohin ein Eintrag gehört: Lokal-Profile (kein Cloud-LLM, kein Transport) immer in die geschützte Datei.
    public static func route(profile: MeetingPrivacyProfile?) -> Kind {
        guard let profile else { return .standard }
        return profile.capabilities.cloudLLM == .never ? .protected : .standard
    }

    public static func open(_ kind: Kind, in directory: URL) throws -> TellDatabase {
        try TellDatabase(kind: kind, url: directory.appendingPathComponent(kind.fileName))
    }

    public init(kind: Kind, url: URL) throws {
        if Self.syncEngineContext, kind == .protected || url.lastPathComponent == Self.protectedFileName {
            throw Failure.protectedFromSync
        }
        guard url.lastPathComponent == kind.fileName else { throw Failure.wrongFileName(url.lastPathComponent) }
        self.kind = kind
        self.url = url
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open"
            sqlite3_close(handle)
            throw Failure.open(msg)
        }
        db = handle
        do {
            chmod(url.path, 0o600)
            // secure_delete: gelöschte Transkripte und Notizen werden in freien Seiten genullt, nicht nur ausgehängt
            // WAL + synchronous=NORMAL: SQLite-Standard für WAL, crash-sicher für App-Abstürze, ohne F_FULLFSYNC je Commit.
            try exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA temp_store = MEMORY; PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000; PRAGMA secure_delete = ON;")
            let appID = try int("PRAGMA application_id")
            if Self.syncEngineContext, appID == Kind.protected.applicationID { throw Failure.protectedFromSync }
            if appID == 0 {
                guard try int("SELECT count(*) FROM sqlite_master") == 0 else { throw Failure.wrongKind("fremde Datenbank") }
                try exec("BEGIN IMMEDIATE; \(kind.schema)\nCOMMIT;")
            } else if appID != kind.applicationID {
                throw Failure.wrongKind(String(format: "application_id %08x", appID))
            }
            try exec(TellDatabaseSchema.extraIndexes)
            chmod(url.path, 0o600)
            if kind == .protected { try seal() }
        } catch {
            sqlite3_close(handle)
            db = nil
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    /// Geschützte Datei: 0600, nie im Backup, auf iOS nur bei entsperrtem Gerät lesbar
    private func seal() throws {
        for suffix in ["", "-wal", "-shm"] {
            let path = url.path + suffix
            guard FileManager.default.fileExists(atPath: path) else { continue }
            chmod(path, 0o600)
            #if os(iOS)
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: path)
            #endif
        }
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }

    // MARK: Einträge

    public struct Item: Sendable, Equatable {
        public var id: String
        public var kind: String
        public var created: Double
        public var updated: Double
        public var profile: String?
        public var title: String
        public var body: String
        public var meta: String?
        public var version: String?
        public var baseVersion: String?

        public init(id: String, kind: String, created: Double, updated: Double, profile: String? = nil, title: String = "",
                    body: String = "", meta: String? = nil, version: String? = nil, baseVersion: String? = nil) {
            self.id = id; self.kind = kind; self.created = created; self.updated = updated; self.profile = profile
            self.title = title; self.body = body; self.meta = meta; self.version = version; self.baseVersion = baseVersion
        }
    }

    func checkProfile(_ profile: String?) throws {
        switch kind {
        case .standard:
            if let p = profile, let known = MeetingPrivacyProfile(rawValue: p), Self.route(profile: known) == .protected {
                throw Failure.protectedProfile(p)
            }
        case .protected:
            guard let p = profile, !p.isEmpty else { throw Failure.protectedProfile("ohne Etikett") }
        }
    }

    public func upsert(_ item: Item) throws {
        try checkProfile(item.profile)
        try run("""
            INSERT INTO items (id, kind, created, updated, profile, title, body, meta, version, base_version)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET kind = excluded.kind, updated = excluded.updated, profile = excluded.profile,
                title = excluded.title, body = excluded.body, meta = excluded.meta, version = excluded.version,
                base_version = excluded.base_version
            """, [.text(item.id), .text(item.kind), .real(item.created), .real(item.updated), .opt(item.profile), .text(item.title),
                  .text(item.body), .opt(item.meta), .opt(item.version), .opt(item.baseVersion)])
    }

    /// Nur einfügen, wenn die ID neu ist (Import). Rückgabe: eingefügt?
    @discardableResult
    public func insertIfMissing(_ item: Item) throws -> Bool {
        try checkProfile(item.profile)
        return try run("""
            INSERT OR IGNORE INTO items (id, kind, created, updated, profile, title, body, meta, version, base_version)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(item.id), .text(item.kind), .real(item.created), .real(item.updated), .opt(item.profile), .text(item.title),
                  .text(item.body), .opt(item.meta), .opt(item.version), .opt(item.baseVersion)]) > 0
    }

    public func item(_ id: String) throws -> Item? {
        try query("SELECT id, kind, created, updated, profile, title, body, meta, version, base_version FROM items WHERE id = ?",
                  [.text(id)], Self.readItem).first
    }

    public func deleteItem(_ id: String) throws { try run("DELETE FROM items WHERE id = ?", [.text(id)]) }

    public func items(kind: String? = nil, limit: Int = 100) throws -> [Item] {
        if let kind {
            return try query("SELECT id, kind, created, updated, profile, title, body, meta, version, base_version FROM items WHERE kind = ? ORDER BY updated DESC LIMIT ?",
                             [.text(kind), .int(Int64(limit))], Self.readItem)
        }
        return try query("SELECT id, kind, created, updated, profile, title, body, meta, version, base_version FROM items ORDER BY updated DESC LIMIT ?",
                         [.int(Int64(limit))], Self.readItem)
    }

    /// Volltextsuche (FTS5, Diakritika egal, Präfix je Wort). Freitext wird sicher zitiert, nie als FTS-Syntax gelesen.
    public func search(_ text: String, limit: Int = 50) throws -> [Item] {
        let tokens = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"*" }
        guard !tokens.isEmpty else { return [] }
        return try query("""
            SELECT i.id, i.kind, i.created, i.updated, i.profile, i.title, i.body, i.meta, i.version, i.base_version
            FROM items_fts f JOIN items i ON i.seq = f.rowid WHERE items_fts MATCH ? ORDER BY bm25(items_fts) LIMIT ?
            """, [.text(tokens.joined(separator: " ")), .int(Int64(limit))], Self.readItem)
    }

    static func readItem(_ s: OpaquePointer) -> Item {
        Item(id: col(s, 0) ?? "", kind: col(s, 1) ?? "", created: sqlite3_column_double(s, 2), updated: sqlite3_column_double(s, 3),
             profile: col(s, 4), title: col(s, 5) ?? "", body: col(s, 6) ?? "", meta: col(s, 7), version: col(s, 8), baseVersion: col(s, 9))
    }

    // MARK: Segmente, Notizen

    public struct Segment: Sendable, Equatable {
        public var index: Int
        public var start: Double
        public var end: Double
        public var speaker: String?
        public var text: String
        public init(index: Int, start: Double, end: Double, speaker: String? = nil, text: String) {
            self.index = index; self.start = start; self.end = end; self.speaker = speaker; self.text = text
        }
    }

    public func setSegments(_ segments: [Segment], for itemID: String) throws {
        try transaction {
            try run("DELETE FROM item_segments WHERE item_id = ?", [.text(itemID)])
            guard !segments.isEmpty else { return }
            let sql = "INSERT INTO item_segments (item_id, idx, t_start, t_end, speaker, text) VALUES (?, ?, ?, ?, ?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw Failure.sql(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for s in segments {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, itemID, -1, transient)
                sqlite3_bind_int64(stmt, 2, Int64(s.index))
                sqlite3_bind_double(stmt, 3, s.start)
                sqlite3_bind_double(stmt, 4, s.end)
                if let speaker = s.speaker {
                    sqlite3_bind_text(stmt, 5, speaker, -1, transient)
                } else {
                    sqlite3_bind_null(stmt, 5)
                }
                sqlite3_bind_text(stmt, 6, s.text, -1, transient)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw Failure.sql(String(cString: sqlite3_errmsg(db)))
                }
            }
        }
    }

    public func segments(for itemID: String) throws -> [Segment] {
        try query("SELECT idx, t_start, t_end, speaker, text FROM item_segments WHERE item_id = ? ORDER BY idx", [.text(itemID)]) { s in
            Segment(index: Int(sqlite3_column_int64(s, 0)), start: sqlite3_column_double(s, 1), end: sqlite3_column_double(s, 2),
                    speaker: Self.col(s, 3), text: Self.col(s, 4) ?? "")
        }
    }

    public func upsertNote(id: String, itemID: String, text: String, updated: Double, version: String? = nil, baseVersion: String? = nil) throws {
        try run("""
            INSERT INTO item_notes (id, item_id, text, updated, version, base_version) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET text = excluded.text, updated = excluded.updated, version = excluded.version,
                base_version = excluded.base_version
            """, [.text(id), .text(itemID), .text(text), .real(updated), .opt(version), .opt(baseVersion)])
    }

    public func note(_ id: String) throws -> (itemID: String, text: String)? {
        try query("SELECT item_id, text FROM item_notes WHERE id = ?", [.text(id)]) { s in (Self.col(s, 0) ?? "", Self.col(s, 1) ?? "") }.first
    }

    // MARK: Meetings

    /// Ein Meeting, wie beide Dateien es speichern und TellSync es abgleicht: Eintrag `meeting`, Transkript in
    /// `item_segments`, Notizen als `<meeting>/<note>` in `item_notes`. `meta` gehört TellMeetings (Ende, Einwilligung,
    /// Teilnehmer, Marker, Zeitanker, Reihenfolge); hier und im Sync bleibt es undurchsichtig.
    public struct MeetingRecord: Sendable, Equatable {
        public struct Note: Sendable, Equatable {
            public var id: String
            public var text: String
            public init(id: String, text: String) { self.id = id; self.text = text }
        }
        public var id: String
        public var title: String
        public var started: Double
        public var profile: String
        public var meta: String?
        public var segments: [Segment]
        /// nach ID sortiert (die Reihenfolge im Editor steht in `meta`)
        public var notes: [Note]

        public init(id: String, title: String, started: Double, profile: String, meta: String? = nil, segments: [Segment] = [],
                    notes: [Note] = []) {
            self.id = id; self.title = title; self.started = started; self.profile = profile; self.meta = meta
            self.segments = segments.sorted { $0.index < $1.index }
            self.notes = notes.sorted { $0.id < $1.id }
        }

        /// Volltext: Notizen vor dem Transkript
        var body: String { (notes.map(\.text) + segments.map(\.text)).joined(separator: "\n") }
    }

    /// Schreibt nur, was sich geändert hat (sonst keine Outbox-Zeile). Rückgabe: geändert?
    @discardableResult
    public func saveMeeting(_ m: MeetingRecord, updated: Double) throws -> Bool {
        try checkProfile(m.profile)
        return try transaction {
            let current = try meeting(m.id)
            guard current != m else { return false }
            if current.map({ ($0.title, $0.started, $0.profile, $0.meta, $0.body) != (m.title, m.started, m.profile, m.meta, m.body) }) ?? true {
                try upsert(Item(id: m.id, kind: "meeting", created: m.started, updated: updated, profile: m.profile, title: m.title,
                                body: m.body, meta: m.meta))
            }
            if current?.segments != m.segments { try setSegments(m.segments, for: m.id) }
            let have = Dictionary((current?.notes ?? []).map { ($0.id, $0.text) }, uniquingKeysWith: { a, _ in a })
            let keep = Set(m.notes.map(\.id))
            for old in have.keys where !keep.contains(old) { try run("DELETE FROM item_notes WHERE id = ?", [.text(Self.noteKey(m.id, old))]) }
            for n in m.notes where have[n.id] != n.text {
                try upsertNote(id: Self.noteKey(m.id, n.id), itemID: m.id, text: n.text, updated: updated)
            }
            return true
        }
    }

    public func meeting(_ id: String) throws -> MeetingRecord? {
        guard let i = try item(id), i.kind == "meeting" else { return nil }
        return try record(i)
    }

    public func meetings() throws -> [MeetingRecord] {
        try locked {
            let meetingItems = try query(
                "SELECT id, kind, created, updated, profile, title, body, meta, version, base_version FROM items WHERE kind = 'meeting' ORDER BY updated DESC",
                [],
                Self.readItem
            )
            guard !meetingItems.isEmpty else { return [] }

            var segmentsByItem: [String: [Segment]] = [:]
            try forEachRow(
                """
                SELECT s.item_id, s.idx, s.t_start, s.t_end, s.speaker, s.text
                FROM item_segments s
                JOIN items i ON i.id = s.item_id
                WHERE i.kind = 'meeting'
                ORDER BY s.item_id, s.idx
                """,
                []
            ) { s in
                let itemID = Self.col(s, 0) ?? ""
                let seg = Segment(
                    index: Int(sqlite3_column_int64(s, 1)),
                    start: sqlite3_column_double(s, 2),
                    end: sqlite3_column_double(s, 3),
                    speaker: Self.col(s, 4),
                    text: Self.col(s, 5) ?? ""
                )
                segmentsByItem[itemID, default: []].append(seg)
            }

            var notesByItem: [String: [MeetingRecord.Note]] = [:]
            try forEachRow(
                """
                SELECT n.item_id, n.id, n.text
                FROM item_notes n
                JOIN items i ON i.id = n.item_id
                WHERE i.kind = 'meeting'
                """,
                []
            ) { s in
                let itemID = Self.col(s, 0) ?? ""
                let rawID = Self.col(s, 1) ?? ""
                let prefix = itemID + "/"
                let noteID = String(rawID.dropFirst(prefix.count))
                notesByItem[itemID, default: []].append(MeetingRecord.Note(id: noteID, text: Self.col(s, 2) ?? ""))
            }

            return meetingItems.map { i in
                MeetingRecord(
                    id: i.id,
                    title: i.title,
                    started: i.created,
                    profile: i.profile ?? "",
                    meta: i.meta,
                    segments: segmentsByItem[i.id] ?? [],
                    notes: notesByItem[i.id] ?? []
                )
            }
        }
    }

    /// Meeting samt Transkript und Notizen löschen. Rückgabe: war vorhanden?
    @discardableResult
    public func deleteMeeting(_ id: String) throws -> Bool {
        try run("DELETE FROM items WHERE id = ? AND kind = 'meeting'", [.text(id)]) > 0
    }

    /// Nach dem Löschen: gelöschter Text darf nirgends in der Datei liegen bleiben. `secure_delete` nullt freie Seiten,
    /// der Volltext-Index bekommt seine Lösch-Marken eingearbeitet (`optimize`), und der WAL wird zurück in die Datei
    /// geschrieben und gekürzt (alte Seitenabbilder mit dem Klartext stehen sonst bis zum nächsten Checkpoint darin).
    public func scrub() throws {
        try exec("INSERT INTO items_fts (items_fts) VALUES ('optimize');")
        try exec("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    static func noteKey(_ meeting: String, _ note: String) -> String { meeting + "/" + note }

    private func record(_ i: Item) throws -> MeetingRecord {
        let prefix = i.id + "/"
        let notes = try query("SELECT id, text FROM item_notes WHERE item_id = ?", [.text(i.id)]) { s in
            MeetingRecord.Note(id: String((Self.col(s, 0) ?? "").dropFirst(prefix.count)), text: Self.col(s, 1) ?? "")
        }
        return MeetingRecord(id: i.id, title: i.title, started: i.created, profile: i.profile ?? "", meta: i.meta,
                             segments: try segments(for: i.id), notes: notes)
    }

    // MARK: Glossar, Snippets (nur tell.db)

    public func upsertGlossaryTerm(_ term: String, updated: Double) throws {
        try run("INSERT INTO glossary (id, kind, term, fixed, updated) VALUES (?, 'term', ?, NULL, ?) ON CONFLICT (id) DO UPDATE SET term = excluded.term, updated = excluded.updated",
                [.text("term:" + LocalGlossaryStore.heardKey(term)), .text(term), .real(updated)])
    }

    public func upsertGlossaryAlias(heard: String, fixed: String, updated: Double) throws {
        try run("INSERT INTO glossary (id, kind, term, fixed, updated) VALUES (?, 'alias', ?, ?, ?) ON CONFLICT (id) DO UPDATE SET fixed = excluded.fixed, updated = excluded.updated",
                [.text("alias:" + heard), .text(heard), .text(fixed), .real(updated)])
    }

    public func glossary() throws -> LocalGlossaryData {
        var g = LocalGlossaryData()
        for (kind, term, fixed) in try query("SELECT kind, term, fixed FROM glossary ORDER BY id", [], { s in
            (Self.col(s, 0) ?? "", Self.col(s, 1) ?? "", Self.col(s, 2)) }) {
            if kind == "term" { g.terms.append(term) } else if let fixed { g.aliases[term] = fixed }
        }
        return g
    }

    public func deleteGlossary(id: String) throws { try run("DELETE FROM glossary WHERE id = ?", [.text(id)]) }

    public func upsertSnippet(id: String, trigger: String, text: String, updated: Double) throws {
        try run("INSERT INTO snippets (id, trigger, text, updated) VALUES (?, ?, ?, ?) ON CONFLICT (id) DO UPDATE SET trigger = excluded.trigger, text = excluded.text, updated = excluded.updated",
                [.text(id), .text(trigger), .text(text), .real(updated)])
    }

    public func snippets() throws -> [(id: String, trigger: String, text: String, updated: Double)] {
        try query("SELECT id, trigger, text, updated FROM snippets ORDER BY id", []) { s in
            (Self.col(s, 0) ?? "", Self.col(s, 1) ?? "", Self.col(s, 2) ?? "", sqlite3_column_double(s, 3))
        }
    }

    public func deleteSnippet(id: String) throws { try run("DELETE FROM snippets WHERE id = ?", [.text(id)]) }

    // MARK: Outbox

    public struct Change: Sendable, Equatable {
        public var seq: Int64
        public var entity: String
        public var entityID: String
        public var op: String
    }

    /// Unbestätigte Änderungen (nur tell.db; die geschützte Datei hat keine Outbox)
    public func pendingChanges(after seq: Int64 = 0, limit: Int = 500) throws -> [Change] {
        guard kind == .standard else { return [] }
        return try query("SELECT seq, entity, entity_id, op FROM changes WHERE seq > ? ORDER BY seq LIMIT ?", [.int(seq), .int(Int64(limit))]) { s in
            Change(seq: sqlite3_column_int64(s, 0), entity: Self.col(s, 1) ?? "", entityID: Self.col(s, 2) ?? "", op: Self.col(s, 3) ?? "")
        }
    }

    public func acknowledgeChanges(through seq: Int64) throws {
        guard kind == .standard else { return }
        try run("DELETE FROM changes WHERE seq <= ?", [.int(seq)])
    }

    /// Fremde (empfangene) Änderungen einspielen, ohne Echo in der Outbox. Alles in einer Transaktion.
    public func applyingRemote<T>(_ body: () throws -> T) throws -> T {
        guard kind == .standard else { throw Failure.protectedFromSync }
        return try transaction {
            try run("UPDATE sync_state SET value = '1' WHERE key = 'applying'")
            defer { try? run("UPDATE sync_state SET value = '0' WHERE key = 'applying'") }
            return try body()
        }
    }

    // MARK: SQL

    enum Value { case text(String), real(Double), int(Int64), null; static func opt(_ s: String?) -> Value { s.map { .text($0) } ?? .null } }

    private var depth = 0

    /// Verschachtelt: nur die äußerste Ebene beginnt und beendet. Scheitert der Körper oder das `COMMIT` (z. B.
    /// `SQLITE_BUSY`, aufgeschobener Fremdschlüssel), rollt sie zurück; es bleibt nie eine offene Transaktion hängen.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            let isOutermost = depth == 0
            if isOutermost { try execLocked("BEGIN IMMEDIATE") }
            depth += 1
            defer { depth -= 1 }
            do {
                let r = try body()
                if isOutermost { try execLocked("COMMIT") }
                return r
            } catch {
                if isOutermost, sqlite3_get_autocommit(db) == 0 { try? execLocked("ROLLBACK") }
                throw error
            }
        }
    }

    // Rekursive Sperre: Einzel-Befehle innerhalb von `transaction` laufen auf demselben Thread weiter.
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        try lock.withLock { try body() }
    }

    func exec(_ sql: String) throws { try locked { try execLocked(sql) } }

    private func execLocked(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "exec"
            sqlite3_free(err)
            throw Failure.sql(msg)
        }
    }

    func int(_ sql: String) throws -> Int32 {
        try query(sql, []) { sqlite3_column_int($0, 0) }.first ?? 0
    }

    @discardableResult
    func run(_ sql: String, _ args: [Value] = []) throws -> Int {
        try locked {
            let s = try prepare(sql, args)
            defer { sqlite3_finalize(s) }
            guard sqlite3_step(s) == SQLITE_DONE else { throw Failure.sql(String(cString: sqlite3_errmsg(db))) }
            return Int(sqlite3_changes(db))
        }
    }

    func query<T>(_ sql: String, _ args: [Value], _ row: (OpaquePointer) -> T) throws -> [T] {
        try locked {
            let s = try prepare(sql, args)
            defer { sqlite3_finalize(s) }
            var out: [T] = []
            while true {
                let rc = sqlite3_step(s)
                if rc == SQLITE_ROW { out.append(row(s)); continue }
                guard rc == SQLITE_DONE else { throw Failure.sql(String(cString: sqlite3_errmsg(db))) }
                return out
            }
        }
    }

    private func forEachRow(_ sql: String, _ args: [Value] = [], _ row: (OpaquePointer) -> Void) throws {
        try locked {
            let s = try prepare(sql, args)
            defer { sqlite3_finalize(s) }
            while true {
                let rc = sqlite3_step(s)
                if rc == SQLITE_ROW { row(s); continue }
                guard rc == SQLITE_DONE else { throw Failure.sql(String(cString: sqlite3_errmsg(db))) }
                return
            }
        }
    }

    private func prepare(_ sql: String, _ args: [Value]) throws -> OpaquePointer {
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { throw Failure.sql(String(cString: sqlite3_errmsg(db))) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case .text(let t): sqlite3_bind_text(s, idx, t, -1, transient)
            case .real(let d): sqlite3_bind_double(s, idx, d)
            case .int(let n): sqlite3_bind_int64(s, idx, n)
            case .null: sqlite3_bind_null(s, idx)
            }
        }
        return s
    }

    static func col(_ s: OpaquePointer, _ i: Int32) -> String? {
        guard sqlite3_column_type(s, i) != SQLITE_NULL, let c = sqlite3_column_text(s, i) else { return nil }
        return String(cString: c)
    }
}

// MARK: - Import bestehender Dateien

/// Übernimmt die alten Formate (`dictations.jsonl`, `glossary.json`, `snippets.json`) idempotent in `tell.db`.
/// Quelldateien bleiben unverändert (nur lesen). Geschützte Profile landen nie in `tell.db` (`TellDatabase.route`).
public enum TellDatabaseImporter {
    public struct Result: Sendable, Equatable {
        public var imported = 0
        public var skipped = 0
        public var unreadable = 0
    }

    /// Diktate: eine Zeile je `DictationStore.Entry`. ID = Hash aus Zeitstempel und Rohtext (gleiche Zeile → gleiche ID).
    public static func importDictations(from url: URL, into db: TellDatabase) throws -> Result {
        var r = Result()
        guard let data = try? Data(contentsOf: url) else { return r }
        try db.transaction {
            for line in data.split(separator: 0x0A) where !line.isEmpty {
                guard let e = try? JSONDecoder().decode(DictationStore.Entry.self, from: Data(line)) else { r.unreadable += 1; continue }
                var meta: [String: String] = ["raw": e.raw, "status": e.status]
                if let a = e.app { meta["app"] = a }
                if let m = e.mode { meta["mode"] = m }
                if let s = e.stt { meta["stt"] = s }
                if let rec = e.recording { meta["recording"] = rec }
                let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
                let metaJSON = (try? enc.encode(meta)).map { String(decoding: $0, as: UTF8.self) }
                let id = "dictation-" + stableID("\(e.ts)|\(e.raw)")
                let item = TellDatabase.Item(id: id, kind: "dictation", created: e.ts, updated: e.ts, body: e.text, meta: metaJSON)
                if try db.insertIfMissing(item) { r.imported += 1 } else { r.skipped += 1 }
            }
        }
        return r
    }

    public static func importGlossary(from url: URL, into db: TellDatabase, now: Double = Date().timeIntervalSince1970) throws -> Result {
        var r = Result()
        guard FileManager.default.fileExists(atPath: url.path) else { return r }
        let g = LocalGlossaryStore(url: url).load()
        let existing = try db.glossary()
        try db.transaction {
            for t in g.terms {
                if existing.terms.contains(t) { r.skipped += 1; continue }
                try db.upsertGlossaryTerm(t, updated: now); r.imported += 1
            }
            for (heard, fixed) in g.aliases.sorted(by: { $0.key < $1.key }) {
                if existing.aliases[heard] == fixed { r.skipped += 1; continue }
                try db.upsertGlossaryAlias(heard: heard, fixed: fixed, updated: now); r.imported += 1
            }
        }
        return r
    }

    /// `snippets.json`: `{"format":"tell-snippets","version":1,"snippets":[{id,trigger,text,updated}]}`
    public static func importSnippets(from url: URL, into db: TellDatabase) throws -> Result {
        struct File: Decodable { struct S: Decodable { var id: String; var trigger: String; var text: String; var updated: Double }; var snippets: [S] }
        var r = Result()
        guard let data = try? Data(contentsOf: url) else { return r }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { r.unreadable += 1; return r }
        let have = Dictionary(try db.snippets().map { ($0.id, $0.updated) }, uniquingKeysWith: { a, _ in a })
        try db.transaction {
            for s in file.snippets {
                if let u = have[s.id], u >= s.updated { r.skipped += 1; continue }
                try db.upsertSnippet(id: s.id, trigger: s.trigger, text: s.text, updated: s.updated); r.imported += 1
            }
        }
        return r
    }

    static func stableID(_ s: String) -> String {
        // FNV-1a 64 bit: stabil über Läufe und Plattformen (Swift `hashValue` ist es nicht)
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100_0000_01b3 }
        return String(format: "%016llx", h)
    }
}
