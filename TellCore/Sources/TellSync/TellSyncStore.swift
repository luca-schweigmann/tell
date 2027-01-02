import CryptoKit
import Foundation
import TellCore

// TellSyncStore: persistenter Replikat-Speicher eines Geräts. Kern ist ein lokaler Blob-Spiegel (`blobs/`, nur
// versiegelte `TSB1`-Umschläge, 0600): `SyncEngine` gleicht das Replikat ausschließlich gegen diesen Spiegel ab.
// Transporte (Tell Relay, Bonjour-Peer, BYO S3/WebDAV/Ordner) kopieren über `SyncReplicator` nur Blobs zwischen
// Spiegel und Transport und sehen nie Klartext. Der Spiegel wird per Snapshot verdichtet (begrenztes Wachstum).
// Harte Invariante: POINT/Kunde betreten weder Replikat noch Spiegel noch Transport, auch nicht verschlüsselt.

// MARK: - Export-Werte (plattformneutral, ohne App-Typen)

/// Snippet im Sync-Export. Die App bildet ihre `Snippet`-Datei darauf ab (Versionen führt das Replikat).
public struct SyncSnippet: Codable, Sendable, Hashable {
    public var id: String
    public var trigger: String
    public var text: String
    public var updated: Double
    public init(id: String, trigger: String, text: String, updated: Double) {
        self.id = id; self.trigger = trigger; self.text = text; self.updated = updated
    }
}

/// Meeting-Notiz im Sync-Export, immer mit Profil des Meetings (POINT/Kunde werden verweigert).
public struct SyncMeetingNote: Codable, Sendable, Hashable {
    public var id: String
    public var meetingID: String
    public var title: String
    public var text: String
    public var profile: MeetingPrivacyProfile
    public init(id: String, meetingID: String, title: String, text: String, profile: MeetingPrivacyProfile) {
        self.id = id; self.meetingID = meetingID; self.title = title; self.text = text; self.profile = profile
    }
}

/// Textdokument im Sync (diff3 bei parallelem Bearbeiten). `profile` nil = Standard; Lokal-Profile werden verweigert.
public struct SyncTextDocument: Codable, Sendable, Hashable {
    public var id: String
    public var title: String
    public var text: String
    public var profile: MeetingPrivacyProfile?
    public init(id: String, title: String, text: String, profile: MeetingPrivacyProfile? = nil) {
        self.id = id; self.title = title; self.text = text; self.profile = profile
    }
}

/// Standard-Meeting im Sync: Titel, Start, Profil, Transkript und Metadaten (letzte Fassung gewinnt). Die Notizen laufen
/// einzeln als `SyncMeetingNote` (Absatz-Merge). POINT/Kunde werden verweigert.
public struct SyncMeeting: Codable, Sendable, Hashable {
    public struct Segment: Codable, Sendable, Hashable {
        public var index: Int
        public var start: Double
        public var end: Double
        public var speaker: String?
        public var text: String
        public init(index: Int, start: Double, end: Double, speaker: String? = nil, text: String) {
            self.index = index; self.start = start; self.end = end; self.speaker = speaker; self.text = text
        }
    }
    public var id: String
    public var title: String
    /// Start (Sekunden seit 1970)
    public var started: Double
    public var profile: MeetingPrivacyProfile
    public var segments: [Segment]
    /// Metadaten aus TellMeetings (JSON: Ende, Einwilligung, Teilnehmer, Marker, Zeitanker), hier undurchsichtig
    public var meta: String?
    public init(id: String, title: String, started: Double, profile: MeetingPrivacyProfile, segments: [Segment] = [], meta: String? = nil) {
        self.id = id; self.title = title; self.started = started; self.profile = profile; self.segments = segments; self.meta = meta
    }
}

/// Was ein Gerät teilt: Wörterbuch (Begriffe + Aliase), Snippets, nicht geschützte Meetings mit ihren Notizen und
/// Textdokumente.
public struct SyncSnapshot: Sendable, Equatable {
    public var glossary: LocalGlossaryData
    public var snippets: [SyncSnippet]
    public var notes: [SyncMeetingNote]
    public var documents: [SyncTextDocument]
    public var meetings: [SyncMeeting]
    public init(glossary: LocalGlossaryData = LocalGlossaryData(), snippets: [SyncSnippet] = [], notes: [SyncMeetingNote] = [],
                documents: [SyncTextDocument] = [], meetings: [SyncMeeting] = []) {
        self.glossary = glossary
        self.snippets = snippets.sorted { $0.id < $1.id }
        self.notes = notes.sorted { $0.id < $1.id }
        self.documents = documents.sorted { $0.id < $1.id }
        self.meetings = meetings.sorted { $0.id < $1.id }
    }
}

public enum SyncExport {
    public struct Staged: Sendable, Equatable {
        /// neue Versionen im Replikat (neu, geändert, gelöscht)
        public var changed = 0
        /// POINT-/Kunde-Notizen, die nicht in den Export durften
        public var refused = 0
    }

    /// Empfangene Änderungen nur dort übernehmen, wo der lokale Eintrag seit Rundenbeginn unverändert ist.
    public static func applyingPeerChanges<Value: Equatable, ID: Hashable>(
        from baseline: [Value], to received: [Value], onto current: [Value], id: (Value) -> ID
    ) -> [Value] {
        let before = Dictionary(grouping: baseline, by: id)
        let remote = Dictionary(grouping: received, by: id)
        let local = Dictionary(grouping: current, by: id)
        let changed = Set(before.keys).union(remote.keys).filter { before[$0] != remote[$0] && before[$0] == local[$0] }
        return current.filter { !changed.contains(id($0)) } + received.filter { changed.contains(id($0)) }
    }

    private static func encode<T: Encodable>(_ v: T) -> Data? {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        return try? e.encode(v)
    }

    /// Lokalen Stand gegen das Replikat buchen. Das Replikat ist der zuletzt angewendete Stand: was dort lebt und lokal
    /// fehlt, wurde lokal gelöscht (Grabstein). Deshalb nach jedem Abgleich `snapshot(of:)` lokal anwenden.
    @discardableResult
    public static func stage(_ s: SyncSnapshot, into r: inout SyncReplica, includesMeetings: Bool = true,
                             includesDocuments: Bool = false) -> Staged {
        (try? stageStrict(s, into: &r, includesMeetings: includesMeetings, includesDocuments: includesDocuments)) ?? Staged()
    }

    /// Strenger Pfad für Speicher/Sync: unlesbare oder nicht kodierbare Einträge brechen mit explizitem Fehler ab,
    /// statt still als gelöscht zu gelten. Auf POINT/Kunde verschärfte Einträge werden sofort gesperrt und aus der
    /// Warteschlange entfernt.
    @discardableResult
    public static func stageStrict(_ s: SyncSnapshot, into r: inout SyncReplica, includesMeetings: Bool = true,
                                   includesDocuments: Bool = false) throws -> Staged {
        // Unlesbare Einträge (korrupt oder neueres Schema eines anderen Geräts) fehlen lokal nur, weil sie nie
        // angewendet werden konnten. Vor jeder Mutation abbrechen, statt sie unten als „lokal gelöscht" zu begraben
        // und den Grabstein an alle Geräte zu senden.
        for rec in r.live(.snippet) { try requireReadable(SyncSnippet.self, rec) }
        if includesDocuments { for rec in r.live(.document) { try requireReadable(SyncTextDocument.self, rec) } }
        if includesMeetings { for rec in r.live(.meeting) { try requireReadable(SyncMeeting.self, rec) } }
        let before = r.clock
        var refused = 0
        GlossarySync.record(s.glossary, into: &r)
        if includesDocuments {
            var docs: [String: (Data, MeetingPrivacyProfile?)] = [:]
            var blockedDocs: [String: MeetingPrivacyProfile] = [:]
            for d in s.documents {
                if let p = d.profile, !SyncReplica.isSyncable(p) {
                    refused += 1
                    blockedDocs[d.id] = p
                    continue
                }
                let key = SyncRecord.Key(kind: .document, id: d.id)
                guard let data = encode(d) else { throw SyncEngine.Failure.unencodableRecord(key) }
                docs[d.id] = (data, d.profile)
            }
            for (id, p) in blockedDocs { r.protect(document: id, profile: p) }
            for id in docs.keys { r.releasePrivacyLock(document: id) }
            for (id, v) in docs.sorted(by: { $0.key < $1.key }) where r.value(.document, id) != v.0 {
                _ = try r.put(.document, id, v.0, profile: v.1)
            }
            for rec in r.live(.document) where docs[rec.key.id] == nil {
                // lokal gelöscht/geschützt: Sperre merken und Grabstein senden; alte Warteschlangen-Inhalte fallen weg
                r.lockPrivacy(document: rec.key.id, profile: .point)
                r.delete(.document, rec.key.id)
            }
        }

        var snippets: [String: Data] = [:]
        for sn in s.snippets {
            let key = SyncRecord.Key(kind: .snippet, id: sn.id)
            guard let d = encode(sn) else { throw SyncEngine.Failure.unencodableRecord(key) }
            snippets[sn.id] = d
        }
        for (id, d) in snippets.sorted(by: { $0.key < $1.key }) where r.value(.snippet, id) != d { _ = try r.put(.snippet, id, d) }
        for rec in r.live(.snippet) where snippets[rec.key.id] == nil { r.delete(.snippet, rec.key.id) }

        // Clients ohne lokale Meetings dürfen fremde Meetings und Notizen nicht als gelöscht buchen.
        guard includesMeetings else { return Staged(changed: Int(r.clock - before), refused: refused) }
        var blocked: [String: MeetingPrivacyProfile] = [:]
        for m in s.meetings where !SyncReplica.isSyncable(m.profile) { blocked[m.id] = m.profile }
        for n in s.notes where !SyncReplica.isSyncable(n.profile) {
            if let old = blocked[n.meetingID], old.strictness >= n.profile.strictness { continue }
            blocked[n.meetingID] = n.profile
        }
        for (id, p) in blocked { r.protect(meeting: id, profile: p) }

        var meetings: [String: (Data, MeetingPrivacyProfile)] = [:]
        for m in s.meetings {
            guard blocked[m.id] == nil, SyncReplica.isSyncable(m.profile) else { refused += 1; continue }
            let key = SyncRecord.Key(kind: .meeting, id: m.id)
            guard let d = encode(m) else { throw SyncEngine.Failure.unencodableRecord(key) }
            meetings[m.id] = (d, m.profile)
        }
        for id in meetings.keys { r.releasePrivacyLock(meeting: id) }
        for (id, v) in meetings.sorted(by: { $0.key < $1.key }) where r.value(.meeting, id) != v.0 {
            _ = try r.put(.meeting, id, v.0, profile: v.1)
        }
        // fehlt lokal (gelöscht oder auf POINT/Kunde verschärft): Sperre setzen und Grabstein senden, damit die Kopie
        // auch drüben verschwindet; alte offene Warteschlangen-Inhalte werden so nie mehr hochgeladen.
        var owned = Set(meetings.keys)
        for rec in r.live(.meeting) where meetings[rec.key.id] == nil {
            r.lockPrivacy(meeting: rec.key.id, profile: .point)
            r.delete(.meeting, rec.key.id)
            owned.insert(rec.key.id)
        }

        var notes: [String: (Data, MeetingPrivacyProfile)] = [:]
        for n in s.notes {
            guard blocked[n.meetingID] == nil, SyncReplica.isSyncable(n.profile) else { refused += 1; continue }
            let key = SyncRecord.Key(kind: .meetingNote, id: n.id)
            guard let d = encode(n) else { throw SyncEngine.Failure.unencodableRecord(key) }
            notes[n.id] = (d, n.profile)
        }
        for (id, v) in notes.sorted(by: { $0.key < $1.key }) where r.value(.meetingNote, id) != v.0 {
            _ = try r.put(.meetingNote, id, v.0, profile: v.1)
        }
        // Grabstein nur für Notizen, deren Meeting dieses Gerät führt oder gerade löscht. Notizen ohne Meeting-Eintrag
        // (Notiz-Clients vor D-019) entscheidet weiter, wer sie führt.
        for rec in r.live(.meetingNote) where notes[rec.key.id] == nil {
            guard let p = rec.payload, let n = try? JSONDecoder().decode(SyncMeetingNote.self, from: p),
                  owned.contains(n.meetingID) || r.record(.meeting, n.meetingID) == nil else { continue }
            r.delete(.meetingNote, rec.key.id)
        }
        return Staged(changed: Int(r.clock - before), refused: refused)
    }

    private static func requireReadable<T: Decodable>(_ type: T.Type, _ rec: SyncRecord) throws {
        guard let p = rec.payload, (try? JSONDecoder().decode(type, from: p)) != nil else {
            throw SyncEngine.Failure.unreadableRecord(rec.key)
        }
    }

    /// Strenger Snapshot: jeder Eintrag muss lesbar/decodierbar sein; sonst expliziter Fehler statt stillem Verlust.
    public static func snapshotStrict(of r: SyncReplica) throws -> SyncSnapshot {
        let dec = JSONDecoder()
        func decode<T: Decodable>(_ type: T.Type, _ rec: SyncRecord) throws -> T {
            guard rec.isSyncable else { throw SyncEngine.Failure.unreadableRecord(rec.key) }
            guard let p = rec.payload, let v = try? dec.decode(type, from: p) else {
                throw SyncEngine.Failure.unreadableRecord(rec.key)
            }
            return v
        }
        var snippets: [SyncSnippet] = []
        for rec in r.live(.snippet) { snippets.append(try decode(SyncSnippet.self, rec)) }
        var notes: [SyncMeetingNote] = []
        for rec in r.live(.meetingNote) { notes.append(try decode(SyncMeetingNote.self, rec)) }
        var docs: [SyncTextDocument] = []
        for rec in r.live(.document) { docs.append(try decode(SyncTextDocument.self, rec)) }
        var meetings: [SyncMeeting] = []
        for rec in r.live(.meeting) { meetings.append(try decode(SyncMeeting.self, rec)) }
        return SyncSnapshot(glossary: GlossarySync.glossary(from: r), snippets: snippets, notes: notes, documents: docs, meetings: meetings)
    }

    /// Vollständigkeitsprüfung vor einer Snapshot-Verdichtung (inkl. nicht syncbarer/korrupter Reste).
    public static func validateSnapshot(_ r: SyncReplica) throws {
        for rec in r.records.values where !rec.isDeleted {
            guard rec.isSyncable else { throw SyncEngine.Failure.unreadableRecord(rec.key) }
        }
        _ = try snapshotStrict(of: r)
    }

    /// Zusammengeführter Stand aus dem Replikat (geschützte Profile auch hier noch einmal gefiltert).
    /// Kompatibler, nachsichtiger Lesepfad für UI/Aufrufer außerhalb des Syncs; TellSyncStore nutzt `snapshotStrict`.
    public static func snapshot(of r: SyncReplica) -> SyncSnapshot {
        if let strict = try? snapshotStrict(of: r) { return strict }
        let dec = JSONDecoder()
        let snippets = r.live(.snippet).compactMap { $0.payload.flatMap { try? dec.decode(SyncSnippet.self, from: $0) } }
        let notes = r.live(.meetingNote).filter(\.isSyncable)
            .compactMap { $0.payload.flatMap { try? dec.decode(SyncMeetingNote.self, from: $0) } }
        let docs = r.live(.document).filter(\.isSyncable)
            .compactMap { $0.payload.flatMap { try? dec.decode(SyncTextDocument.self, from: $0) } }
        let meetings = r.live(.meeting).filter(\.isSyncable)
            .compactMap { $0.payload.flatMap { try? dec.decode(SyncMeeting.self, from: $0) } }
        return SyncSnapshot(glossary: GlossarySync.glossary(from: r), snippets: snippets, notes: notes, documents: docs, meetings: meetings)
    }
}

extension GlossarySync {
    /// Zusammengeführtes Wörterbuch auf das lokale anwenden, ohne lokale Schreibvarianten mit gleicher ID zu verlieren
    /// („Graphql“ neben „GraphQL“ teilt sich einen Sync-Eintrag; die lokale Variante bleibt, solange der Eintrag lebt).
    public static func applying(_ merged: LocalGlossaryData, onto local: LocalGlossaryData) -> LocalGlossaryData {
        // lokale Reihenfolge bleibt (überlebende Begriffe), Neues von drüben kommt sortiert dahinter
        let ids = Set(merged.terms.map(termID))
        var terms = local.terms.filter { ids.contains(termID($0)) }
        let have = Set(terms.map(termID))
        terms += merged.terms.filter { !have.contains(termID($0)) }.sorted()
        return LocalGlossaryData(terms: terms, aliases: merged.aliases)
    }

    public static func applyingPeerChanges(from baseline: LocalGlossaryData, to received: LocalGlossaryData,
                                           onto current: LocalGlossaryData) -> LocalGlossaryData {
        let remote = applying(received, onto: baseline)
        let terms = SyncExport.applyingPeerChanges(from: baseline.terms, to: remote.terms, onto: current.terms, id: termID)
        var aliases = current.aliases
        for key in Set(baseline.aliases.keys).union(remote.aliases.keys) where current.aliases[key] == baseline.aliases[key] {
            aliases[key] = remote.aliases[key]
        }
        return LocalGlossaryData(terms: terms, aliases: aliases)
    }
}

// MARK: - Speicher

public final class TellSyncStore: @unchecked Sendable {
    public enum Failure: Error, Equatable {
        case notEnabled, writeFailed, invalidRemoteID, unreadableKey
        /// Ein unterbrochener Tresorwechsel ließ sich nicht auflösen (`.retired-*` liegt noch): keine Tresornutzung,
        /// bis er aufgelöst ist oder Sync ausgeschaltet wird.
        case vaultChangeUnresolved
        /// Ein Schlüsselwechsel läuft; parallele Sync-/Transportläufe werden abgewiesen.
        case rotationInProgress
        /// Ein Sync-/Transportlauf läuft; eine Rotation wird erst nach dessen Abschluss erlaubt.
        case syncInProgress
        /// Neue verschlüsselte Rotationsdateien haben den Roundtrip-Lesetest nicht bestanden.
        case rotationVerificationFailed
        /// Ein gesperrtes POINT/Kunde-Inhaltselement darf den lokalen Spiegel/Transport nicht verlassen.
        case privacyBlocked
    }

    public struct Round: Sendable {
        public var staged: SyncExport.Staged
        public var report: SyncEngine.Report
        /// Zusammengeführter Stand: lokal anwenden (Wörterbuch, Snippets, Meetings, Notizen, Dokumente)
        public var snapshot: SyncSnapshot
        /// Replikat-Datei war beschädigt oder fremd: frisch aus dem Spiegel aufgebaut
        public var recovered: Bool
        /// Spiegel wurde zu einem Snapshot verdichtet (abgedeckte Blobs)
        public var compacted: Int
    }

    public let dir: URL
    public let device: String
    /// Ab so vielen Blobs im Spiegel verdichten (Tests setzen kleiner)
    public var compactionThreshold = SyncEngine.compactionThreshold
    private let lock = NSLock()
    /// Transport-ID → vorgerückter Sequenz-Cursor, der erst nach erfolgreichem `receive` + `apply` gespeichert wird.
    /// Bis dahin bleibt der gespeicherte Cursor vor den neuen Blobs (ein Absturz dazwischen listet sie nur erneut).
    private var pendingCursors: [String: String?] = [:]
    /// Schutz gegen parallele Sync-/Transportläufe während einer Rotation (und umgekehrt).
    private var activeOperations = 0
    private var rotationInProgress = false
    /// Nur für Tests: läuft unmittelbar vor dem Schreiben eines neuen Tresorschlüssels (simuliert vollen Speicher).
    var willWriteNewVaultKey: (() throws -> Void)?
    /// Nur für Tests: läuft nach dem Schreiben/Verifizieren der neuen Rotationsdateien, vor dem Schlüsseltausch.
    var willFinishRotation: (() throws -> Void)?
    /// Nur für Tests: läuft nach dem atomaren Schlüsseltausch, vor dem Einhängen des neuen Stands (simuliert Absturz).
    var willInstallRotation: (() throws -> Void)?

    static let replicaMagic = Data("TSR2".utf8)

    private let deviceOnly: @Sendable () -> Bool

    public init(dir: URL, device: String, deviceOnly: @escaping @Sendable () -> Bool = { false }) {
        self.deviceOnly = deviceOnly
        self.dir = dir
        self.device = device
        // Vor jeder Tresornutzung: ein durch Prozessabbruch unterbrochener Tresorwechsel wird aufgelöst. Gelingt das
        // nicht, wirft jede Tresoroperation, bis er aufgelöst ist.
        lock.withLock { try? settleInterruptedVaultChangeLocked() }
    }

    var keyURL: URL { dir.appendingPathComponent("sync.key") }
    var replicaURL: URL { dir.appendingPathComponent("replica.tsr") }
    var remotesDir: URL { dir.appendingPathComponent("remotes", isDirectory: true) }
    /// Lokaler Spiegel aller bekannten versiegelten Blobs (Quelle und Ziel jedes Transports)
    public var blobs: FolderTransport { FolderTransport(dir: dir.appendingPathComponent("blobs", isDirectory: true)) }

    // MARK: Schlüssel

    public var transferAllowed: Bool { !deviceOnly() }

    public var isEnabled: Bool { key() != nil }

    /// 16-Byte-Wurzel (12 Wörter). Alte 32-Byte-Schlüssel (iCloud-Passphrase, vor D-017) gelten als aus.
    public func key() -> SyncKey? {
        guard let d = try? Data(contentsOf: keyURL), d.count == SyncKey.rootBytes else { return nil }
        return try? SyncKey(rootData: d)
    }

    /// Der aktive Schlüssel, streng gelesen: `nil` nur, wenn `sync.key` fehlt (`ENOENT`). Jeder andere Lesefehler und
    /// jeder ungültige Inhalt wirft, damit niemand „kein Schlüssel“ mit „Schlüssel gerade unlesbar“ verwechselt.
    public func activeKey() throws -> SyncKey? {
        let d: Data
        do {
            d = try Data(contentsOf: keyURL)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
        guard d.count == SyncKey.rootBytes else { throw Failure.unreadableKey }
        return try SyncKey(rootData: d)
    }

    /// Sync einschalten (oder Tresor wechseln: dann beginnen Replikat, Spiegel und Transport-Stände neu).
    /// Ein Tresorwechsel ist atomar: Replikat, Spiegel und Transport-Stände werden erst in `.retired-<uuid>` beiseitegelegt
    /// (mit dem Tresor, dem sie gehören), dann wird der neue Schlüssel geschrieben. Scheitert das, kommt der alte Stand
    /// geprüft zurück; die Sicherung geht nur, wenn wirklich alles wieder an seinem Platz ist. Stirbt der Prozess
    /// dazwischen, löst `settleInterruptedVaultChangeLocked` den Wechsel vor der nächsten Tresornutzung auf.
    public func enable(key: SyncKey) throws {
        try lock.withLock {
            try settleInterruptedVaultChangeLocked()
            let fm = FileManager.default
            let old = self.key()
            guard old?.vaultID != key.vaultID else {
                try Self.atomicWrite(key.rootData, to: keyURL, excludedFromBackup: true)
                return
            }
            let retired = dir.appendingPathComponent("\(Self.retiredPrefix)\(UUID().uuidString)", isDirectory: true)
            var moved: [(from: URL, to: URL)] = []
            do {
                for u in [replicaURL, blobs.dir, remotesDir] where fm.fileExists(atPath: u.path) {
                    if moved.isEmpty {
                        try fm.createDirectory(at: retired, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                        // Wem der Stand gehört: entscheidet nach einem Abbruch, ob er zurückkommt oder geht.
                        try Self.atomicWrite(Data((old?.vaultID ?? "").utf8), to: retired.appendingPathComponent(Self.retiredOwnerFile))
                    }
                    let target = retired.appendingPathComponent(u.lastPathComponent)
                    guard rename(u.path, target.path) == 0 else { throw Failure.writeFailed }
                    moved.append((u, target))
                }
                try willWriteNewVaultKey?()
                try Self.atomicWrite(key.rootData, to: keyURL, excludedFromBackup: true)
                pendingCursors = [:]
            } catch {
                if Self.moveBack(moved) { try? fm.removeItem(at: retired) }
                throw error
            }
            // Der alte Stand ist ab hier ungültig; was nicht gelöscht werden kann, räumt die nächste Auflösung weg.
            try? fm.removeItem(at: retired)
            try settleInterruptedVaultChangeLocked()
        }
    }

    static let retiredPrefix = ".retired-"
    /// Staging eines laufenden Schlüsselwechsels: neuer Spiegel/Replikat vollständig verifiziert, aber noch nicht aktiv.
    static let rotatingPrefix = ".rotate-"
    /// Datei in `.retired-<uuid>`/`.rotate-<uuid>`: Tresor-ID des Schlüssels, dem der Stand gehört (leer: kein Schlüssel).
    static let retiredOwnerFile = "owner"

    /// Was `enable` in `owner` schreibt: leer (kein Schlüssel vorher) oder eine Tresor-ID (32 Hex, klein).
    static func isRetiredOwner(_ owner: String) -> Bool {
        owner.isEmpty || (owner.utf8.count == 32 && owner.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
    }

    /// Rück-Renames, jeder geprüft. `false`, sobald einer scheitert (die Sicherung bleibt dann liegen).
    private static func moveBack(_ moved: [(from: URL, to: URL)]) -> Bool {
        var complete = true
        for item in moved.reversed() where rename(item.to.path, item.from.path) != 0 { complete = false }
        return complete
    }

    /// Löst einen unterbrochenen Tresorwechsel anhand des tatsächlich aktiven Schlüssels auf: Gehört die Sicherung dem
    /// aktiven Tresor (der neue Schlüssel wurde nie geschrieben), kommt sie zurück, aber nur auf freie Plätze. Gehört sie
    /// einem anderen, ist sie ungültig und geht. Ist der Schlüssel unlesbar, die Sicherung ohne lesbare Herkunft oder
    /// kommt sie nicht vollständig zurück (Rück-Rename scheitert, Platz belegt), bleibt alles liegen und das wirft
    /// `vaultChangeUnresolved`: Wer dann weiterarbeitet, schriebe ein neues Replikat über den Platz des alten.
    private func settleInterruptedVaultChangeLocked() throws {
        let fm = FileManager.default
        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: dir.path)
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return
        } catch {
            // Unlesbar ist nicht leer: eine Sicherung könnte darin liegen.
            throw Failure.vaultChangeUnresolved
        }
        let hasRotation = names.contains(where: { $0.hasPrefix(Self.rotatingPrefix) })
        guard names.contains(where: { $0.hasPrefix(Self.retiredPrefix) }) || hasRotation else { return }
        let active: String
        do {
            active = try activeKey()?.vaultID ?? ""
        } catch {
            throw Failure.vaultChangeUnresolved
        }
        var unresolved = false
        // Unterbrochene Rotation: neuer Stand liegt vollständig in `.rotate-*`, der neue Schlüssel ist aktiv.
        // Gehört die Sicherung noch dem alten Schlüssel (Abbruch vor dem Schlüsseltausch), wird sie verworfen.
        for name in names where name.hasPrefix(Self.rotatingPrefix) {
            let staging = dir.appendingPathComponent(name, isDirectory: true)
            let raw = try? Data(contentsOf: staging.appendingPathComponent(Self.retiredOwnerFile))
            let fileOwner = raw.flatMap { String(data: $0, encoding: .utf8) }
                .flatMap { Self.isRetiredOwner($0) && !$0.isEmpty ? $0 : nil }
            // Der Verzeichnisname trägt die Ziel-Tresor-ID als Fallback (Crash direkt nach mkdir, vor `owner`).
            let stem = String(name.dropFirst(Self.rotatingPrefix.count))
            let nameOwner: String? = stem.count > 33 && stem[stem.index(stem.startIndex, offsetBy: 32)] == "-"
                ? String(stem.prefix(32)) : nil
            let owner = fileOwner ?? (nameOwner.flatMap { Self.isRetiredOwner($0) ? $0 : nil })
            guard let owner else {
                unresolved = true
                continue
            }
            guard owner == active else {
                try? fm.removeItem(at: staging)
                continue
            }
            pendingCursors = [:]
            var complete = true
            for u in [replicaURL, blobs.dir] {
                let staged = staging.appendingPathComponent(u.lastPathComponent)
                if fm.fileExists(atPath: staged.path) {
                    if fm.fileExists(atPath: u.path) {
                        do { try fm.removeItem(at: u) } catch { complete = false; continue }
                    }
                    do { try fm.moveItem(at: staged, to: u) } catch { complete = false }
                } else if !fm.fileExists(atPath: u.path) {
                    complete = false
                }
            }
            if fm.fileExists(atPath: remotesDir.path), (try? fm.removeItem(at: remotesDir)) == nil { complete = false }
            if complete { try? fm.removeItem(at: staging) } else { unresolved = true }
        }
        for name in names where name.hasPrefix(Self.retiredPrefix) {
            let retired = dir.appendingPathComponent(name, isDirectory: true)
            guard let raw = try? Data(contentsOf: retired.appendingPathComponent(Self.retiredOwnerFile)),
                  let owner = String(data: raw, encoding: .utf8), Self.isRetiredOwner(owner) else {
                unresolved = true
                continue
            }
            guard owner == active else {
                try? fm.removeItem(at: retired)
                continue
            }
            var moved: [(from: URL, to: URL)] = []
            var complete = true
            for u in [replicaURL, blobs.dir, remotesDir] {
                let kept = retired.appendingPathComponent(u.lastPathComponent)
                guard fm.fileExists(atPath: kept.path) else { continue }
                guard !fm.fileExists(atPath: u.path) else { complete = false; continue }
                moved.append((u, kept))
            }
            for item in moved where rename(item.to.path, item.from.path) != 0 { complete = false }
            if complete { try? fm.removeItem(at: retired) } else { unresolved = true }
        }
        if unresolved { throw Failure.vaultChangeUnresolved }
    }

    /// Aus: Schlüssel, Replikat, Spiegel, Transport-Stände und beiseitegelegte Tresorstände weg (lokale Wörter, Snippets
    /// und Notizen bleiben). Damit endet auch ein ungeklärter Tresorwechsel.
    public func disable() {
        lock.withLock {
            let fm = FileManager.default
            let retired = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasPrefix(Self.retiredPrefix) || $0.hasPrefix(Self.rotatingPrefix) }
                .map { dir.appendingPathComponent($0, isDirectory: true) }
            for u in [keyURL, replicaURL, blobs.dir, remotesDir, dir.appendingPathComponent("dictations"),
                      dir.appendingPathComponent("bridge")] + retired { try? fm.removeItem(at: u) }
            pendingCursors = [:]
        }
    }

    private func beginRotationLocked() throws {
        guard !deviceOnly() else { throw Failure.notEnabled }
        if rotationInProgress { throw Failure.rotationInProgress }
        if activeOperations > 0 { throw Failure.syncInProgress }
        try settleInterruptedVaultChangeLocked()
        guard key() != nil else { throw Failure.notEnabled }
        rotationInProgress = true
    }

    private func endRotationLocked() { rotationInProgress = false }

    private func beginOperationLocked() throws {
        guard !deviceOnly() else { throw Failure.notEnabled }
        if rotationInProgress { throw Failure.rotationInProgress }
        try settleInterruptedVaultChangeLocked()
        activeOperations += 1
    }

    private func endOperationLocked() { activeOperations = max(0, activeOperations - 1) }

    /// „Sync-Key wechseln“ (Gerät entfernen wie bei Obsidian): neuer Tresor mit allen Einträgen als Snapshot, alter
    /// Spiegel und Transport-Stände weg. Rückgabe: alter Schlüssel, damit der Aufrufer den alten Tresor leert
    /// (`SyncReplicator.wipe`). Andere Geräte müssen danach mit den neuen 12 Wörtern neu koppeln.
    ///
    /// Synchroner Pfad: zieht vor der Rotation den vollständigen lokalen Spiegel in das Replikat ein (was `replicate`
    /// bereits geholt hat) und schreibt/verifiziert den neuen Tresor vollständig in `.rotate-*`, bevor der alte
    /// Schlüssel oder alte Dateien ersetzt werden. Der asynchrone Overload zieht zusätzlich alle übergebenen Remote-
    /// Transporte vorher ab und ist gegen parallele Sync-Läufe gesperrt.
    @discardableResult
    public func rotateKey(to new: SyncKey = .random(), now: Double = Date().timeIntervalSince1970) throws -> SyncKey {
        try lock.withLock {
            try beginRotationLocked()
            defer { endRotationLocked() }
            return try rotateKeyLocked(to: new, now: now)
        }
    }

    /// Rotation mit Netz-Abgleich davor: jeder Transport wird zuerst in den lokalen Spiegel gezogen und mitgemergt,
    /// damit fremde Geräte-Änderungen nicht verloren gehen. Scheitert der Abruf, bleibt der alte Schlüssel aktiv.
    @discardableResult
    public func rotateKey(to new: SyncKey = .random(), now: Double = Date().timeIntervalSince1970,
                          remotes: [(id: String, transport: any SyncTransport)],
                          gate: SyncTransferGate = SyncTransferGate()) async throws -> SyncKey {
        try lock.withLock { try beginRotationLocked() }
        defer { lock.withLock { endRotationLocked() } }
        for r in remotes {
            guard Self.validRemoteID(r.id) else { throw Failure.invalidRemoteID }
            _ = try await replicateImpl(with: r.transport, id: r.id, gate: gate)
        }
        return try lock.withLock { try rotateKeyLocked(to: new, now: now) }
    }

    private func rotateKeyLocked(to new: SyncKey, now: Double) throws -> SyncKey {
        try settleInterruptedVaultChangeLocked()
        guard let old = key() else { throw Failure.notEnabled }
        var (replica, _) = loadReplica(key: old)
        replica.dropPrivacyBlockedRecords()
        // Aktuellen Spiegel-Stand vollständig einlesen/mergen, bevor irgendetwas kopiert oder ersetzt wird.
        _ = try SyncEngine.receive(&replica, via: blobs, key: old, now: now)
        try SyncExport.validateSnapshot(replica)
        var fresh = SyncReplica(device: freshReplicaDeviceID())
        fresh.privacyLocks = replica.privacyLocks
        fresh.merge(replica.records.values.filter(\.isSyncable))
        fresh.dropPrivacyBlockedRecords()
        fresh.dropExpiredTombstones(now: now)

        let fm = FileManager.default
        let staging = dir.appendingPathComponent("\(Self.rotatingPrefix)\(new.vaultID)-\(UUID().uuidString)", isDirectory: true)
        let previousKey = key()?.vaultID
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Self.atomicWrite(Data(new.vaultID.utf8), to: staging.appendingPathComponent(Self.retiredOwnerFile))
            let stagedBlobsDir = staging.appendingPathComponent(blobs.dir.lastPathComponent)
            try fm.createDirectory(at: stagedBlobsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let stagedBlobs = FolderTransport(dir: stagedBlobsDir)
            let records = fresh.records.values.sorted { $0.key < $1.key }
            for chunk in try SyncEngine.splitEncoded(records).chunks where !chunk.records.isEmpty {
                let bundle = ChangeBundle(id: UUID().uuidString, device: fresh.device, records: chunk.records)
                let name = SyncEngine.randomName()
                let sealed = try SyncEnvelope.sealPreencoded(id: bundle.id, device: bundle.device,
                                                             encodedRecords: chunk.encoded, snapshot: nil, key: new)
                guard sealed.count <= SyncBlobName.maxBytes else { throw SyncEnvelope.Failure.tooLarge }
                try stagedBlobs.upload(name, sealed)
                // Roundtrip-Lesetest: erst wenn der neue Blob zurückgelesen und mit dem neuen Schlüssel exakt
                // denselben Inhalt öffnet, gilt er als vollständig geschrieben.
                guard let back = try? stagedBlobs.download(name), back == sealed,
                      let opened = try? SyncEnvelope.open(back, key: new), opened == bundle else {
                    throw Failure.rotationVerificationFailed
                }
                fresh.apply(bundle)
                fresh.seenBlobs.insert(name)
            }
            let outfitting = try Self.encryptedReplica(fresh, key: new, device: device)
            let stagedReplica = staging.appendingPathComponent(replicaURL.lastPathComponent)
            try Self.atomicWrite(outfitting, to: stagedReplica)
            guard let readBack = try? Data(contentsOf: stagedReplica),
                  let checked = try? Self.decryptReplica(readBack, key: new, device: device),
                  checked.device == fresh.device, checked.digest == fresh.digest else {
                throw Failure.rotationVerificationFailed
            }
            try willFinishRotation?()
            try willWriteNewVaultKey?()
            // Ab hier ist der neue Schlüssel atomar gesetzt. Der alte Stand wird erst jetzt bewegt; stürzt der
            // Prozess dazwischen ab, hängt `settleInterruptedVaultChangeLocked` den verifizierten Stand ein.
            try Self.atomicWrite(new.rootData, to: keyURL, excludedFromBackup: true)
            pendingCursors = [:]
            try willInstallRotation?()
            do {
                try installRotatedVaultLocked(staging: staging, old: old)
            } catch {
                // Schlüssel ist bereits neu: Staging für die nächste Auflösung liegen lassen.
                throw error
            }
            pendingCursors = [:]
            return old
        } catch {
            // Scheitern vor dem Schlüsseltausch (z. B. volle Platte): Staging entfernen, alter Tresor bleibt intakt.
            if key()?.vaultID == previousKey { try? fm.removeItem(at: staging) }
            throw error
        }
    }

    private func installRotatedVaultLocked(staging: URL, old: SyncKey) throws {
        let fm = FileManager.default
        let retired = dir.appendingPathComponent("\(Self.retiredPrefix)\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: retired, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.atomicWrite(Data(old.vaultID.utf8), to: retired.appendingPathComponent(Self.retiredOwnerFile))
        for u in [replicaURL, blobs.dir, remotesDir] where fm.fileExists(atPath: u.path) {
            let target = retired.appendingPathComponent(u.lastPathComponent)
            guard rename(u.path, target.path) == 0 else { throw Failure.writeFailed }
        }
        for u in [replicaURL, blobs.dir] {
            let staged = staging.appendingPathComponent(u.lastPathComponent)
            if fm.fileExists(atPath: staged.path) {
                if fm.fileExists(atPath: u.path) { try fm.removeItem(at: u) }
                try fm.moveItem(at: staged, to: u)
            } else if !fm.fileExists(atPath: u.path) {
                throw Failure.rotationVerificationFailed
            }
        }
        try? fm.removeItem(at: staging)
        try? fm.removeItem(at: retired)
    }

    // MARK: Replikat (versiegelt, 0600, atomar)

    private func freshReplicaDeviceID() -> String {
        "\(device)#\(UUID().uuidString.prefix(8))"
    }

    private static func encryptedReplica(_ r: SyncReplica, key k: SyncKey, device: String) throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        let box = try AES.GCM.seal(try e.encode(r), using: k.replicaKey, authenticating: replicaMagic + Data(device.utf8))
        guard let c = box.combined else { throw Failure.writeFailed }
        return replicaMagic + c
    }

    private static func decryptReplica(_ d: Data, key k: SyncKey, device: String) throws -> SyncReplica {
        guard d.count > 4 + 28, d.prefix(4) == replicaMagic,
              let box = try? AES.GCM.SealedBox(combined: d.dropFirst(4)),
              let plain = try? AES.GCM.open(box, using: k.replicaKey, authenticating: replicaMagic + Data(device.utf8)),
              let r = try? JSONDecoder().decode(SyncReplica.self, from: plain) else { throw Failure.unreadableKey }
        return r
    }

    /// Replikat laden. Fehlt die Datei: neu mit frischer Epoche. Beschädigt/manipuliert/fremder Tresor: neu und
    /// `recovered` (der Spiegel liefert alle Blobs beim nächsten Abgleich wieder, Mischen ist idempotent).
    public func loadReplica(key k: SyncKey) -> (replica: SyncReplica, recovered: Bool) {
        guard let d = try? Data(contentsOf: replicaURL) else { return (SyncReplica(device: freshReplicaDeviceID()), false) }
        guard let r = try? Self.decryptReplica(d, key: k, device: device),
              r.device == device || r.device.hasPrefix(device + "#")
        else { return (SyncReplica(device: freshReplicaDeviceID()), true) }
        return (r, false)
    }

    public func saveReplica(_ r: SyncReplica, key k: SyncKey) throws {
        try Self.atomicWrite(try Self.encryptedReplica(r, key: k, device: device), to: replicaURL)
    }

    // MARK: Abgleich Replikat ↔ Spiegel

    /// Lokalen Stand einmal buchen und in den Spiegel schreiben, bevor ein Transport startklar ist.
    @discardableResult
    public func stage(local: SyncSnapshot, includesMeetings: Bool = true, includesDocuments: Bool = false) throws -> Round {
        try lock.withLock {
            guard !rotationInProgress else { throw Failure.rotationInProgress }
            return try stageLocked(local, includesMeetings: includesMeetings, includesDocuments: includesDocuments)
        }
    }

    private func stageLocked(_ local: SyncSnapshot, includesMeetings: Bool = true, includesDocuments: Bool = false) throws -> Round {
        try settleInterruptedVaultChangeLocked()
        guard let key = key() else { throw Failure.notEnabled }
        var (replica, recovered) = loadReplica(key: key)
        replica.dropPrivacyBlockedRecords()
        let staged = try SyncExport.stageStrict(local, into: &replica, includesMeetings: includesMeetings, includesDocuments: includesDocuments)
        let snapshot = try SyncExport.snapshotStrict(of: replica)
        _ = try purgeBlockedBlobsLocked(&replica, key: key)
        var report = SyncEngine.Report()
        (report.sent, report.oversized) = try SyncEngine.sendReporting(&replica, via: blobs, key: key)
        try saveReplica(replica, key: key)
        return Round(staged: staged, report: report, snapshot: snapshot, recovered: recovered, compacted: 0)
    }

    /// Alte, noch nicht hochgeladene Spiegel-Blobs mit POINT/Kunde-Inhalt sofort entfernen und zum gezielten
    /// Remote-Löschen vormerken; übrige Einträge daraus bleiben erhalten und werden erneut eingereiht.
    @discardableResult
    private func purgeBlockedBlobsLocked(_ replica: inout SyncReplica, key: SyncKey, requeueSafe: Bool = true) throws -> Bool {
        guard !replica.privacyLocks.isEmpty else { return false }
        var removed = false
        var requeue: [SyncRecord.Key] = []
        var gone: [String] = []
        var remoteTargets: [String] = []
        for name in try blobs.names() {
            guard let data = try? blobs.read(name), let bundle = try? SyncEnvelope.open(data, key: key) else { continue }
            guard bundle.records.contains(where: { replica.privacyLocks.blocks($0) }) else { continue }
            try blobs.remove([name])
            gone.append(name)
            remoteTargets.append(name)
            if let covers = bundle.snapshot?.covers { remoteTargets.append(contentsOf: covers) }
            removed = true
            if requeueSafe {
                for rec in bundle.records where !replica.privacyLocks.blocks(rec) {
                    if replica.records[rec.key] != nil { requeue.append(rec.key) }
                }
            }
        }
        if !gone.isEmpty {
            replica.seenBlobs.remove(gone)
            for n in gone { replica.snapshotHeads[n] = nil }
        }
        if !remoteTargets.isEmpty {
            replica.blockedBlobs.formUnion(remoteTargets)
        }
        if !requeue.isEmpty { replica.requeue(requeue) }
        return removed
    }

    /// Der lokale Export wurde bereits gebucht. Der empfangene Stand wird erst nach erfolgreichem Anwenden gespeichert;
    /// danach wird der Spiegel bei Bedarf verdichtet.
    public func receive(after staged: Round, now: Double = Date().timeIntervalSince1970, apply: (SyncSnapshot) throws -> Void) throws -> Round {
        try lock.withLock {
            guard !rotationInProgress else { throw Failure.rotationInProgress }
            return try receiveLocked(after: staged, now: now, apply: apply)
        }
    }

    private func receiveLocked(after staged: Round, now: Double = Date().timeIntervalSince1970, apply: (SyncSnapshot) throws -> Void) throws -> Round {
        try settleInterruptedVaultChangeLocked()
        guard let key = key() else { throw Failure.notEnabled }
        var (replica, recovered) = loadReplica(key: key)
        replica.dropPrivacyBlockedRecords()
        var report = try SyncEngine.receive(&replica, via: blobs, key: key, now: now)
        report.sent = staged.report.sent
        report.oversized = staged.report.oversized
        _ = try purgeBlockedBlobsLocked(&replica, key: key, requeueSafe: false)
        let snapshot = try SyncExport.snapshotStrict(of: replica)
        try apply(snapshot)
        let compacted = try SyncEngine.compact(&replica, via: blobs, key: key, now: now, threshold: compactionThreshold)
        try saveReplica(replica, key: key)
        try commitPendingCursors(vaultID: key.vaultID)
        return Round(staged: staged.staged, report: report, snapshot: snapshot,
                     recovered: staged.recovered || recovered, compacted: compacted)
    }

    /// Ein Durchgang gegen den lokalen Spiegel.
    @discardableResult
    public func commit(local: SyncSnapshot, includesDocuments: Bool = false, apply: (SyncSnapshot) throws -> Void) throws -> Round {
        try lock.withLock {
            guard !rotationInProgress else { throw Failure.rotationInProgress }
            let staged = try stageLocked(local, includesDocuments: includesDocuments)
            return try receiveLocked(after: staged, apply: apply)
        }
    }

    // MARK: Spiegel ↔ Transport

    static func validRemoteID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" || $0 == "_" }
    }

    func remoteState(_ id: String) -> RemoteSyncState {
        guard let d = try? Data(contentsOf: remoteStateURL(id)),
              let s = try? JSONDecoder().decode(RemoteSyncState.self, from: d) else { return RemoteSyncState() }
        return s
    }

    private func remoteStateURL(_ id: String) -> URL { remotesDir.appendingPathComponent("\(id).json") }

    private func writeRemoteState(_ state: RemoteSyncState, id: String) throws {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        try Self.atomicWrite(try e.encode(state), to: remoteStateURL(id))
    }

    /// Gespeicherter Sequenz-Cursor eines Transports (ohne noch nicht angewendete Vorrückungen)
    public func committedCursor(_ id: String) -> String? { lock.withLock { remoteState(id).cursor } }

    /// Nach erfolgreichem Anwenden: vorgerückte Cursor festschreiben (Aufrufer hält `lock`).
    private func commitPendingCursors(vaultID: String) throws {
        guard self.key()?.vaultID == vaultID else { pendingCursors = [:]; return }
        for (id, cursor) in pendingCursors.sorted(by: { $0.key < $1.key }) {
            var state = remoteState(id)
            state.cursor = cursor
            try writeRemoteState(state, id: id)
            pendingCursors[id] = nil
        }
    }

    /// Das Profil kann sich zwischen zwei Seiten oder nach dem Auflisten ändern.
    /// Auch ein bereits gestarteter Schlüsselwechsel prüft vor jedem Zugriff erneut.
    private struct GuardedRemote: SyncTransport {
        let remote: any SyncTransport
        let deviceOnly: @Sendable () -> Bool
        var durableCursor: Bool { remote.durableCursor }

        private func check() throws {
            try Task.checkCancellation()
            guard !deviceOnly() else { throw CancellationError() }
        }

        func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?) {
            try check()
            return try await remote.list(after: cursor)
        }
        func download(_ name: String) async throws -> Data {
            try check()
            return try await remote.download(name)
        }
        func upload(_ name: String, _ data: Data) async throws {
            try check()
            try await remote.upload(name, data)
        }
        func delete(names: [String]) async throws {
            try check()
            try await remote.delete(names: names)
        }
    }

    /// Letzte Verteidigung gegen das Hochladen eines inzwischen gesperrten POINT/Kunde-Inhalts (z. B. wenn eine
    /// Verschärfung parallel zu einem laufenden Transport eintrifft). Bereits in `SyncReplicator` aus denselben Bytes
    /// entschlüsselte Bündel vermeiden mehrfaches AES-GCM-Öffnen; unbekannte Blobs werden weiter strikt geöffnet.
    private struct PrivacyGuardedRemote: VerifiedBundleUploading {
        let remote: any SyncTransport
        let key: SyncKey
        let locks: PrivacyLocks
        var durableCursor: Bool { remote.durableCursor }

        func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?) {
            try await remote.list(after: cursor)
        }
        func download(_ name: String) async throws -> Data { try await remote.download(name) }
        func upload(_ name: String, _ data: Data) async throws {
            guard let bundle = try? SyncEnvelope.open(data, key: key),
                  !bundle.records.contains(where: { locks.blocks($0) }) else {
                throw TellSyncStore.Failure.privacyBlocked
            }
            try await remote.upload(name, data)
        }
        func upload(_ name: String, _ data: Data, verifiedBundle: ChangeBundle) async throws {
            guard SyncEnvelope.hasSealedShape(data),
                  verifiedBundle.records.allSatisfy(\.isSyncable),
                  !verifiedBundle.records.contains(where: { locks.blocks($0) }) else {
                throw TellSyncStore.Failure.privacyBlocked
            }
            try await remote.upload(name, data)
        }
        func delete(names: [String]) async throws { try await remote.delete(names: names) }
    }

    public func wipeAfterRotation(_ remote: any SyncTransport) async throws {
        _ = try await SyncReplicator.wipe(GuardedRemote(remote: remote, deviceOnly: deviceOnly))
    }

    /// Spiegel mit einem Transport abgleichen. `id` benennt den Transport dauerhaft (z. B. `relay`, `s3`, `webdav`),
    /// damit Cursor und bekannte Namen über Durchgänge erhalten bleiben. Der vorgerückte Cursor wird erst mit dem
    /// nächsten erfolgreichen `receive` (Anwenden geklappt) gespeichert.
    public func replicate(with remote: any SyncTransport, id: String, gate: SyncTransferGate = SyncTransferGate()) async throws -> SyncReplicator.Copied {
        try lock.withLock { try beginOperationLocked() }
        defer { lock.withLock { endOperationLocked() } }
        return try await replicateImpl(with: remote, id: id, gate: gate)
    }

    private func replicateImpl(with remote: any SyncTransport, id: String, gate: SyncTransferGate) async throws -> SyncReplicator.Copied {
        guard !deviceOnly() else { throw Failure.notEnabled }
        guard Self.validRemoteID(id) else { throw Failure.invalidRemoteID }
        let prepared: (state: RemoteSyncState, key: SyncKey, locks: PrivacyLocks) = try lock.withLock {
            try settleInterruptedVaultChangeLocked()
            guard let key = self.key() else { throw Failure.notEnabled }
            var (replica, recovered) = loadReplica(key: key)
            if !replica.privacyLocks.isEmpty, try purgeBlockedBlobsLocked(&replica, key: key) {
                _ = try SyncEngine.sendReporting(&replica, via: blobs, key: key)
                if !recovered { try saveReplica(replica, key: key) }
            }
            var st = remoteState(id)
            let toDelete = replica.blockedBlobs.subtracting(st.purgedBlobs)
            if !toDelete.isEmpty { st.pendingDeletes.formUnion(toDelete) }
            return (st, key, replica.privacyLocks)
        }
        let key = prepared.key
        var state = prepared.state
        let committed = state.cursor
        let guarded = GuardedRemote(remote: remote, deviceOnly: deviceOnly)
        let target: any SyncTransport
        if prepared.locks.isEmpty {
            target = guarded
        } else {
            target = PrivacyGuardedRemote(remote: guarded, key: key, locks: prepared.locks)
        }
        let copied: SyncReplicator.Copied
        do {
            copied = try await SyncReplicator.replicate(mirror: blobs, remote: target, state: &state, key: key,
                                                        gate: gate, privacyLocks: prepared.locks)
        } catch {
            let discovered = state.pendingDeletes.subtracting(prepared.state.pendingDeletes)
            if !discovered.isEmpty {
                var saved = state
                saved.cursor = committed
                try? lock.withLock {
                    guard self.key()?.vaultID == key.vaultID else { return }
                    try writeRemoteState(saved, id: id)
                    var (replica, recovered) = loadReplica(key: key)
                    if !recovered {
                        replica.blockedBlobs.formUnion(discovered)
                        try saveReplica(replica, key: key)
                    }
                }
            }
            throw error
        }
        let advanced = state.cursor
        state.cursor = committed
        let newlyBlocked = state.pendingDeletes.union(state.purgedBlobs)
            .subtracting(prepared.state.pendingDeletes)
            .subtracting(prepared.state.purgedBlobs)
        try lock.withLock {
            guard self.key()?.vaultID == key.vaultID else { return }
            try writeRemoteState(state, id: id)
            if !newlyBlocked.isEmpty {
                var (replica, recovered) = loadReplica(key: key)
                if !recovered, !newlyBlocked.isSubset(of: replica.blockedBlobs) {
                    replica.blockedBlobs.formUnion(newlyBlocked)
                    try saveReplica(replica, key: key)
                }
            }
            if advanced != committed { pendingCursors[id] = .some(advanced) }
        }
        return copied
    }

    /// Voller Durchgang: lokal buchen, alle Transporte abgleichen, empfangen und anwenden, verdichten, Snapshot senden.
    public func sync(local: SyncSnapshot, remotes: [(id: String, transport: any SyncTransport)], includesMeetings: Bool = true,
                     includesDocuments: Bool = false, gate: SyncTransferGate = SyncTransferGate(),
                     apply: (SyncSnapshot) throws -> Void) async throws -> (round: Round, copied: [SyncReplicator.Copied]) {
        try lock.withLock { try beginOperationLocked() }
        defer { lock.withLock { endOperationLocked() } }
        let staged = try stage(local: local, includesMeetings: includesMeetings, includesDocuments: includesDocuments)
        var copied: [SyncReplicator.Copied] = []
        for r in remotes { copied.append(try await replicate(with: r.transport, id: r.id, gate: gate)) }
        let round = try receive(after: staged, apply: apply)
        if round.compacted > 0 || round.report.pruned > 0 {
            for (i, r) in remotes.enumerated() {
                let more = try await replicate(with: r.transport, id: r.id, gate: gate)
                copied[i].pushed += more.pushed
                copied[i].deleted += more.deleted
                copied[i].pulled += more.pulled
            }
        }
        return (round, copied)
    }

    // MARK: Datei

    /// `excludedFromBackup`: Die Kennung sitzt geprüft auf der noch leeren Datei, bevor das erste Byte darin steht.
    /// Lässt sie sich nicht setzen, bleibt die bisherige Datei unverändert und der Fehler geht an den Aufrufer.
    static func atomicWrite(_ data: Data, to url: URL, excludedFromBackup: Bool = false,
                            exclude: (URL) throws -> Void = BackupExclusion.require) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Failure.writeFailed }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            if excludedFromBackup { try exclude(tmp) }
            try file.write(contentsOf: data)
            if excludedFromBackup { try file.synchronize() }
            try file.close()
            guard rename(tmp.path, url.path) == 0 else { throw Failure.writeFailed }
        } catch {
            try? file.close()
            try? fm.removeItem(at: tmp)
            throw error
        }
        chmod(url.path, 0o600)
    }
}
