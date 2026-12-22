import CryptoKit
import Foundation
import TellCore

extension SyncKey {
    public var profileKey: SyncKey {
        let bytes = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: root), salt: Self.hkdfSalt,
                                          info: Data("profiles-v1".utf8), outputByteCount: Self.rootBytes)
        return try! SyncKey(rootData: bytes.withUnsafeBytes { Data($0) })
    }
}

public struct ProfileStore: Sendable {
    struct Change: Codable, Equatable, Sendable {
        let id: UUID
        let revision: UInt64
        let operation: UUID
        let profile: DictationProfile?

        func wins(over other: Change) -> Bool {
            if revision != other.revision { return revision > other.revision }
            if (profile == nil) != (other.profile == nil) { return profile == nil }
            return operation.uuidString > other.operation.uuidString
        }
    }

    private let url: URL
    public init(directory: URL) { url = directory.appendingPathComponent("profiles.json") }

    private func read() throws -> [Change] {
        do { return try JSONDecoder().decode([Change].self, from: Data(contentsOf: url)) }
        catch CocoaError.fileReadNoSuchFile { return [] }
    }

    public func profiles() throws -> [DictationProfile] {
        try read().compactMap(\.profile).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func save(_ profile: DictationProfile) throws {
        var profile = profile
        profile.normalizeRules()
        try edit(profile.id, profile)
    }
    public func delete(_ id: UUID) throws { try edit(id, nil) }

    private func edit(_ id: UUID, _ value: DictationProfile?) throws {
        try StoreFileLock.withExclusiveLock(for: url) {
            let current = try read()
            let revision = current.first { $0.id == id }?.revision ?? 0
            guard revision < UInt64.max - 1 else { throw CocoaError(.fileWriteUnknown) }
            try apply(Change(id: id, revision: revision + 1, operation: UUID(), profile: value), to: current)
        }
    }

    private func apply(_ change: Change, to current: [Change]) throws {
        guard change.revision > 0, change.revision < UInt64.max,
              change.profile.map({ $0.id == change.id && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true,
              try JSONEncoder().encode(change).count <= 64_000 else { throw SyncEnvelope.Failure.invalidRecords }
        if let old = current.first(where: { $0.id == change.id }), !change.wins(over: old) { return }
        let next = current.filter { $0.id != change.id } + [change]
        try JSONEncoder().encode(next).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private var toggle: URL { url.deletingLastPathComponent().appendingPathComponent("profiles.enabled") }
    public var enabled: Bool { (try? Data(contentsOf: toggle)) == Data([1]) }

    public func enable(_ value: Bool) throws {
        try FileManager.default.createDirectory(at: toggle.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([value ? 1 : 0]).write(to: toggle, options: .atomic)
    }

    /// Each revision is immutable. Receipts are scoped to the paired key and relay, never to the main replica.
    public func transfer(store: TellSyncStore, pairedKey: SyncKey, remote: any SyncTransport) async throws {
        func allowed() -> Bool {
            enabled && store.transferAllowed && !Task.isCancelled && store.key() == pairedKey
        }
        guard allowed() else { return }
        let key = pairedKey.profileKey
        let relay = remote as? TellRelayTransport
        if let relay {
            guard relay.vaultID == key.vaultID, relay.baseURL.scheme?.lowercased() == "https" else { throw SyncTransportError.forbidden }
        }
        let dir = store.dir.appendingPathComponent("profiles/" + key.vaultID + "/" + (relay?.cursorScope ?? "local"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        func receipt(_ change: Change) -> URL { dir.appendingPathComponent(change.operation.uuidString) }
        var page = try await SyncReplicator.ImportPage(from: remote, cursorURL: dir.appendingPathComponent("cursor"))
        for name in page.names {
            guard allowed() else { return }
            guard let blob = try await page.download(name) else { continue }
            guard let data = try? SyncEnvelope.openPayload(blob, key: key), data.count <= 64_000,
                  let change = try? JSONDecoder().decode(Change.self, from: data) else { continue }
            guard allowed() else { return }
            do {
                try StoreFileLock.withExclusiveLock(for: url) { try apply(change, to: read()) }
            } catch is SyncEnvelope.Failure {
                continue
            }
            try Data().write(to: receipt(change))
        }
        guard allowed() else { return }
        try page.commit()
        for change in try read() where !FileManager.default.fileExists(atPath: receipt(change).path) {
            let blob = try SyncEnvelope.sealPayload(JSONEncoder().encode(change), key: key)
            guard allowed() else { return }
            try await remote.upload(SyncEngine.randomName(), blob)
            try Data().write(to: receipt(change))
        }
    }
}
