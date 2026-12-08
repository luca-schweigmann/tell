import Foundation
import Testing
@testable import TellCore

@Suite("Astra Re-Check #2 · Transaktion und Spool fail-closed")
struct AstraRecheck2CoreTests {
    static func tempDir() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ar2-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("COMMIT scheitert (aufgeschobener Fremdschlüssel): ROLLBACK, depth zurück, nächste Transaktion committet")
    func failedCommitRollsBack() throws {
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let db = try TellDatabase.open(.standard, in: dir)
        try db.exec("""
            CREATE TABLE ar2_p(id INTEGER PRIMARY KEY);
            CREATE TABLE ar2_c(pid INTEGER REFERENCES ar2_p(id) DEFERRABLE INITIALLY DEFERRED);
            """)
        #expect(throws: (any Error).self) { try db.transaction { try db.exec("INSERT INTO ar2_c VALUES (5)") } }
        try db.transaction { try db.exec("INSERT INTO ar2_p VALUES (1)") }

        // eine zweite Verbindung sieht genau den bestätigten Stand: keine offene Transaktion hängt
        let other = try TellDatabase.open(.standard, in: dir)
        #expect(try other.int("SELECT count(*) FROM ar2_p") == 1)
        #expect(try other.int("SELECT count(*) FROM ar2_c") == 0)
    }

    @Test("Erstes synchronize() scheitert, spätere gelingen: finish() meldet unvollständig, .part bleibt")
    func firstSyncErrorIsNotSwallowed() throws {
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let spool = try RecordingSpool(directory: dir)
        spool.synchronizeFile = { _ in throw POSIXError(.EIO) }
        spool.append([Int16](repeating: 4, count: 16_000))
        spool.flushNow()
        spool.synchronizeFile = { try $0.synchronize() }
        let f = spool.finish()
        #expect(!f.complete && f.url == nil)
        #expect(FileManager.default.fileExists(atPath: spool.partURL.path))
        #expect(!FileManager.default.fileExists(atPath: spool.partURL.deletingPathExtension().path))
    }
}
