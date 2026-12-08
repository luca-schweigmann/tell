import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

@Suite("Wave 1 · Meetings: Absturz-Audio heilen, Löschen räumt den Export ab")
struct Wave1MeetingsTests {
    static func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tm-wave1-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("Abgebrochene „Mit Audio“-Spur (.wav.part unter audio/<profil>/<id>/{mic,system}) wird zur abspielbaren WAV")
    func meetingAudioOrphanHealed() throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let meeting = root.appendingPathComponent("audio/privat/abc123", isDirectory: true)
        let consent = ConsentRecord(mode: .consentAudio, givenAt: Date(), by: .chat)
        var sinks: [ConsentAudioSink] = []
        for track in ["mic", "system"] {
            let sink = try ConsentAudioSink(directory: meeting.appendingPathComponent(track, isDirectory: true), consent: consent)
            sink.append([Int16](repeating: 1000, count: 16_000), t: 0)
            sink.spool.flushNow()   // Stand wie nach einem Absturz: Daten auf der Platte, Kopf nie gesetzt, nie umbenannt
            sinks.append(sink)
        }
        // Spur läuft noch (Sperre gehalten): ein zweiter Start fasst sie nicht an
        for track in ["mic", "system"] {
            #expect(RecordingStore.recoverOrphans(in: meeting.appendingPathComponent(track, isDirectory: true)).isEmpty)
        }
        sinks.forEach { $0.spool.simulateCrash() }   // Prozessende gibt die Sperre frei
        var healed: [URL] = []
        for track in ["mic", "system"] {
            healed += RecordingStore.recoverOrphans(in: meeting.appendingPathComponent(track, isDirectory: true))
        }
        #expect(healed.count == 2)
        for wav in healed {
            #expect(wav.pathExtension == "wav" && !FileManager.default.fileExists(atPath: wav.path + ".part"))
            #expect(try WavReader.read16kMono(wav.path).count == 16_000)
        }
        _ = sinks
    }

    @Test("Export-Bundle eines gelöschten Meetings verschwindet (auch nach Titelwechsel), fremde Bundles bleiben")
    func removeExport() async throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let (m, s) = try await ExporterTests.prepared()
        try GranolaBundleExporter.export(m, summary: s, to: root)
        var other = m; other.id = "anderes"
        try GranolaBundleExporter.export(other, summary: s, to: root)
        #expect(try GranolaBundleExporter.removeExport(meetingID: m.id, from: root) == 1)
        let left = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(left.count == 1 && left[0].hasSuffix(" -- tm_anderes"))
        #expect(try GranolaBundleExporter.removeExport(meetingID: m.id, from: root.appendingPathComponent("sources/granola")) == 0)
    }

    @Test("Unlesbarer Export-Ordner und unlesbare agent-shares.json: Fehler statt „aufgeräumt“/„widerrufen“, Aufgabe bleibt")
    func unreadableExportAndSharesThrow() async throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let exports = root.appendingPathComponent("exports", isDirectory: true)
        let (m, s) = try await ExporterTests.prepared()
        try GranolaBundleExporter.export(m, summary: s, to: exports)
        let shares = AgentShareStore(url: root.appendingPathComponent("shares/agent-shares.json"))
        var shareable = m; shareable.profile = .privat
        guard case .success = shares.share(shareable) else { Issue.record("Freigabe nicht gesichert"); return }

        // nur ENOENT zählt als leer
        #expect(try GranolaBundleExporter.exportURLs(meetingID: m.id, in: root.appendingPathComponent("fehlt")).isEmpty)
        chmod(exports.path, 0o000)
        chmod(shares.url.path, 0o000)
        defer { chmod(exports.path, 0o700); chmod(shares.url.path, 0o600) }
        #expect(throws: (any Error).self) { try GranolaBundleExporter.exportURLs(meetingID: m.id, in: exports) }
        #expect(throws: (any Error).self) { try GranolaBundleExporter.removeExport(meetingID: m.id, from: exports) }
        #expect(!shares.revoke(m.id))   // unlesbar ist nicht „nie freigegeben“
        #expect(!shares.isShared(m.id)) // Abfragen bleiben fail-closed

        let data = root.appendingPathComponent("data", isDirectory: true)
        let cleanup = MeetingCleanup(archive: MeetingArchive(dir: data.appendingPathComponent("meetings", isDirectory: true), keys: InMemoryJournalKey()),
                                     database: MeetingDatabase(directory: data), shares: shares,
                                     audioRoot: data.appendingPathComponent("meetings/audio", isDirectory: true))
        let o = cleanup.delete(m.id, exportFolder: exports)
        #expect(!o.ok && o.failed == [.share, .export] && cleanup.pendingDeletes() == [m.id])

        chmod(exports.path, 0o700); chmod(shares.url.path, 0o600)
        if case .shared = shares.state(m.id) {} else { Issue.record("Freigabe hätte bis zum echten Widerruf bestehen müssen") }
        #expect(cleanup.retryPending()[m.id]?.ok == true && cleanup.pending().isEmpty)
        #expect(try GranolaBundleExporter.exportURLs(meetingID: m.id, in: exports).isEmpty)
        if case .revoked = shares.state(m.id) {} else { Issue.record("Freigabe nicht widerrufen") }
    }

    @Test("Umbenanntes Alt-JSON (B.json mit interner ID A) überschreibt nie unlesbares A.sealed und wird als unlesbar abgelehnt")
    func renamedLegacyJsonRejectedByIdMismatch() throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let archive = MeetingArchive(dir: dir, keys: InMemoryJournalKey())
        let sealedBytes = Data("korruptes-point-siegel".utf8)
        try sealedBytes.write(to: archive.url("meetingA"))
        // Offenes Privat-Meeting mit ID "meetingA", aber als "meetingB.json" abgelegt
        var legacy = Meeting(id: "meetingA", title: "Alt", startedAt: Date(), profile: .privat,
                             consent: ConsentRecord(mode: .consentAudio, givenAt: Date(), by: .chat),
                             owner: Attendee(name: "Luca"))
        legacy.endedAt = nil
        try MeetingArchive.encoder.encode(legacy).write(to: archive.legacyURL("meetingB"))

        let loaded = archive.loadAll()
        #expect(loaded.meetings.isEmpty)
        #expect(loaded.unreadable == ["meetingA.sealed", "meetingB.json"])
        #expect(archive.meeting("meetingA") == nil)
        #expect(archive.meeting("meetingB") == nil)
        #expect(throws: (any Error).self) { _ = try archive.authoritativeMeeting("meetingB") }
        #expect(archive.recover().isEmpty)
        #expect(try Data(contentsOf: archive.url("meetingA")) == sealedBytes)
    }
}
