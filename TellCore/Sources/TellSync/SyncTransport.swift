import CryptoKit
import Foundation

// MARK: - Vertrag

/// Ein Blob im Transport. `cursor` setzen nur Transporte mit dauerhafter Sequenz (Tell Relay).
public struct BlobMeta: Sendable, Hashable, Codable {
    public var name: String
    public var size: Int?
    public var cursor: String?
    public init(name: String, size: Int? = nil, cursor: String? = nil) { self.name = name; self.size = size; self.cursor = cursor }
}

/// Wohin die versiegelten `TSB1`-Blobs gehen (D-017 · S1). Alle Transporte teilen dasselbe Byte-Format; keiner sieht
/// Klartext. Implementiert von `TellRelayTransport`, `BonjourPeerTransport`, `BYOStorageTransport` (S3/R2, WebDAV,
/// Ordner) und `FolderTransport`.
public protocol SyncTransport: Sendable {
    /// true: Der Cursor bleibt über Durchgänge gültig (Server-Sequenz), `list(after:)` liefert nur Neues.
    /// false: Der Cursor ist nur ein Seiten-Token innerhalb einer vollständigen Auflistung (`nil` = von vorn).
    var durableCursor: Bool { get }
    /// Eine Seite. `nextCursor == nil` heißt: Auflistung für jetzt vollständig.
    func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?)
    func download(_ name: String) async throws -> Data
    /// Idempotent: gleicher Name mit gleichen Bytes darf wiederholt werden.
    func upload(_ name: String, _ data: Data) async throws
    /// Unbekannte Namen werden ignoriert.
    func delete(names: [String]) async throws
}

public enum SyncTransportError: Error, Equatable {
    /// `unsealed`: Netz-Transporte verschicken nur Bytes in TSB1-Hüllenform (siehe `SyncEnvelope.hasSealedShape`)
    case notFound, unauthorized, forbidden, tooLarge, quotaExceeded, conflict, invalidName, invalidResponse, unsealed, http(Int)
}

extension SyncTransport {
    /// Alle Seiten ab `cursor` einsammeln. Rückgabe: Einträge und der letzte gesehene Sequenz-Cursor.
    public func listAll(after cursor: String? = nil) async throws -> (items: [BlobMeta], lastCursor: String?) {
        var items: [BlobMeta] = []
        var next = cursor
        var last = cursor
        var pages = 0
        repeat {
            let page = try await list(after: next)
            items += page.items
            if let c = page.items.last?.cursor { last = c }
            guard page.nextCursor != next || page.items.isEmpty == false else { break }
            next = page.nextCursor
            pages += 1
        } while next != nil && pages < 10_000
        return (items, last)
    }
}

/// Interne Erweiterung für Transporte mit Datenschutz-Wächter: erlaubt das Übergeben eines bereits aus denselben
/// Bytes entschlüsselten `ChangeBundle`, ohne `SyncEnvelope.open` mehrfach auszuführen.
protocol VerifiedBundleUploading: SyncTransport {
    func upload(_ name: String, _ data: Data, verifiedBundle: ChangeBundle) async throws
}

/// Synchroner lokaler Blob-Speicher (der Spiegel, gegen den `SyncEngine` das Replikat abgleicht).
public protocol LocalBlobStore: Sendable {
    func names() throws -> [String]
    func read(_ name: String) throws -> Data
    func write(_ name: String, _ data: Data) throws
    func remove(_ names: [String]) throws
}

/// Gültige Transport-Namen: genau das, was `SyncEngine.randomName` erzeugt (32 Hex + `.tsb`). Alles andere (Pfade,
/// `..`, versteckte Dateien, fremde Endungen) kommt nie aus einem fremden Transport oder Peer in den Spiegel.
public enum SyncBlobName {
    public static func isValid(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1] == Substring(FolderTransport.fileExtension), parts[0].count == 32 else { return false }
        return parts[0].allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }

    static func accepts(_ data: Data, key: SyncKey) -> Bool {
        data.count <= maxBytes && (try? SyncEnvelope.open(data, key: key)) != nil
    }

    /// Größte zulässige Blob-Größe (gleich der Relay-Grenze)
    public static let maxBytes = 8 << 20
}

// MARK: - Ordner (Spiegel und einfacher Transport)

/// Ordner: jede Datei ein Blob (`<zufall>.tsb`, 0600), atomar geschrieben, nie überschrieben.
public struct FolderTransport: SyncTransport, LocalBlobStore {
    public let dir: URL
    public static let fileExtension = "tsb"
    public init(dir: URL) { self.dir = dir }

    public func list() throws -> [String] {
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: dir.path).filter(SyncBlobName.isValid).sorted()
    }

    public func download(_ name: String) throws -> Data {
        guard SyncBlobName.isValid(name) else { throw SyncTransportError.invalidName }
        return try Data(contentsOf: dir.appendingPathComponent(name))
    }

    public func upload(_ name: String, _ data: Data) throws {
        guard SyncBlobName.isValid(name) else { throw SyncTransportError.invalidName }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = dir.appendingPathComponent(name)
        guard !fm.fileExists(atPath: target.path) else { return }
        let tmp = dir.appendingPathComponent(".\(name).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        guard rename(tmp.path, target.path) == 0 else { try? fm.removeItem(at: tmp); throw CocoaError(.fileWriteUnknown) }
    }

    public func delete(names: [String]) throws {
        var firstError: Error?
        for n in names where SyncBlobName.isValid(n) {
            do {
                try FileManager.default.removeItem(at: dir.appendingPathComponent(n))
            } catch CocoaError.fileNoSuchFile {
                continue
            } catch let e as NSError where e.domain == NSPOSIXErrorDomain && e.code == Int(ENOENT) {
                continue
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    // SyncTransport
    public var durableCursor: Bool { false }
    public func list(after cursor: String?) throws -> (items: [BlobMeta], nextCursor: String?) {
        (try list().map { BlobMeta(name: $0) }, nil)
    }

    // LocalBlobStore
    public func names() throws -> [String] { try list() }
    public func read(_ name: String) throws -> Data { try download(name) }
    public func write(_ name: String, _ data: Data) throws { try upload(name, data) }
    public func remove(_ names: [String]) throws { try delete(names: names) }
}

// MARK: - Abbruch-Sperre

/// Sperrt Transport-Schreibzugriffe gegen das Ausschalten. Eine laufende Schreiboperation darf abschließen;
/// nach `cancel()` kann der alte Durchgang keine weiteren beginnen.
public final class SyncTransferGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public func cancel() { lock.withLock { cancelled = true } }

    public var isCancelled: Bool { lock.withLock { cancelled } }

    func whileActive<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            try Task.checkCancellation()
            guard !cancelled else { throw CancellationError() }
            return try body()
        }
    }
}

// MARK: - Spiegel ↔ Transport

/// Merkt sich je Transport, wo der letzte Durchgang stand. Alles begrenzt auf den aktuellen Spiegel.
public struct RemoteSyncState: Codable, Sendable, Equatable {
    /// letzter Sequenz-Cursor (nur `durableCursor`)
    public var cursor: String?
    /// Namen, die der Transport sicher hat (gesendet oder empfangen)
    public var known = RecentSet(cap: 16_384)
    /// Spiegel-Name → Snapshot-Kopf (leer für normale Bündel); spart wiederholtes Entschlüsseln
    public var inspected: [String: ChangeBundle.Snapshot] = [:]
    /// Snapshots, deren abgedeckte Blobs auf diesem Transport schon gelöscht wurden
    public var coversDeleted: Set<String> = []
    /// Echte Blobs dieses Tresors, deren Inhalt diese Version noch nicht lesen kann (neueres Schema). Der Cursor darf
    /// an ihnen vorbei; jeder Durchgang lädt sie erneut, bis ein Update sie öffnet oder der Transport sie löscht.
    /// Bewusst ohne Obergrenze: ein verdrängter Eintrag wäre hinter dem Cursor für immer verloren.
    public var quarantine: Set<String> = []
    /// Remote-Blobs mit durch `privacyLocks` gesperrtem Inhalt, die auf diesem Transport gezielt gelöscht werden müssen.
    public var pendingDeletes: Set<String> = []
    /// Bereits auf diesem Transport erfolgreich gelöschte blockierte Blobs (verhindert erneutes DELETE je Durchgang).
    public var purgedBlobs: Set<String> = []
    public init() {}

    enum CodingKeys: String, CodingKey { case cursor, known, inspected, coversDeleted, quarantine, pendingDeletes, purgedBlobs }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cursor = try c.decodeIfPresent(String.self, forKey: .cursor)
        known = try c.decodeIfPresent(RecentSet.self, forKey: .known) ?? known
        inspected = try c.decodeIfPresent([String: ChangeBundle.Snapshot].self, forKey: .inspected) ?? [:]
        coversDeleted = try c.decodeIfPresent(Set<String>.self, forKey: .coversDeleted) ?? []
        // Stände vor Wave 1b speicherten die Quarantäne als begrenzte `RecentSet`
        if let set = try? c.decodeIfPresent(Set<String>.self, forKey: .quarantine) {
            quarantine = set
        } else if let old = try? c.decodeIfPresent(RecentSet.self, forKey: .quarantine) {
            quarantine = Set(old.order)
        }
        pendingDeletes = try c.decodeIfPresent(Set<String>.self, forKey: .pendingDeletes) ?? []
        purgedBlobs = try c.decodeIfPresent(Set<String>.self, forKey: .purgedBlobs) ?? []
    }
}

public enum SyncReplicator {
    public enum WipeError: Error, Equatable {
        /// Mindestens ein Blob blieb nach dem Löschen auf dem Transport zurück.
        case incomplete(deleted: Int, remaining: [String])
    }

    public struct Copied: Sendable, Equatable {
        public var pulled = 0
        public var pushed = 0
        /// abgelehnt: falscher Name, zu groß, nicht zu öffnen (fremder Tresor, manipuliert)
        public var rejected = 0
        /// auf dem Transport gelöschte, durch einen Snapshot ersetzte oder datenschutzgesperrte Blobs
        public var deleted = 0
        /// davon: größer als die Blob-Grenze (übersprungen, der Rest der Runde läuft weiter)
        public var tooLarge = 0
        /// davon: echt, aber mit neuerem Schema (Quarantäne, jeder Durchgang versucht es erneut)
        public var quarantined = 0
        /// nicht ladbar (Netz, 5xx, 423 …): neue Blobs halten den Cursor oder liegen in Quarantäne, der nächste Durchgang holt sie
        public var failed: [String] = []
        public init() {}
    }

    enum Pull { case pulled, privacyBlocked, rejected, tooLarge, quarantined, unavailable, failed }

    package enum PullVerdict {
        case accepted(ChangeBundle)
        case privacyBlocked(safeRecords: [SyncRecord], device: String)
        case rejected
        case tooLarge
        case quarantined
    }

    /// Belegt endgültig verschwunden: 404/410, ungültiger Name oder eine fehlende Datei im Ordner-Transport
    static func isGone(_ error: Error) -> Bool {
        if let e = error as? SyncTransportError {
            switch e {
            case .notFound, .invalidName, .http(404), .http(410): return true
            default: return false
            }
        }
        if (error as? FolderSyncTransport.Failure) == .invalidName { return true }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError { return true }
        return ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT)
    }

    /// Vorübergehende Fehler halten den Cursor; alles andere (gelöscht, zu groß, ungültig) ist endgültig für diesen Blob.
    static func isTransient(_ error: Error) -> Bool {
        if error is URLError { return true }
        guard let e = error as? SyncTransportError else { return false }
        switch e {
        case .notFound, .tooLarge, .invalidName, .unsealed: return false
        case .http(let code): return code >= 500 || code == 408 || code == 429
        case .unauthorized, .forbidden, .quotaExceeded, .conflict, .invalidResponse: return true
        }
    }

    private static func downloadFailure(_ error: Error) -> Pull {
        if isTransient(error) { return .failed }
        if (error as? SyncTransportError) == .tooLarge || (error as? FolderSyncTransport.Failure) == .tooLarge {
            return .tooLarge
        }
        return isGone(error) || error is SyncEnvelope.Failure ? .rejected : .unavailable
    }

    /// Read-only consumers have no mirror. Persist retry names before advancing past them.
    package struct ImportPage {
        private let remote: any SyncTransport
        private let cursorURL: URL
        private let cursor: String?
        private let last: String?
        private let previous: Set<String>
        package let names: [String]
        package var quarantine = Set<String>()

        package init(from remote: any SyncTransport, cursorURL: URL, reset: Bool = false) async throws {
            self.remote = remote
            self.cursorURL = cursorURL
            cursor = remote.durableCursor && !reset ? try? String(contentsOf: cursorURL, encoding: .utf8) : nil
            let page = try await remote.listAll(after: cursor)
            last = page.lastCursor
            let listed = page.items.map(\.name)
            let file = cursorURL.appendingPathExtension("retry")
            if remote.durableCursor, FileManager.default.fileExists(atPath: file.path) {
                previous = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file))
            } else {
                previous = []
            }
            names = listed + previous.subtracting(listed).sorted()
        }

        package mutating func download(_ name: String) async throws -> Data? {
            do {
                let data = try await remote.download(name)
                return data.count <= SyncBlobName.maxBytes ? data : nil
            } catch {
                if error is CancellationError { throw error }
                let failure = downloadFailure(error)
                if failure == .failed { throw error }
                if failure == .unavailable { quarantine.insert(name) }
                return nil
            }
        }

        package func commit() throws {
            guard remote.durableCursor, quarantine != previous || last != cursor else { return }
            try FileManager.default.createDirectory(at: cursorURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if quarantine != previous {
                try JSONEncoder().encode(quarantine).write(to: cursorURL.appendingPathExtension("retry"), options: .atomic)
            }
            if let last, last != cursor { try Data(last.utf8).write(to: cursorURL, options: .atomic) }
        }
    }

    /// Prüft einen geladenen Blob einmalig: echt und lesbar → annehmen; durch `privacyLocks` gesperrt → nicht spiegeln
    /// und zur Remote-Löschung vormerken (sichere Reste separat bewahren); unbekanntes Schema → Quarantäne; fremd,
    /// manipuliert oder geschütztes Profil → ablehnen.
    package static func inspectPull(_ data: Data, key: SyncKey, privacyLocks: PrivacyLocks) -> PullVerdict {
        guard data.count <= SyncBlobName.maxBytes else { return .tooLarge }
        guard let plain = try? SyncEnvelope.openPayload(data, key: key) else { return .rejected }
        guard let bundle = try? JSONDecoder().decode(ChangeBundle.self, from: plain) else { return .quarantined }
        guard !bundle.records.contains(where: { $0.key.kind == .dictation }) else { return .rejected }
        let admissions = bundle.records.map(\.admission)
        if admissions.contains(.violation) { return .rejected }
        if !privacyLocks.isEmpty, bundle.records.contains(where: { privacyLocks.blocks($0) }) {
            let safe = bundle.records.filter { !privacyLocks.blocks($0) && $0.admission == .accepted }
            return .privacyBlocked(safeRecords: safe, device: bundle.device)
        }
        return admissions.contains(.unreadable) ? .quarantined : .accepted(bundle)
    }

    static func verdict(_ data: Data, key: SyncKey) -> Pull {
        switch inspectPull(data, key: key, privacyLocks: PrivacyLocks()) {
        case .accepted: .pulled
        case .privacyBlocked: .privacyBlocked
        case .rejected: .rejected
        case .tooLarge: .tooLarge
        case .quarantined: .quarantined
        }
    }

    /// Fehlende Blobs in beide Richtungen kopieren. Herein kommt nur, was einen gültigen Namen hat, klein genug ist und
    /// sich mit dem Tresor öffnen lässt. Snapshots gehen nach ihren Teilen hinaus; erst danach werden die abgedeckten
    /// oder datenschutzgesperrten Blobs auf dem Transport gelöscht (nie vorher: kein Fenster ohne Inhalt).
    public static func replicate(mirror: FolderTransport, remote: any SyncTransport, state: inout RemoteSyncState,
                                 key: SyncKey, gate: SyncTransferGate = SyncTransferGate(),
                                 privacyLocks: PrivacyLocks = PrivacyLocks()) async throws -> Copied {
        try gate.whileActive {}
        var c = Copied()
        var local = Set(try mirror.list())
        var openedBundles: [String: (digest: Data, bundle: ChangeBundle)] = [:]
        inspect(mirror: mirror, names: local, state: &state, key: key, cache: &openedBundles)
        let complete = state.inspected.filter { !$0.value.covers.isEmpty && $0.value.parts.allSatisfy(local.contains) }
        let covered = Set(complete.values.flatMap(\.covers)).subtracting(local)

        let listing = try await remote.listAll(after: remote.durableCursor ? state.cursor : nil)
        let remoteNames = listing.items.map(\.name).filter(SyncBlobName.isValid)

        func pull(_ name: String) async throws -> Pull {
            try gate.whileActive {}
            let d: Data
            do { d = try await remote.download(name) } catch {
                if error is CancellationError { throw error }
                return downloadFailure(error)
            }
            switch inspectPull(d, key: key, privacyLocks: privacyLocks) {
            case .accepted(let bundle):
                try gate.whileActive { try mirror.upload(name, d) }
                local.insert(name)
                state.known.insert(name)
                state.inspected[name] = bundle.snapshot ?? ChangeBundle.Snapshot(covers: [], parts: [])
                return .pulled
            case .privacyBlocked(let safeRecords, let device):
                state.pendingDeletes.insert(name)
                state.quarantine.remove(name)
                state.known.remove([name])
                if !safeRecords.isEmpty {
                    let (chunks, _) = try SyncEngine.splitEncoded(safeRecords)
                    for chunk in chunks where !chunk.records.isEmpty {
                        let cleanBundle = ChangeBundle(id: UUID().uuidString, device: device, records: chunk.records)
                        let cleanData = try SyncEnvelope.sealPreencoded(id: cleanBundle.id, device: cleanBundle.device,
                                                                        encodedRecords: chunk.encoded, snapshot: nil, key: key)
                        let cleanName = SyncEngine.randomName()
                        try gate.whileActive { try mirror.upload(cleanName, cleanData) }
                        local.insert(cleanName)
                        state.inspected[cleanName] = ChangeBundle.Snapshot(covers: [], parts: [])
                        openedBundles[cleanName] = (Data(SHA256.hash(data: cleanData)), cleanBundle)
                    }
                }
                return .privacyBlocked
            case .rejected: return .rejected
            case .tooLarge: return .tooLarge
            case .quarantined: return .quarantined
            }
        }
        func count(_ p: Pull, _ name: String) {
            switch p {
            case .pulled: c.pulled += 1; state.quarantine.remove(name)
            case .privacyBlocked: state.quarantine.remove(name)
            case .rejected: c.rejected += 1; state.quarantine.remove(name)
            case .tooLarge: c.rejected += 1; c.tooLarge += 1; state.quarantine.remove(name)
            case .quarantined: c.rejected += 1; c.quarantined += 1; state.quarantine.insert(name)
            case .unavailable: c.failed.append(name); state.quarantine.insert(name)
            case .failed: c.failed.append(name)
            }
        }

        // Der Cursor wandert nur bis vor den ersten vorübergehend fehlgeschlagenen Blob (lückenlos geladen)
        var cursor = state.cursor
        var held = false
        for item in listing.items {
            var ok = true
            if SyncBlobName.isValid(item.name), !local.contains(item.name), !covered.contains(item.name),
               !state.pendingDeletes.contains(item.name) {
                let p = try await pull(item.name)
                count(p, item.name)
                ok = p != .failed
            }
            if !ok { held = true } else if !held, let next = item.cursor { cursor = next }
        }
        if remote.durableCursor { state.cursor = held ? cursor : listing.lastCursor }
        // Quarantäne erneut versuchen (der Cursor ist schon an ihnen vorbei)
        let listed = Set(remoteNames)
        state.quarantine.subtract(state.pendingDeletes)
        for name in state.quarantine.sorted()
        where !listed.contains(name) && !local.contains(name) && !covered.contains(name) && !state.pendingDeletes.contains(name) {
            // vorübergehend gescheitert (`.failed`) oder nicht ladbar (`.unavailable`): bleibt in Quarantäne
            count(try await pull(name), name)
        }
        for n in remoteNames where !state.pendingDeletes.contains(n) { state.known.insert(n) }

        // Senden: normale Bündel und Snapshot-Teile zuerst, abdeckende Snapshots zuletzt
        inspect(mirror: mirror, names: local, state: &state, key: key, cache: &openedBundles)
        let onRemote = remote.durableCursor ? Set(state.known.order) : Set(remoteNames)
        let outgoing = local.subtracting(onRemote)
            .sorted { a, b in
                let ca = state.inspected[a]?.covers.isEmpty == false, cb = state.inspected[b]?.covers.isEmpty == false
                return ca == cb ? a < b : !ca
            }
        for name in outgoing {
            // nicht zu öffnen (fremder Tresor, manipuliert, geschütztes Profil): verlässt den Spiegel nie
            guard state.inspected[name] != nil else { c.rejected += 1; continue }
            let read = try gate.whileActive { try? mirror.download(name) }
            guard let data = read, data.count <= SyncBlobName.maxBytes else { c.rejected += 1; continue }
            let verified: ChangeBundle
            if let cached = openedBundles[name], Data(SHA256.hash(data: data)) == cached.digest {
                verified = cached.bundle
            } else if let opened = try? SyncEnvelope.open(data, key: key) {
                verified = opened
            } else {
                c.rejected += 1
                continue
            }
            try gate.whileActive {}
            if let verifiedRemote = remote as? any VerifiedBundleUploading {
                try await verifiedRemote.upload(name, data, verifiedBundle: verified)
            } else {
                if !privacyLocks.isEmpty, verified.records.contains(where: { privacyLocks.blocks($0) }) {
                    c.rejected += 1
                    continue
                }
                try await remote.upload(name, data)
            }
            state.known.insert(name)
            c.pushed += 1
        }

        // Abgedecktes und datenschutzgesperrtes löschen: was der Transport noch listet, einmal je vollständigem
        // Snapshot und alle vorgemerkten gesperrten Blobs.
        var doomed = Set(remoteNames.filter(covered.contains))
        var completedSnapshots: [String] = []
        for (name, s) in state.inspected where !s.covers.isEmpty && s.parts.allSatisfy(local.contains) && !state.coversDeleted.contains(name) {
            doomed.formUnion(s.covers.filter { !local.contains($0) })
            completedSnapshots.append(name)
        }
        let allPrivacyDeletes = Set(state.pendingDeletes.filter { SyncBlobName.isValid($0) && !local.contains($0) })
        let privacyDeletes: Set<String>
        if remote.durableCursor {
            privacyDeletes = allPrivacyDeletes
        } else {
            let absent = allPrivacyDeletes.subtracting(listed)
            if !absent.isEmpty {
                state.pendingDeletes.subtract(absent)
                state.purgedBlobs.formUnion(absent)
            }
            privacyDeletes = allPrivacyDeletes.intersection(listed)
        }
        doomed.formUnion(privacyDeletes)
        if !doomed.isEmpty {
            try gate.whileActive {}
            let doomedList = doomed.sorted()
            for chunk in stride(from: 0, to: doomedList.count, by: 1000) {
                try await remote.delete(names: Array(doomedList[chunk..<min(chunk + 1000, doomedList.count)]))
            }
            c.deleted = doomed.count
            state.pendingDeletes.subtract(privacyDeletes)
            state.purgedBlobs.formUnion(privacyDeletes)
            state.known.remove(doomed)
            state.quarantine.subtract(doomed)
        }
        state.coversDeleted.formUnion(completedSnapshots)
        state.coversDeleted.formIntersection(local)
        state.known.keepOnly(local)
        return c
    }

    static func inspect(mirror: FolderTransport, names: Set<String>, state: inout RemoteSyncState, key: SyncKey,
                        cache: inout [String: (digest: Data, bundle: ChangeBundle)]) {
        state.inspected = state.inspected.filter { names.contains($0.key) }
        for name in names where state.inspected[name] == nil {
            guard let d = try? mirror.download(name), d.count <= SyncBlobName.maxBytes,
                  let b = try? SyncEnvelope.open(d, key: key) else { continue }
            state.inspected[name] = b.snapshot ?? ChangeBundle.Snapshot(covers: [], parts: [])
            cache[name] = (Data(SHA256.hash(data: d)), b)
        }
    }

    /// Alles im Transport löschen (nach einer Schlüssel-Rotation den alten Tresor leeren).
    /// Meldet nur wirklich entfernte Blobs; Löschfehler und zurückbleibende Blobs werden als Fehler propagiert.
    public static func wipe(_ remote: any SyncTransport) async throws -> Int {
        var seen = Set<String>()
        let names = try await remote.listAll(after: nil).items
            .map(\.name)
            .filter { SyncBlobName.isValid($0) && seen.insert($0).inserted }
        guard !names.isEmpty else { return 0 }
        var firstError: Error?
        for chunk in stride(from: 0, to: names.count, by: 1000) {
            let batch = Array(names[chunk..<min(chunk + 1000, names.count)])
            do {
                try await remote.delete(names: batch)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        let remaining = Set(try await remote.listAll(after: nil).items.map(\.name))
            .intersection(names)
            .sorted()
        if !remaining.isEmpty {
            throw WipeError.incomplete(deleted: names.count - remaining.count, remaining: remaining)
        }
        return names.count
    }
}
