import Foundation
import Testing
@testable import TellCore

@Suite("Backup: „Nur auf diesem Mac“ trägt die Kennung ab dem Anlegen")
struct BackupExclusionTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)", isDirectory: true)

    private func excluded(_ url: URL) throws -> Bool {
        try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    }

    @Test func requireFailsWhenTheFlagCannotBeSet() throws {
        let missing = home.appendingPathComponent("fehlt")
        #expect(throws: (any Error).self) { try BackupExclusion.require(on: missing) }
        BackupExclusion.apply(to: missing)
    }

    /// Ein frisches Diktat steht zuerst nur im WAL. Er entsteht nach jedem letzten Schließen neu.
    @Test func historyIncludingItsLogStaysOutOfBackup() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        func files(_ name: String) -> [URL] { ["", "-wal", "-shm"].map { home.appendingPathComponent(name + $0) } }
        for round in 1...2 {
            let history = DictationHistory(url: files("device.db")[0], excludedFromBackup: true)
            #expect(history.record(app: nil, mode: nil, raw: "eins", text: "Eins", sttMs: nil, polishMs: nil) == round)
            for file in files("device.db") { #expect(try excluded(file), "\(round) \(file.lastPathComponent)") }
        }
        let normal = DictationHistory(url: files("history.db")[0])
        normal.record(app: nil, mode: nil, raw: "eins", text: "Eins", sttMs: nil, polishMs: nil)
        for file in files("history.db") + [home] { #expect(try !excluded(file), "\(file.lastPathComponent)") }
    }

    @Test func textStoreStaysOutOfBackupAlsoAfterTrimming() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let store = DictationStore(url: home.appendingPathComponent("device.jsonl"), excludedFromBackup: true)
        let entry = DictationStore.Entry(ts: 1, raw: "eins", text: "Eins", status: "pending")
        #expect(store.append(entry))
        #expect(try excluded(store.url))
        // Genau bis zum Kürzen: Der nächste `append` würde eine fehlende Kennung verdecken.
        for _ in 0..<(DictationStore.cap + 20) { _ = store.append(entry) }
        #expect(store.all().count == DictationStore.cap, "gekürzt, also durch eine neue Datei ersetzt")
        #expect(try excluded(store.url))

        let normal = DictationStore(url: home.appendingPathComponent("normal.jsonl"))
        #expect(normal.append(entry))
        #expect(try !excluded(normal.url))
    }

    @Test func recordingFolderStaysOutOfBackupFromTheFirstSample() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent("recordings", isDirectory: true)
        let spool = try RecordingSpool(directory: dir)
        defer { spool.discard() }
        #expect(try excluded(dir))
    }

    // MARK: Kennung lässt sich nicht setzen

    /// Echter Kernel-Fehler statt Attrappe: Neue Dateien und Ordner in `home` erben das Verbot, Kennungen zu schreiben.
    private func denyFlags(_ on: Bool = true) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let chmod = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: on
            ? ["+a", "everyone deny writeextattr,file_inherit,directory_inherit", home.path] : ["-R", "-N", home.path])
        chmod.waitUntilExit()
        try #require(chmod.terminationStatus == 0)
    }

    private func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: home.path).sorted() }

    private func onDisk(_ text: String) throws -> Bool {
        try names().contains { try Data(contentsOf: home.appendingPathComponent($0)).range(of: Data(text.utf8)) != nil }
    }

    @Test func newHistoryWithoutTheFlagStoresNothingAndLeavesNoFile() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try denyFlags()
        let history = DictationHistory(url: home.appendingPathComponent("device.db"), excludedFromBackup: true)
        #expect(history.record(app: nil, mode: nil, raw: "Birkenwald", text: "Birkenwald", sttMs: nil, polishMs: nil) == nil)
        #expect(try names() == [])
        try denyFlags(false)
        #expect(history.record(app: nil, mode: nil, raw: "Birkenwald", text: "Birkenwald", sttMs: nil, polishMs: nil) == 1)
        #expect(try excluded(history.url))
    }

    /// SQLite kann den WAL beim Öffnen neu anlegen. Die Kennung der Datenbank allein reicht deshalb nicht.
    @Test(arguments: [true, false]) func existingHistoryWithoutTheFlagStaysReadableButTakesNoText(databaseExcluded: Bool) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let url = home.appendingPathComponent("device.db")
        #expect(DictationHistory(url: url, excludedFromBackup: databaseExcluded)
            .record(app: nil, mode: nil, raw: "alt", text: "Alt", sttMs: nil, polishMs: nil) == 1)
        try denyFlags()
        // Neu angelegte Dateien erben das Verbot.
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        if !databaseExcluded {
            let data = try Data(contentsOf: url)
            try FileManager.default.removeItem(at: url)
            try data.write(to: url)
        }
        let history = DictationHistory(url: url, excludedFromBackup: true)
        #expect(history.search().map(\.text) == ["Alt"])
        #expect(history.record(app: nil, mode: nil, raw: "Birkenwald", text: "Birkenwald", sttMs: nil, polishMs: nil) == nil)
        #expect(!history.setCorrected(id: 1, corrected: "Birkenwald"))
        #expect(throws: (any Error).self) { try history.importText(id: UUID(), text: "Birkenwald", source: "iPhone", ts: 1) }
        #expect(try !onDisk("Birkenwald"))
        #expect(history.search().map(\.text) == ["Alt"])
        #expect(history.delete(id: 1))
    }

    @Test func textStoreWithoutTheFlagWritesNothing() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try denyFlags()
        let entry = DictationStore.Entry(ts: 1, raw: "Birkenwald", text: "Birkenwald", status: "pending")
        let store = DictationStore(url: home.appendingPathComponent("device.jsonl"), excludedFromBackup: true)
        #expect(!store.append(entry))
        #expect(try names() == [])
        // Datei einer älteren Version ohne Kennung: Inhalt bleibt, nichts kommt dazu.
        let old = DictationStore.Entry(ts: 0, raw: "alt", text: "Alt", status: "pending")
        #expect(DictationStore(url: store.url).append(old))
        #expect(!store.append(entry))
        #expect(store.all() == [old])
    }

    @Test func trimmingWithoutTheFlagKeepsTheProtectedFile() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let store = DictationStore(url: home.appendingPathComponent("device.jsonl"), excludedFromBackup: true)
        let entry = DictationStore.Entry(ts: 1, raw: "eins", text: "Eins", status: "pending")
        #expect(store.append(entry))
        try denyFlags()
        for _ in 0..<(DictationStore.cap + 20) { #expect(store.append(entry)) }
        #expect(store.all().count == DictationStore.cap + 21, "ungekürzt, kein Text verloren")
        #expect(try names() == ["device.jsonl"])
        #expect(try excluded(store.url))
    }

    @Test func onlyDeviceRecordingsNeedTheFlag() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try denyFlags()
        let device = home.appendingPathComponent("device-recordings", isDirectory: true)
        #expect(throws: (any Error).self) { try RecordingStore.ensureDir(device, requireBackupExclusion: true) }
        #expect(throws: (any Error).self) { try RecordingSpool(directory: device, requireBackupExclusion: true) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: device.path) == [])
        // Ein normales Diktat geht auch ohne Kennung nicht verloren.
        let spool = try RecordingSpool(directory: home.appendingPathComponent("recordings", isDirectory: true))
        spool.append([1, 2, 3])
        #expect(spool.finish().complete)
    }
}
