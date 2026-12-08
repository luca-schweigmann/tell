import Foundation
import Testing
@testable import TellCore

private func tempDir() -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wave1-\(UUID().uuidString)", isDirectory: true)
}

@Suite("Wave 1 · Kern: Löschen endgültig, Aufnahmen nie still verloren")
struct Wave1CoreTests {
    @Test("secure_delete ist an: gelöschter Text steht danach nicht mehr in der Datei")
    func secureDelete() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        for kind in [TellDatabase.Kind.standard, .protected] {
            let db = try TellDatabase.open(kind, in: dir)
            #expect(try db.int("PRAGMA secure_delete") == 1)
        }
        let db = try TellDatabase.open(.standard, in: dir)
        let secret = "Kontonummer DE89 3704 0044 0532 0130 00 von Frau Beispiel"
        try db.upsert(.init(id: "geheim", kind: "dictation", created: 1, updated: 1, body: secret))
        try db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        let bytes = { try Data(contentsOf: db.url) }
        #expect(try bytes().range(of: Data(secret.utf8)) != nil)
        try db.deleteItem("geheim")
        try db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        #expect(try bytes().range(of: Data(secret.utf8)) == nil)
    }

    @Test("Schreibfehler (ENOSPC) zählt nichts als geschrieben, schneidet halbe Bytes ab, nächster Takt holt nach")
    func spoolWriteErrorIsNotCounted() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let spool = try RecordingSpool(directory: dir)
        spool.writeChunk = { h, d in try h.write(contentsOf: d.prefix(3)); throw POSIXError(.ENOSPC) }
        spool.append([Int16](repeating: 7, count: 100))
        spool.flushNow()
        let size = { (try? FileManager.default.attributesOfItem(atPath: spool.partURL.path)[.size] as? Int) ?? -1 }
        #expect(spool.writtenSamples == 0 && spool.writeFailed && size() == 44)
        #expect(spool.sampleCount == 100)   // die Samples sind nicht verloren, nur noch nicht auf der Platte

        spool.writeChunk = { try $0.write(contentsOf: $1) }
        spool.append([Int16](repeating: 9, count: 50))
        spool.flushNow()
        #expect(spool.writtenSamples == 150 && !spool.writeFailed && size() == 44 + 300)
        let wav = try #require(spool.finalize())
        #expect(try Data(contentsOf: wav).count == 44 + 300)
    }

    @Test("Aufnahmen-Menü: alle nicht zugestellten ohne 5er-Grenze, „Erneut umwandeln“ nimmt die gescheiterte statt der zuletzt eingefügten")
    func recordingMenuList() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func rec(_ i: Int, done: Bool) -> RecordingStore.Recording {
            RecordingStore.Recording(url: URL(fileURLWithPath: "/tmp/rec-\(i)\(done ? ".done" : "").wav"),
                                     date: now.addingTimeInterval(-Double(i) * 60), seconds: 5, done: done)
        }
        // neueste zuerst: 3 eingefügte vor 8 gescheiterten, danach noch 4 eingefügte
        let recs = (0..<3).map { rec($0, done: true) } + (3..<11).map { rec($0, done: false) } + (11..<15).map { rec($0, done: true) }
        let menu = RecordingStore.menuList(recs)
        #expect(menu.filter { !$0.done }.count == 8 && menu.filter(\.done).count == 5)
        #expect(menu.prefix(8).allSatisfy { !$0.done })
        #expect(RecordingStore.retranscribeCandidate(recs)?.url.lastPathComponent == "rec-3.wav")
        #expect(RecordingStore.retranscribeCandidate((0..<2).map { rec($0, done: true) })?.done == true)
        #expect(RecordingStore.retranscribeCandidate([]) == nil)
    }
}


@Suite("Wave 1b · Spool bei dauerhaft voller Platte, Modell-Laden mit Frist und Generation")
struct Wave1bCoreTests {
    @Test("Platte bleibt voll: RAM-Puffer gedeckelt, Dauerfehler erkannt, finish() meldet unvollständig statt Erfolg")
    func persistentENOSPC() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wave1b-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let spool = try RecordingSpool(directory: dir)
        spool.pendingCap = 16_000   // 1 s statt 60 s
        // erste halbe Sekunde kommt noch auf die Platte
        spool.append([Int16](repeating: 3, count: 8_000))
        spool.flushNow()
        #expect(spool.writtenSamples == 8_000 && !spool.persistentlyFailing)

        spool.writeChunk = { _, _ in throw POSIXError(.ENOSPC) }
        for _ in 0..<10 {   // 10 s Sprechen gegen eine volle Platte
            spool.append([Int16](repeating: 5, count: 16_000))
            spool.flushNow()
            #expect(spool.pendingSamples <= 16_000)
        }
        #expect(spool.persistentlyFailing && spool.writeFailed && spool.droppedSamples >= 9 * 16_000)
        let f = spool.finish()
        #expect(!f.complete && f.lostSamples >= 10 * 16_000)
        let wav = try #require(f.url)   // gerettet ist, was steht (die halbe Sekunde), aber nie „vollständig“
        #expect(try WavReader.read16kMono(wav.path).count == 8_000)
        #expect(spool.finish() == f)   // idempotent

        let ok = try RecordingSpool(directory: dir)
        ok.append([Int16](repeating: 1, count: 16_000))
        let good = ok.finish()
        #expect(good.complete && good.lostSamples == 0)
    }

    @Test("WAV-Kopf lässt sich beim Abschließen nicht schreiben: finish() meldet unvollständig, `.part` bleibt unberührt")
    func headerWriteFailureKeepsPart() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wave1b-hdr-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let spool = try RecordingSpool(directory: dir)
        spool.append([Int16](repeating: 7, count: 16_000))
        spool.writeHeader = { _, _ in throw POSIXError(.EIO) }
        let f = spool.finish()
        #expect(!f.complete && f.url == nil && f.lostSamples == 0)
        let wav = spool.partURL.deletingPathExtension()
        #expect(FileManager.default.fileExists(atPath: spool.partURL.path) && !FileManager.default.fileExists(atPath: wav.path))
        // Audio steht vollständig in der `.part`; der Start-Rettungspfad stellt sie danach korrekt fertig
        let size = try #require(try FileManager.default.attributesOfItem(atPath: spool.partURL.path)[.size] as? Int)
        #expect(size == 44 + 32_000)
        #expect(RecordingStore.recoverOrphans(in: dir).map(\.lastPathComponent) == [wav.lastPathComponent])
        #expect(try WavReader.read16kMono(wav.path).count == 16_000)
        #expect(throws: (any Error).self) { try RecordingStore.sealPart(dir.appendingPathComponent("fehlt.wav.part")) }
    }

    /// wie `AsrModels.loadLocal`: blockiert den Thread synchron (kein `await`)
    static func blockSynchronously(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var calls = 0
        func next() -> Int { lock.withLock { calls += 1; return calls } }
    }

    @Test("Ladetor: synchron blockierendes Laden läuft in die Frist, zweiter Aufruf startet keinen zweiten Lauf")
    func blockingLoadTimesOutWithoutSecondLoad() async throws {
        let gate = ModelLoadGate<Int>()
        let box = Box()
        let started = Date()
        await #expect(throws: ModelLoadGate<Int>.Failure.timedOut) {
            _ = try await gate.load(timeout: 0.2) { let n = box.next(); Self.blockSynchronously(1.0); return n }
        }
        #expect(Date().timeIntervalSince(started) < 0.8)   // Frist griff, obwohl die Arbeit synchron blockierte
        // zweiter Versuch übernimmt den laufenden Lauf (kein zweites CoreML-Laden, kein Wedge)
        let v = try await gate.load(timeout: 3) { box.next() + 100 }
        #expect(v == 1 && box.calls == 1)
        let (started1, peak1, value1) = (await gate.started, await gate.peakConcurrent, await gate.value)
        #expect(started1 == 1 && peak1 == 1 && value1 == 1)
    }

    @Test("Ladetor: ein veralteter Lauf überschreibt nie ein neueres Ergebnis, Läufe nie parallel")
    func staleGenerationNeverWins() async throws {
        let gate = ModelLoadGate<String>()
        await #expect(throws: ModelLoadGate<String>.Failure.timedOut) {
            _ = try await gate.load(timeout: 0.05) { try await Task.sleep(nanoseconds: 400_000_000); return "alt" }
        }
        await gate.invalidate()
        let fresh = try await gate.load(timeout: 3) { "neu" }
        #expect(fresh == "neu")
        try await Task.sleep(nanoseconds: 300_000_000)   // alter Lauf ist inzwischen fertig
        let (value2, peak2, started2) = (await gate.value, await gate.peakConcurrent, await gate.started)
        #expect(value2 == "neu" && peak2 == 1 && started2 == 2)
        // Fehler: nächster Aufruf lädt neu, nichts bleibt hängen
        let failing = ModelLoadGate<Int>()
        struct Boom: Error {}
        await #expect(throws: Boom.self) { _ = try await failing.load(timeout: 1) { throw Boom() } }
        #expect(try await failing.load(timeout: 1) { 7 } == 7)
    }
}
