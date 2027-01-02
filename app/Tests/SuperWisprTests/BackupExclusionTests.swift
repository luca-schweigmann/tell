import TellCore
import TellMCP
import XCTest
@testable import SuperWispr

final class BackupExclusionTests: XCTestCase {
    private func excluded(_ url: URL) throws -> Bool {
        try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    }

    func testAudioKeysAndDeviceOnlyTextStayOnThisMacWhileTheHistoryIsBackedUp() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func file(_ path: String) throws -> URL {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
            return url
        }
        let device = try ["data/device-history.db", "data/device-history.db-wal", "data/device-history.db-shm",
                          "data/device-dictations.jsonl", "sync/sync.key", "logs/latency.jsonl"].map(file)
        let audio = try ["data/recordings/a.wav", "data/device-recordings/b.wav", "data/meetings/c.sealed"].map(file)
            .map { $0.deletingLastPathComponent() }
        let kept = try ["data/history.db", "data/dictations.jsonl", "sync/sharing.json"].map(file)

        LocalFiles.keepOutOfBackup(home: home, latencyLog: device[5])

        for url in device + audio { XCTAssertTrue(try excluded(url), url.lastPathComponent) }
        // Kein Diktat geht verloren: der normale Verlauf und die Datenschutz-Sperren überstehen eine Wiederherstellung.
        for url in kept + [home.appendingPathComponent("data"), home.appendingPathComponent("sync")] {
            XCTAssertFalse(try excluded(url), url.lastPathComponent)
        }
    }

    /// Ein Datei-Import löst kein `keepOutOfBackup` aus: Ton und Text müssen die Kennung schon beim Anlegen bekommen.
    func testFirstDeviceOnlyFileImportIsNeverBackedUp() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let before = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", home.path, 1)
        defer {
            if let before { setenv("SUPERWISPR_HOME", before, 1) } else { unsetenv("SUPERWISPR_HOME") }
            try? FileManager.default.removeItem(at: home)
        }
        XCTAssertEqual(DeviceHistory.directory.path, home.appendingPathComponent("data/device-recordings").path)
        try AgentPrivacyStore().update { $0.deviceOnly = true }
        let source = home.appendingPathComponent("import.wav")
        try WavWriter.write(samples: Array(repeating: 321, count: 1600), to: source)

        let result = try await FileTranscription.run(source, profile: nil, languages: LanguageSelection(),
                                                     recognize: { _, _, _ in LocalSTT.Output(text: "Test", ms: 1) })

        XCTAssertLessThan(result.id, 0)
        XCTAssertTrue(DeviceHistory.protected(result.audio))
        XCTAssertTrue(try excluded(DeviceHistory.directory))
        let database = home.appendingPathComponent("data/device-history.db")
        XCTAssertTrue(try excluded(database))
        // Der Verlauf im Fenster hält die Datenbank offen, dann liegt neuer Text im WAL.
        let reader = DeviceHistory.history
        XCTAssertEqual(reader.search().map(\.text), ["Test"])
        for suffix in ["-wal", "-shm"] { XCTAssertTrue(try excluded(URL(fileURLWithPath: database.path + suffix)), suffix) }
    }

    // MARK: Kennung lässt sich nicht setzen

    /// Geräteschutz an, aber neue Dateien in `data` erben das Verbot, Kennungen zu schreiben (echter Kernel-Fehler).
    private func deviceOnlyHomeWithoutFlags() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let before = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", home.path, 1)
        addTeardownBlock {
            if let before { setenv("SUPERWISPR_HOME", before, 1) } else { unsetenv("SUPERWISPR_HOME") }
            try? FileManager.default.removeItem(at: home)
        }
        try AgentPrivacyStore().update { $0.deviceOnly = true }
        let data = home.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let chmod = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments:
            ["+a", "everyone deny writeextattr,file_inherit,directory_inherit", data.path])
        chmod.waitUntilExit()
        XCTAssertEqual(chmod.terminationStatus, 0)
        return home
    }

    private func deviceFiles(_ home: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: home.appendingPathComponent("data").path)
            .filter { $0.hasPrefix("device-") && $0 != "device-recordings" }
    }

    func testFileImportWithoutTheFlagWritesNothingAndHandsTheTextBack() async throws {
        let home = try deviceOnlyHomeWithoutFlags()
        let source = home.appendingPathComponent("import.wav")
        try WavWriter.write(samples: Array(repeating: 321, count: 1600), to: source)
        let recognize: FileTranscription.Recognize = { _, _, _ in LocalSTT.Output(text: "Birkenwald", ms: 1) }
        // Ordner gesperrt, dann nur die Datenbank: Auch der schon geschützte Ton bleibt nicht ohne Text zurück.
        for folderExcluded in [false, true] {
            if folderExcluded {
                try FileManager.default.removeItem(at: DeviceHistory.directory)
                let outside = home.appendingPathComponent("device-recordings", isDirectory: true)
                try RecordingStore.ensureDir(outside, requireBackupExclusion: true)
                try FileManager.default.moveItem(at: outside, to: DeviceHistory.directory)
            }
            do {
                _ = try await FileTranscription.run(source, profile: nil, languages: LanguageSelection(), recognize: recognize)
                XCTFail("ohne Kennung gespeichert")
            } catch FileTranscription.Failure.history(let text) {
                XCTAssertEqual(text, "Birkenwald")
            }
            XCTAssertEqual(try deviceFiles(home), [], "Ordner mit Kennung: \(folderExcluded)")
        }
    }

    @MainActor
    func testUnsavedImportTextStaysReachableInHistoryAndCommandLine() async throws {
        let home = try deviceOnlyHomeWithoutFlags()
        let name = "test.backup.\(UUID().uuidString)"
        nonisolated(unsafe) let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }

        let buffer = RescueBuffer()
        let state = AppState(settings: Settings(defaults: suite))
        state.bindRescue(buffer)
        state.onRescueUnsaved("Birkenwald")
        XCTAssertEqual(state.rescueItem?.text, "Birkenwald")
        XCTAssertEqual(state.rescueItem?.reason, .saveFailed)

        let source = home.appendingPathComponent("import.wav")
        try WavWriter.write(samples: Array(repeating: 321, count: 1600), to: source)
        let cap = CLIContracts.Capture()
        let env = CLIContracts.makeEnv(suite: suite, suiteName: name, home: home, root: home, cap: cap)
        for flags in [[], ["--json"]] {
            cap.out.removeAll()
            let code = await TellCLI.transcribe(["transcribe", source.path] + flags, env: env) { _, _, _ in
                LocalSTT.Output(text: "Birkenwald", ms: 1)
            }
            XCTAssertEqual(code, 1)
            XCTAssertTrue(cap.out.joined().contains("Birkenwald"), "\(flags)")
        }
        await LocalSTT.shared.configure(engine: { .parakeet })
        XCTAssertEqual(try deviceFiles(home), [])
    }

    @MainActor
    func testDictationWithoutTheFlagIsRescuedInsteadOfStored() async throws {
        let home = try deviceOnlyHomeWithoutFlags()
        let rig = PipelineContracts.Rig()
        var pipeline = rig.pipeline(local: PipelineContracts.text("Birkenwald"))
        pipeline.store = DeviceHistory.backup
        pipeline.history = DeviceHistory.history
        var rescued: [String] = []
        pipeline.rescue = { text, _, _ in rescued.append(text) }

        let outcome = await pipeline.run(samples: [Int16](repeating: 0, count: 16_000), rig.req(raw: true))

        XCTAssertEqual(outcome.kind, .rescued(.saveFailed))
        XCTAssertEqual(rescued, ["Birkenwald"])
        XCTAssertFalse(outcome.canMarkRecordingDone)
        XCTAssertTrue(rig.audioKept)
        XCTAssertEqual(try deviceFiles(home), [])
    }

    func testRecordingsReachTheDeviceFolderOnlyWithTheFlag() throws {
        let home = try deviceOnlyHomeWithoutFlags()
        XCTAssertThrowsError(try DeviceHistory.spool(in: DeviceHistory.directory))
        let spool = try DeviceHistory.spool(in: RecordingStore.dir)
        spool.append([1, 2, 3])
        let recording = try XCTUnwrap(spool.finish().url)

        XCTAssertEqual(AppController.protectRecordingIfNeeded(recording, deviceOnly: true), recording)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.path))
        XCTAssertEqual(try deviceFiles(home), [])
    }
}
