import Foundation
import TellCore

/// Meeting-Journal auf der internen SSD: `<TellHome>/data/meetings/<id>.sealed`, nur Text (nie Audio), verschlüsselt mit
/// AES-256-GCM (`JournalCipher`, Schlüssel im Schlüsselbund dieses Geräts), Dateien 0600, Ordner 0700 und vom Backup
/// ausgenommen. Die App schreibt während der Aufnahme spätestens alle 5 s (atomar: temporäre Datei, auf die Platte
/// zwingen, umbenennen). Die CLI und `tell-mcp` lesen dieselben Dateien mit demselben Schlüssel.
/// Alte Klartext-Dateien (`<id>.json`, bis 541c465) werden gelesen und beim nächsten Sichern bzw. `migrateLegacy()` ersetzt.
public struct MeetingArchive: Sendable {
    public var dir: URL
    public var cipher: JournalCipher

    public init(dir: URL = TellHome.url.appendingPathComponent("data/meetings", isDirectory: true),
                keys: any JournalKeyStore = KeychainJournalKey()) {
        self.dir = dir
        cipher = JournalCipher(keys: keys)
    }

    public static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e
    }()
    public static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    public static let sealedExtension = "sealed"
    public func url(_ id: String) -> URL { dir.appendingPathComponent("\(id).\(Self.sealedExtension)") }
    public func legacyURL(_ id: String) -> URL { dir.appendingPathComponent("\(id).json") }

    private func prepareDirectory() -> Bool {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil else { return false }
        }
        // nie in ein Backup (POINT/Kunde bleiben auf diesem Gerät), auch wenn `AgentShareStore` den Ordner angelegt hat
        BackupExclusion.apply(to: dir)
        return true
    }

    /// Vor dem Öffnen der Quellen. Bei einer Kollision darf auch ein Startabbruch
    /// kein bestehendes Meeting ersetzen oder löschen.
    public func begin(_ m: Meeting) -> Bool {
        guard MeetingID.isSafe(m.id), m.endedAt == nil, m.consent.isValid,
              prepareDirectory(), (try? Self.exists(legacyURL(m.id))) == false else { return false }
        return createSealed(m)
    }

    /// Atomar, dauerhaft und verschlüsselt. true = gesichert. Ohne Schlüssel wird nichts geschrieben (nie Klartext).
    @discardableResult
    public func save(_ m: Meeting) -> Bool {
        guard MeetingID.isSafe(m.id), prepareDirectory() else { return false }
        return (try? withWriterLock {
            var merged = m
            // Auch ein verspäteter lokaler Schnappschuss darf eine Sperre nie zurücksetzen.
            if let saved = try authoritativeMeeting(m.id) {
                guard saved.profile.canChange(to: m.profile) else { return false }
                if m.endedAt != nil { merged.adoptWriteback(from: saved) }
            }
            return saveLocked(merged)
        }) ?? false
    }

    /// Eine verspätete Übersicht darf weder ein gelöschtes Meeting zurückholen noch neuere Notizen überschreiben.
    @discardableResult
    public func cacheSummary(_ summary: MeetingSummary, for snapshot: Meeting) -> Bool {
        guard summary.provisional != true, MeetingID.isSafe(snapshot.id) else { return false }
        return (try? withWriterLock {
            guard var saved = try authoritativeMeeting(snapshot.id), saved.endedAt != nil,
                  saved.profile == snapshot.profile, saved.segments == snapshot.segments,
                  saved.notes == snapshot.notes else { return false }
            saved.cachedSummary = summary
            return saveLocked(saved)
        }) ?? false
    }

    /// Check the authoritative journal under the writer lock before importing a remote version.
    public func saveSynced(_ m: Meeting) throws {
        guard MeetingID.isSafe(m.id), AgentShareStore.canShare(m), prepareDirectory() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try withWriterLock {
            if let current = try authoritativeMeeting(m.id) {
                guard current.id == m.id, AgentShareStore.canShare(current),
                      current.profile.strictness <= m.profile.strictness else { throw CocoaError(.fileWriteNoPermission) }
            }
            guard saveLocked(m) else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    // App saves, deletes and external read-modify-write operations share one stable lock.
    private func withWriterLock<T>(_ body: () throws -> T) throws -> T {
        let fd = open(dir.appendingPathComponent(".journal.lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        try Self.acquireWriterLock(fd)
        return try body()
    }

    static func acquireWriterLock(_ fd: Int32, lock: (Int32, Int32) -> Int32 = { flock($0, $1) }) throws {
        while lock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    /// Only a fresh journal may be edited. A corrupt journal is never treated as an empty import slot.
    public func editStandard(_ id: String, change: (Meeting?) throws -> Meeting?) throws -> Meeting? {
        guard MeetingID.isSafe(id), prepareDirectory() else { throw CocoaError(.fileWriteNoPermission) }
        return try withWriterLock {
            let current = try authoritativeMeeting(id)
            if let current, current.id != id || !AgentShareStore.canShare(current) {
                throw CocoaError(.fileWriteNoPermission)
            }
            guard var next = try change(current) else { return current }
            guard next.id == id, next.profile == (current?.profile ?? .privat) else {
                throw CocoaError(.fileWriteNoPermission)
            }
            if next.details == nil { next.details = .init() }
            next.details?.revision = UUID()
            guard saveLocked(next) else { throw CocoaError(.fileWriteUnknown) }
            return next
        }
    }

    public func appendHighlight(_ marker: TimelineMarker, to id: String, authorize: (Meeting) throws -> Void) throws -> Bool {
        try withWriterLock {
            guard var current = exportableMeeting(id) else { return false }
            try authorize(current)
            guard !current.markers.contains(marker) else { return true }
            current.markers.append(marker)
            guard saveLocked(current) else { throw CocoaError(.fileWriteUnknown) }
            return true
        }
    }

    private func saveLocked(_ m: Meeting) -> Bool {
        guard MeetingID.isSafe(m.id), let plain = try? Self.encoder.encode(m), let data = try? cipher.seal(plain, id: m.id),
              prepareDirectory() else { return false }
        let fm = FileManager.default
        let u = url(m.id), tmp = dir.appendingPathComponent(".\(m.id).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]),
              let h = try? FileHandle(forWritingTo: tmp) else { return false }
        let synced = (try? h.synchronize()) != nil
        try? h.close()
        guard synced, rename(tmp.path, u.path) == 0 else { try? fm.removeItem(at: tmp); return false }
        // Klartext-Vorgänger erst nach erfolgreichem verschlüsseltem Schreiben entfernen
        if fm.fileExists(atPath: legacyURL(m.id).path) { try? fm.removeItem(at: legacyURL(m.id)) }
        return true
    }

    /// Eine Datei lesen: verschlüsselt (Datei-ID ist authentifiziert) oder alter Klartext.
    func read(_ file: URL) -> Meeting? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let id = file.deletingPathExtension().lastPathComponent
        if file.pathExtension == Self.sealedExtension {
            guard let plain = try? cipher.open(data, id: id),
                  let m = try? Self.decoder.decode(Meeting.self, from: plain),
                  m.id == id else { return nil }
            return m
        }
        guard !JournalCipher.isSealed(data),
              let m = try? Self.decoder.decode(Meeting.self, from: data),
              m.id == id else { return nil }
        return m
    }

    /// Alle Meetings plus Dateien, die sich nicht öffnen ließen (manipuliert, falscher Schlüssel). Nie still verworfen.
    public func loadAll() -> (meetings: [Meeting], unreadable: [String]) {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let ids = Set(files.filter { !$0.lastPathComponent.hasPrefix(".") && [Self.sealedExtension, "json"].contains($0.pathExtension) }
            .map { $0.deletingPathExtension().lastPathComponent })
        var meetings: [Meeting] = [], bad: [String] = []
        for id in ids {
            // wie `authoritativeMeeting`: ein vorhandenes oder nicht prüfbares .sealed gewinnt, unlesbar fällt die ID
            // ganz weg (nie ein alter Klartext-Vorgänger, den `recover` oder das Spiegeln zurückschreiben würden)
            let f: URL
            do { f = try Self.exists(url(id)) ? url(id) : legacyURL(id) } catch { bad.append(url(id).lastPathComponent); continue }
            // eine ID, die einen Pfad bilden könnte, kommt nie weiter (Audio-Ordner, Export, Löschen)
            guard var m = read(f), MeetingID.isSafe(m.id) else { bad.append(f.lastPathComponent); continue }
            m.markMetadataSaved()
            meetings.append(m)
        }
        return (meetings.sorted { $0.startedAt > $1.startedAt }, bad.sorted())
    }

    public func load() -> [Meeting] { loadAll().meetings }

    /// Read the current journal and outstanding protection/deletion tasks before releasing any bytes.
    public func exportableMeeting(_ id: String) -> Meeting? {
        guard let m = meeting(id), m.id == id, AgentShareStore.canShare(m) else { return nil }
        do {
            let data = try Data(contentsOf: dir.appendingPathComponent(".pending-cleanup.json"))
            guard try !JSONDecoder().decode([MeetingCleanup.Task].self, from: data).contains(where: { $0.meetingID == id })
            else { return nil }
        } catch where GranolaBundleExporter.isMissing(error) {
            return m
        } catch { return nil }
        return m
    }

    public func meeting(_ id: String) -> Meeting? {
        (try? authoritativeMeeting(id)) ?? nil
    }

    /// Das maßgebliche Journal für Schutzprüfungen: die verschlüsselte Datei, nur wenn sie nachweislich fehlt (ENOENT)
    /// der Klartext-Vorgänger. nil = keins da. Wirft, wenn ein vorhandenes Journal unlesbar oder sein Status nicht prüfbar
    /// ist (nie still auf einen alten Privat-Vorgänger ausweichen).
    func authoritativeMeeting(_ id: String) throws -> Meeting? {
        guard MeetingID.isSafe(id) else { return nil }
        for u in [url(id), legacyURL(id)] where try Self.exists(u) {
            guard var m = read(u) else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: u.path]) }
            m.markMetadataSaved()
            return m
        }
        return nil
    }

    /// Gibt es die Datei? Nur ENOENT heißt nein; Rechte, E/A und andere Fehler werden geworfen.
    static func exists(_ u: URL) throws -> Bool {
        do { _ = try FileManager.default.attributesOfItem(atPath: u.path); return true } catch where GranolaBundleExporter.isMissing(error) { return false }
    }

    public func delete(_ id: String) { try? remove(id) }

    /// Journal (verschlüsselt und alter Klartext) entfernen. Wirft, wenn eine vorhandene Datei bleibt.
    public func isAbsent(_ id: String) -> Bool {
        do { return try MeetingID.isSafe(id) && authoritativeMeeting(id) == nil }
        catch { return false }
    }

    public func remove(_ id: String) throws {
        _ = try removeCheckingProfile(id)
    }

    func removeCheckingProfile(_ id: String) throws -> Bool {
        guard MeetingID.isSafe(id) else { throw CocoaError(.fileNoSuchFile) }
        let fm = FileManager.default
        guard try Self.exists(dir) else { return false }
        return try withWriterLock {
            let visible = exportableMeeting(id) != nil
            for u in [url(id), legacyURL(id)] where fm.fileExists(atPath: u.path) { try fm.removeItem(at: u) }
            return visible
        }
    }

    /// Klartext-Journale aus Phase 2 einmalig verschlüsseln. Rückgabe: Anzahl umgestellter Meetings. Nur wenn das
    /// verschlüsselte Ziel fehlt: ein neueres oder nicht prüfbares Ziel wird nie überschrieben, auch nicht, wenn es
    /// zwischen Prüfung und Schreiben entsteht (`createSealed`).
    @discardableResult
    public func migrateLegacy() -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var n = 0
        for f in files where f.pathExtension == "json" && !f.lastPathComponent.hasPrefix(".") {
            let target = url(f.deletingPathExtension().lastPathComponent)
            guard (try? Self.exists(target)) == false else { continue }
            guard let m = read(f), m.id == f.deletingPathExtension().lastPathComponent, createSealed(m) else { continue }
            try? FileManager.default.removeItem(at: f)
            n += 1
        }
        return n
    }

    /// Verschlüsseltes Journal nur neu anlegen: eindeutige temporäre Datei, auf die Platte zwingen, dann atomar und
    /// exklusiv veröffentlichen (`RENAME_EXCL`). Existiert das Ziel schon (EEXIST) oder scheitert ein Schritt, bleibt es
    /// unberührt, die temporäre Datei wird entfernt (false).
    func createSealed(_ m: Meeting) -> Bool {
        guard MeetingID.isSafe(m.id), let plain = try? Self.encoder.encode(m), let data = try? cipher.seal(plain, id: m.id) else { return false }
        let fm = FileManager.default, tmp = dir.appendingPathComponent(".\(m.id).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        var synced = false
        if let h = try? FileHandle(forWritingTo: tmp) { synced = (try? h.synchronize()) != nil; try? h.close() }
        guard synced, renamex_np(tmp.path, url(m.id).path, UInt32(RENAME_EXCL)) == 0 else { try? fm.removeItem(at: tmp); return false }
        return true
    }

    /// Nach einem Absturz: Meetings ohne Ende bekommen das Ende der letzten gesicherten Stelle und eine Lücken-Marke.
    /// Profil, Notizen und Zeitanker bleiben, wie sie gesichert wurden.
    @discardableResult
    public func recover(except running: String? = nil) -> [Meeting] {
        var out: [Meeting] = []
        for var m in load() where m.endedAt == nil && m.id != running {
            let last = max(m.segments.map(\.t1).max() ?? 0, m.notes.map { $0.editedAtOffset ?? $0.typedAtOffset }.max() ?? 0)
            // Die Dauer umfasst auch bereits gerettete WAVs. Die Marke bleibt am letzten
            // Journalstand, sonst würde das Audio selbst den fehlenden Text verdecken.
            let audio = MeetingAudioRecovery.summary(m, audioRoot: dir.appendingPathComponent("audio", isDirectory: true))
            let end = max(last, audio.end, m.markers.map(\.t).max() ?? 0)
            m.endedAt = m.startedAt.addingTimeInterval(end)
            m.markers.append(TimelineMarker(kind: .gap, t: last, detail: Self.recoveredMarker))
            m.resultNotice = MeetingResultNotice(meeting: m, at: Date())
            if save(m) { out.append(m) }
        }
        return out
    }

    public static let recoveredMarker = "wiederhergestellt"
    /// auch nachdem das Audio-Ende nachgetragen wurde („wiederhergestellt · aus Audio nachgetragen“)
    public static func isRecovered(_ m: Meeting) -> Bool { m.markers.contains { $0.kind == .gap && $0.detail.hasPrefix(recoveredMarker) } }
}

/// Agent-Schnittstelle (`tell-meetings list|show --json`): stabiles, flaches JSON für Ben, Hermes, Claude, Codex.
/// Geschützte Meetings bleiben auch mit historischen CLI-Optionen gesperrt.
public enum MeetingAgentJSON {
    public static let schema = "tell-meetings/agent-v1"

    public static func isProtected(_ p: MeetingPrivacyProfile) -> Bool { p.capabilities.cloudLLM == .never }

    static func iso(_ d: Date?) -> Any { d.map { ISO8601DateFormatter().string(from: $0) } ?? NSNull() }

    static func speaker(_ s: TranscriptSegment) -> String {
        switch s.role { case .me: "Du"; case .them: "Gegenüber"; case .room: "Raum" }
    }

    static func evidence(_ e: Evidence) -> [String: Any] {
        ["segment_id": e.segmentId, "quote": e.quote, "t0": e.t0, "t1": e.t1, "speaker_id": e.speakerId]
    }

    static func claim(_ c: EvidencedClaim) -> [String: Any] {
        var d: [String: Any] = ["text": c.text, "kind": c.kind.rawValue, "evidence": c.evidence.map(evidence)]
        switch c.origin {
        case .transcript: d["origin"] = "transcript"
        case .userNote(let id): d["origin"] = "note"; d["note_id"] = id
        }
        if let s = c.speakerId { d["speaker_id"] = s }
        return d
    }

    /// Kopf je Meeting (für `list`): bei geschützten Profilen ohne Titel
    public static func header(_ m: Meeting, includeProtected: Bool) -> [String: Any] {
        guard !isProtected(m.profile) else { return [:] }
        var d: [String: Any] = [
            "id": m.id, "profile": m.profile.rawValue, "started_at": iso(m.startedAt), "ended_at": iso(m.endedAt),
            "duration_s": (m.endedAt ?? m.startedAt).timeIntervalSince(m.startedAt).rounded(),
            "recovered": MeetingArchive.isRecovered(m), "consent_mode": m.consent.mode.rawValue,
            "notes_count": m.notes.count, "segments_count": m.segments.count, "withheld": false,
        ]
        d["title"] = m.title
        if let result = m.resultNotice {
            d["phase"] = result.phase.rawValue
            if result.phase == .ready { d["ready_at_ms"] = result.changedAtMS }
        }
        return d
    }

    /// Ganzes Meeting mit Hybrid-Notizen, Transkript und Belegen (für `show`)
    public static func full(_ m: Meeting, summary: MeetingSummary?, includeProtected: Bool) -> [String: Any] {
        var d = header(m, includeProtected: includeProtected)
        guard !d.isEmpty else { return [:] }
        d["schema"] = schema
        let merged = TurnMerger.merge(m.segments)
        d["notes"] = m.notes.map { n -> [String: Any] in
            ["id": n.id, "text": n.text, "typed_at_s": n.typedAtOffset, "edited_at_s": n.editedAtOffset as Any? ?? NSNull()]
        }
        d["transcript"] = merged.map { s -> [String: Any] in
            ["id": s.id, "t0": s.t0, "t1": s.t1, "speaker": speaker(s), "speaker_id": s.attribution.speakerId,
             "source": s.source.granolaSource, "text": s.text, "suspected_echo": s.isSuspectedEcho]
        }
        if let s = summary {
            d["hybrid_notes"] = s.bullets.map { b -> [String: Any] in
                ["note_id": b.noteId, "original": b.original, "typed_at_s": b.typedAtOffset, "scope": b.scope.rawValue,
                 "claims": b.claims.map(claim)]
            }
            d["overview"] = s.overview.map(claim)
            d["todos"] = s.todos.map(claim)
            d["not_noted"] = s.gaps.map { g -> [String: Any] in
                ["t0": g.t0, "t1": g.t1, "keywords": g.keywords, "segment_ids": g.segmentIds, "excerpt": evidence(g.excerpt)]
            }
            d["withheld_claims"] = s.unsure.count
            d["guard"] = s.guardVersion
            d["enricher"] = s.enricher
        }
        d["highlights"] = m.markers.filter { $0.kind == .highlight }.map { h -> [String: Any] in
            ["t": h.t, "label": h.detail, "context": context(m, around: h.t)]
        }
        d["gaps"] = m.markers.filter { $0.kind == .gap || $0.kind == .routeChange }.map { g -> [String: Any] in
            ["t": g.t, "kind": g.kind.rawValue, "detail": g.detail]
        }
        return d
    }

    /// Transkript rund um einen Zeitpunkt (−20 s bis +10 s), damit ein Agent den Moment ohne ganzes Transkript versteht
    static func context(_ m: Meeting, around t: Double) -> [[String: Any]] {
        TurnMerger.effective(TurnMerger.merge(m.segments)).filter { $0.t1 >= t - 20 && $0.t0 <= t + 10 }.map { s in
            ["segment_id": s.id, "t0": s.t0, "speaker": speaker(s), "quote": s.text]
        }
    }

    public static func data(_ object: Any) -> Data {
        var d = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        d.append(0x0A)
        return d
    }
}
