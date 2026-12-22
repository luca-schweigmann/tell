import Foundation
import TellCore
import Testing
@testable import TellSync

struct ProfileSyncTests {
    @Test func invalidChangeDoesNotBlockNextProfileOrGetReceipt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TellSyncStore(dir: dir, device: "mac")
        let key = SyncKey.random()
        try store.enable(key: key)
        let profiles = ProfileStore(directory: dir)
        try profiles.enable(true)
        let remote = MemoryTransport()
        let profile = DictationProfile(name: "Valid")
        let invalid = ProfileStore.Change(id: profile.id, revision: 0, operation: UUID(), profile: profile)
        let valid = ProfileStore.Change(id: profile.id, revision: 1, operation: UUID(), profile: profile)
        for change in [invalid, valid] {
            let data = try JSONEncoder().encode(change)
            try await remote.upload(SyncEngine.randomName(), SyncEnvelope.sealPayload(data, key: key.profileKey))
        }
        try await profiles.transfer(store: store, pairedKey: key, remote: remote)
        #expect(try profiles.profiles() == [profile])
        let receipts = dir.appendingPathComponent("profiles/" + key.profileKey.vaultID + "/local")
        #expect(try String(contentsOf: receipts.appendingPathComponent("cursor"), encoding: .utf8) == "2")
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: receipts.path)) == ["cursor", valid.operation.uuidString])
        #expect(try FileManager.default.attributesOfItem(atPath: receipts.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test func normalizedRulesMatchBeforeAndAfterSaving() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProfileStore(directory: dir)
        var profile = DictationProfile(name: "Web")
        profile.domains = [" .Example.ORG. ", " . "]
        profile.bundleIDs = [" com.Apple.Mail "]
        try store.save(profile)
        let saved = try #require(store.profiles().first)
        #expect(saved.domains == ["example.org"])
        for p in [profile, saved] {
            #expect(DictationProfile.resolve([p], override: nil, domain: " Docs.example.org. ", bundleID: nil) == p)
            #expect(DictationProfile.resolve([p], override: nil, domain: nil, bundleID: "COM.apple.mail") == p)
        }
    }

    @Test func separateVaultAndOptIn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TellSyncStore(dir: dir, device: "mac")
        let key = SyncKey.random()
        try store.enable(key: key)
        let profiles = ProfileStore(directory: dir)
        var p = DictationProfile(name: "Deutsch")
        p.delivery = .localCommand
        p.domains = ["example.org"]
        try profiles.save(p)
        let remote = FolderSyncTransport(dir: dir.appendingPathComponent("remote"))
        try await profiles.transfer(store: store, pairedKey: key, remote: remote)
        #expect(try remote.folder.list().isEmpty)
        try profiles.enable(true)
        let locked = TellSyncStore(dir: dir, device: "mac", deviceOnly: { true })
        try await profiles.transfer(store: locked, pairedKey: key, remote: remote)
        #expect(try remote.folder.list().isEmpty)
        try await profiles.transfer(store: store, pairedKey: key, remote: remote)
        let names = try remote.folder.list()
        #expect(names.count == 1)
        let blob = try remote.folder.download(#require(names.first))
        #expect(blob.prefix(4) == Data("TSB1".utf8))
        #expect(blob.range(of: Data("example.org".utf8)) == nil)
        #expect(throws: SyncEnvelope.Failure.self) { try SyncEnvelope.openPayload(blob, key: key) }
        #expect(throws: SyncEnvelope.Failure.self) { try SyncEnvelope.openPayload(blob, key: key.dictationKey) }
        let data = try SyncEnvelope.openPayload(blob, key: key.profileKey)
        let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let profile = try #require(payload["profile"] as? [String: Any])
        #expect(Set(profile.keys) == ["id", "name", "sttEngine", "language", "vocabularySet", "fillersOff",
                                     "formatting", "bundleIDs", "domains", "delivery"])
        try await profiles.transfer(store: store, pairedKey: key, remote: remote)
        #expect(try remote.folder.list() == names)
    }

    @Test func overlappingDomainsAndExplicitSelection() {
        var parent = DictationProfile(name: "Web")
        parent.domains = ["example.org"]
        var child = DictationProfile(name: "Docs")
        child.domains = ["docs.example.org"]
        for list in [[parent, child], [child, parent]] {
            #expect(DictationProfile.resolve(list, override: nil, domain: "team.docs.example.org", bundleID: nil) == child)
            #expect(DictationProfile.resolve(list, override: parent.id, domain: "docs.example.org", bundleID: nil) == parent)
            #expect(DictationProfile.resolve(list, override: nil, domain: "badexample.org", bundleID: nil) == nil)
        }
    }
}
