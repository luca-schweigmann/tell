import Foundation
import TellCore

/// Löschen und nachträgliches Schützen (Privat → POINT/Kunde) eines Meetings über alle Ablagen: Agenten-Freigabe,
/// `tell.db`/`tell-protected.db`, verschlüsseltes Journal, Audio-Ordner je Profil und exportiertes Bundle.
///
/// Jeder Teilschritt wird geprüft. Scheitert einer (Platte voll, Rechte, Sperre), bleibt eine dauerhafte Aufgabe in
/// `<journal>/.pending-cleanup.json` (nur IDs, Schritte, Profil, Export-Ordner; 0600). `retryPending` holt sie beim
/// nächsten Start oder nach dem Stopp der Aufnahme nach. Erfolg meldet nur, was tatsächlich bestätigt ist.
public struct MeetingCleanup: Sendable {
    public enum Step: String, Codable, Sendable, CaseIterable {
        /// Agenten-Freigabe widerrufen (zuerst: ab dann bekommt jeder Abruf nichts mehr)
        case share
        /// Datenbanken: Löschen aus beiden Dateien bzw. Standard-Kopie raus und geschützte Fassung schreiben
        case database
        /// verschlüsseltes Journal löschen bzw. mit dem strengeren Profil sichern
        case journal
        /// Audio-Ordner: löschen (alle Profile) bzw. in den Ordner des neuen Profils umziehen
        case audio
        /// exportiertes Bundle (nur Löschen)
        case export
    }

    /// `syncDelete`: ein Gerät hat das Meeting gelöscht und `tell.db` hat die Zeile schon verloren. Gemerkt wird es in
    /// derselben Transaktion (vor dem Commit), ausgeführt erst nach der Schutzprüfung (`syncDeleteGuard`).
    public enum Kind: String, Codable, Sendable { case delete, protect, syncDelete }

    /// Darf ein Sync-Löschen lokal alles abräumen?
    public enum SyncDeleteGuard: Sendable, Equatable {
        /// Standard-Meeting, sicher lesbar: löschen
        case proceed
        /// lokal POINT/Kunde (Journal, `tell-protected.db`, Audio-Ordner oder offenes Schützen): nur die alte Standard-Kopie war gemeint
        case protected
        /// `tell.db` hat (wieder) eine Kopie: das Löschen kam nie an oder ist überholt
        case stale
        /// Schutz nicht prüfbar (Journal, Datenbank oder Aufgabenliste unlesbar): aufschieben, nichts löschen
        case unverifiable
    }

    /// Offene Nacharbeit für ein Meeting
    public struct Task: Codable, Sendable, Equatable {
        public var kind: Kind
        public var meetingID: String
        public var steps: [Step]
        /// Ziel-Profil (nur `protect`)
        public var profile: MeetingPrivacyProfile?
        public var exportFolder: String?
    }

    public struct Deletion: Sendable, Equatable {
        public let id: String
        public let date: Date
        fileprivate init(id: String, date: Date) { self.id = id; self.date = date }
    }

    public struct Outcome: Sendable, Equatable {
        public fileprivate(set) var deletion: Deletion?
        /// gescheiterte Schritte (als Aufgabe gemerkt)
        public var failed: [Step] = []
        /// bewusst aufgeschoben (Audio während der laufenden Aufnahme), ebenfalls als Aufgabe gemerkt
        public var deferred: [Step] = []
        /// `tell.db` hat sich geändert: Geräte-Sync anstoßen (verteilt das Löschen)
        public var standardChanged = false
        /// Aufgabe ließ sich nicht dauerhaft merken (zusätzlich zu `failed`)
        public var pendingNotSaved = false
        public var ok: Bool { failed.isEmpty && !pendingNotSaved }
        public init() {}
    }

    public let archive: MeetingArchive
    public let database: MeetingDatabase
    public let shares: AgentShareStore
    /// `<home>/data/meetings/audio`, darunter `<profil>/<id>/{mic,system}`
    public let audioRoot: URL
    public let pendingURL: URL
    private let wholeArea: @Sendable () -> Bool

    public init(archive: MeetingArchive, database: MeetingDatabase, shares: AgentShareStore, audioRoot: URL, pendingURL: URL? = nil,
                wholeArea: @escaping @Sendable () -> Bool = { false }) {
        self.wholeArea = wholeArea
        self.archive = archive
        self.database = database
        self.shares = shares
        self.audioRoot = audioRoot
        self.pendingURL = pendingURL ?? archive.dir.appendingPathComponent(".pending-cleanup.json")
    }

    /// Audio-Ordner eines Meetings unter einem Profil. nil für IDs, die einen Pfad bilden könnten.
    public func audioDirectory(profile: MeetingPrivacyProfile, meetingID: String) -> URL? {
        guard MeetingID.isSafe(meetingID) else { return nil }
        return audioRoot.appendingPathComponent(profile.rawValue, isDirectory: true).appendingPathComponent(meetingID, isDirectory: true)
    }

    /// Nach dem Journal-Commit den neuesten Stand unter der Datenbanksperre lesen.
    /// Ein Agent darf beim Spiegeln niemals eine geschützte Kopie entfernen.
    public func mirrorStandard(_ id: String, permitted: (Meeting) throws -> Bool) throws {
        let db = try database.database(.standard)
        try db.transaction {
            guard let current = archive.exportableMeeting(id), current.endedAt != nil,
                  try !heldFromMirroring().contains(id), try !database.hasProtectedCopy(id),
                  try permitted(current) else { throw CocoaError(.fileWriteNoPermission) }
            _ = try db.saveMeeting(MeetingDatabase.record(current), updated: Date().timeIntervalSince1970)
        }
    }

    // MARK: Löschen

    /// Überall weg: Freigabe, beide Datenbanken (Text genullt), Journal, Audio unter jedem Profil, Export-Bundle.
    @discardableResult
    public func delete(_ id: String, exportFolder: URL?, now: Date = Date()) -> Outcome {
        var o = Outcome()
        let visible = (try? database.hasProtectedCopy(id)) == false && (try? shares.isNotExcluded(id)) == true
        for step in Step.allCases where !run(step, kind: .delete, id: id, meeting: nil, profile: nil, exportFolder: exportFolder, now: now, into: &o) {
            o.failed.append(step)
        }
        remember(Task(kind: .delete, meetingID: id, steps: o.failed, profile: nil, exportFolder: exportFolder?.path), outcome: &o)
        if !visible || !o.ok || !permitsDeletion(id) { o.deletion = nil }
        return o
    }

    private func permitsDeletion(_ id: String) -> Bool {
        guard let records = try? shares.checkedRecords() else { return false }
        guard let share = records[id] else { return wholeArea() }
        return share.isExcluded && share.revokedByDeletion == true
    }

    // MARK: Nachträglich schützen

    /// Meeting `m` trägt schon das strengere Profil. Freigabe widerrufen, Journal mit dem Profil sichern, `tell.db`-Kopie
    /// entfernen (fertige Meetings: geschützte Fassung in `tell-protected.db`), Audio in den Ordner des Profils
    /// umziehen. `audioReady == false` (Aufnahme schreibt noch): Audio als Aufgabe für den Stopp merken.
    @discardableResult
    public func protect(_ m: Meeting, audioReady: Bool, now: Date = Date()) -> Outcome {
        var o = Outcome()
        for step in [Step.share, .journal, .database, .audio] {
            if step == .audio, !audioReady { o.deferred.append(step); continue }
            if !run(step, kind: .protect, id: m.id, meeting: m, profile: m.profile, exportFolder: nil, now: now, into: &o) {
                o.failed.append(step)
            }
        }
        remember(Task(kind: .protect, meetingID: m.id, steps: o.failed + o.deferred, profile: m.profile, exportFolder: nil), outcome: &o)
        return o
    }

    // MARK: Nacharbeit

    public func pending() -> [Task] { (try? loadPending()) ?? [] }

    /// Wie `pending()`, wirft aber, wenn die Datei da und nicht lesbar ist (nur „fehlt“ heißt „nichts offen“)
    func loadPending() throws -> [Task] {
        let d: Data
        do { d = try Data(contentsOf: pendingURL) } catch where GranolaBundleExporter.isMissing(error) { return [] }
        return try JSONDecoder().decode([Task].self, from: d)
    }

    /// IDs, deren Journal nicht in die Datenbanken gespiegelt werden darf, solange die Aufgabe offen ist: Löschen,
    /// Sync-Löschen und Schützen (sonst schriebe der Start ein altes Privat-Journal zurück nach `tell.db`). Wirft, wenn
    /// die Aufgabenliste da, aber unlesbar ist: dann darf gar nichts gespiegelt werden.
    public func heldFromMirroring() throws -> Set<String> { Set(try loadPending().map(\.meetingID)) }

    // MARK: Sync-Löschen

    /// Vom Sync gelöschte Meetings dauerhaft merken, bevor `tell.db` die Zeilen verliert. Wirft, wenn die Aufgabe nicht
    /// gesichert ist (dann rollt die Sync-Transaktion zurück).
    public func recordSyncDeletes(_ ids: [String], exportFolder: URL?) throws {
        let ids = ids.filter(MeetingID.isSafe)
        guard !ids.isEmpty else { return }
        var all = try loadPending()
        for id in ids where !all.contains(where: { $0.meetingID == id && ($0.kind == .delete || $0.kind == .syncDelete) }) {
            all.append(Task(kind: .syncDelete, meetingID: id, steps: Step.allCases, profile: nil, exportFolder: exportFolder?.path))
        }
        var o = Outcome()
        save(all, outcome: &o)
        if o.pendingNotSaved { throw CocoaError(.fileWriteUnknown) }
    }

    /// Schutzprüfung vor einem Sync-Löschen. Im Zweifel nie löschen.
    public func syncDeleteGuard(_ id: String) -> SyncDeleteGuard {
        guard MeetingID.isSafe(id) else { return .stale }
        // nur ENOENT heißt „kein Beleg“; Rechte- oder E/A-Fehler, unlesbares Journal: nicht prüfbar
        do {
            if try database.hasStandardCopy(id) { return .stale }
            if try loadPending().contains(where: { $0.meetingID == id && $0.kind == .protect }) { return .protected }
            if try database.hasProtectedCopy(id) { return .protected }
            for p in MeetingPrivacyProfile.allCases where TellDatabase.route(profile: p) == .protected {
                if let dir = audioDirectory(profile: p, meetingID: id), try MeetingArchive.exists(dir) { return .protected }
            }
            if let m = try archive.authoritativeMeeting(id), !AgentShareStore.canShare(m) { return .protected }
        } catch {
            return .unverifiable
        }
        return .proceed
    }

    /// Sync-Löschen ausführen, falls die Schutzprüfung es erlaubt. `willDelete` läuft unmittelbar davor (offenes
    /// Meeting schließen). Geschützt oder überholt: Aufgabe entfällt; nicht prüfbar: Aufgabe bleibt (aufgeschoben).
    @discardableResult
    public func applySyncDelete(_ id: String, exportFolder: URL?, now: Date = Date(), willDelete: () -> Void = {}) -> (SyncDeleteGuard, Outcome) {
        let verdict = syncDeleteGuard(id)
        var o = Outcome()
        switch verdict {
        case .proceed:
            // nur die offenen Schritte; der Rest bleibt als `syncDelete` gemerkt, damit jeder Retry erneut prüft
            willDelete()
            // Aufgabenliste inzwischen unlesbar: nie auf alle Schritte ausweichen, Liste unberührt für den nächsten Retry
            guard let all = try? loadPending() else { o.deferred = Step.allCases; return (.unverifiable, o) }
            let steps = all.first { $0.meetingID == id && $0.kind == .syncDelete }?.steps ?? Step.allCases
            for step in steps where !run(step, kind: .delete, id: id, meeting: nil, profile: nil, exportFolder: exportFolder, now: now, into: &o) {
                o.failed.append(step)
            }
            remember(Task(kind: .syncDelete, meetingID: id, steps: o.failed, profile: nil, exportFolder: exportFolder?.path), outcome: &o)
        case .protected, .stale:
            guard let all = try? loadPending() else { o.pendingNotSaved = true; break }
            if all.contains(where: { $0.meetingID == id && $0.kind == .syncDelete }) {
                save(all.filter { !($0.meetingID == id && $0.kind == .syncDelete) }, outcome: &o)
            }
        case .unverifiable:
            o.deferred = Step.allCases
            if !pending().contains(where: { $0.meetingID == id && $0.kind == .syncDelete }) {
                do { try recordSyncDeletes([id], exportFolder: exportFolder) } catch { o.pendingNotSaved = true }
            }
        }
        return (verdict, o)
    }

    /// IDs mit offener Löschung (die Übersicht zeigt sie nicht mehr)
    public func pendingDeletes() -> Set<String> { Set(pending().filter { $0.kind == .delete }.map(\.meetingID)) }

    /// Offene Aufgaben erneut versuchen (`only`: nur dieses Meeting; `except`: läuft gerade, Audio wird noch geschrieben;
    /// `kinds`: nur diese Arten, z. B. beim Stopp nur das Schützen).
    @discardableResult
    public func retryPending(only: String? = nil, except running: String? = nil, kinds: Set<Kind>? = nil, now: Date = Date()) -> [String: Outcome] {
        var results: [String: Outcome] = [:]
        for t in pending() where t.meetingID != running && (only == nil || only == t.meetingID) && kinds?.contains(t.kind) != false {
            if t.kind == .syncDelete {
                results[t.meetingID] = applySyncDelete(t.meetingID, exportFolder: t.exportFolder.map { URL(fileURLWithPath: $0, isDirectory: true) },
                                                       now: now).1
                continue
            }
            var o = Outcome()
            // unlesbares Journal: ohne Meeting weiter (Journalschritt bleibt offen), nie ein alter Klartext-Vorgänger
            var m = t.kind == .protect ? try? archive.authoritativeMeeting(t.meetingID) : nil
            // das Journal kann noch das alte Profil tragen (sein Schritt war gescheitert): das Ziel-Profil gilt
            if let target = t.profile, m != nil, m?.profile != target { _ = m?.changeProfile(to: target) }
            let profile = t.profile ?? m?.profile
            for step in t.steps where !run(step, kind: t.kind, id: t.meetingID, meeting: m, profile: profile,
                                           exportFolder: t.exportFolder.map { URL(fileURLWithPath: $0, isDirectory: true) },
                                           now: now, into: &o) {
                o.failed.append(step)
            }
            var next = t
            next.steps = o.failed
            remember(next, outcome: &o)
            results[t.meetingID] = o
        }
        return results
    }

    // MARK: Meeting-Video (Frist und manuelles Löschen)

    public struct VideoSweep: Sendable, Equatable {
        /// Meetings, deren abgelaufenes Video entfernt wurde
        public var removed: [String] = []
        /// Datei ließ sich nicht löschen (Rechte, Sperre): bleibt, nächster Lauf versucht es erneut
        public var failed: [String] = []
        /// liegengebliebene `video.part.mp4` (Absturz mitten in der Aufnahme, nie abspielbar) entfernt
        public var partialsRemoved = 0
        /// `tell.db` hat sich geändert (Standard-Meeting): Geräte-Sync anstoßen
        public var standardChanged = false
        public init() {}
    }

    /// `<audio>/<profil>/<id>/video.mp4`. nil für IDs, die einen Pfad bilden könnten.
    public func videoURL(profile: MeetingPrivacyProfile, meetingID: String, partial: Bool = false) -> URL? {
        audioDirectory(profile: profile, meetingID: meetingID)?
            .appendingPathComponent(partial ? MeetingVideo.partialFileName : MeetingVideo.fileName)
    }

    /// Nur die Video-Dateien eines Meetings entfernen (Transkript, Notizen und Audio bleiben). true = nichts mehr da.
    @discardableResult
    public func removeVideoFiles(profile: MeetingPrivacyProfile, meetingID: String) -> Bool {
        let fm = FileManager.default
        var ok = true
        for partial in [false, true] {
            guard let u = videoURL(profile: profile, meetingID: meetingID, partial: partial), fm.fileExists(atPath: u.path) else { continue }
            if (try? fm.removeItem(at: u)) == nil { ok = false }
        }
        return ok
    }

    /// Abgelaufene Meeting-Videos löschen, ohne Transkript, Notizen oder Audio anzufassen. Reihenfolge: erst die Datei,
    /// dann der Journal-Eintrag (stürzt der Lauf dazwischen ab, findet der nächste Lauf das Meeting weiter abgelaufen
    /// und räumt nur noch den Eintrag auf). `running`: dieses Meeting nimmt gerade auf, nichts anfassen. Meetings mit
    /// offener Nacharbeit (Löschen, Schützen) bekommen ihr Journal nie zurückgeschrieben, nur die Datei geht weg.
    @discardableResult
    public func sweepExpiredVideos(now: Date = Date(), except running: String? = nil) -> VideoSweep {
        var r = VideoSweep()
        let held = try? heldFromMirroring()
        let fm = FileManager.default
        // Absturz-Reste: beim Start nimmt nichts auf; was laufen kann, steht in `running`
        for p in MeetingPrivacyProfile.allCases {
            let dir = audioRoot.appendingPathComponent(p.rawValue, isDirectory: true)
            for d in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where d.lastPathComponent != running {
                let part = d.appendingPathComponent(MeetingVideo.partialFileName)
                if fm.fileExists(atPath: part.path), (try? fm.removeItem(at: part)) != nil { r.partialsRemoved += 1 }
            }
        }
        for var m in archive.loadAll().meetings where m.id != running && m.videoIsExpired(at: now) {
            guard removeVideoFiles(profile: m.profile, meetingID: m.id) else { r.failed.append(m.id); continue }
            // das Video kann nach einem Profilwechsel noch im alten Ordner liegen (Umzug offen): überall wegräumen
            for p in MeetingPrivacyProfile.allCases where p != m.profile { _ = removeVideoFiles(profile: p, meetingID: m.id) }
            r.removed.append(m.id)
            guard let held, !held.contains(m.id) else { continue }
            m.clearVideo()
            guard archive.save(m) else { continue }
            if m.endedAt != nil, (try? database.save(m, now: now)) == true { r.standardChanged = true }
        }
        return r
    }

    // MARK: Schritte

    private func run(_ step: Step, kind: Kind, id: String, meeting: Meeting?, profile: MeetingPrivacyProfile?,
                     exportFolder: URL?, now: Date, into o: inout Outcome) -> Bool {
        let fm = FileManager.default
        switch (kind, step) {
        case (.syncDelete, _):
            return false   // läuft nur über `applySyncDelete` (Schutzprüfung zuerst)
        case (_, .share):
            if kind == .protect, let meeting, AgentShareStore.canShare(meeting) { return true }
            return shares.revoke(id, at: now, deletion: kind == .delete)
        case (.delete, .database):
            do { if try database.delete(id) { o.standardChanged = true } } catch { return false }
            return true
        case (.protect, .database):
            do {
                if let meeting, meeting.endedAt != nil {
                    if try database.save(meeting, now: now) { o.standardChanged = true }
                } else if try database.removeStandardCopy(id) {
                    o.standardChanged = true
                }
                // bestätigt erst, wenn `tell.db` keine Kopie mehr hat (Agent, Sync und Suche sehen sie sonst weiter)
                if let profile, TellDatabase.route(profile: profile) == .protected { return try !database.hasStandardCopy(id) }
                return true
            } catch { return false }
        case (.delete, .journal):
            guard let visible = try? archive.removeCheckingProfile(id) else { return false }
            if visible { o.deletion = Deletion(id: id, date: now) }
            return true
        case (.protect, .journal):
            // erledigt nur bei bestätigtem Ziel-Profil oder nachweislich fehlendem Journal (ENOENT); Lesefehler: offen
            guard let meeting else {
                do { return try archive.authoritativeMeeting(id).map { $0.profile == profile } ?? true } catch { return false }
            }
            return archive.save(meeting)
        case (.delete, .audio):
            guard MeetingID.isSafe(id) else { return true }
            for p in MeetingPrivacyProfile.allCases {
                guard let dir = audioDirectory(profile: p, meetingID: id), fm.fileExists(atPath: dir.path) else { continue }
                guard (try? fm.removeItem(at: dir)) != nil else { return false }
            }
            return true
        case (.protect, .audio):
            guard let profile, let target = audioDirectory(profile: profile, meetingID: id) else { return true }
            for p in MeetingPrivacyProfile.allCases where p != profile {
                guard let src = audioDirectory(profile: p, meetingID: id), fm.fileExists(atPath: src.path) else { continue }
                guard (try? Self.merge(src, into: target)) != nil else { return false }
            }
            return true
        case (.delete, .export):
            guard let exportFolder else { return true }
            guard (try? GranolaBundleExporter.removeExport(meetingID: id, from: exportFolder)) != nil else { return false }
            return (try? GranolaBundleExporter.exportURLs(meetingID: id, in: exportFolder).isEmpty) ?? false
        case (.protect, .export):
            return true
        }
    }

    /// Ordner zusammenführen: was am Ziel fehlt, wird verschoben; bei gleichem Dateinamen bekommt die verschobene Datei
    /// einen freien Namen (nie überschreiben). Die Quelle ist danach weg.
    static func merge(_ src: URL, into dst: URL) throws {
        let fm = FileManager.default
        var srcDir: ObjCBool = false
        guard fm.fileExists(atPath: src.path, isDirectory: &srcDir) else { return }
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var dstDir: ObjCBool = false
        guard fm.fileExists(atPath: dst.path, isDirectory: &dstDir) else { try fm.moveItem(at: src, to: dst); return }
        guard srcDir.boolValue, dstDir.boolValue else { try fm.moveItem(at: src, to: freeName(dst)); return }
        for child in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) {
            try merge(child, into: dst.appendingPathComponent(child.lastPathComponent))
        }
        try fm.removeItem(at: src)
    }

    static func freeName(_ u: URL) -> URL {
        let base = u.deletingPathExtension().lastPathComponent, ext = u.pathExtension
        var i = 2
        while true {
            let c = u.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(base)-\(i)" : "\(base)-\(i).\(ext)")
            if !FileManager.default.fileExists(atPath: c.path) { return c }
            i += 1
        }
    }

    /// Aufgabe sichern (leere Schrittliste: erledigt, Eintrag entfällt). Löschen ersetzt ein offenes Schützen.
    /// Eine vorhandene, unlesbare Aufgabenliste wird nie überschrieben (sonst gingen offene Löschungen verloren).
    private func remember(_ t: Task, outcome o: inout Outcome) {
        guard let current = try? loadPending() else { o.pendingNotSaved = true; return }
        var all = current.filter { $0.meetingID != t.meetingID || ($0.kind == .delete && t.kind == .protect) }
        if all.contains(where: { $0.meetingID == t.meetingID && $0.kind == .delete }) { return save(all, outcome: &o) }
        if !t.steps.isEmpty { all.append(t) }
        save(all, outcome: &o)
    }

    private func save(_ all: [Task], outcome o: inout Outcome) {
        let fm = FileManager.default
        if all.isEmpty {
            if fm.fileExists(atPath: pendingURL.path), (try? fm.removeItem(at: pendingURL)) == nil { o.pendingNotSaved = true }
            return
        }
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        let dir = pendingURL.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".pending-cleanup.\(UUID().uuidString).tmp")
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil,
              let data = try? e.encode(all),
              fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(tmp.path, pendingURL.path) == 0
        else { try? fm.removeItem(at: tmp); o.pendingNotSaved = true; return }
    }
}
