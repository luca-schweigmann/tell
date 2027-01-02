import Foundation
import SQLite3
import Testing
@testable import TellCore

private func tempDir() -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("telldb-\(UUID().uuidString)", isDirectory: true)
}

private let contractDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("contract")

@Suite("TellDatabase: tell.db (WAL + FTS5 + Outbox) und physisch getrennte tell-protected.db")
struct TellDatabaseTests {
    @Test("Schema ist wörtlich contract/schema.sql bzw. contract/schema-protected.sql")
    func schemaMatchesContract() throws {
        #expect(TellDatabaseSchema.standard + "\n" == (try String(contentsOf: contractDir.appendingPathComponent("schema.sql"), encoding: .utf8)))
        #expect(TellDatabaseSchema.protected + "\n" == (try String(contentsOf: contractDir.appendingPathComponent("schema-protected.sql"), encoding: .utf8)))
    }

    @Test("WAL, 0600, Kennung TELL; FTS5 findet ohne Akzente und per Präfix; FTS-Syntax im Suchtext ist harmlos")
    func walAndSearch() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let db = try TellDatabase.open(.standard, in: dir)
        #expect(try db.query("PRAGMA journal_mode", []) { TellDatabase.col($0, 0) } == ["wal"])
        #expect(try db.int("PRAGMA application_id") == 0x5445_4C4C)
        let mode = (try FileManager.default.attributesOfItem(atPath: db.url.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
        try db.upsert(.init(id: "d1", kind: "dictation", created: 1, updated: 1, body: "Termin mit Frau Müller wegen Hallenmiete"))
        try db.upsert(.init(id: "n1", kind: "note", created: 2, updated: 2, profile: "privat", title: "Vereinsabend", body: "Budget für Getränke"))
        #expect(try db.search("muller").map(\.id) == ["d1"])
        #expect(try db.search("Hallen").map(\.id) == ["d1"])
        #expect(try db.search("verein").map(\.id) == ["n1"])
        #expect(try db.search("\"; DROP TABLE items; -- OR NEAR(*)").isEmpty)
        #expect(try db.item("n1")?.title == "Vereinsabend")
        // Aktualisieren hält den Volltext synchron
        try db.upsert(.init(id: "n1", kind: "note", created: 2, updated: 3, profile: "privat", title: "Vereinsabend", body: "Budget für Snacks"))
        #expect(try db.search("Getränke").isEmpty && db.search("Snacks").map(\.id) == ["n1"])
        try db.deleteItem("n1")
        #expect(try db.search("Snacks").isEmpty)
    }

    @Test("Outbox: jede Änderung schreibt in derselben Transaktion; Rollback nimmt beides zurück; Fremd-Änderungen ohne Echo")
    func transactionalOutbox() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let db = try TellDatabase.open(.standard, in: dir)
        try db.upsert(.init(id: "doc", kind: "document", created: 1, updated: 1, title: "Plan", body: "A"))
        try db.upsertGlossaryTerm("Nordstern", updated: 1)
        try db.upsertSnippet(id: "s1", trigger: "sig", text: "Gruß", updated: 1)
        try db.upsertNote(id: "doc/n1", itemID: "doc", text: "Notiz", updated: 1)
        let changes = try db.pendingChanges()
        #expect(changes.map(\.entity) == ["item", "glossary", "snippet", "note"] && changes.allSatisfy { $0.op == "upsert" })

        struct Boom: Error {}
        #expect(throws: Boom.self) {
            try db.transaction {
                try db.upsert(.init(id: "weg", kind: "document", created: 1, updated: 1, body: "nie"))
                throw Boom()
            }
        }
        #expect(try db.item("weg") == nil && db.pendingChanges().count == 4)

        try db.applyingRemote {
            try db.upsert(.init(id: "remote", kind: "document", created: 1, updated: 1, body: "von drüben"))
            try db.deleteSnippet(id: "s1")
        }
        #expect(try db.pendingChanges().count == 4 && db.item("remote") != nil)
        try db.deleteItem("doc")
        let after = try db.pendingChanges()
        #expect(after.suffix(2).map(\.op) == ["delete", "delete"])   // Item + kaskadierte Notiz
        try db.acknowledgeChanges(through: after.last!.seq)
        #expect(try db.pendingChanges().isEmpty)
    }

    @Test("Physische Trennung: POINT/Kunde nie in tell.db; tell-protected.db ohne Outbox, 0600, nicht im Backup, Kennung TELP")
    func physicalSeparation() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let std = try TellDatabase.open(.standard, in: dir)
        let prot = try TellDatabase.open(.protected, in: dir)
        #expect(TellDatabase.route(profile: .point) == .protected && TellDatabase.route(profile: .kunde) == .protected)
        #expect(TellDatabase.route(profile: .privat) == .standard && TellDatabase.route(profile: nil) == .standard)
        #expect(throws: TellDatabase.Failure.protectedProfile("point")) {
            try std.upsert(.init(id: "p", kind: "meeting", created: 1, updated: 1, profile: "point", body: "Gehaltsliste"))
        }
        // auch ohne Swift-Prüfung verweigert das Schema selbst geschützte Profile und Lokal-Zeilen
        #expect(throws: TellDatabase.Failure.self) {
            try std.run("INSERT INTO items (id, kind, created, updated, profile) VALUES ('x', 'meeting', 1, 1, 'kunde')")
        }
        #expect(throws: TellDatabase.Failure.self) {
            try std.run("INSERT INTO items (id, kind, created, updated, privacy) VALUES ('y', 'meeting', 1, 1, 'lokal')")
        }
        try prot.upsert(.init(id: "p", kind: "meeting", created: 1, updated: 1, profile: "point", body: "Gehaltsliste POINT"))
        #expect(throws: TellDatabase.Failure.protectedProfile("ohne Etikett")) {
            try prot.upsert(.init(id: "q", kind: "meeting", created: 1, updated: 1, body: "ohne Profil"))
        }
        #expect(try prot.search("Gehaltsliste").map(\.id) == ["p"] && std.search("Gehaltsliste").isEmpty)
        #expect(try prot.pendingChanges().isEmpty)
        #expect(throws: TellDatabase.Failure.self) { try prot.run("SELECT count(*) FROM changes") }
        #expect(try prot.int("PRAGMA application_id") == 0x5445_4C50)
        let mode = (try FileManager.default.attributesOfItem(atPath: prot.url.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
        // Neue Zeilen stehen zuerst im WAL: auch er darf nicht ins Backup
        for suffix in ["", "-wal"] {
            let file = URL(fileURLWithPath: prot.url.path + suffix)
            #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "\(suffix)")
        }
        // zwei getrennte Dateien
        #expect(std.url.lastPathComponent == "tell.db" && prot.url.lastPathComponent == "tell-protected.db" && std.url != prot.url)
    }

    @Test("Sync-Kontext: tell-protected.db ist unerreichbar, auch umbenannt oder über einen Pfad; falsche Datei für die Art abgelehnt")
    func syncContextCannotOpenProtected() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        _ = try TellDatabase.open(.protected, in: dir)
        try TellDatabase.$syncEngineContext.withValue(true) {
            #expect(throws: TellDatabase.Failure.protectedFromSync) { try TellDatabase.open(.protected, in: dir) }
            #expect(throws: TellDatabase.Failure.protectedFromSync) {
                try TellDatabase(kind: .standard, url: dir.appendingPathComponent("tell-protected.db"))
            }
            // umbenannte geschützte Datei: an der Kennung TELP erkannt
            let disguised = dir.appendingPathComponent("tarn", isDirectory: true)
            try FileManager.default.createDirectory(at: disguised, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: dir.appendingPathComponent("tell-protected.db"), to: disguised.appendingPathComponent("tell.db"))
            #expect(throws: TellDatabase.Failure.protectedFromSync) { try TellDatabase.open(.standard, in: disguised) }
            #expect(try TellDatabase.open(.standard, in: dir).kind == .standard)
        }
        #expect(throws: TellDatabase.Failure.wrongFileName("andere.db")) { try TellDatabase(kind: .standard, url: dir.appendingPathComponent("andere.db")) }
        let disguised = dir.appendingPathComponent("tarn/tell.db")
        #expect(throws: TellDatabase.Failure.self) { try TellDatabase(kind: .standard, url: disguised) }
    }

    @Test("Import: dictations.jsonl, glossary.json, snippets.json idempotent; Quelldateien unverändert")
    func importLegacy() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try TellDatabase.open(.standard, in: dir)
        let dict = dir.appendingPathComponent("dictations.jsonl")
        let store = DictationStore(url: dict)
        let enc = JSONEncoder()
        var lines = Data()
        for e in [DictationStore.Entry(ts: 1, raw: "hallo welt", text: "Hallo Welt.", app: "Notes", status: "ok"),
                  DictationStore.Entry(ts: 2, raw: "termin müller", text: "Termin Müller.", status: "ok")] {
            lines += try enc.encode(e) + Data([0x0A])
        }
        lines += Data("kaputte zeile\n".utf8)
        try lines.write(to: dict)
        _ = store
        let first = try TellDatabaseImporter.importDictations(from: dict, into: db)
        #expect(first.imported == 2 && first.unreadable == 1)
        #expect(try TellDatabaseImporter.importDictations(from: dict, into: db).imported == 0)
        #expect(try db.search("muller").count == 1 && db.items(kind: "dictation").count == 2)
        #expect(try Data(contentsOf: dict) == lines)

        let glossaryURL = dir.appendingPathComponent("glossary.json")
        let g = LocalGlossaryStore(url: glossaryURL)
        try g.replaceForSync { _ in LocalGlossaryData(terms: ["Nordstern", "GraphQL"], aliases: ["nord stern": "Nordstern"]) }
        #expect(try TellDatabaseImporter.importGlossary(from: glossaryURL, into: db).imported == 3)
        #expect(try TellDatabaseImporter.importGlossary(from: glossaryURL, into: db).imported == 0)
        #expect(try db.glossary().aliases == ["nord stern": "Nordstern"] && Set(db.glossary().terms) == ["Nordstern", "GraphQL"])

        let snippetsURL = dir.appendingPathComponent("snippets.json")
        try Data(#"{"format":"tell-snippets","version":1,"snippets":[{"id":"s1","trigger":"sig","text":"Liebe Grüße","updated":5}]}"#.utf8).write(to: snippetsURL)
        #expect(try TellDatabaseImporter.importSnippets(from: snippetsURL, into: db).imported == 1)
        #expect(try TellDatabaseImporter.importSnippets(from: snippetsURL, into: db).skipped == 1)
        #expect(try db.snippets().map(\.text) == ["Liebe Grüße"])
        // fehlende Dateien sind kein Fehler
        #expect(try TellDatabaseImporter.importDictations(from: dir.appendingPathComponent("fehlt.jsonl"), into: db) == .init())
    }

    @Test("LocalGlossaryStore: stat-Cache erkennt externe Änderung und Löschung sofort")
    func glossaryStatCacheInvalidatesOnExternalWrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-gcache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("glossary.json")
        let store = LocalGlossaryStore(url: file)

        #expect(store.load().isEmpty)
        #expect(store.addTerm("TellCore"))
        #expect(store.load().terms == ["TellCore"])
        #expect(store.load().terms == ["TellCore"]) // Cache-Treffer

        // Externe Änderung (wie CLI/Sync) über atomares Ersetzen → neuer Inode & Größe → sofort sichtbar
        let tmp = dir.appendingPathComponent("ext.tmp")
        try Data(#"{"terms":["TellCore","Cohere"],"aliases":{"kohere":"Cohere"}}"#.utf8).write(to: tmp)
        #expect(rename(tmp.path, file.path) == 0)
        let afterExt = store.load()
        #expect(afterExt.terms == ["TellCore", "Cohere"] && afterExt.aliases == ["kohere": "Cohere"])

        // Datei gelöscht → sofort leer
        try FileManager.default.removeItem(at: file)
        #expect(store.load().isEmpty)
    }
}
