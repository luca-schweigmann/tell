import CryptoKit
import Foundation

extension SyncKey {
    /// Legacy decoders reject an entire bundle on an unknown kind. Keep their namespace unchanged.
    public var dictationKey: SyncKey {
        let bytes = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: root), salt: Self.hkdfSalt,
                                           info: Data("dictations-v1".utf8), outputByteCount: Self.rootBytes)
        return try! SyncKey(rootData: bytes.withUnsafeBytes { Data($0) })
    }
}

public struct SyncDictation: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable { case iPhone, mac, android }
    public enum Context: Sendable { case standard, password, incognito, excludedApp, protected, unknown }
    public let id: UUID
    public let text: String
    public let createdAt: Double
    public let sourceDevice: Source

    public init?(id: UUID, text: String, createdAt: Double, sourceDevice: Source, context: Context) {
        guard context == .standard else { return nil }
        self.id = id
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.createdAt = createdAt
        self.sourceDevice = sourceDevice
        guard valid else { return nil }
    }

    public var valid: Bool {
        guard !text.isEmpty, text.utf8.count <= 512_000, (0...253402300799).contains(createdAt) else { return false }
        return !text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .contains { $0 == "point" || $0 == "kunde" || $0 == "lokal" }
    }
}

extension SyncRecord {
    var dictation: SyncDictation? {
        guard key.kind == .dictation, profile == nil, base == nil, ancestry == nil, let payload,
              let fields = try? JSONSerialization.jsonObject(with: payload) as? [String: Any], fields.count == 4,
              let value = try? JSONDecoder().decode(SyncDictation.self, from: payload),
              value.valid, value.id.uuidString == key.id, value.sourceDevice.rawValue == version.device else { return nil }
        return value
    }

    /// Valid in every respect except for a source that only a newer version knows. Must wait for an update, never be skipped.
    var hasUnknownDictationSource: Bool {
        guard let payload, var fields = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let source = fields["sourceDevice"] as? String, !source.isEmpty, source == version.device,
              SyncDictation.Source(rawValue: source) == nil else { return false }
        let known = SyncDictation.Source.mac.rawValue
        fields["sourceDevice"] = known
        var record = self
        record.version.device = known
        record.payload = try? JSONSerialization.data(withJSONObject: fields)
        return record.dictation != nil
    }
}

/// Immutable, encrypted pending records. The receiver commits the cursor only after durable import.
public struct DictationSync: Sendable {
    public struct UnknownSource: Error {}

    public let key: SyncKey
    public let pending: FolderTransport
    private let enabled: @Sendable () -> Bool

    public init(store: TellSyncStore, pairedKey: SyncKey, syncDictations: @escaping @Sendable () -> Bool) {
        key = pairedKey.dictationKey
        pending = FolderTransport(dir: store.dir.appendingPathComponent("dictations/" + key.vaultID))
        enabled = { store.transferAllowed && syncDictations() && store.key() == pairedKey && !Task.isCancelled }
    }

    public func enqueue(_ value: SyncDictation) throws {
        guard enabled(), value.valid else { return }
        let id = value.id.uuidString
        let source = value.sourceDevice.rawValue
        let record = SyncRecord(key: .init(kind: .dictation, id: id), version: .init(counter: 1, device: source),
                                payload: try JSONEncoder().encode(value), op: id)
        let bundle = ChangeBundle(id: id, device: source, records: [record])
        let blob = try SyncEnvelope.seal(bundle, key: key)
        guard enabled() else { return }
        try pending.upload(SyncEngine.randomName(), blob)
    }

    public func decode(_ blob: Data) throws -> SyncDictation {
        let plain = try SyncEnvelope.openPayload(blob, key: key)
        guard let bundle = try? JSONDecoder().decode(ChangeBundle.self, from: plain),
              bundle.snapshot == nil, bundle.records.count == 1, let record = bundle.records.first,
              bundle.id == record.key.id, record.op == bundle.id,
              record.version.device == bundle.device, record.version.counter == 1 else {
            throw SyncEnvelope.Failure.invalidRecords
        }
        if let value = record.dictation { return value }
        throw record.hasUnknownDictationSource ? UnknownSource() : SyncEnvelope.Failure.invalidRecords
    }

    private func check(_ remote: any SyncTransport) throws {
        if let relay = remote as? TellRelayTransport {
            guard relay.vaultID == key.vaultID, relay.baseURL.scheme?.lowercased() == "https" else {
                throw SyncTransportError.forbidden
            }
        }
    }

    @discardableResult
    public func push(to remote: any SyncTransport, allow: @Sendable (SyncDictation) -> Bool) async throws -> Int {
        guard enabled() else { return 0 }
        try check(remote)
        var sent = 0
        for name in try pending.list() {
            guard enabled() else { break }
            let blob = try pending.download(name)
            let allowed = (try? decode(blob)).map(allow) == true
            guard enabled() else { break }
            guard allowed else {
                try pending.delete(names: [name])
                continue
            }
            try await remote.upload(name, blob)
            try pending.delete(names: [name])
            sent += 1
        }
        return sent
    }

    public func pull(from remote: any SyncTransport, cursorURL: URL,
                     apply: @Sendable (SyncDictation) throws -> Void) async throws {
        guard enabled() else { return }
        try check(remote)
        let cursorURL = (remote as? TellRelayTransport).map { cursorURL.appendingPathExtension($0.cursorScope) } ?? cursorURL
        var page = try await SyncReplicator.ImportPage(from: remote, cursorURL: cursorURL)
        for name in page.names {
            guard enabled() else { return }
            guard let blob = try await page.download(name) else { continue }
            let value: SyncDictation
            do { value = try decode(blob) }
            catch is UnknownSource {
                page.quarantine.insert(name)
                continue
            }
            catch is SyncEnvelope.Failure { continue }
            guard enabled() else { return }
            try apply(value)
        }
        guard enabled() else { return }
        try page.commit()
    }
}

extension TellRelayTransport {
    /// Changing relay must never skip the beginning of the new server's sequence.
    public var cursorScope: String {
        Data(SHA256.hash(data: Data(baseURL.absoluteString.utf8))).hex
    }
}
