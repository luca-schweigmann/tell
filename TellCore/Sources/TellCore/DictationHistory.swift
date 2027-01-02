import Foundation
import SQLite3

/// Verlauf aller Diktate in `<home>/data/history.db` (SQLite aus dem System, 0600). Dasselbe Schema wie früher der
/// Python-Daemon (`dictations (id, ts, app, mode, raw, text, corrected, stt_ms, polish_ms)`): der bestehende Verlauf
/// bleibt ohne Umzug lesbar, IDs laufen weiter. Private Diktate (Inkognito, ausgeschlossene App, Passwortfeld) kommen
/// nie hier hinein. Thread-sicher über einen Lock, eine Verbindung je Datei.
public final class DictationHistory: @unchecked Sendable {
    public struct Row: Sendable, Equatable, Identifiable {
        public var id: Int
        public var ts: Double
        public var app: String?
        public var mode: String?
        public var raw: String?
        public var text: String?
        public var corrected: String?
        public var sttMs: Double?
        public var polishMs: Double?
        public var recording: String?
        public var sourceFile: String?
    }

    /// Zeitfenster für `search`: `since` einschließlich, `until` einschließlich oder (Datum ohne Uhrzeit = Tagesende) ausschließlich
    public struct TimeRange: Sendable, Equatable {
        public var since: Date?
        public var until: Date?
        public var untilExclusive: Bool
        public init(since: Date? = nil, until: Date? = nil, untilExclusive: Bool = false) {
            self.since = since; self.until = until; self.untilExclusive = untilExclusive
        }
        public static let all = TimeRange()
        public var isBounded: Bool { since != nil || until != nil }
        public func contains(_ ts: Double) -> Bool {
            if let since, ts < since.timeIntervalSince1970 { return false }
            if let until { return untilExclusive ? ts < until.timeIntervalSince1970 : ts <= until.timeIntervalSince1970 }
            return true
        }
    }

    public static let shared = DictationHistory()

    private let fixedURL: URL?
    private let excludedFromBackup: Bool
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var openedPath: String?

    /// `url` nil: `TellHome.url/data/history.db` (zur Laufzeit gelesen, damit Selftests mit `SUPERWISPR_HOME` isoliert sind)
    /// `excludedFromBackup`: Datenbank samt WAL bleibt aus Time Machine heraus („Nur auf diesem Mac“). Ohne nachgewiesene
    /// Kennung kommt kein Text hinein, vorhandener bleibt lesbar und löschbar.
    public init(url: URL? = nil, excludedFromBackup: Bool = false) {
        fixedURL = url
        self.excludedFromBackup = excludedFromBackup
    }

    public var url: URL { fixedURL ?? TellHome.url.appendingPathComponent("data/history.db") }

    deinit { if let db { sqlite3_close_v2(db) } }

    // MARK: Schreiben

    /// Neue Zeile, gibt die ID zurück (nil = Datenbank nicht nutzbar; das Diktat läuft trotzdem weiter)
    @discardableResult
    public func record(app: String?, mode: String?, raw: String, text: String, sttMs: Double?, polishMs: Double?,
                       ts: Double = Date().timeIntervalSince1970, recording: String? = nil, sourceFile: String? = nil) -> Int? {
        withDB(storing: true) { db in
            let sql = "insert into dictations (ts, app, mode, raw, text, stt_ms, polish_ms, recording, source_file) values (?,?,?,?,?,?,?,?,?)"
            guard let st = Self.prepare(db, sql) else { return nil }
            defer { sqlite3_finalize(st) }
            sqlite3_bind_double(st, 1, ts)
            Self.bind(st, 2, app); Self.bind(st, 3, mode); Self.bind(st, 4, raw); Self.bind(st, 5, text)
            Self.bind(st, 6, sttMs); Self.bind(st, 7, polishMs)
            Self.bind(st, 8, recording); Self.bind(st, 9, sourceFile)
            guard sqlite3_step(st) == SQLITE_DONE else { return nil }
            return Int(sqlite3_last_insert_rowid(db))
        } ?? nil
    }

    /// Keep the receipt after deletion so a full relay replay cannot resurrect a deleted dictation.
    public func importText(id: UUID, text: String, source: String, ts: Double) throws -> Int? {
        let result: Int? = withDB(storing: true) { db in
            guard sqlite3_exec(db, "create table if not exists sync_receipts (uuid text primary key); begin immediate", nil, nil, nil) == SQLITE_OK else { return nil }
            defer { if sqlite3_get_autocommit(db) == 0 { sqlite3_exec(db, "rollback", nil, nil, nil) } }
            guard let receipt = Self.prepare(db, "insert or ignore into sync_receipts values (?)") else { return nil }
            defer { sqlite3_finalize(receipt) }
            Self.bind(receipt, 1, id.uuidString)
            guard sqlite3_step(receipt) == SQLITE_DONE else { return nil }
            guard sqlite3_changes(db) == 1 else { return 0 }
            guard let row = Self.prepare(db, "insert into dictations (ts, app, mode, raw, text) values (?, ?, 'sync', ?, ?)") else { return nil }
            defer { sqlite3_finalize(row) }
            sqlite3_bind_double(row, 1, ts)
            Self.bind(row, 2, source)
            Self.bind(row, 3, text)
            Self.bind(row, 4, text)
            guard sqlite3_step(row) == SQLITE_DONE, sqlite3_exec(db, "commit", nil, nil, nil) == SQLITE_OK else { return nil }
            return Int(sqlite3_last_insert_rowid(db))
        } ?? nil
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return result == 0 ? nil : result
    }

    @discardableResult
    public func setCorrected(id: Int, corrected: String) -> Bool {
        withDB(storing: true) { db in
            guard let st = Self.prepare(db, "update dictations set corrected=? where id=?") else { return false }
            defer { sqlite3_finalize(st) }
            Self.bind(st, 1, corrected)
            sqlite3_bind_int64(st, 2, sqlite3_int64(id))
            return sqlite3_step(st) == SQLITE_DONE && sqlite3_changes(db) == 1
        } ?? false
    }

    /// Ein Diktat endgültig löschen (Text wird dank `secure_delete` in der Datei genullt). true = es gab die Zeile.
    /// Bei WAL wird anschließend gecheckpointet und die WAL gekürzt, damit auch alte Seitenabbilder mit dem
    /// Klartext nicht in `-wal` liegen bleiben.
    @discardableResult
    public func delete(id: Int) -> Bool {
        withDB { db in
            guard let st = Self.prepare(db, "delete from dictations where id=?") else { return false }
            sqlite3_bind_int64(st, 1, sqlite3_int64(id))
            let deleted = sqlite3_step(st) == SQLITE_DONE && sqlite3_changes(db) == 1
            sqlite3_finalize(st)
            if deleted { sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) }
            return deleted
        } ?? false
    }

    // MARK: Lesen

    public func row(id: Int) -> Row? {
        withDB { db in
            guard let st = Self.prepare(db, "select \(Self.columns) from dictations where id=?") else { return nil }
            defer { sqlite3_finalize(st) }
            sqlite3_bind_int64(st, 1, sqlite3_int64(id))
            return sqlite3_step(st) == SQLITE_ROW ? Self.read(st) : nil
        } ?? nil
    }

    /// Neueste zuerst; `query` sucht in Rohtext, Text und Korrektur (wie früher `/history?q=`), `range` grenzt nach Zeitpunkt ein
    public func search(_ query: String = "", range: TimeRange = .all, limit: Int = 50) -> [Row] {
        withDB { db in
            let untilOp = range.untilExclusive ? "<" : "<="
            guard let st = Self.prepare(db, "select \(Self.columns) from dictations where (raw like ?1 or text like ?1 "
                                        + "or coalesce(corrected,'') like ?1) and (?3 is null or ts >= ?3) "
                                        + "and (?4 is null or ts \(untilOp) ?4) order by id desc limit ?2") else { return [] }
            defer { sqlite3_finalize(st) }
            Self.bind(st, 1, "%\(query)%")
            sqlite3_bind_int64(st, 2, sqlite3_int64(max(1, limit)))
            Self.bind(st, 3, range.since?.timeIntervalSince1970)
            Self.bind(st, 4, range.until?.timeIntervalSince1970)
            var out: [Row] = []
            while sqlite3_step(st) == SQLITE_ROW { out.append(Self.read(st)) }
            return out
        } ?? []
    }

    public func count() -> Int {
        withDB { db in
            guard let st = Self.prepare(db, "select count(*) from dictations") else { return 0 }
            defer { sqlite3_finalize(st) }
            return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
        } ?? 0
    }

    // MARK: SQLite

    private static let columns = "id, ts, app, mode, raw, text, corrected, stt_ms, polish_ms, recording, source_file"
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `storing`: `body` legt Text ab.
    private func withDB<T>(storing: Bool = false, _ body: (OpaquePointer) -> T) -> T? {
        lock.lock(); defer { lock.unlock() }
        let path = url.path
        let files = ["", "-wal", "-shm"].map { URL(fileURLWithPath: path + $0) }
        var fresh = false
        if db == nil || openedPath != path {
            if let db { sqlite3_close_v2(db) }
            db = nil
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fresh = !fm.fileExists(atPath: path)
            var handle: OpaquePointer?
            guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
                  let handle else {
                if let handle { sqlite3_close_v2(handle) }
                NSLog("Tell: Verlauf nicht lesbar (%@)", path)
                return nil
            }
            // Vor WAL/erster Tabellenanlage 0600 setzen, damit auch -wal/-shm im selben Modus entstehen.
            if fresh { chmod(path, 0o600) }
            sqlite3_busy_timeout(handle, 2000)
            // wie `tell.db`: WAL + synchronous=NORMAL (schnelle crash-sichere Commits), temp_store=MEMORY,
            // gelöschte Diktate werden in freien Seiten genullt statt nur ausgehängt
            guard sqlite3_exec(handle, "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA temp_store = MEMORY; PRAGMA secure_delete = ON", nil, nil, nil) == SQLITE_OK else { sqlite3_close_v2(handle); return nil }
            let create = "create table if not exists dictations (id integer primary key, ts real, app text, mode text, raw text, "
                + "text text, corrected text, stt_ms real, polish_ms real)"
            guard sqlite3_exec(handle, create, nil, nil, nil) == SQLITE_OK else { sqlite3_close_v2(handle); return nil }
            for column in ["recording", "source_file"] {
                if sqlite3_table_column_metadata(handle, nil, "dictations", column, nil, nil, nil, nil, nil) != SQLITE_OK {
                    sqlite3_exec(handle, "alter table dictations add column \(column) text", nil, nil, nil)
                }
            }
            for file in files {
                if fresh { chmod(file.path, 0o600) }
                // Bei jedem Öffnen: SQLite legt `-wal` und `-shm` nach dem letzten Schließen neu an.
                if excludedFromBackup { BackupExclusion.apply(to: file) }
            }
            db = handle
            openedPath = path
        }
        if storing, excludedFromBackup {
            do { try files.forEach(BackupExclusion.require) } catch {
                NSLog("Tell: Geräteverlauf ohne Backup-Ausschluss, nichts gespeichert")
                if fresh {
                    sqlite3_close_v2(db)
                    db = nil
                    for file in files { unlink(file.path) }
                }
                return nil
            }
        }
        return db.map(body)
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String) -> OpaquePointer? {
        var st: OpaquePointer?
        return sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK ? st : nil
    }

    private static func bind(_ st: OpaquePointer, _ i: Int32, _ s: String?) {
        if let s { sqlite3_bind_text(st, i, s, -1, transient) } else { sqlite3_bind_null(st, i) }
    }

    private static func bind(_ st: OpaquePointer, _ i: Int32, _ d: Double?) {
        if let d { sqlite3_bind_double(st, i, d) } else { sqlite3_bind_null(st, i) }
    }

    private static func text(_ st: OpaquePointer, _ i: Int32) -> String? {
        guard sqlite3_column_type(st, i) != SQLITE_NULL, let c = sqlite3_column_text(st, i) else { return nil }
        return String(cString: c)
    }

    private static func double(_ st: OpaquePointer, _ i: Int32) -> Double? {
        sqlite3_column_type(st, i) == SQLITE_NULL ? nil : sqlite3_column_double(st, i)
    }

    private static func read(_ st: OpaquePointer) -> Row {
        Row(id: Int(sqlite3_column_int64(st, 0)), ts: double(st, 1) ?? 0, app: text(st, 2), mode: text(st, 3), raw: text(st, 4),
            text: text(st, 5), corrected: text(st, 6), sttMs: double(st, 7), polishMs: double(st, 8), recording: text(st, 9), sourceFile: text(st, 10))
    }
}
