import Foundation
import Testing
@testable import TellCore
@testable import TellMCP
@testable import TellMeetings

/// E2E über die echte JSON-RPC-Zeilenschnittstelle von `tell-mcp`, echtes verschlüsseltes Journal, echte SQLite-Dateien
/// (`tell.db`, `tell-protected.db`, `history.db`) in einem Temp-`SUPERWISPR_HOME`: Ein freigegebenes Standard-Meeting ist
/// sichtbar; nach Löschen oder Privat → POINT (fertig und live) liefert der Server sofort nichts mehr, und der gelöschte
/// Text steht in keiner Datenbankdatei mehr (auch nicht in WAL oder Volltext-Index).
@Suite("Wave 1b · tell-mcp E2E: Löschen und Privat → POINT", .serialized)
struct Wave1MCPLifecycleTests {
    static let phrase = "Zebrastreifen Geheimprojekt Quarzuhr"
    static let token = "0zebraquarz4711"

    struct Home {
        let root: URL
        let data: URL
        let archive: MeetingArchive
        let database: MeetingDatabase
        let shares: AgentShareStore
        let cleanup: MeetingCleanup
        let server: MCPServer
    }

    static func home() -> Home {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-mcp-e2e-\(UUID().uuidString)", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        let archive = MeetingArchive(dir: data.appendingPathComponent("meetings", isDirectory: true), keys: InMemoryJournalKey())
        let database = MeetingDatabase(directory: data)
        let shares = AgentShareStore(url: root.appendingPathComponent("shares/agent-shares.json"))
        let cleanup = MeetingCleanup(archive: archive, database: database, shares: shares,
                                     audioRoot: data.appendingPathComponent("meetings/audio", isDirectory: true))
        // wie `MCPLauncher.makeConfig`: Journal bei jedem Aufruf frisch von der Platte
        let server = MCPServer(config: .init(meetings: { archive.load() }, glossary: { LocalGlossaryData() }, shares: shares,
                                             enricher: ExtractiveEnricher()))
        return Home(root: root, data: data, archive: archive, database: database, shares: shares, cleanup: cleanup, server: server)
    }

    static func meeting(_ id: String, finished: Bool = true) -> Meeting {
        var m = SyntheticMeeting.make(profile: .privat)
        m.id = id
        m.title = "Standard-Meeting \(id)"
        m.endedAt = finished ? m.startedAt.addingTimeInterval(120) : nil
        m.segments[0].text = "\(phrase) \(token) bleibt unter uns."
        return m
    }

    static func listed(_ s: MCPServer) async throws -> Int {
        try await MCPServerTests.call(s, "tell_list_meetings")["total"] as? Int ?? -1
    }

    static func hits(_ s: MCPServer) async throws -> Int {
        try await MCPServerTests.call(s, "tell_search_meetings", ["query": "Quarzuhr"])["count"] as? Int ?? -1
    }

    /// Datei samt `-wal`/`-shm` (roh gelesen, ohne SQLite) enthält die Bytes?
    static func onDisk(_ db: URL, _ text: String) -> Bool {
        ["", "-wal", "-shm", "-journal"].contains { suffix in
            (try? Data(contentsOf: URL(fileURLWithPath: db.path + suffix)))?.range(of: Data(text.utf8)) != nil
        }
    }

    @Test("Löschen: tell-mcp sieht sofort nichts mehr, Text ist in tell.db (inkl. WAL/FTS) und history.db genullt")
    func deleteEndToEnd() async throws {
        let h = Self.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        let m = Self.meeting("e2edel01")
        #expect(h.archive.save(m))
        #expect(try h.database.save(m))
        if case .failure = h.shares.share(m) { Issue.record("Freigabe ging nicht") }
        let tellDB = h.data.appendingPathComponent(TellDatabase.standardFileName)
        let (listedBefore, hitsBefore) = (try await Self.listed(h.server), try await Self.hits(h.server))
        #expect(listedBefore == 1 && hitsBefore == 1)
        #expect(Self.onDisk(tellDB, Self.phrase))

        // Diktat mit demselben Geheimnis im Verlauf
        let history = DictationHistory(url: h.data.appendingPathComponent("history.db"))
        let row = try #require(history.record(app: "x", mode: "default", raw: Self.phrase, text: "\(Self.phrase) \(Self.token)",
                                              sttMs: 1, polishMs: 1))
        #expect(Self.onDisk(history.url, Self.phrase))

        let o = h.cleanup.delete(m.id, exportFolder: nil)
        #expect(o.ok && o.standardChanged && o.failed.isEmpty)
        let (listedAfter, hitsAfter) = (try await Self.listed(h.server), try await Self.hits(h.server))
        #expect(listedAfter == 0 && hitsAfter == 0)
        #expect(try h.database.meeting(m.id) == nil && h.archive.meeting(m.id) == nil)
        #expect(!Self.onDisk(tellDB, Self.phrase) && !Self.onDisk(tellDB, Self.token))
        #expect(h.cleanup.pending().isEmpty)

        #expect(history.delete(id: row) && history.row(id: row) == nil)
        #expect(!Self.onDisk(history.url, Self.phrase) && !Self.onDisk(history.url, Self.token))
    }

    @Test("Privat → POINT nach dem Meeting: tell-mcp sofort 0, tell.db-Kopie genullt, Fassung in tell-protected.db, Audio zusammengeführt")
    func escalateFinished() async throws {
        let h = Self.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        var m = Self.meeting("e2eesc01")
        #expect(h.archive.save(m))
        #expect(try h.database.save(m))
        _ = h.shares.share(m)
        // Audio unter Privat, im POINT-Ordner liegt schon eine Datei gleichen Namens (nie überschreiben)
        let privat = try #require(h.cleanup.audioDirectory(profile: .privat, meetingID: m.id))
        let point = try #require(h.cleanup.audioDirectory(profile: .point, meetingID: m.id))
        for (dir, byte) in [(privat, UInt8(1)), (point, UInt8(2))] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("mic"), withIntermediateDirectories: true)
            try Data([byte]).write(to: dir.appendingPathComponent("mic/rec-a.wav"))
        }
        #expect(try await Self.listed(h.server) == 1)

        let stricter = m.changeProfile(to: .point)
        #expect(stricter)
        let o = h.cleanup.protect(m, audioReady: true)
        #expect(o.ok && o.deferred.isEmpty && o.standardChanged)
        let (listedAfter, hitsAfter) = (try await Self.listed(h.server), try await Self.hits(h.server))
        #expect(listedAfter == 0 && hitsAfter == 0)
        #expect(h.archive.meeting(m.id)?.profile == .point)
        #expect(try !h.database.hasStandardCopy(m.id))
        let protected = try TellDatabase.open(.protected, in: h.data)
        #expect(try protected.meeting(m.id)?.profile == "point")
        let tellDB = h.data.appendingPathComponent(TellDatabase.standardFileName)
        #expect(!Self.onDisk(tellDB, Self.phrase) && !Self.onDisk(tellDB, Self.token))
        let files = try FileManager.default.contentsOfDirectory(atPath: point.appendingPathComponent("mic").path).sorted()
        #expect(files == ["rec-a-2.wav", "rec-a.wav"] && !FileManager.default.fileExists(atPath: privat.path))
        #expect(try Data(contentsOf: point.appendingPathComponent("mic/rec-a.wav")) == Data([2]))
        if case .revoked = h.shares.state(m.id) {} else { Issue.record("Freigabe nicht widerrufen") }
    }

    @Test("Privat → POINT live: sofort 0 in tell-mcp, Audio wartet als dauerhafte Aufgabe bis zum Stopp")
    func escalateLive() async throws {
        let h = Self.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        var m = Self.meeting("e2elive1", finished: false)
        #expect(h.archive.save(m))
        _ = h.shares.share(m)
        let privat = try #require(h.cleanup.audioDirectory(profile: .privat, meetingID: m.id))
        try FileManager.default.createDirectory(at: privat.appendingPathComponent("mic"), withIntermediateDirectories: true)
        try Data([7]).write(to: privat.appendingPathComponent("mic/rec-live.wav.part"))
        #expect(try await Self.listed(h.server) == 1)

        let stricter = m.changeProfile(to: .point)
        #expect(stricter)
        let o = h.cleanup.protect(m, audioReady: false)
        #expect(o.ok && o.deferred == [.audio])
        let (listedAfter, hitsAfter) = (try await Self.listed(h.server), try await Self.hits(h.server))
        #expect(listedAfter == 0 && hitsAfter == 0)
        #expect(h.cleanup.pending().map(\.kind) == [.protect] && FileManager.default.fileExists(atPath: privat.path))

        // Stopp: Dateien sind zu, Audio zieht um, Aufgabe erledigt (auch über einen Neustart, die Aufgabe liegt auf der Platte)
        let again = MeetingCleanup(archive: h.archive, database: h.database, shares: h.shares, audioRoot: h.cleanup.audioRoot)
        let r = try #require(again.retryPending(only: m.id)[m.id])
        #expect(r.ok && again.pending().isEmpty && !FileManager.default.fileExists(atPath: privat.path))
        let moved = try #require(again.audioDirectory(profile: .point, meetingID: m.id)).appendingPathComponent("mic/rec-live.wav.part")
        #expect(FileManager.default.fileExists(atPath: moved.path))
    }

    @Test("Teilschritt scheitert (Audio-Ordner gesperrt, Freigabe nicht schreibbar): kein falsches „gelöscht“, Aufgabe überlebt, Neustart holt nach")
    func durableRetry() async throws {
        let h = Self.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        let m = Self.meeting("e2eretry")
        #expect(h.archive.save(m))
        #expect(try h.database.save(m))
        _ = h.shares.share(m)
        let audio = try #require(h.cleanup.audioDirectory(profile: .privat, meetingID: m.id))
        try FileManager.default.createDirectory(at: audio.appendingPathComponent("mic"), withIntermediateDirectories: true)
        try Data([1]).write(to: audio.appendingPathComponent("mic/rec.wav"))
        let profileDir = audio.deletingLastPathComponent()
        chmod(profileDir.path, 0o500)   // Meeting-Ordner lässt sich nicht entfernen
        defer { chmod(profileDir.path, 0o700) }

        let o = h.cleanup.delete(m.id, exportFolder: nil)
        #expect(!o.ok && o.failed == [.audio])
        #expect(h.cleanup.pendingDeletes() == [m.id])
        #expect(try await Self.listed(h.server) == 0)   // Freigabe ist trotzdem weg, das Journal auch
        #expect(h.cleanup.retryPending()[m.id]?.ok == false)

        chmod(profileDir.path, 0o700)
        let fresh = MeetingCleanup(archive: h.archive, database: h.database, shares: h.shares, audioRoot: h.cleanup.audioRoot)
        #expect(fresh.retryPending()[m.id]?.ok == true)
        #expect(fresh.pending().isEmpty && !FileManager.default.fileExists(atPath: audio.path))

        // Widerruf nicht schreibbar: Löschen meldet das, statt still Erfolg
        let n = Self.meeting("e2eshare")
        #expect(h.archive.save(n))
        _ = h.shares.share(n)
        let sharesDir = h.shares.url.deletingLastPathComponent()
        chmod(sharesDir.path, 0o500)
        let blocked = h.cleanup.delete(n.id, exportFolder: nil)
        chmod(sharesDir.path, 0o700)
        #expect(blocked.failed.contains(.share) && h.cleanup.pendingDeletes().contains(n.id))
        #expect(h.cleanup.retryPending()[n.id]?.ok == true)
        if case .shared = h.shares.state(n.id) { Issue.record("Freigabe noch aktiv") }
    }

    @Test("Sync-Löschen ist vor dem Commit gemerkt: Absturz vor der Nacharbeit, Neustart löscht statt das Journal zurückzuspiegeln")
    func syncDeleteSurvivesCrash() async throws {
        let h = Self.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        let m = Self.meeting("e2esync1")
        #expect(h.archive.save(m))
        #expect(try h.database.save(m))
        _ = h.shares.share(m)

        // Sync-Transaktion: erst die Aufgabe, dann verliert `tell.db` die Zeile; danach „Absturz“ (keine Nacharbeit)
        try h.cleanup.recordSyncDeletes([m.id], exportFolder: nil)
        #expect(try h.database.removeStandardCopy(m.id))
        #expect(try h.cleanup.heldFromMirroring() == [m.id])

        // Neustart: die Nacharbeit läuft vor dem Spiegeln, das Journal ist weg und kann nichts zurückschreiben
        let relaunch = MeetingCleanup(archive: h.archive, database: h.database, shares: h.shares, audioRoot: h.cleanup.audioRoot)
        #expect(relaunch.retryPending()[m.id]?.ok == true)
        let stillStandard = try h.database.hasStandardCopy(m.id)
        #expect(h.archive.meeting(m.id) == nil && relaunch.pending().isEmpty && !stillStandard)
        #expect(try await Self.listed(h.server) == 0)

        // Transaktion rollte zurück (Zeile noch da): die gemerkte Aufgabe ist überholt und löscht nichts
        let n = Self.meeting("e2esync2")
        #expect(h.archive.save(n))
        #expect(try h.database.save(n))
        try h.cleanup.recordSyncDeletes([n.id], exportFolder: nil)
        #expect(h.cleanup.syncDeleteGuard(n.id) == .stale)
        _ = relaunch.retryPending()
        let kept = try h.database.hasStandardCopy(n.id)
        #expect(h.archive.meeting(n.id) != nil && relaunch.pending().isEmpty && kept)
    }

    @Test("Unlesbares POINT-Journal + Sync-Löschen: tell-protected.db und Audio bleiben; nicht prüfbar wird aufgeschoben")
    func syncDeleteNeverTouchesUnreadableProtected() throws {
        let h = Self.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        var m = Self.meeting("e2eprot1")
        let toPoint = m.changeProfile(to: .point)
        #expect(toPoint)
        #expect(h.archive.save(m))
        #expect(try !h.database.save(m))   // nur tell-protected.db
        let audio = try #require(h.cleanup.audioDirectory(profile: .point, meetingID: m.id))
        try FileManager.default.createDirectory(at: audio.appendingPathComponent("mic"), withIntermediateDirectories: true)
        try Data([5]).write(to: audio.appendingPathComponent("mic/rec.wav"))
        try Data("kaputt".utf8).write(to: h.archive.url(m.id))   // Journal unlesbar
        #expect(h.archive.meeting(m.id) == nil)

        try h.cleanup.recordSyncDeletes([m.id], exportFolder: nil)
        let (verdict, o) = h.cleanup.applySyncDelete(m.id, exportFolder: nil)
        #expect(verdict == .protected && o.ok && h.cleanup.pending().isEmpty)
        #expect(try h.database.hasProtectedCopy(m.id))
        #expect(FileManager.default.fileExists(atPath: audio.path) && FileManager.default.fileExists(atPath: h.archive.url(m.id).path))

        // ohne geschützte Zeile und Audio, Journal unlesbar: Schutz nicht prüfbar → nichts löschen, Aufgabe bleibt
        let u = Self.meeting("e2eprot2")
        #expect(h.archive.save(u))
        try Data("kaputt".utf8).write(to: h.archive.url(u.id))
        let (later, deferred) = h.cleanup.applySyncDelete(u.id, exportFolder: nil)
        #expect(later == .unverifiable && deferred.failed.isEmpty && deferred.deferred == MeetingCleanup.Step.allCases)
        #expect(FileManager.default.fileExists(atPath: h.archive.url(u.id).path))
        #expect(try h.cleanup.pending().map(\.kind) == [.syncDelete] && h.cleanup.heldFromMirroring() == [u.id])
        // offenes Schützen zählt ebenfalls als geschützt
        let p = Self.meeting("e2eprot3")
        #expect(h.archive.save(p))
        var q = p
        let toKunde = q.changeProfile(to: .kunde)
        #expect(toKunde)
        let blocker = h.archive.dir.appendingPathComponent(".\(p.id).tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: blocker.appendingPathComponent("x"), withIntermediateDirectories: true)
        #expect(h.cleanup.protect(q, audioReady: true).failed == [.journal])
        #expect(h.cleanup.syncDeleteGuard(p.id) == .protected)
    }

    @Test("Offenes POINT-Schützen mit gescheitertem Journal: Startschleife spiegelt das alte Privat-Journal nicht zurück nach tell.db")
    func pendingProtectionHeldFromMirroring() throws {
        let h = Self.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        let old = Self.meeting("e2eheld1")
        #expect(h.archive.save(old))
        #expect(try h.database.save(old))
        var m = old
        let escalated = m.changeProfile(to: .point)
        #expect(escalated)
        // Journal lässt sich nicht neu schreiben (Platz der Temp-Datei belegt): bleibt Privat
        let blocker = h.archive.dir.appendingPathComponent(".\(m.id).tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: blocker.appendingPathComponent("x"), withIntermediateDirectories: true)
        let o = h.cleanup.protect(m, audioReady: true)
        #expect(o.failed == [.journal] && h.archive.meeting(m.id)?.profile == .privat)
        let (std0, prot0) = (try h.database.hasStandardCopy(m.id), try h.database.hasProtectedCopy(m.id))
        #expect(!std0 && prot0)

        // Start: Nacharbeit scheitert erneut, die Spiegel-Schleife lässt das Meeting aus
        let relaunch = MeetingCleanup(archive: h.archive, database: h.database, shares: h.shares, audioRoot: h.cleanup.audioRoot)
        #expect(relaunch.retryPending()[m.id]?.failed == [.journal])
        let held = try relaunch.heldFromMirroring()
        for j in h.archive.load() where j.endedAt != nil && !held.contains(j.id) { _ = try h.database.save(j) }
        let (std1, prot1) = (try h.database.hasStandardCopy(m.id), try h.database.hasProtectedCopy(m.id))
        #expect(held.contains(m.id) && !std1 && prot1)

        try FileManager.default.removeItem(at: blocker)
        #expect(try relaunch.retryPending()[m.id]?.ok == true && relaunch.heldFromMirroring().isEmpty)
        let std2 = try h.database.hasStandardCopy(m.id)
        #expect(h.archive.meeting(m.id)?.profile == .point && !std2)
    }

    @Test("Unsichere Meeting-IDs bilden nie einen Pfad (Journal, Audio, Export)")
    func unsafeIDs() throws {
        let h = Self.home(); defer { try? FileManager.default.removeItem(at: h.root) }
        for bad in ["../x", "a/b", "", ".", "..", "x\u{0}y", String(repeating: "a", count: 129)] {
            #expect(!MeetingID.isSafe(bad))
            #expect(h.cleanup.audioDirectory(profile: .privat, meetingID: bad) == nil)
            #expect(try GranolaBundleExporter.exportURLs(meetingID: bad, in: h.root).isEmpty)
            var m = Self.meeting("ok")
            m.id = bad
            #expect(!h.archive.save(m) && h.archive.meeting(bad) == nil)
        }
        #expect(MeetingID.isSafe("e2edel01") && MeetingID.isSafe("A1-b_2"))
        // Journal-Datei mit gültigem Namen, aber unsicherer ID im Inhalt (alter Klartext): kommt nie in die Liste
        var legacy = Self.meeting("legacy")
        legacy.id = "../../escape"
        try FileManager.default.createDirectory(at: h.archive.dir, withIntermediateDirectories: true)
        try MeetingArchive.encoder.encode(legacy).write(to: h.archive.dir.appendingPathComponent("legacy.json"))
        let all = h.archive.loadAll()
        #expect(all.meetings.isEmpty && all.unreadable == ["legacy.json"])
    }
}
