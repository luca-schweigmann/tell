import Foundation
import SQLite3
import TellCore

/// Persistente Zustell-Queue für Webhooks (`<TellHome>/data/webhooks-outbox.db`, SQLite, 0600, `secure_delete`).
///
/// Die Datenbank entsteht erst mit der ersten eingereihten Zustellung (`enqueue`). Alle lesenden Aufrufe legen nie etwas
/// an: ohne Datei sind sie leer. Der Body (Envelope) liegt nur, solange die Zustellung `pending` ist, und wird bei
/// `delivered`, `dead` und `cancelled` genullt. Der Zustell-Log (Status, HTTP-Code, Versuche, Fehlercode) trägt nie Inhalt.
public final class WebhookOutbox: @unchecked Sendable {
    public enum Status: String, Sendable { case pending, delivered, dead, cancelled }

    /// Zeile des Zustell-Logs, ohne Body
    public struct Entry: Sendable, Equatable {
        public var id: String
        public var endpointID: String
        public var event: String
        public var resource: String
        public var eventID: String
        public var status: Status
        public var attempts: Int
        public var nextAttemptAt: Double
        public var httpCode: Int?
        public var lastError: String?
        public var createdAt: Double
        public var updatedAt: Double
        public var privacyKey: String? = nil
    }

    /// Fällige Zustellung samt Body
    public struct Due: Sendable, Equatable {
        public var entry: Entry
        public var body: Data
    }

    /// 5 Versuche insgesamt; Wartezeit nach Fehlversuch 1 bis 4. Nach dem 5. Fehlversuch: `dead`.
    public static let maxAttempts = 5
    public static let backoff: [TimeInterval] = [1, 5, 30, 120]

    public static var defaultURL: URL { TellHome.url.appendingPathComponent("data/webhooks-outbox.db") }

    public let url: URL
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var openedPath: String?

    public init(url: URL = WebhookOutbox.defaultURL) { self.url = url }

    deinit { if let db { sqlite3_close_v2(db) } }

    public var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: Schreiben

    /// Reiht eine Zustellung ein und legt dafür bei Bedarf die Datenbank an. Der Aufrufer prüft vorher, dass ein aktiver
    /// Endpunkt existiert (`WebhookDispatcher.emit`).
    @discardableResult
    public func enqueue(id: String, endpointID: String, event: String, resource: String, eventID: String, body: Data,
                        privacyKey: String? = nil, at now: Date = Date()) -> Bool {
        withDB(create: true) { db in
            let sql = "insert or ignore into deliveries (id, endpoint_id, event, resource, event_id, status, attempts, next_attempt_at, "
                + "created_at, updated_at, privacy_key, body) values (?,?,?,?,?, 'pending', 0, ?, ?, ?, ?, ?)"
            guard let st = Self.prepare(db, sql) else { return false }
            defer { sqlite3_finalize(st) }
            let t = now.timeIntervalSince1970
            Self.bind(st, 1, id); Self.bind(st, 2, endpointID); Self.bind(st, 3, event); Self.bind(st, 4, resource); Self.bind(st, 5, eventID)
            sqlite3_bind_double(st, 6, t); sqlite3_bind_double(st, 7, t); sqlite3_bind_double(st, 8, t)
            Self.bind(st, 9, privacyKey)
            _ = body.withUnsafeBytes { sqlite3_bind_blob(st, 10, $0.baseAddress, Int32(body.count), Self.transient) }
            return sqlite3_step(st) == SQLITE_DONE && sqlite3_changes(db) == 1
        } ?? false
    }

    public func markDelivered(id: String, httpCode: Int, at now: Date = Date()) {
        update(id, "status = 'delivered', attempts = attempts + 1, http_code = ?, last_error = null, body = null", now: now) {
            sqlite3_bind_int($0, $1, Int32(httpCode))
        }
    }

    /// Fehlversuch: Versuche +1, nächster Versuch nach Backoff oder `dead`. Gibt den neuen Status zurück (nil: unbekannt).
    @discardableResult
    public func markFailure(id: String, httpCode: Int?, error: String, at now: Date = Date()) -> Status? {
        guard let attempts = entry(id)?.attempts else { return nil }
        let n = attempts + 1
        let message = String(error.prefix(120))
        if n >= Self.maxAttempts {
            update(id, "status = 'dead', attempts = ?, http_code = ?, last_error = ?, body = null", now: now) { st, i in
                sqlite3_bind_int(st, i, Int32(n)); Self.bindInt(st, i + 1, httpCode); Self.bind(st, i + 2, message)
            }
            return .dead
        }
        let next = now.timeIntervalSince1970 + Self.backoff[min(n - 1, Self.backoff.count - 1)]
        update(id, "attempts = ?, next_attempt_at = ?, http_code = ?, last_error = ?", now: now) { st, i in
            sqlite3_bind_int(st, i, Int32(n)); sqlite3_bind_double(st, i + 1, next)
            Self.bindInt(st, i + 2, httpCode); Self.bind(st, i + 3, message)
        }
        return .pending
    }

    /// Verwerfen ohne Senden (Endpunkt weg, Freigabe widerrufen)
    public func cancel(id: String, reason: String, at now: Date = Date()) {
        update(id, "status = 'cancelled', last_error = ?, body = null", now: now) { Self.bind($0, $1, String(reason.prefix(120))) }
    }

    /// Abgeschlossene Zeilen (`delivered`, `dead`, `cancelled`) löschen, die älter als `age` Sekunden sind
    @discardableResult
    public func prune(olderThan age: TimeInterval, at now: Date = Date()) -> Int {
        withDB(create: false) { db in
            guard let st = Self.prepare(db, "delete from deliveries where status != 'pending' and updated_at < ?") else { return 0 }
            defer { sqlite3_finalize(st) }
            sqlite3_bind_double(st, 1, now.timeIntervalSince1970 - age)
            return sqlite3_step(st) == SQLITE_DONE ? Int(sqlite3_changes(db)) : 0
        } ?? 0
    }

    // MARK: Lesen (legt nie eine Datenbank an)

    public func nextAttempt() -> Date? {
        withDB(create: false) { db -> Date? in
            guard let st = Self.prepare(db, "select min(next_attempt_at) from deliveries where status = 'pending'") else { return nil }
            defer { sqlite3_finalize(st) }
            guard sqlite3_step(st) == SQLITE_ROW, sqlite3_column_type(st, 0) != SQLITE_NULL else { return nil }
            return Date(timeIntervalSince1970: sqlite3_column_double(st, 0))
        } ?? nil
    }

    public func due(at now: Date = Date(), limit: Int = 50) -> [Due] {
        withDB(create: false) { db in
            let sql = "select \(Self.columns), body from deliveries where status = 'pending' and next_attempt_at <= ? and body is not null "
                + "order by next_attempt_at limit ?"
            guard let st = Self.prepare(db, sql) else { return [] }
            defer { sqlite3_finalize(st) }
            sqlite3_bind_double(st, 1, now.timeIntervalSince1970); sqlite3_bind_int(st, 2, Int32(limit))
            var out: [Due] = []
            while sqlite3_step(st) == SQLITE_ROW {
                let n = Int(sqlite3_column_bytes(st, 13))
                let body = n > 0 ? sqlite3_column_blob(st, 13).map { Data(bytes: $0, count: n) } ?? Data() : Data()
                out.append(Due(entry: Self.read(st), body: body))
            }
            return out
        } ?? []
    }

    public func entry(_ id: String) -> Entry? {
        withDB(create: false) { db in
            guard let st = Self.prepare(db, "select \(Self.columns) from deliveries where id = ?") else { return nil }
            defer { sqlite3_finalize(st) }
            Self.bind(st, 1, id)
            return sqlite3_step(st) == SQLITE_ROW ? Self.read(st) : nil
        } ?? nil
    }

    /// Zustell-Log, neueste zuerst
    public func log(endpointID: String? = nil, limit: Int = 100) -> [Entry] {
        withDB(create: false) { db in
            let sql = "select \(Self.columns) from deliveries \(endpointID == nil ? "" : "where endpoint_id = ?") order by created_at desc, rowid desc limit ?"
            guard let st = Self.prepare(db, sql) else { return [] }
            defer { sqlite3_finalize(st) }
            var i: Int32 = 1
            if let endpointID { Self.bind(st, i, endpointID); i += 1 }
            sqlite3_bind_int(st, i, Int32(limit))
            var out: [Entry] = []
            while sqlite3_step(st) == SQLITE_ROW { out.append(Self.read(st)) }
            return out
        } ?? []
    }

    public func count(_ status: Status) -> Int {
        withDB(create: false) { db in
            guard let st = Self.prepare(db, "select count(*) from deliveries where status = ?") else { return 0 }
            defer { sqlite3_finalize(st) }
            Self.bind(st, 1, status.rawValue)
            return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
        } ?? 0
    }

    // MARK: SQLite

    private static let columns = "id, endpoint_id, event, resource, event_id, status, attempts, next_attempt_at, http_code, last_error, created_at, updated_at, privacy_key"
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `set` ist das SET-Fragment; `bind` bindet dessen `?` ab Index 1, danach kommen `updated_at` und `id`
    private func update(_ id: String, _ set: String, now: Date, bind: (OpaquePointer, Int32) -> Void) {
        _ = withDB(create: false) { db in
            guard let st = Self.prepare(db, "update deliveries set \(set), updated_at = ? where id = ?") else { return false }
            defer { sqlite3_finalize(st) }
            bind(st, 1)
            let n = Int32(set.filter { $0 == "?" }.count)
            sqlite3_bind_double(st, n + 1, now.timeIntervalSince1970); Self.bind(st, n + 2, id)
            return sqlite3_step(st) == SQLITE_DONE
        }
    }

    /// `create: false` öffnet nie eine fehlende Datei
    private func withDB<T>(create: Bool, _ body: (OpaquePointer) -> T) -> T? {
        lock.lock(); defer { lock.unlock() }
        let path = url.path
        let fm = FileManager.default
        if db == nil || openedPath != path {
            if let db { sqlite3_close_v2(db) }
            db = nil
            guard create || fm.fileExists(atPath: path) else { return nil }
            if create { try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
            let fresh = !fm.fileExists(atPath: path)
            var handle: OpaquePointer?
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | (create ? SQLITE_OPEN_CREATE : 0)
            guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
                if let handle { sqlite3_close_v2(handle) }
                return nil
            }
            sqlite3_busy_timeout(handle, 2000)
            let schema = """
                pragma secure_delete = on;
                create table if not exists deliveries (
                    id text primary key, endpoint_id text not null, event text not null, resource text not null, event_id text not null,
                    status text not null, attempts integer not null default 0, next_attempt_at real not null, http_code integer,
                    last_error text, created_at real not null, updated_at real not null, privacy_key text, body blob);
                create index if not exists deliveries_due on deliveries (status, next_attempt_at);
                """
            guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else { sqlite3_close_v2(handle); return nil }
            // Idempotente Migration bestehender Outbox-Datenbanken ohne privacy_key-Spalte
            _ = sqlite3_exec(handle, "alter table deliveries add column privacy_key text;", nil, nil, nil)
            if fresh { chmod(path, 0o600) }
            db = handle
            openedPath = path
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

    private static func bindInt(_ st: OpaquePointer, _ i: Int32, _ n: Int?) {
        if let n { sqlite3_bind_int64(st, i, Int64(n)) } else { sqlite3_bind_null(st, i) }
    }

    private static func text(_ st: OpaquePointer, _ i: Int32) -> String? {
        guard sqlite3_column_type(st, i) != SQLITE_NULL, let c = sqlite3_column_text(st, i) else { return nil }
        return String(cString: c)
    }

    private static func read(_ st: OpaquePointer) -> Entry {
        Entry(id: text(st, 0) ?? "", endpointID: text(st, 1) ?? "", event: text(st, 2) ?? "", resource: text(st, 3) ?? "",
              eventID: text(st, 4) ?? "", status: Status(rawValue: text(st, 5) ?? "") ?? .dead, attempts: Int(sqlite3_column_int64(st, 6)),
              nextAttemptAt: sqlite3_column_double(st, 7),
              httpCode: sqlite3_column_type(st, 8) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(st, 8)),
              lastError: text(st, 9), createdAt: sqlite3_column_double(st, 10), updatedAt: sqlite3_column_double(st, 11),
              privacyKey: text(st, 12))
    }
}
