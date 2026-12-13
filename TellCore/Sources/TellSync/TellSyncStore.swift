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
        let before = r.clock
        var refused = 0
        GlossarySync.record(s.glossary, into: &r)
        if includesDocuments {
            var docs: [String: (Data, MeetingPrivacyProfile?)] = [:]
            for d in s.documents {
                guard SyncReplica.isSyncable(d.profile) else { refused += 1; continue }
                if let data = encode(d) { docs[d.id] = (data, d.profile) }
            }
            for (id, v) in docs where r.value(.document, id) != v.0 { _ = try? r.put(.document, id, v.0, profile: v.1) }
            for rec in r.live(.document) where docs[rec.key.id] == nil { r.delete(.document, rec.key.id) }
        }

        var snippets: [String: Data] = [:]
        for sn in s.snippets { if let d = encode(sn) { snippets[sn.id] = d } }
        for (id, d) in snippets where r.value(.snippet, id) != d { _ = try? r.put(.snippet, id, d) }
        for rec in r.live(.snippet) where snippets[rec.key.id] == nil { r.delete(.snippet, rec.key.id) }

        // Clients ohne lokale Meetings dürfen fremde Meetings und Notizen nicht als gelöscht buchen.
        guard includesMeetings else { return Staged(changed: Int(r.clock - before), refused: refused) }
        var meetings: [String: (Data, MeetingPrivacyProfile)] = [:]
        let blocked = Set(s.meetings.filter { !SyncReplica.isSyncable($0.profile) }.map(\.id))
        for m in s.meetings {
            guard !blocked.contains(m.id), SyncReplica.isSyncable(m.profile) else { refused += 1; continue }
            if let d = encode(m) { meetings[m.id] = (d, m.profile) }
        }
        for (id, v) in meetings where r.value(.meeting, id) != v.0 { _ = try? r.put(.meeting, id, v.0, profile: v.1) }
        // fehlt lokal (gelöscht oder auf POINT/Kunde umgestellt): Grabstein, damit die Kopie auch drüben verschwindet
        var owned = Set(meetings.keys)
        for rec in r.live(.meeting) where meetings[rec.key.id] == nil {
            r.delete(.meeting, rec.key.id)
            owned.insert(rec.key.id)
        }

        var notes: [String: (Data, MeetingPrivacyProfile)] = [:]
        for n in s.notes {
            guard !blocked.contains(n.meetingID), SyncReplica.isSyncable(n.profile) else { refused += 1; continue }
            if let d = encode(n) { notes[n.id] = (d, n.profile) }
        }
        for (id, v) in notes where r.value(.meetingNote, id) != v.0 { _ = try? r.put(.meetingNote, id, v.0, profile: v.1) }
        // Grabstein nur für Notizen, deren Meeting dieses Gerät führt oder gerade löscht. Notizen ohne Meeting-Eintrag
        // (Notiz-Clients vor D-019) entscheidet weiter, wer sie führt.
        for rec in r.live(.meetingNote) where notes[rec.key.id] == nil {
            guard let p = rec.payload, let n = try? JSONDecoder().decode(SyncMeetingNote.self, from: p),
                  owned.contains(n.meetingID) || r.record(.meeting, n.meetingID) == nil else { continue }
            r.delete(.meetingNote, rec.key.id)
        }
        return Staged(changed: Int(r.clock - before), refused: refused)
    }

    /// Zusammengeführter Stand aus dem Replikat (geschützte Profile auch hier noch einmal gefiltert)
    public static func snapshot(of r: SyncReplica) -> SyncSnapshot {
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
    /// Nur für Tests: läuft unmittelbar vor dem Schreiben eines neuen Tresorschlüssels (simuliert vollen Speicher).
    var willWriteNewVaultKey: (() throws -> Void)?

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
                try Self.atomicWrite(key.rootData, to: keyURL)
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
                try Self.atomicWrite(key.rootData, to: keyURL)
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
    /// Datei in `.retired-<uuid>`: Tresor-ID des Schlüssels, dem der beiseitegelegte Stand gehört (leer: kein Schlüssel).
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
        guard names.contains(where: { $0.hasPrefix(Self.retiredPrefix) }) else { return }
        let active: String
        do {
            active = try activeKey()?.vaultID ?? ""
        } catch {
            throw Failure.vaultChangeUnresolved
        }
        var unresolved = false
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
                .filter { $0.hasPrefix(Self.retiredPrefix) }.map { dir.appendingPathComponent($0, isDirectory: true) }
            for u in [keyURL, replicaURL, blobs.dir, remotesDir] + retired { try? fm.removeItem(at: u) }
            pendingCursors = [:]
        }
    }

    /// „Sync-Key wechseln“ (Gerät entfernen wie bei Obsidian): neuer Tresor mit allen Einträgen als Snapshot, alter
    /// Spiegel und Transport-Stände weg. Rückgabe: alter Schlüssel, damit der Aufrufer den alten Tresor leert
    /// (`SyncReplicator.wipe`). Andere Geräte müssen danach mit den neuen 12 Wörtern neu koppeln.
    @discardableResult
    public func rotateKey(to new: SyncKey = .random(), now: Double = Date().timeIntervalSince1970) throws -> SyncKey {
        try lock.withLock {
            try settleInterruptedVaultChangeLocked()
            guard let old = key() else { throw Failure.notEnabled }
            let (replica, _) = loadReplica(key: old)
            var fresh = SyncReplica(device: freshReplicaDeviceID())
            fresh.merge(Array(replica.records.values))
            fresh.dropExpiredTombstones(now: now)
            let fm = FileManager.default
            for u in [replicaURL, blobs.dir, remotesDir] { try? fm.removeItem(at: u) }
            pendingCursors = [:]
            let records = fresh.records.values.sorted { $0.key < $1.key }
            for chunk in try SyncEngine.chunked(records) where !chunk.isEmpty {
                let bundle = ChangeBundle(id: UUID().uuidString, device: fresh.device, records: chunk)
                let name = SyncEngine.randomName()
                try blobs.upload(name, try SyncEnvelope.seal(bundle, key: new))
                fresh.apply(bundle)
                fresh.seenBlobs.insert(name)
            }
            try Self.atomicWrite(new.rootData, to: keyURL)
            try saveReplica(fresh, key: new)
            return old
        }
    }

    // MARK: Replikat (versiegelt, 0600, atomar)

    private func freshReplicaDeviceID() -> String {
        "\(device)#\(UUID().uuidString.prefix(8))"
    }

    /// Replikat laden. Fehlt die Datei: neu mit frischer Epoche. Beschädigt/manipuliert/fremder Tresor: neu und
    /// `recovered` (der Spiegel liefert alle Blobs beim nächsten Abgleich wieder, Mischen ist idempotent).
    public func loadReplica(key k: SyncKey) -> (replica: SyncReplica, recovered: Bool) {
        guard let d = try? Data(contentsOf: replicaURL) else { return (SyncReplica(device: freshReplicaDeviceID()), false) }
        guard d.count > 4 + 28, d.prefix(4) == Self.replicaMagic,
              let box = try? AES.GCM.SealedBox(combined: d.dropFirst(4)),
              let plain = try? AES.GCM.open(box, using: k.replicaKey, authenticating: Self.replicaMagic + Data(device.utf8)),
              let r = try? JSONDecoder().decode(SyncReplica.self, from: plain),
              r.device == device || r.device.hasPrefix(device + "#")
        else { return (SyncReplica(device: freshReplicaDeviceID()), true) }
        return (r, false)
    }

    public func saveReplica(_ r: SyncReplica, key k: SyncKey) throws {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        let box = try AES.GCM.seal(try e.encode(r), using: k.replicaKey, authenticating: Self.replicaMagic + Data(device.utf8))
        guard let c = box.combined else { throw Failure.writeFailed }
        try Self.atomicWrite(Self.replicaMagic + c, to: replicaURL)
    }

    // MARK: Abgleich Replikat ↔ Spiegel

    /// Lokalen Stand einmal buchen und in den Spiegel schreiben, bevor ein Transport startklar ist.
    @discardableResult
    public func stage(local: SyncSnapshot, includesMeetings: Bool = true, includesDocuments: Bool = false) throws -> Round {
        try lock.withLock { try stageLocked(local, includesMeetings: includesMeetings, includesDocuments: includesDocuments) }
    }

    private func stageLocked(_ local: SyncSnapshot, includesMeetings: Bool = true, includesDocuments: Bool = false) throws -> Round {
        try settleInterruptedVaultChangeLocked()
        guard let key = key() else { throw Failure.notEnabled }
        var (replica, recovered) = loadReplica(key: key)
        let staged = SyncExport.stage(local, into: &replica, includesMeetings: includesMeetings, includesDocuments: includesDocuments)
        var report = SyncEngine.Report()
        (report.sent, report.oversized) = try SyncEngine.sendReporting(&replica, via: blobs, key: key)
        try saveReplica(replica, key: key)
        return Round(staged: staged, report: report, snapshot: SyncExport.snapshot(of: replica), recovered: recovered, compacted: 0)
    }

    /// Der lokale Export wurde bereits gebucht. Der empfangene Stand wird erst nach erfolgreichem Anwenden gespeichert;
    /// danach wird der Spiegel bei Bedarf verdichtet.
    public func receive(after staged: Round, now: Double = Date().timeIntervalSince1970, apply: (SyncSnapshot) throws -> Void) throws -> Round {
        try lock.withLock { try receiveLocked(after: staged, now: now, apply: apply) }
    }

    private func receiveLocked(after staged: Round, now: Double = Date().timeIntervalSince1970, apply: (SyncSnapshot) throws -> Void) throws -> Round {
        try settleInterruptedVaultChangeLocked()
        guard let key = key() else { throw Failure.notEnabled }
        var (replica, recovered) = loadReplica(key: key)
        var report = try SyncEngine.receive(&replica, via: blobs, key: key, now: now)
        report.sent = staged.report.sent
        report.oversized = staged.report.oversized
        let snapshot = SyncExport.snapshot(of: replica)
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

    public func wipeAfterRotation(_ remote: any SyncTransport) async throws {
        _ = try await SyncReplicator.wipe(GuardedRemote(remote: remote, deviceOnly: deviceOnly))
    }

    /// Spiegel mit einem Transport abgleichen. `id` benennt den Transport dauerhaft (z. B. `relay`, `s3`, `webdav`),
    /// damit Cursor und bekannte Namen über Durchgänge erhalten bleiben. Der vorgerückte Cursor wird erst mit dem
    /// nächsten erfolgreichen `receive` (Anwenden geklappt) gespeichert.
    public func replicate(with remote: any SyncTransport, id: String, gate: SyncTransferGate = SyncTransferGate()) async throws -> SyncReplicator.Copied {
        guard !deviceOnly() else { throw Failure.notEnabled }
        guard Self.validRemoteID(id) else { throw Failure.invalidRemoteID }
        var state = try lock.withLock {
            try settleInterruptedVaultChangeLocked()
            return remoteState(id)
        }
        guard let key = key() else { throw Failure.notEnabled }
        let committed = state.cursor
        let guarded = GuardedRemote(remote: remote, deviceOnly: deviceOnly)
        let copied = try await SyncReplicator.replicate(mirror: blobs, remote: guarded, state: &state, key: key, gate: gate)
        let advanced = state.cursor
        state.cursor = committed
        try lock.withLock {
            guard self.key()?.vaultID == key.vaultID else { return }
            try writeRemoteState(state, id: id)
            if advanced != committed { pendingCursors[id] = .some(advanced) }
        }
        return copied
    }

    /// Voller Durchgang: lokal buchen, alle Transporte abgleichen, empfangen und anwenden, verdichten, Snapshot senden.
    public func sync(local: SyncSnapshot, remotes: [(id: String, transport: any SyncTransport)], includesMeetings: Bool = true,
                     includesDocuments: Bool = false, gate: SyncTransferGate = SyncTransferGate(),
                     apply: (SyncSnapshot) throws -> Void) async throws -> (round: Round, copied: [SyncReplicator.Copied]) {
        guard !deviceOnly() else { throw Failure.notEnabled }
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

    static func atomicWrite(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { throw Failure.writeFailed }
        guard rename(tmp.path, url.path) == 0 else { try? fm.removeItem(at: tmp); throw Failure.writeFailed }
        chmod(url.path, 0o600)
    }
}
