import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

/// Astra Re-Check #2: Nacharbeit und Schutzprüfung bleiben fail-closed, wenn Aufgabenliste, Journal oder Audio-Ordner
/// da, aber nicht lesbar sind. Echte Dateien, echtes verschlüsseltes Journal, echte SQLite-Dateien im Temp-Home.
@Suite("Astra Re-Check #2 · Nacharbeit und Schutzprüfung fail-closed", .serialized)
struct AstraRecheck2CleanupTests {
    typealias H = Wave1MCPLifecycleTests

    @Test("Unlesbare .pending-cleanup.json: Spiegeln wird ausgesetzt, remember überschreibt sie nie")
    func unreadablePendingIsNeverEmpty() throws {
        let h = H.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        let m = H.meeting("ar2pend1")
        #expect(h.archive.save(m))
        let garbage = Data("{kaputt".utf8)
        try garbage.write(to: h.cleanup.pendingURL)

        #expect(throws: (any Error).self) { try h.cleanup.heldFromMirroring() }
        let o = h.cleanup.delete(m.id, exportFolder: nil)
        #expect(o.pendingNotSaved && !o.ok)
        #expect(try Data(contentsOf: h.cleanup.pendingURL) == garbage)
        #expect(throws: (any Error).self) { try h.cleanup.recordSyncDeletes([m.id], exportFolder: nil) }
        #expect(try Data(contentsOf: h.cleanup.pendingURL) == garbage)
    }

    @Test("Schutzbelege: unlesbarer POINT-Audio-Ordner und unlesbares .sealed mit Privat-Vorgänger ergeben .unverifiable")
    func guardUsesThrowingAccessAndNoLegacyFallback() throws {
        let h = H.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        // a) POINT-Audio-Ordner nicht prüfbar (EACCES), Journal Privat und lesbar
        let a = H.meeting("ar2guard1")
        #expect(h.archive.save(a))
        #expect(h.cleanup.syncDeleteGuard(a.id) == .proceed)
        let pointRoot = h.cleanup.audioRoot.appendingPathComponent(MeetingPrivacyProfile.point.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: pointRoot, withIntermediateDirectories: true)
        chmod(pointRoot.path, 0o000); defer { chmod(pointRoot.path, 0o700) }
        #expect(h.cleanup.syncDeleteGuard(a.id) == .unverifiable)
        chmod(pointRoot.path, 0o700)

        // b) verschlüsseltes Journal unlesbar, daneben ein alter Privat-Klartext: nie auf den Vorgänger ausweichen
        var b = H.meeting("ar2guard2")
        let legacy = try MeetingArchive.encoder.encode(b)
        let toPoint = b.changeProfile(to: .point)
        #expect(toPoint)
        #expect(h.archive.save(b))
        try legacy.write(to: h.archive.legacyURL(b.id))
        try Data("kaputt".utf8).write(to: h.archive.url(b.id))
        #expect(h.cleanup.syncDeleteGuard(b.id) == .unverifiable)
        let (verdict, o) = h.cleanup.applySyncDelete(b.id, exportFolder: nil)
        #expect(verdict == .unverifiable && o.deferred == MeetingCleanup.Step.allCases)
        #expect(FileManager.default.fileExists(atPath: h.archive.url(b.id).path))
    }

    @Test("migrateLegacy überschreibt nie ein vorhandenes neueres .sealed")
    func migrateLegacyKeepsNewerSealed() throws {
        let h = H.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        var m = H.meeting("ar2migr1")
        let legacy = try MeetingArchive.encoder.encode(m)   // alter Privat-Stand
        let toPoint = m.changeProfile(to: .point)
        #expect(toPoint)
        #expect(h.archive.save(m))
        try legacy.write(to: h.archive.legacyURL(m.id))
        #expect(h.archive.migrateLegacy() == 0)
        #expect(h.archive.meeting(m.id)?.profile == .point)

        // ohne verschlüsseltes Ziel wird weiterhin migriert
        let n = H.meeting("ar2migr2")
        try MeetingArchive.encoder.encode(n).write(to: h.archive.legacyURL(n.id))
        #expect(h.archive.migrateLegacy() == 1)
        #expect(FileManager.default.fileExists(atPath: h.archive.url(n.id).path))
        #expect(!FileManager.default.fileExists(atPath: h.archive.legacyURL(n.id).path))
    }

    @Test("Schutz-Retry mit unlesbarem Journal hakt den Journalschritt nicht ab")
    func protectRetryKeepsJournalStepOnReadError() throws {
        let h = H.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        var m = H.meeting("ar2prot1")
        #expect(h.archive.save(m))
        let toPoint = m.changeProfile(to: .point)
        #expect(toPoint)
        let blocker = h.archive.dir.appendingPathComponent(".\(m.id).tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: blocker.appendingPathComponent("x"), withIntermediateDirectories: true)
        #expect(h.cleanup.protect(m, audioReady: true).failed == [.journal])
        try FileManager.default.removeItem(at: blocker)

        try Data("kaputt".utf8).write(to: h.archive.url(m.id))
        #expect(h.cleanup.retryPending()[m.id]?.failed == [.journal])
        #expect(h.cleanup.pending().map(\.kind) == [.protect])
    }

    @Test("Sync-Löschen mit gescheitertem Teilschritt bleibt .syncDelete; der Retry prüft den Schutz erneut")
    func syncDeleteKeepsOriginAcrossRetries() throws {
        let h = H.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        let m = H.meeting("ar2sync1")
        #expect(h.archive.save(m))
        let exports = h.root.appendingPathComponent("exports", isDirectory: true)
        let bundle = exports.appendingPathComponent("Meeting -- tm_\(m.id)", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try h.cleanup.recordSyncDeletes([m.id], exportFolder: exports)

        chmod(exports.path, 0o000); defer { chmod(exports.path, 0o700) }
        let (first, o) = h.cleanup.applySyncDelete(m.id, exportFolder: exports)
        #expect(first == .proceed && o.failed == [.export])
        let left = h.cleanup.pending()
        #expect(left.map(\.kind) == [.syncDelete] && left.first?.steps == [.export])
        #expect(h.archive.meeting(m.id) == nil)
        chmod(exports.path, 0o700)

        // inzwischen lokal geschützt (POINT-Audio): der Retry prüft erneut und lässt das Bundle stehen
        let point = try #require(h.cleanup.audioDirectory(profile: .point, meetingID: m.id))
        try FileManager.default.createDirectory(at: point, withIntermediateDirectories: true)
        let relaunch = MeetingCleanup(archive: h.archive, database: h.database, shares: h.shares, audioRoot: h.cleanup.audioRoot)
        #expect(relaunch.retryPending()[m.id]?.ok == true && relaunch.pending().isEmpty)
        #expect(FileManager.default.fileExists(atPath: bundle.path) && FileManager.default.fileExists(atPath: point.path))
    }
}
