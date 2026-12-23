import Foundation
import Testing
@testable import TellCore
@testable import TellSync

private struct Vault<Case: Decodable>: Decodable {
    let paired_root, root, vault_id, blob_id, nonce, payload, blob: String
    let cases: [Case]
}

private struct DictationCase: Decodable {
    let name, expect, bundle: String
}

private struct ProfileCase: Decodable {
    let name: String
    let changes: [String]
    let winner: Int?
}

private struct Vaults: Decodable {
    let dictations: Vault<DictationCase>
    let profiles: Vault<ProfileCase>

    static func load() throws -> Vaults {
        struct File: Decodable { let vaults: Vaults }
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: contractDir.appendingPathComponent("tsb1-vectors.json"))).vaults
    }
}

private struct Random {
    var state: UInt64
    mutating func below(_ n: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 32) % UInt64(n))
    }
}

private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SyncDictation] = []
    var values: [SyncDictation] { lock.withLock { items } }
    func append(_ value: SyncDictation) { lock.withLock { items.append(value) } }
}

/// The relay as one receiver sees it: single downloads fail, or answer with other bytes.
private final class Relay: SyncTransport, @unchecked Sendable {
    let base = MemoryTransport()
    private let lock = NSLock()
    private var down = false
    private var swaps: [String: Data] = [:]
    let durableCursor = true
    func set(down value: Bool) { lock.withLock { down = value } }
    func replace(_ name: String, with data: Data) { lock.withLock { swaps[name] = data } }
    func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?) { try await base.list(after: cursor) }
    func download(_ name: String) async throws -> Data {
        let (failing, swap) = lock.withLock { (down, swaps[name]) }
        if failing { throw SyncTransportError.http(503) }
        if let swap { return swap }
        return try await base.download(name)
    }
    func upload(_ name: String, _ data: Data) async throws { try await base.upload(name, data) }
    func delete(names: [String]) async throws { try await base.delete(names: names) }
}

@Suite("contract/: Tresore dictations-v1 und profiles-v1")
struct VaultContractTests {
    private func fixture(_ body: (URL, TellSyncStore, SyncKey) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-vault-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TellSyncStore(dir: dir, device: "mac"), key = SyncKey.random()
        try store.enable(key: key)
        try await body(dir, store, key)
    }

    private func bundle(source: String, id: UUID = UUID(), text: String = "Termin") throws -> Data {
        let payload = try JSONSerialization.data(withJSONObject: ["id": id.uuidString, "text": text, "createdAt": 1, "sourceDevice": source])
        let record = SyncRecord(key: .init(kind: .dictation, id: id.uuidString), version: .init(counter: 1, device: source),
                                payload: payload, op: id.uuidString)
        return try JSONEncoder().encode(ChangeBundle(id: id.uuidString, device: source, records: [record]))
    }

    @Test("Ableitung und Umschlag beider Tresore sind byte-gleich mit der Node-Referenz")
    func derivation() throws {
        let vaults = try Vaults.load()
        func check<C>(_ v: Vault<C>, _ derive: (SyncKey) -> SyncKey) throws {
            let paired = try SyncKey(rootData: #require(Data(hex: v.paired_root)))
            let key = derive(paired), blob = try #require(Data(hex: v.blob))
            #expect(key.root.hex == v.root && key.vaultID == v.vault_id)
            #expect(try SyncEnvelope.sealPayload(Data(v.payload.utf8), key: key, blobID: Data(hex: v.blob_id), nonce: Data(hex: v.nonce)) == blob)
            #expect(throws: SyncEnvelope.Failure.tampered) { try SyncEnvelope.openPayload(blob, key: paired) }
        }
        try check(vaults.dictations) { $0.dictationKey }
        try check(vaults.profiles) { $0.profileKey }
    }

    @Test("Android-Diktat: verlustfrei gelesen und unverändert weitergeschrieben")
    func androidRoundTrip() async throws {
        try await fixture { _, store, key in
            let lane = DictationSync(store: store, pairedKey: key, syncDictations: { true })
            let id = UUID(), text = "Grüße aus Android, 20 €\nzweite Zeile 🚀"
            let value = try lane.decode(SyncEnvelope.sealPayload(bundle(source: "android", id: id, text: text), key: lane.key))
            #expect(value.id == id && value.text == text && value.createdAt == 1 && value.sourceDevice.rawValue == "android")
            try lane.enqueue(value)
            #expect(try lane.pending.list().map { try lane.decode(lane.pending.download($0)) } == [value])
        }
    }

    @Test("Jeder Diktat-Fall des Vertrags landet in genau seiner Gruppe")
    func dictationCases() async throws {
        let cases = try Vaults.load().dictations.cases
        #expect(Set(cases.map(\.expect)) == ["accept", "wait", "reject"])
        for c in cases {
            try await fixture { dir, store, key in
                let lane = DictationSync(store: store, pairedKey: key, syncDictations: { true })
                let relay = MemoryTransport(), received = Received(), name = SyncEngine.randomName()
                let cursor = dir.appendingPathComponent("cursor")
                try await relay.upload(name, SyncEnvelope.sealPayload(Data(c.bundle.utf8), key: lane.key))
                try await lane.pull(from: relay, cursorURL: cursor) { received.append($0) }
                let waiting = (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: cursor.appendingPathExtension("retry")))) ?? []
                #expect(received.values.count == (c.expect == "accept" ? 1 : 0), "\(c.name)")
                #expect(waiting == (c.expect == "wait" ? [name] : []), "\(c.name)")
                #expect(try String(contentsOf: cursor, encoding: .utf8) == "1", "\(c.name)")
            }
        }
    }

    /// Model: every uploaded packet is imported, waiting or invalid. `learn` stands for the update that knows the source:
    /// the waiting packet becomes readable under the same name.
    @Test("MBT: Kein Diktat geht hinter dem Cursor verloren", arguments: UInt64(1)...40)
    func noDictationIsLost(seed: UInt64) async throws {
        try await fixture { dir, store, key in
            let lane = DictationSync(store: store, pairedKey: key, syncDictations: { true })
            let relay = Relay(), received = Received(), cursor = dir.appendingPathComponent("cursor")
            var random = Random(state: seed), known = Set<UUID>(), waiting: [String: UUID] = [:], trace: [String] = []
            var pulledKnown = Set<UUID>(), pulledWaiting = Set<String>()
            for step in 0..<40 {
                let action = step < 4 ? step : random.below(7)
                switch action {
                case 0, 1, 2, 3:
                    let id = UUID(), name = SyncEngine.randomName()
                    let source = ["android", "iPhone", "watch", "broken"][action]
                    trace.append(source)
                    let plain = source == "broken" ? Data("{}".utf8) : try bundle(source: source, id: id)
                    try await relay.upload(name, SyncEnvelope.sealPayload(plain, key: lane.key))
                    if source == "watch" { waiting[name] = id } else if source != "broken" { known.insert(id) }
                case 4:
                    trace.append("learn")
                    guard let (name, id) = waiting.min(by: { $0.key < $1.key }) else { continue }
                    try relay.replace(name, with: SyncEnvelope.sealPayload(bundle(source: "android", id: id), key: lane.key))
                    waiting[name] = nil
                    known.insert(id)
                case 5:
                    trace.append("outage")
                    relay.set(down: true)
                    do { try await lane.pull(from: relay, cursorURL: cursor) { received.append($0) } } catch SyncTransportError.http(503) {}
                    relay.set(down: false)
                default:
                    trace.append("pull")
                    try await lane.pull(from: relay, cursorURL: cursor) { received.append($0) }
                    pulledKnown = known
                    pulledWaiting = Set(waiting.keys)
                }
                let ids = received.values.map(\.id)
                let file = cursor.appendingPathExtension("retry")
                let stored = (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file))) ?? []
                #expect(ids.count == Set(ids).count && Set(ids) == pulledKnown, "Seed \(seed): \(trace)")
                #expect(stored == pulledWaiting, "Seed \(seed): \(trace)")
                guard Set(ids) == pulledKnown, stored == pulledWaiting else { return }
            }
        }
    }

    @Test("Jeder Profil-Fall des Vertrags hat denselben Gewinner, egal in welcher Reihenfolge zugestellt")
    func profileCases() async throws {
        let cases = try Vaults.load().profiles.cases
        #expect(cases.count >= 7)
        for c in cases {
            for order in [c.changes, c.changes.reversed()] {
                try await fixture { dir, store, key in
                    let profiles = ProfileStore(directory: dir), relay = MemoryTransport()
                    try profiles.enable(true)
                    for change in order {
                        try await relay.upload(SyncEngine.randomName(), SyncEnvelope.sealPayload(Data(change.utf8), key: key.profileKey))
                        try await profiles.transfer(store: store, pairedKey: key, remote: relay)
                    }
                    let expected = try c.winner.map { try JSONDecoder().decode(ProfileStore.Change.self, from: Data(c.changes[$0].utf8)) }
                    #expect(try stored(dir) == (expected.map { [$0] } ?? []), "\(c.name)")
                }
            }
        }
    }

    private func stored(_ dir: URL) throws -> [ProfileStore.Change] {
        let url = dir.appendingPathComponent("profiles.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([ProfileStore.Change].self, from: Data(contentsOf: url))
    }

    /// Two devices edit, delete and receive stale changes in any order.
    @Test("MBT: Ältere Profil-Revision gewinnt nie, beide Geräte enden gleich", arguments: UInt64(1)...40)
    func olderRevisionNeverWins(seed: UInt64) async throws {
        try await fixture { root, _, key in
            let relay = MemoryTransport(), id = UUID()
            let devices = try ["a", "b"].map { name in
                let dir = root.appendingPathComponent(name), store = TellSyncStore(dir: dir, device: name), profiles = ProfileStore(directory: dir)
                try store.enable(key: key)
                try profiles.enable(true)
                return (dir: dir, store: store, profiles: profiles)
            }
            var random = Random(state: seed), revisions: [UInt64] = [0, 0], highest: UInt64 = 0, trace: [String] = []
            for step in 0..<30 {
                let n = random.below(2), device = devices[n], action = random.below(5)
                trace.append("\(n):\(action)")
                switch action {
                case 0: try device.profiles.save(DictationProfile(id: id, name: "P\(step)"))
                case 1: try device.profiles.delete(id)
                case 2:
                    let stale = ProfileStore.Change(id: id, revision: UInt64(random.below(4)), operation: UUID(),
                                                    profile: random.below(2) == 0 ? nil : DictationProfile(id: id, name: "Alt"))
                    highest = max(highest, stale.revision)
                    try await relay.upload(SyncEngine.randomName(), SyncEnvelope.sealPayload(JSONEncoder().encode(stale), key: key.profileKey))
                default: try await device.profiles.transfer(store: device.store, pairedKey: key, remote: relay)
                }
                let revision = try stored(device.dir).first?.revision ?? 0
                #expect(revision >= revisions[n], "Seed \(seed): \(trace)")
                revisions[n] = revision
                highest = max(highest, revision)
            }
            for device in devices + devices {
                try await device.profiles.transfer(store: device.store, pairedKey: key, remote: relay)
            }
            let a = try stored(devices[0].dir), b = try stored(devices[1].dir)
            #expect(a == b, "Seed \(seed): \(trace)")
            #expect((a.first?.revision ?? 0) == highest, "Seed \(seed): \(trace)")
        }
    }
}
