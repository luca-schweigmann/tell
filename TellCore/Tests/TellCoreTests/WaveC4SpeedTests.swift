import Foundation
import SQLite3
import Testing
@testable import TellCore

private func waveCTempDir() -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wave-c4-\(UUID().uuidString)", isDirectory: true)
}

/// Welle C4: Fast-Paths in `LocalPostprocess` dürfen kein Verhalten ändern; SQLite läuft mit WAL,
/// `synchronous=NORMAL` und `temp_store=MEMORY`, ohne Durability-/Shutdown-Verhalten zu verlieren.
@Suite("Wave C4 · TellCore Laufzeit-Speedup (Fast-Paths + SQLite)")
struct WaveC4SpeedTests {
    @Test("Zögerlaut-Vorab-Check: Namen, Mail-Lokalteile, Höhenmeter und Umlaute bleiben unverändert")
    func fillerPrefilterKeepsAllEdgeCases() {
        for keep in ["Frau Ehm kommt später.", "Herr Ehm, bitte kurz warten.",
                     "Schreib an hm+tag@example.com", "Schreib an ähm+tag@example.com",
                     "Mail an tag+hm+probe@example.com", "Lokalpart hm+tag ohne At",
                     "500 hm bergauf", "Die Höhe beträgt 500 hm.", "OHNE Zögerlaute hier.",
                     "Nur ein kurzer Satz."] {
            #expect(LocalPostprocess.process(keep) == keep, "\(keep)")
        }
        // Umlaut ohne h/H/m/M im Text muss weiter über den nackten-Umlaut-Pfad laufen
        #expect(LocalPostprocess.process("ä Öl") == "Öl")
        #expect(LocalPostprocess.process("ä Wieso können wir nicht?") == "Wieso können wir nicht?")
        #expect(LocalPostprocess.process("Wieso, ä, nicht?") == "Wieso, nicht?")
        // Alle Zögerlaut-Formen
        for filler in ["mhm", "uhm", "umm", "ähm", "öh", "hm", "ehm"] {
            #expect(LocalPostprocess.removeFillers(filler).isEmpty, "\(filler)")
        }
        #expect(LocalPostprocess.process("Das war mhm gut.") == "Das war gut.")
        // Texte ohne Kandidaten-Bytes gehen unverändert durch (inkl. Leerraum)
        #expect(LocalPostprocess.removeFillers("  Nur Text.  ") == "  Nur Text.  ")
    }

    @Test("insideAddress nutzt kompilierte Regex bit-identisch: Domäne/Datei bleibt, Wort mit Leerzeichen nicht")
    func insideAddressCompiledRegexKeepsBehavior() {
        #expect(LocalPostprocess.snapTerms("next.js", terms: [], aliases: ["next": "Next"]) == "next.js")
        #expect(LocalPostprocess.snapTerms("example.com", terms: [], aliases: ["example": "Example"]) == "example.com")
        #expect(LocalPostprocess.snapTerms("foo/bar", terms: [], aliases: ["foo": "Foo"]) == "foo/bar")
        #expect(LocalPostprocess.snapTerms("next js", terms: [], aliases: ["next": "Next"]) == "Next js")
        #expect(LocalPostprocess.snapTerms("next.js", terms: ["next.js"], aliases: [:]) == "next.js")
    }

    @Test("TellDatabase: WAL, synchronous=NORMAL, temp_store=MEMORY, secure_delete=ON für beide Dateien")
    func databaseUsesWALNormalSynchronousAndMemoryTempStore() throws {
        let dir = waveCTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        for kind in [TellDatabase.Kind.standard, .protected] {
            let db = try TellDatabase.open(kind, in: dir)
            #expect(try db.query("PRAGMA journal_mode", []) { TellDatabase.col($0, 0) } == ["wal"])
            #expect(try db.int("PRAGMA synchronous") == 1)
            #expect(try db.int("PRAGMA temp_store") == 2)
            #expect(try db.int("PRAGMA secure_delete") == 1)
            #expect(try db.int("PRAGMA foreign_keys") == 1)
        }
    }

    @Test("DictationHistory: WAL aktiv, Schreiben/Ändern/Löschen über Neustart und Zweitverbindung konsistent")
    func historyUsesWALAndPersistsAcrossReopen() throws {
        let dir = waveCTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("history.db")
        let h = DictationHistory(url: url)
        let id = try #require(h.record(app: "Notes", mode: "dictate", raw: "hallo", text: "Hallo.",
                                       sttMs: 12, polishMs: 0.5, ts: 100))
        #expect(h.row(id: id)?.text == "Hallo.")
        #expect(waveCPragmaString(url.path, "PRAGMA journal_mode") == "wal")
        #expect(h.setCorrected(id: id, corrected: "Hallo Welt."))
        let reopened = DictationHistory(url: url)
        #expect(reopened.row(id: id)?.corrected == "Hallo Welt.")
        #expect(reopened.search("welt").map(\.id) == [id])
        #expect(reopened.delete(id: id))
        #expect(reopened.count() == 0)
    }
}

private func waveCPragmaString(_ path: String, _ pragma: String) -> String? {
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
        if let db { sqlite3_close_v2(db) }
        return nil
    }
    defer { sqlite3_close_v2(db) }
    var st: OpaquePointer?
    guard sqlite3_prepare_v2(db, pragma, -1, &st, nil) == SQLITE_OK, let st else { return nil }
    defer { sqlite3_finalize(st) }
    guard sqlite3_step(st) == SQLITE_ROW, let c = sqlite3_column_text(st, 0) else { return nil }
    return String(cString: c)
}
