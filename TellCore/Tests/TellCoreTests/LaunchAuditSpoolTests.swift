import Foundation
import Testing
@testable import TellCore

private func tempDir() -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("launch-audit-\(UUID().uuidString)", isDirectory: true)
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

@Suite("Launch-Audit · Aufnahme-Spool unverlierbar")
struct LaunchAuditSpoolTests {
    @Test("Spool-Namen: 12 Hex-Zeichen, exklusiv angelegt, 50 Spools in derselben Sekunde kollidieren nie")
    func uniqueExclusiveNames() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let spools = try (0..<50).map { _ in try RecordingSpool(directory: dir, date: date) }
        let names = Set(spools.map(\.partURL.lastPathComponent))
        #expect(names.count == 50)
        #expect(names.allSatisfy { $0.range(of: #"^rec-\d{8}-\d{6}-[0-9a-f]{12}\.wav\.part$"#, options: .regularExpression) != nil })
        spools.forEach { $0.discard() }
    }

    @Test("Laufende Aufnahme hält eine Sperre: ein zweiter Start versiegelt oder löscht sie nie, nach Absturz wird gerettet")
    func activeSpoolSurvivesSecondLaunch() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let live = try RecordingSpool(directory: dir)
        live.append([Int16](repeating: 4, count: 16_000))
        live.flushNow()
        let empty = try RecordingSpool(directory: dir)   // erst der Kopf steht, Aufnahme läuft aber
        #expect(RecordingStore.recoverOrphans(in: dir).isEmpty)
        #expect(exists(live.partURL) && exists(empty.partURL))

        live.simulateCrash()   // Prozessende gibt die Sperre frei
        let rescued = RecordingStore.recoverOrphans(in: dir)
        #expect(rescued.count == 1)
        #expect(try WavReader.read16kMono(try #require(rescued.first).path).count == 16_000)
        #expect(exists(empty.partURL))   // läuft weiter, bleibt unberührt
        let done = empty.finish()
        #expect(done.url != nil && done.lostSamples == 0)
    }

    @Test("Verwaiste, nachweislich leere Teildatei (nur Kopf) wird gelöscht")
    func emptyOrphanIsRemoved() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let spool = try RecordingSpool(directory: dir)
        spool.simulateCrash()
        #expect(RecordingStore.recoverOrphans(in: dir).isEmpty && !exists(spool.partURL))
    }

    @Test("Abschließen überschreibt nie eine vorhandene WAV: die neue Datei bekommt -2, beide bleiben")
    func sealNeverOverwrites() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try RecordingStore.ensureDir(dir)
        let part = dir.appendingPathComponent("rec-20261206-120000-abcdef123456.wav.part")
        let existing = part.deletingPathExtension()
        _ = try WavWriter.write(samples: [Int16](repeating: 2, count: 1_600), to: part)
        try Data([1, 2, 3]).write(to: existing)
        let sealed = try #require(RecordingStore.finalizePart(part))
        #expect(sealed.lastPathComponent == "rec-20261206-120000-abcdef123456-2.wav")
        #expect(try Data(contentsOf: existing) == Data([1, 2, 3]))
        #expect(try WavReader.read16kMono(sealed.path).count == 1_600)
        #expect(!exists(part))
    }

    @Test("Übergroße Teildatei (über 4 GiB, RIFF-Grenze) lässt den Start nicht abstürzen, sie bleibt als .part liegen")
    func oversizedPartDoesNotTrap() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try RecordingStore.ensureDir(dir)
        let part = dir.appendingPathComponent("rec-big.wav.part")
        #expect(FileManager.default.createFile(atPath: part.path, contents: WavWriter.data(samples: [])))
        let h = try FileHandle(forWritingTo: part)
        try h.truncate(atOffset: UInt64(UInt32.max) + 1_024)   // dünn besetzt: belegt keinen Platz
        try h.close()
        #expect(RecordingStore.finalizePart(part) == nil)
        #expect(RecordingStore.recoverOrphans(in: dir).isEmpty)
        #expect(exists(part) && !exists(part.deletingPathExtension()))
    }
}
