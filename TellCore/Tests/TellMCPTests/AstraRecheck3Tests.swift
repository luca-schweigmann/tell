import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

/// Astra Re-Check #3: Übersicht, Migration und Sync-Löschen weichen nie auf einen alten Stand aus, wenn das maßgebliche
/// Journal oder die Aufgabenliste da, aber nicht lesbar ist. Echte Dateien und echtes verschlüsseltes Journal im Temp-Home.
@Suite("Astra Re-Check #3 · kein Ausweichen auf alte Stände", .serialized)
struct AstraRecheck3Tests {
    typealias H = Wave1MCPLifecycleTests

    @Test("loadAll: unlesbares .sealed lässt die ID ganz weg, recover überschreibt es nicht mit dem Privat-Vorgänger")
    func loadAllNeverFallsBackToLegacy() throws {
        let h = H.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        var m = H.meeting("ar3load1", finished: false)
        let legacy = try MeetingArchive.encoder.encode(m)   // alter Privat-Stand
        let toPoint = m.changeProfile(to: .point)
        #expect(toPoint)
        #expect(h.archive.save(m))
        try legacy.write(to: h.archive.legacyURL(m.id))
        let broken = Data("kaputt".utf8)
        try broken.write(to: h.archive.url(m.id))
        // reiner Klartext-Altbestand ohne .sealed wird weiterhin gelesen
        let old = H.meeting("ar3load2")
        try MeetingArchive.encoder.encode(old).write(to: h.archive.legacyURL(old.id))

        let all = h.archive.loadAll()
        #expect(all.meetings.map(\.id) == [old.id])
        #expect(all.unreadable == ["\(m.id).sealed"])
        #expect(h.archive.recover().isEmpty)
        #expect(try Data(contentsOf: h.archive.url(m.id)) == broken)
    }

    @Test("Migration veröffentlicht exklusiv: ein inzwischen entstandenes .sealed bleibt unberührt, keine Temp-Reste")
    func createSealedIsExclusive() throws {
        let h = H.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        var m = H.meeting("ar3migr1")
        let privat = m
        let toPoint = m.changeProfile(to: .point)
        #expect(toPoint)
        #expect(h.archive.save(m))
        let newer = try Data(contentsOf: h.archive.url(m.id))

        #expect(!h.archive.createSealed(privat))   // EEXIST
        #expect(try Data(contentsOf: h.archive.url(m.id)) == newer)
        #expect(h.archive.meeting(m.id)?.profile == .point)
        let n = H.meeting("ar3migr2")
        #expect(h.archive.createSealed(n) && !h.archive.createSealed(n))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: h.archive.dir.path).filter { $0.hasSuffix(".tmp") }
        #expect(leftovers.isEmpty)
    }

    @Test("Sync-Löschen: Aufgabenliste beim zweiten Lesen unlesbar ergibt .unverifiable, nichts gelöscht, Liste unberührt")
    func syncDeleteAbortsOnUnreadablePending() throws {
        let h = H.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        let m = H.meeting("ar3sync1")
        #expect(h.archive.save(m))
        try h.cleanup.recordSyncDeletes([m.id], exportFolder: nil)
        let garbage = Data("{kaputt".utf8)

        let (verdict, o) = h.cleanup.applySyncDelete(m.id, exportFolder: nil) { try? garbage.write(to: h.cleanup.pendingURL) }
        #expect(verdict == .unverifiable && o.failed.isEmpty && o.deferred == MeetingCleanup.Step.allCases)
        #expect(try Data(contentsOf: h.cleanup.pendingURL) == garbage)
        #expect(h.archive.meeting(m.id) != nil)
    }
}
