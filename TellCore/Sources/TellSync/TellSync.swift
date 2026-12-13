import CryptoKit
import Foundation
import TellCore

// TellSync (D-005, D-017): Geräte-Sync nach dem Obsidian-Sync-Prinzip, ohne iCloud/CloudKit. Jeder Transport (Tell Relay,
// Bonjour-LAN, BYO S3/R2/WebDAV/Ordner) sieht nur zufällige Namen und gepaddete `TSB1`-Blobs (AES-256-GCM); Schlüssel,
// Geräte-ID, Eintrags-IDs und Inhalte liegen ausschließlich im Chiffrat.
// Konflikte: pro Eintrag höhere logische Version (Lamport + Geräte-ID). Notizen und Textdokumente tragen zusätzlich
// `base` + `ancestry`: Parallele Bearbeitung auf Mac und iPhone wird per Absatz-diff3 zusammengeführt, ein echter
// Konflikt im selben Absatz bleibt mit beiden Fassungen sichtbar (kein stilles LWW). Löschungen sind Grabsteine mit
// Ablaufzeit; Snapshots verdichten Bündel, damit Transport, Spiegel und Replikat nicht unbegrenzt wachsen.
// POINT und Kunde (Lokal-Profile) nehmen an keinem Transport teil, auch nicht verschlüsselt.

// MARK: - Einträge und Versionen

/// Logische Version: Lamport-Zähler plus Geräte-ID (Gleichstand-Brecher). Unabhängig von Uhren der Geräte.
public struct SyncVersion: Codable, Sendable, Hashable, Comparable, CustomStringConvertible {
    public var counter: UInt64
    public var device: String
    public init(counter: UInt64, device: String) { self.counter = counter; self.device = device }
    public static func < (a: SyncVersion, b: SyncVersion) -> Bool { a.counter != b.counter ? a.counter < b.counter : a.device < b.device }
    public var description: String { "\(counter)@\(device)" }
}

/// Gemeinsame Basis einer Textbearbeitung (diff3): Version und Text, auf dem die Änderung beruht.
public struct SyncBase: Codable, Sendable, Hashable {
    public var version: SyncVersion
    public var text: String
}

public struct SyncRecord: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case meetingNote, glossaryTerm, glossaryAlias, snippet, document
        /// Standard-Meeting ohne Notizen (Titel, Start, Profil, Transkript, Metadaten); Notizen laufen als `meetingNote`
        case meeting
        /// Text wird bei parallelem Bearbeiten absatzweise zusammengeführt statt per LWW ersetzt
        public var mergesText: Bool { self == .meetingNote || self == .document }
    }
    public struct Key: Codable, Sendable, Hashable, Comparable {
        public var kind: Kind
        public var id: String
        public init(kind: Kind, id: String) { self.kind = kind; self.id = id }
        public static func < (a: Key, b: Key) -> Bool { (a.kind.rawValue, a.id) < (b.kind.rawValue, b.id) }
    }

    public var key: Key
    public var version: SyncVersion
    /// nil = gelöscht (Grabstein)
    public var payload: Data?
    /// Profil des Ursprungs (Meeting-Inhalte, Dokumente), damit auch ein manipulierter Sender nichts Geschütztes einschleust
    public var profile: MeetingPrivacyProfile?
    /// idempotente Operations-ID
    public var op: String
    /// Wanduhr der Änderung (Sekunden seit 1970): nur für die Grabstein-Ablaufzeit, nie für Konfliktentscheidungen
    public var at: Double?
    /// diff3-Basis (nur Kinds mit `mergesText`)
    public var base: SyncBase?
    /// begrenzte Vorgänger-Versionen (nur `mergesText`): erkennt Nachfahren statt falscher Konflikte
    public var ancestry: [SyncVersion]?

    public init(key: Key, version: SyncVersion, payload: Data?, profile: MeetingPrivacyProfile? = nil, op: String,
                at: Double? = nil, base: SyncBase? = nil, ancestry: [SyncVersion]? = nil) {
        self.key = key; self.version = version; self.payload = payload; self.profile = profile; self.op = op
        self.at = at; self.base = base; self.ancestry = ancestry
    }

    public var isDeleted: Bool { payload == nil }

    func descends(from other: SyncRecord) -> Bool { ancestry?.contains(other.version) ?? false }
}

/// Ein Bündel lokaler Änderungen oder ein verdichteter Snapshot, so wie es verschlüsselt verschickt wird.
public struct ChangeBundle: Codable, Sendable, Equatable {
    /// Snapshot: ersetzt die Blobs in `covers` (erst gültig, wenn alle `parts` vorliegen)
    public struct Snapshot: Codable, Sendable, Equatable {
        public var covers: [String]
        public var parts: [String]
    }
    public var id: String
    public var device: String
    public var records: [SyncRecord]
    public var snapshot: Snapshot?

    public init(id: String, device: String, records: [SyncRecord], snapshot: Snapshot? = nil) {
        self.id = id; self.device = device; self.records = records; self.snapshot = snapshot
    }
}

// MARK: - Umschlag (TSB1)

/// `TSB1` (4) ‖ Blob-ID (16, zufällig) ‖ Nonce (12) ‖ Chiffrat ‖ Tag (16), AES-256-GCM mit `bundle_key`.
/// AAD = `TSB1` ‖ Blob-ID ‖ UTF-8(`vault_id`): Kopf vertauschen oder Blob in fremden Tresor legen schlägt fehl.
/// Klartext = u32be(Länge) ‖ Nutzlast ‖ Nullen bis zur Eimergröße (Padding verbirgt die genaue Länge).
/// Byte-genaue Spezifikation: `contract/tsb1.md`, Vektoren: `contract/tsb1-vectors.json`.
public enum SyncEnvelope {
    public static let magic = Data("TSB1".utf8)
    public static let overhead = 4 + 16 + 12 + 16
    public enum Failure: Error, Equatable { case malformed, tampered, invalidRecords, tooLarge }

    /// Strukturprüfung ohne Schlüssel: Magic `TSB1` und eine Länge, die genau einem Padding-Eimer entspricht. Netz-Transporte
    /// (Relay, S3, WebDAV) laden nur solche Bytes hoch – Klartext oder ungepaddete Daten können sie gar nicht verschicken.
    public static func hasSealedShape(_ blob: Data) -> Bool {
        guard blob.count >= overhead + 512, blob.prefix(4) == magic else { return false }
        let p = blob.count - overhead
        return p <= 65_536 ? p & (p - 1) == 0 : p % 65_536 == 0
    }

    /// Eimergröße des Klartexts: ≤ 64 KiB nächste Zweierpotenz (mindestens 512), darüber Vielfache von 64 KiB
    public static func paddedLength(_ payloadCount: Int) -> Int {
        let l = 4 + payloadCount
        if l <= 65_536 {
            var p = 512
            while p < l { p <<= 1 }
            return p
        }
        return (l + 65_535) / 65_536 * 65_536
    }

    static func pad(_ payload: Data) -> Data {
        var out = Data(count: 4)
        let n = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: n) { out = Data($0) }
        out += payload
        out += Data(count: paddedLength(payload.count) - out.count)
        return out
    }

    static func unpad(_ plain: Data) throws -> Data {
        guard plain.count >= 4 else { throw Failure.malformed }
        let n = plain.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard n <= plain.count - 4, plain.count == paddedLength(n),
              plain.dropFirst(4 + n).allSatisfy({ $0 == 0 }) else { throw Failure.malformed }
        return Data(plain.dropFirst(4).prefix(n))
    }

    static func aad(_ blobID: Data, _ key: SyncKey) -> Data { magic + blobID + Data(key.vaultID.utf8) }

    /// Rohe Nutzlast versiegeln. `blobID`/`nonce` nur für deterministische Testvektoren setzen.
    public static func sealPayload(_ payload: Data, key: SyncKey, blobID: Data? = nil, nonce: Data? = nil) throws -> Data {
        let bid = blobID ?? SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        guard bid.count == 16 else { throw Failure.malformed }
        let n = try nonce.map { try AES.GCM.Nonce(data: $0) } ?? AES.GCM.Nonce()
        let box = try AES.GCM.seal(pad(payload), using: key.bundleKey, nonce: n, authenticating: aad(bid, key))
        guard let c = box.combined else { throw Failure.malformed }
        return magic + bid + c
    }

    public static func openPayload(_ data: Data, key: SyncKey) throws -> Data {
        guard data.count >= overhead + 512, data.prefix(4) == magic else { throw Failure.malformed }
        let bid = Data(data.dropFirst(4).prefix(16))
        let plain: Data
        do {
            let box = try AES.GCM.SealedBox(combined: data.dropFirst(20))
            plain = try AES.GCM.open(box, using: key.bundleKey, authenticating: aad(bid, key))
        } catch { throw Failure.tampered }
        do { return try unpad(plain) } catch { throw Failure.tampered }
    }

    public static func seal(_ bundle: ChangeBundle, key: SyncKey) throws -> Data {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        return try sealPayload(try enc.encode(bundle), key: key)
    }

    public static func open(_ data: Data, key: SyncKey) throws -> ChangeBundle {
        let plain = try openPayload(data, key: key)
        guard let bundle = try? JSONDecoder().decode(ChangeBundle.self, from: plain) else { throw Failure.tampered }
        guard bundle.records.allSatisfy(\.isSyncable) else { throw Failure.invalidRecords }
        return bundle
    }
}

extension SyncRecord {
    /// Ob ein Eintrag in Replikat und Spiegel darf. `unreadable`: das Profil ist syncbar, die eingebettete Nutzlast
    /// aber (noch) nicht lesbar, etwa ein Meeting aus einer neueren App-Version. Das ist kein Schutzverstoß: der Blob
    /// wartet in Quarantäne auf ein Update. `violation`: POINT/Kunde oder ein Profil, das nicht zur Nutzlast passt.
    enum Admission: Equatable { case accepted, unreadable, violation }

    var admission: Admission {
        guard SyncReplica.isSyncable(profile) else { return .violation }
        guard let payload else { return .accepted }
        let dec = JSONDecoder()
        switch key.kind {
        case .meetingNote:
            guard let profile else { return .violation }
            guard let note = try? dec.decode(SyncMeetingNote.self, from: payload) else { return .unreadable }
            return note.profile == profile ? .accepted : .violation
        case .document:
            guard let doc = try? dec.decode(SyncTextDocument.self, from: payload) else { return .unreadable }
            return doc.profile == profile && SyncReplica.isSyncable(doc.profile) ? .accepted : .violation
        case .meeting:
            guard let profile else { return .violation }
            guard let m = try? dec.decode(SyncMeeting.self, from: payload) else { return .unreadable }
            return m.profile == profile ? .accepted : .violation
        default:
            return .accepted
        }
    }

    var isSyncable: Bool { admission == .accepted }
}

// MARK: - Begrenzte Menge

/// Menge mit fester Obergrenze (älteste fallen heraus). Für Idempotenz-Caches, die sonst unbegrenzt wachsen würden:
/// ein vergessener Eintrag kostet höchstens ein erneutes, folgenloses Anwenden.
public struct RecentSet: Codable, Sendable, Equatable {
    public private(set) var order: [String] = []
    private var members: Set<String> = []
    public let cap: Int

    public init(cap: Int) { self.cap = cap }

    enum CodingKeys: String, CodingKey { case order, cap }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cap = try c.decode(Int.self, forKey: .cap)
        order = Array(try c.decode([String].self, forKey: .order).suffix(cap))
        members = Set(order)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(order, forKey: .order)
        try c.encode(cap, forKey: .cap)
    }

    public var count: Int { order.count }
    public func contains(_ s: String) -> Bool { members.contains(s) }

    public mutating func insert(_ s: String) {
        guard members.insert(s).inserted else { return }
        order.append(s)
        if order.count > cap {
            let drop = order.count - cap
            for x in order.prefix(drop) { members.remove(x) }
            order.removeFirst(drop)
        }
    }

    public mutating func remove<S: Sequence>(_ names: S) where S.Element == String {
        let gone = Set(names).intersection(members)
        guard !gone.isEmpty else { return }
        members.subtract(gone)
        order.removeAll { gone.contains($0) }
    }

    /// Nur behalten, was noch existiert (z. B. aktuelle Spiegel-Namen)
    public mutating func keepOnly(_ present: Set<String>) {
        remove(order.filter { !present.contains($0) })
    }
}

// MARK: - Replikat

/// Zustand eines Geräts. Codable, damit die App ihn (versiegelt) sichern kann.
public struct SyncReplica: Codable, Sendable {
    public static let appliedCap = 4096
    public static let seenCap = 8192
    public static let ancestryCap = 16
    /// Grabsteine leben 180 Tage. Ein Gerät, das länger nicht empfangen hat, baut sein Replikat aus dem Spiegel neu auf
    /// (`rebase`), damit ein abgelaufener Grabstein nichts wiederbelebt.
    public static let tombstoneTTL: TimeInterval = 180 * 24 * 3600

    public let device: String
    public private(set) var clock: UInt64 = 0
    public private(set) var records: [SyncRecord.Key: SyncRecord] = [:]
    /// lokale Änderungen, die noch in kein Bündel gegangen sind
    public private(set) var pending: [SyncRecord.Key] = []
    /// schon angewendete Bündel (Idempotenz, begrenzt)
    public private(set) var appliedBundles = RecentSet(cap: appliedCap)
    /// schon gelesene Spiegel-Namen (begrenzt, wird auf vorhandene Namen gestutzt)
    public var seenBlobs = RecentSet(cap: seenCap)
    /// letzter erfolgreicher Empfang (Wanduhr), für die Grabstein-Regel
    public internal(set) var lastReceived: Double?
    /// abdeckende Snapshots im Spiegel (Name → Kopf), bis alle Teile da sind und auch danach, damit später erneut
    /// eintreffende abgedeckte Blobs wieder wegfallen. Begrenzt auf die aktuellen Spiegel-Namen.
    public internal(set) var snapshotHeads: [String: ChangeBundle.Snapshot] = [:]

    public init(device: String) { self.device = device }

    /// Profile, deren Inhalte nie einen Transport betreten
    public static func isSyncable(_ p: MeetingPrivacyProfile?) -> Bool {
        guard let p else { return true }
        return !p.capabilities.networkAllowlist.isEmpty && p.capabilities.cloudLLM != .never
    }

    public enum Refusal: Error, Equatable { case protectedProfile, clockExhausted }

    /// Lokal ändern. POINT/Kunde: verweigert (bleibt nur auf diesem Gerät).
    @discardableResult
    public mutating func put(_ kind: SyncRecord.Kind, _ id: String, _ payload: Data?, profile: MeetingPrivacyProfile? = nil,
                             now: Double = Date().timeIntervalSince1970) throws -> SyncRecord {
        guard Self.isSyncable(profile) else { throw Refusal.protectedProfile }
        guard clock < UInt64.max - 1 else { throw Refusal.clockExhausted }
        let next = clock + 1
        let key = SyncRecord.Key(kind: kind, id: id)
        var base: SyncBase?
        var ancestry: [SyncVersion]?
        if kind.mergesText {
            let cur = records[key]
            ancestry = cur.map { Self.bounded(($0.ancestry ?? []) + [$0.version]) } ?? []
            if let cur, !cur.isDeleted, payload != nil, let text = Self.text(of: cur) {
                // Eigene Folge-Bearbeitung behält die Basis der letzten fremden/zusammengeführten Fassung
                if cur.version.device == device, let b = cur.base { base = b } else { base = SyncBase(version: cur.version, text: text) }
            }
        }
        let r = SyncRecord(key: key, version: SyncVersion(counter: next, device: device), payload: payload, profile: profile,
                           op: "\(device):\(next)", at: now, base: base, ancestry: ancestry)
        guard r.isSyncable else { throw Refusal.protectedProfile }
        clock = next
        records[key] = r
        if !pending.contains(key) { pending.append(key) }
        return r
    }

    public mutating func delete(_ kind: SyncRecord.Kind, _ id: String, now: Double = Date().timeIntervalSince1970) {
        _ = try? put(kind, id, nil, profile: records[SyncRecord.Key(kind: kind, id: id)]?.profile, now: now)
    }

    public func value(_ kind: SyncRecord.Kind, _ id: String) -> Data? { records[SyncRecord.Key(kind: kind, id: id)]?.payload }

    public func record(_ kind: SyncRecord.Kind, _ id: String) -> SyncRecord? { records[SyncRecord.Key(kind: kind, id: id)] }

    public func live(_ kind: SyncRecord.Kind) -> [SyncRecord] {
        records.values.filter { $0.key.kind == kind && !$0.isDeleted }.sorted { $0.key.id < $1.key.id }
    }

    public var tombstoneCount: Int { records.values.filter(\.isDeleted).count }

    /// Fremde Einträge einmischen. Rückgabe: Zahl geänderter Einträge.
    @discardableResult
    public mutating func merge(_ incoming: [SyncRecord]) -> Int {
        guard incoming.allSatisfy({ $0.isSyncable && $0.version.counter < UInt64.max - 1 }) else { return 0 }
        return mergeValidated(incoming)
    }

    private mutating func mergeValidated(_ incoming: [SyncRecord]) -> Int {
        var changed = 0
        for r in incoming {
            clock = max(clock, r.version.counter)
            guard let cur = records[r.key] else { records[r.key] = r; changed += 1; continue }
            if cur.version == r.version || cur.descends(from: r) { continue }
            if r.key.kind.mergesText {
                if r.descends(from: cur) { records[r.key] = r; changed += 1; continue }
                if let m = Self.textMerge(cur, r) {
                    clock = max(clock, m.version.counter)
                    if m != cur { records[r.key] = m; changed += 1 }
                    continue
                }
            }
            if cur.version >= r.version { continue }
            records[r.key] = r
            changed += 1
        }
        return changed
    }

    /// Ein entschlüsseltes Bündel anwenden (idempotent über die Bündel-ID; eigene alte Bündel dürfen nach
    /// einem Reset wieder eingelesen werden, damit die Lamport-Uhr nicht zurückfällt).
    @discardableResult
    public mutating func apply(_ b: ChangeBundle) -> Int {
        guard !appliedBundles.contains(b.id),
              b.records.allSatisfy({ $0.isSyncable && $0.version.counter < UInt64.max - 1 }) else { return 0 }
        appliedBundles.insert(b.id)
        return mergeValidated(b.records)
    }

    /// Ausstehende Änderungen als Bündel herausgeben (nil = nichts zu senden)
    public mutating func takeBundle() -> ChangeBundle? {
        let rs = pending.compactMap { records[$0] }
        guard !rs.isEmpty else { return nil }
        pending.removeAll()
        let b = ChangeBundle(id: UUID().uuidString, device: device, records: rs)
        appliedBundles.insert(b.id)
        return b
    }

    /// Nicht versendbare Einträge (über der Blob-Grenze) bleiben ausstehend: nie still als gesendet quittiert,
    /// jeder Durchgang meldet sie erneut, bis sie klein genug sind.
    mutating func requeue(_ keys: [SyncRecord.Key]) {
        for k in keys where records[k] != nil && !pending.contains(k) { pending.append(k) }
    }

    /// Fingerabdruck des Inhalts (für Konvergenz-Prüfungen)
    public var digest: String {
        let lines = records.values.sorted { $0.key < $1.key }
            .map { "\($0.key.kind.rawValue)|\($0.key.id)|\($0.version.counter)|\($0.version.device)|\($0.payload?.base64EncodedString() ?? "∅")" }
        return Data(SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))).hex
    }

    // MARK: Verdichtung

    /// Abgelaufene Grabsteine entfernen (nie ausstehende). Rückgabe: Zahl entfernter.
    @discardableResult
    mutating func dropExpiredTombstones(now: Double) -> Int {
        let pendingSet = Set(pending)
        let expired = records.values.filter {
            $0.isDeleted && !pendingSet.contains($0.key) && ($0.at ?? now) < now - Self.tombstoneTTL
        }.map(\.key)
        for k in expired { records.removeValue(forKey: k) }
        return expired.count
    }

    func isStale(now: Double) -> Bool {
        guard let lastReceived else { return false }
        return now - lastReceived > Self.tombstoneTTL
    }

    /// Länger als die Grabstein-Frist offline: nur ausstehende Änderungen und die Uhr behalten, alles andere frisch aus
    /// dem Spiegel einlesen. Lebende Einträge stehen dort immer (Bündel oder Snapshot), abgelaufene Grabsteine nicht.
    mutating func rebase() {
        let keep = Set(pending)
        records = records.filter { keep.contains($0.key) }
        appliedBundles = RecentSet(cap: Self.appliedCap)
        seenBlobs = RecentSet(cap: Self.seenCap)
        snapshotHeads = [:]
    }

    // MARK: diff3

    static func bounded(_ versions: [SyncVersion]) -> [SyncVersion] {
        Array(Set(versions).sorted().suffix(ancestryCap))
    }

    static func text(of r: SyncRecord) -> String? {
        guard let p = r.payload else { return nil }
        switch r.key.kind {
        case .meetingNote: return (try? JSONDecoder().decode(SyncMeetingNote.self, from: p))?.text
        case .document: return (try? JSONDecoder().decode(SyncTextDocument.self, from: p))?.text
        default: return nil
        }
    }

    static func replacingText(_ r: SyncRecord, with text: String) -> Data? {
        guard let p = r.payload else { return nil }
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        switch r.key.kind {
        case .meetingNote:
            guard var n = try? JSONDecoder().decode(SyncMeetingNote.self, from: p) else { return nil }
            n.text = text
            return try? e.encode(n)
        case .document:
            guard var d = try? JSONDecoder().decode(SyncTextDocument.self, from: p) else { return nil }
            d.text = text
            return try? e.encode(d)
        default: return nil
        }
    }

    static func label(_ v: SyncVersion) -> String {
        v.device.hasPrefix("merge:") ? "Zusammenführung" : String(v.device.split(separator: "#").first ?? Substring(v.device))
    }

    /// Zwei parallele Fassungen deterministisch zusammenführen (auf jedem Gerät derselbe Eintrag). nil = nicht möglich
    /// (Grabstein, fehlende Basis): dann gilt LWW.
    static func textMerge(_ x: SyncRecord, _ y: SyncRecord) -> SyncRecord? {
        let (lo, hi) = x.version < y.version ? (x, y) : (y, x)
        guard !lo.isDeleted, !hi.isDeleted, let tl = text(of: lo), let th = text(of: hi) else { return nil }
        // ältere Basis ist sicher (schlimmstenfalls ein sichtbarer Konflikt), eine zu junge könnte Text verlieren
        let bases = [lo.base, hi.base].compactMap { $0 }
        guard let base = bases.min(by: { $0.version < $1.version }) else { return nil }
        let result = ParagraphMerge.merge(base: base.text, a: tl, b: th, labelA: label(lo.version), labelB: label(hi.version))
        guard let payload = replacingText(hi, with: result.text) else { return nil }
        let tag = Data(SHA256.hash(data: Data("\(lo.version)|\(hi.version)".utf8))).prefix(6).hex
        return SyncRecord(key: hi.key, version: SyncVersion(counter: hi.version.counter + 1, device: "merge:" + tag),
                          payload: payload, profile: hi.profile, op: "merge:" + tag,
                          at: max(lo.at ?? 0, hi.at ?? 0), base: base,
                          ancestry: bounded((lo.ancestry ?? []) + (hi.ancestry ?? []) + [lo.version, hi.version]))
    }
}

// MARK: - Abgleich Replikat ↔ lokaler Spiegel

public enum SyncEngine {
    /// Ab so vielen Blobs im Spiegel wird zu einem Snapshot verdichtet
    public static let compactionThreshold = 64

    public struct Report: Sendable, Equatable {
        public var sent = 0
        public var received = 0
        public var changed = 0
        /// Blobs, die sich nicht öffnen ließen (manipuliert, fremder Tresor): bleiben liegen, werden gemeldet, nie gemischt
        public var rejected: [String] = []
        /// durch einen vollständigen Snapshot ersetzte und gelöschte Blobs
        public var pruned = 0
        /// Replikat nach langer Offline-Zeit neu aufgebaut
        public var rebased = false
        /// Einträge über der Blob-Grenze: bleiben lokal, gehen nicht auf die Reise, blockieren den Rest der Runde nicht
        public var oversized: [SyncRecord.Key] = []
        public init() {}
    }

    /// Einmal abgleichen: eigene Änderungen versiegelt ablegen, neue Blobs holen, prüfen, mischen.
    public static func sync(_ replica: inout SyncReplica, via store: any LocalBlobStore, key: SyncKey,
                            now: Double = Date().timeIntervalSince1970) throws -> Report {
        let sent = try sendReporting(&replica, via: store, key: key)
        var report = try receive(&replica, via: store, key: key, now: now)
        report.sent = sent.sent
        report.oversized = sent.oversized
        return report
    }

    static func send(_ replica: inout SyncReplica, via store: any LocalBlobStore, key: SyncKey) throws -> Int {
        try sendReporting(&replica, via: store, key: key).sent
    }

    static func sendReporting(_ replica: inout SyncReplica, via store: any LocalBlobStore, key: SyncKey) throws -> (sent: Int, oversized: [SyncRecord.Key]) {
        guard let bundle = replica.takeBundle() else { return (0, []) }
        // große Runden (z. B. erster Abgleich vieler Meetings mit Transkript) in Teile unter der Blob-Grenze
        let (chunks, oversized) = try split(bundle.records)
        for chunk in chunks where !chunk.isEmpty {
            let part = chunks.count == 1 && oversized.isEmpty ? bundle : ChangeBundle(id: UUID().uuidString, device: bundle.device, records: chunk)
            let name = randomName()
            try store.write(name, try SyncEnvelope.seal(part, key: key))
            replica.seenBlobs.insert(name)
            _ = replica.apply(part)   // nur die Bündel-ID merken, der Inhalt steht schon im Replikat
        }
        replica.requeue(oversized)
        return (bundle.records.count - oversized.count, oversized)
    }

    static func receive(_ replica: inout SyncReplica, via store: any LocalBlobStore, key: SyncKey,
                        now: Double = Date().timeIntervalSince1970) throws -> Report {
        var report = Report()
        if replica.isStale(now: now) {
            replica.rebase()
            report.rebased = true
        }
        let names = try store.names()
        for name in names where !replica.seenBlobs.contains(name) {
            guard let data = try? store.read(name), let bundle = try? SyncEnvelope.open(data, key: key) else {
                report.rejected.append(name)
                continue
            }
            replica.seenBlobs.insert(name)
            report.received += 1
            report.changed += replica.apply(bundle)
            if let s = bundle.snapshot, !s.covers.isEmpty { replica.snapshotHeads[name] = s }
        }
        // Vollständige Snapshots ersetzen, was sie abdecken (Inhalt steckt im Snapshot)
        var present = Set(names)
        for (name, s) in replica.snapshotHeads.sorted(by: { $0.key < $1.key })
        where present.contains(name) && s.parts.allSatisfy({ present.contains($0) && replica.seenBlobs.contains($0) }) {
            let gone = s.covers.filter { present.contains($0) && $0 != name && !s.parts.contains($0) && replica.seenBlobs.contains($0) }
            guard !gone.isEmpty else { continue }
            try store.remove(gone)
            present.subtract(gone)
            report.pruned += gone.count
        }
        replica.seenBlobs.keepOnly(present)
        replica.snapshotHeads = replica.snapshotHeads.filter { present.contains($0.key) }
        replica.lastReceived = now
        return report
    }

    /// Spiegel verdichten: ein Snapshot (ggf. in Teilen ≤ 8 MiB) mit allen Einträgen ersetzt alle schon angewendeten
    /// Blobs. Voraussetzung: vorher `receive` (sonst deckt der Snapshot nichts ab). Abgelaufene Grabsteine entfallen.
    /// Passt ein Eintrag in keinen Teil (über der Blob-Grenze), unterbleibt die Verdichtung ganz: die abgedeckten
    /// Blobs könnten seine letzte versendbare Fassung tragen, ein neu gekoppeltes Gerät verlöre sie sonst.
    @discardableResult
    public static func compact(_ replica: inout SyncReplica, via store: any LocalBlobStore, key: SyncKey,
                               now: Double = Date().timeIntervalSince1970, threshold: Int = compactionThreshold,
                               partLimit: Int = SyncEngine.partLimit) throws -> Int {
        let names = try store.names()
        let covers = names.filter { replica.seenBlobs.contains($0) }
        guard names.count >= threshold, covers.count >= 2 else { return 0 }
        guard try split(Array(replica.records.values), limit: partLimit).oversized.isEmpty else { return 0 }
        replica.dropExpiredTombstones(now: now)
        let records = replica.records.values.sorted { $0.key < $1.key }
        let chunks = try chunked(records, limit: partLimit)
        var partNames: [String] = []
        for (i, chunk) in chunks.enumerated() {
            let name = randomName()
            let last = i == chunks.count - 1
            let bundle = ChangeBundle(id: UUID().uuidString, device: replica.device, records: chunk,
                                      snapshot: last ? .init(covers: covers.sorted(), parts: partNames) : .init(covers: [], parts: []))
            let blob = try SyncEnvelope.seal(bundle, key: key)
            guard blob.count <= SyncBlobName.maxBytes else { throw SyncEnvelope.Failure.tooLarge }
            try store.write(name, blob)
            replica.seenBlobs.insert(name)
            _ = replica.apply(bundle)
            if last { replica.snapshotHeads[name] = bundle.snapshot }
            partNames.append(name)
        }
        try store.remove(covers)
        replica.seenBlobs.remove(covers)
        return covers.count
    }

    /// Größte JSON-Nutzlast eines Snapshot-Teils (Blob-Grenze minus Umschlag, Padding und Kopf)
    public static let partLimit = SyncBlobName.maxBytes - SyncEnvelope.overhead - 70_000

    /// Einträge so teilen, dass jeder versiegelte Teil unter der Blob-Grenze bleibt (Base64 der Nutzlast eingerechnet).
    /// Ein einzelner Eintrag über der Grenze wird übersprungen, statt die ganze Runde zu blockieren.
    static func chunked(_ records: [SyncRecord], limit: Int = SyncEngine.partLimit) throws -> [[SyncRecord]] {
        try split(records, limit: limit).chunks
    }

    static func split(_ records: [SyncRecord], limit: Int = SyncEngine.partLimit) throws -> (chunks: [[SyncRecord]], oversized: [SyncRecord.Key]) {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        var out: [[SyncRecord]] = []
        var oversized: [SyncRecord.Key] = []
        var cur: [SyncRecord] = []
        var size = 256
        for r in records {
            let n = try enc.encode(r).count + 1
            guard n < limit else { oversized.append(r.key); continue }
            if size + n > limit, !cur.isEmpty { out.append(cur); cur = []; size = 256 }
            cur.append(r); size += n
        }
        out.append(cur)
        return (out, oversized)
    }

    public static func randomName() -> String {
        SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }.hex + "." + FolderTransport.fileExtension
    }
}

// MARK: - Wörterbuch als Einträge

/// Wörterbuch ↔ Sync-Einträge: jeder Begriff und jede Korrektur ein eigener Eintrag (stabile ID), damit paralleles
/// Hinzufügen auf Mac und iPhone nie etwas überschreibt.
public enum GlossarySync {
    public static func termID(_ t: String) -> String { LocalGlossaryStore.heardKey(t) }

    /// Lokale Änderungen gegenüber dem Replikat als Einträge buchen (neu, geändert, gelöscht)
    public static func record(_ g: LocalGlossaryData, into r: inout SyncReplica) {
        let terms = Dictionary(g.terms.map { (termID($0), $0) }, uniquingKeysWith: { a, _ in a })
        for (id, t) in terms where r.value(.glossaryTerm, id) != Data(t.utf8) { _ = try? r.put(.glossaryTerm, id, Data(t.utf8)) }
        for rec in r.live(.glossaryTerm) where terms[rec.key.id] == nil { r.delete(.glossaryTerm, rec.key.id) }
        for (heard, fixed) in g.aliases where r.value(.glossaryAlias, heard) != Data(fixed.utf8) { _ = try? r.put(.glossaryAlias, heard, Data(fixed.utf8)) }
        for rec in r.live(.glossaryAlias) where g.aliases[rec.key.id] == nil { r.delete(.glossaryAlias, rec.key.id) }
    }

    public static func glossary(from r: SyncReplica) -> LocalGlossaryData {
        LocalGlossaryData(terms: r.live(.glossaryTerm).compactMap { $0.payload.map { String(decoding: $0, as: UTF8.self) } }.sorted(),
                          aliases: Dictionary(r.live(.glossaryAlias).compactMap { rec in rec.payload.map { (rec.key.id, String(decoding: $0, as: UTF8.self)) } },
                                              uniquingKeysWith: { a, _ in a }))
    }
}
