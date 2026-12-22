import Foundation
import UIKit
import TellShared
import XCTest
@testable import Tell

@MainActor
final class VaultPairingTests: DeviceStoreTestCase {
    func testMobileProfilesEncryptedRoundTripAndSelection() async throws {
        let dir = try makeTempDir()
        let key = SyncKey.random()
        let mac = TellSyncStore(dir: dir.appendingPathComponent("mac"), device: "mac")
        let defaults = try makeDefaults()
        let phone = TellSyncController(directory: dir.appendingPathComponent("phone"), defaults: defaults)
        try mac.enable(key: key)
        try phone.store.enable(key: key)
        let source = ProfileStore(directory: mac.dir)
        let receiver = ProfileStore(directory: phone.store.dir)
        let remote = FolderSyncTransport(dir: dir.appendingPathComponent("transport"))
        var profile = DictationProfile(name: "Schreiben")
        profile.language = "de"
        profile.sttEngine = .appleSpeech
        profile.delivery = .localCommand
        profile.vocabularySet = ["Testbegriff"]
        try source.save(profile)
        try source.enable(true)
        try await source.transfer(store: mac, pairedKey: key, remote: remote)
        try await receiver.transfer(store: phone.store, pairedKey: key, remote: remote)
        XCTAssertTrue(try receiver.profiles().isEmpty)
        phone.setProfileSync(true)
        try await receiver.transfer(store: phone.store, pairedKey: key, remote: remote)
        phone.reloadProfiles()
        XCTAssertEqual(phone.profiles, [profile])
        let settings = MobileProfiles(defaults)
        settings.select(profile.id)
        XCTAssertEqual(settings.active, profile)
        XCTAssertEqual(LanguageSettings(defaults: defaults).dictationLanguage, "de")
        XCTAssertFalse(CohereNanoSettings(defaults: defaults).isEnabled)
        let data = try JSONEncoder().encode(settings.active)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(fields["path"])
        XCTAssertNil(fields["command"])
        try receiver.delete(profile.id)
        try await receiver.transfer(store: phone.store, pairedKey: key, remote: remote)
        try await source.transfer(store: mac, pairedKey: key, remote: remote)
        phone.reloadProfiles()
        XCTAssertNil(settings.active)
        XCTAssertTrue(try source.profiles().isEmpty)
    }

    func testDeepLinkAndQRNeverPairUntilConfirmedAndCancelKeepsVaultAndRelay() throws {
        let dir = try makeTempDir()
        let mac = try makeSync(in: dir.appendingPathComponent("mac"))
        mac.setupNewVault()
        mac.relayURLString = "https://relay.example.com"
        let uri = try XCTUnwrap(mac.pairingURI)

        // A fresh iPhone: the link only shows a preview.
        let fresh = try makeSync(in: dir.appendingPathComponent("fresh"))
        XCTAssertTrue(fresh.preparePairing(from: uri))
        XCTAssertFalse(fresh.isConnected, "Opening a tell-sync:// link must never pair silently")
        XCTAssertNil(fresh.store.key())
        XCTAssertEqual(fresh.relayURLString, TellSyncController.defaultRelayURLString)
        let preview = try XCTUnwrap(fresh.pendingPairing)
        XCTAssertEqual(preview.vaultPrefix, mac.vaultIDPrefix)
        XCTAssertEqual(preview.relayHost, "relay.example.com")
        XCTAssertFalse(preview.alreadyConnected)
        fresh.cancelPairing()
        XCTAssertNil(fresh.pendingPairing)
        XCTAssertFalse(fresh.isConnected)
        XCTAssertEqual(fresh.relayURLString, TellSyncController.defaultRelayURLString)

        // An iPhone with its own vault: cancelling leaves vault and relay exactly as they were.
        let connected = try makeSync(in: dir.appendingPathComponent("connected"))
        connected.setupNewVault()
        connected.relayURLString = "https://own-relay.example.org"
        let ownWords = connected.words
        let ownVault = try XCTUnwrap(connected.store.key()?.vaultID)
        XCTAssertTrue(connected.preparePairing(from: uri))
        let replace = try XCTUnwrap(connected.pendingPairing)
        XCTAssertTrue(replace.alreadyConnected)
        XCTAssertFalse(replace.isSameVault)
        connected.cancelPairing()
        XCTAssertEqual(connected.words, ownWords)
        XCTAssertEqual(connected.store.key()?.vaultID, ownVault)
        XCTAssertEqual(connected.relayURLString, "https://own-relay.example.org")

        // A QR scan takes the same path; only the explicit confirmation replaces the vault.
        XCTAssertTrue(connected.preparePairing(from: uri))
        XCTAssertTrue(connected.confirmPairing(expected: try XCTUnwrap(connected.pendingPairing)))
        XCTAssertEqual(connected.words, mac.words)
        XCTAssertEqual(connected.relayURLString, "https://relay.example.com")
        XCTAssertNil(connected.pendingPairing)
        XCTAssertFalse(connected.confirmPairing(expected: replace), "Nothing pending: nothing applied")

        // Invalid input never produces a preview.
        XCTAssertFalse(fresh.preparePairing(from: "only three words"))
        XCTAssertNil(fresh.pendingPairing)
        XCTAssertNotNil(fresh.errorMessage)
    }

    func testConfirmAppliesOnlyTheShownRequestAndLeavingForegroundDropsIt() throws {
        let dir = try makeTempDir()
        let macA = try makeSync(in: dir.appendingPathComponent("macA"))
        macA.setupNewVault()
        let uriA = try XCTUnwrap(macA.pairingURI)
        let macB = try makeSync(in: dir.appendingPathComponent("macB"))
        macB.setupNewVault()
        macB.relayURLString = "https://evil.example.net"
        let uriB = try XCTUnwrap(macB.pairingURI)

        let phone = try makeSync(in: dir.appendingPathComponent("phone"))
        // A is shown, B arrives meanwhile (a second link or scan): confirming A never writes B.
        XCTAssertTrue(phone.preparePairing(from: uriA))
        let shownA = try XCTUnwrap(phone.pendingPairing)
        XCTAssertTrue(phone.preparePairing(from: uriB))
        XCTAssertNotEqual(phone.pendingPairing?.id, shownA.id)
        XCTAssertFalse(phone.confirmPairing(expected: shownA))
        XCTAssertFalse(phone.isConnected)
        XCTAssertNil(phone.store.key())
        XCTAssertEqual(phone.relayURLString, TellSyncController.defaultRelayURLString, "B's relay never applied")
        XCTAssertNil(phone.pendingPairing)
        XCTAssertNotNil(phone.errorMessage)

        // The same link twice is two requests: an old confirmation never applies a newer one.
        XCTAssertTrue(phone.preparePairing(from: uriA))
        let first = try XCTUnwrap(phone.pendingPairing)
        XCTAssertTrue(phone.preparePairing(from: uriA))
        XCTAssertFalse(phone.confirmPairing(expected: first))
        XCTAssertFalse(phone.isConnected)

        // Leaving the foreground drops the dialog's request.
        XCTAssertTrue(phone.preparePairing(from: uriA))
        let beforeBackground = try XCTUnwrap(phone.pendingPairing)
        phone.sceneLeftForeground()
        XCTAssertNil(phone.pendingPairing)
        XCTAssertFalse(phone.confirmPairing(expected: beforeBackground))
        XCTAssertFalse(phone.isConnected)

        // The request shown and confirmed is applied.
        XCTAssertTrue(phone.preparePairing(from: uriA))
        XCTAssertTrue(phone.confirmPairing(expected: try XCTUnwrap(phone.pendingPairing)))
        XCTAssertEqual(phone.words, macA.words)
    }

    func testKeyRotationWipeFailureSurfacesRetryableErrorInsteadOfSuccess() async throws {
        let dir = try makeTempDir()
        let sync = try makeSync(in: dir)
        sync.setupNewVault()
        sync.relayURLString = "https://relay.test"
        let oldWords = sync.words
        let relay = RecordingRelay()

        await sync.rotateKey(httpClient: DeleteFailingHTTPClient(relay: relay))
        XCTAssertNotEqual(sync.words, oldWords, "the new key is active")
        XCTAssertNil(sync.statusMessage, "no success claim")
        XCTAssertTrue(sync.errorMessage?.contains("ließ sich aber nicht leeren") == true, sync.errorMessage ?? "")
        XCTAssertTrue(sync.hasUnwipedOldVault)

        await sync.retryOldVaultWipe(httpClient: relay)
        XCTAssertNil(sync.errorMessage)
        XCTAssertTrue(sync.statusMessage?.contains("alte Tresor auf dem Tell Relay ist geleert") == true)
        XCTAssertFalse(sync.hasUnwipedOldVault)
        XCTAssertGreaterThan(relay.requestCount, 0)
    }

    func testOldVaultWipeIsBoundToOriginalRelayAndSurvivesRelaunch() async throws {
        let dir = try makeTempDir()
        let syncDir = dir.appendingPathComponent("sync", isDirectory: true)
        let defaults = try makeDefaults()
        let sync = TellSyncController(directory: syncDir, defaults: defaults)
        sync.bonjourEnabled = false
        sync.setupNewVault()
        sync.relayURLString = "https://old-relay.test"
        let oldKey = try XCTUnwrap(sync.store.key())
        let oldVault = oldKey.vaultID
        let relay = RecordingRelay()
        await sync.rotateKey(httpClient: DeleteFailingHTTPClient(relay: relay))
        XCTAssertTrue(sync.hasUnwipedOldVault)
        XCTAssertEqual(sync.pendingVaultWipes.map(\.relayURL), ["https://old-relay.test"])
        XCTAssertEqual(sync.pendingVaultWipes.first?.vaultPrefix, String(oldVault.prefix(8)))

        // The relay URL changes, Tell relaunches: the job is still there, for the original relay.
        sync.relayURLString = "https://new-relay.test"
        let relaunched = TellSyncController(directory: syncDir, defaults: defaults)
        XCTAssertTrue(relaunched.hasUnwipedOldVault, "kept across a relaunch")
        XCTAssertEqual(relaunched.pendingVaultWipes.map(\.relayURL), ["https://old-relay.test"])

        await relaunched.retryOldVaultWipe(httpClient: relay)
        XCTAssertFalse(relaunched.hasUnwipedOldVault)
        XCTAssertGreaterThan(relay.requestCount, 0)
        XCTAssertEqual(Set(relay.hosts), ["old-relay.test"], "never the relay URL set later")
        let touched = Set(relay.paths.compactMap { path -> String? in
            let parts = path.split(separator: "/")
            guard parts.count >= 3, parts[1] == "vault" else { return nil }
            return String(parts[2])
        })
        XCTAssertEqual(touched, [oldVault, oldKey.dictationKey.vaultID, oldKey.profileKey.vaultID], "only the three original vaults")
        XCTAssertTrue(relay.paths.allSatisfy { path in touched.contains { path.contains("/vault/\($0)/") } })
        XCTAssertFalse(TellSyncController(directory: syncDir, defaults: defaults).hasUnwipedOldVault, "done for good")
    }

    func testOldVaultWipeNeverEmptiesTheActiveVaultOrRunsOnAnUnreadableKey() async throws {
        let dir = try makeTempDir()
        let relay = RecordingRelay()
        let jobs = FakeSecureItem()
        let syncDir = dir.appendingPathComponent("sync", isDirectory: true)
        let sync = TellSyncController(directory: syncDir, defaults: try makeDefaults(), wipeJobs: jobs)
        sync.bonjourEnabled = false
        sync.setupNewVault()
        sync.relayURLString = "https://relay.test"
        let companion = try makeCompanion(in: dir, sync: sync)
        XCTAssertTrue(companion.addTerm("TrailMap"))
        await sync.syncNow(companion: companion, httpClient: relay, discoverSeconds: 0)
        let active = try XCTUnwrap(sync.store.key())
        let onRelay = relay.allBlobs().count
        XCTAssertGreaterThan(onRelay, 0)

        // Tell died after saving the job and before the key changed: the job names the vault still in use.
        let stale = TellSyncController.PendingVaultWipe(id: "stale", relayURL: "https://relay.test", oldKeyRoot: active.rootData,
                                                        vaultPrefix: String(active.vaultID.prefix(8)))
        jobs.data = try JSONEncoder().encode([stale])
        let relaunched = TellSyncController(directory: syncDir, defaults: try makeDefaults(), wipeJobs: jobs)
        relaunched.bonjourEnabled = false
        relaunched.relayURLString = "https://relay.test"
        XCTAssertTrue(relaunched.hasUnwipedOldVault)
        let requestsBefore = relay.requestCount
        await relaunched.retryOldVaultWipe(httpClient: relay)
        XCTAssertEqual(relay.requestCount, requestsBefore, "not one request against the active vault")
        XCTAssertEqual(relay.allBlobs().count, onRelay)
        XCTAssertTrue(relaunched.statusMessage?.contains("auf dem Tell Relay wurde nichts gelöscht") == true, relaunched.statusMessage ?? "")
        XCTAssertFalse(relaunched.hasUnwipedOldVault, "the job that never applied is dropped")
        XCTAssertNil(jobs.data)

        // A real rotation whose wipe failed; then the active key can't be read: nothing is wiped, the job stays.
        await relaunched.rotateKey(httpClient: DeleteFailingHTTPClient(relay: relay))
        XCTAssertEqual(relaunched.pendingVaultWipes.count, 1)
        let keyURL = syncDir.appendingPathComponent("sync.key")
        let goodKey = try Data(contentsOf: keyURL)
        try Data("kaputt".utf8).write(to: keyURL)
        let beforeUnreadable = relay.requestCount
        await relaunched.retryOldVaultWipe(httpClient: relay)
        XCTAssertEqual(relay.requestCount, beforeUnreadable)
        XCTAssertEqual(relay.allBlobs().count, onRelay)
        XCTAssertTrue(relaunched.errorMessage?.contains("Es wurde nichts gelöscht") == true, relaunched.errorMessage ?? "")
        XCTAssertEqual(relaunched.pendingVaultWipes.count, 1)

        // Readable again (the new key): the old vault is emptied.
        try goodKey.write(to: keyURL)
        await relaunched.retryOldVaultWipe(httpClient: relay)
        XCTAssertGreaterThan(relay.requestCount, beforeUnreadable)
        XCTAssertEqual(relay.allBlobs().count, 0)
        XCTAssertFalse(relaunched.hasUnwipedOldVault)
    }

    func testUnreadableWipeJobListIsNeverOverwritten() async throws {
        let dir = try makeTempDir()
        let jobs = FakeSecureItem()
        let other = SyncKey.random()
        let kept = TellSyncController.PendingVaultWipe(id: "kept", relayURL: "https://elsewhere.test", oldKeyRoot: other.rootData,
                                                       vaultPrefix: String(other.vaultID.prefix(8)))
        let keptData = try JSONEncoder().encode([kept])
        jobs.data = keptData
        jobs.readError = TellKeychainItem.Failure(status: errSecInteractionNotAllowed)
        let sync = TellSyncController(directory: dir.appendingPathComponent("sync", isDirectory: true), defaults: try makeDefaults(), wipeJobs: jobs)
        sync.bonjourEnabled = false
        sync.setupNewVault()
        sync.relayURLString = "https://relay.test"
        XCTAssertTrue(sync.vaultWipesUnreadable)
        XCTAssertTrue(sync.hasUnwipedOldVault, "the retry stays offered")

        let words = sync.words
        await sync.rotateKey(httpClient: FailingHTTPClient())
        XCTAssertEqual(sync.words, words, "no key change without the job on record")
        XCTAssertNotNil(sync.errorMessage)
        await sync.retryOldVaultWipe(httpClient: FailingHTTPClient())
        XCTAssertTrue(sync.errorMessage?.contains("nicht lesen") == true, sync.errorMessage ?? "")
        XCTAssertEqual(jobs.writes, 0, "a list that can't be read is never written over")
        XCTAssertEqual(jobs.data, keptData)

        // Garbage in the item is unreadable too.
        jobs.readError = nil
        jobs.data = Data("kaputt".utf8)
        await sync.rotateKey(httpClient: FailingHTTPClient())
        XCTAssertEqual(sync.words, words)
        XCTAssertEqual(jobs.writes, 0)

        // Readable again: the new job joins the one already there.
        jobs.data = keptData
        let relay = RecordingRelay()
        await sync.rotateKey(httpClient: DeleteFailingHTTPClient(relay: relay))
        XCTAssertNotEqual(sync.words, words)
        let stored = try JSONDecoder().decode([TellSyncController.PendingVaultWipe].self, from: try XCTUnwrap(jobs.data))
        XCTAssertEqual(stored.map(\.id).first, "kept")
        XCTAssertEqual(stored.count, 2)
        XCTAssertFalse(sync.vaultWipesUnreadable)

        // The real Keychain: only „no item“ is empty.
        XCTAssertNil(try TellKeychainItem(service: "app.usetell.tell.tests", account: UUID().uuidString).read())
    }

    func testTakingOverAnotherRelayResetsCursorSoAnEmptyRelayGetsEveryBlob() async throws {
        let dir = try makeTempDir()
        let relayA = RecordingRelay()
        let relayB = RecordingRelay()
        let phoneSync = try makeSync(in: dir.appendingPathComponent("phone"))
        phoneSync.setupNewVault()
        phoneSync.relayURLString = "https://relay-a.test"
        let key = try XCTUnwrap(phoneSync.store.key())
        let phone = try makeCompanion(in: dir.appendingPathComponent("phone"), sync: phoneSync)
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "s1", title: "Planung", start: Date(timeIntervalSince1970: 1_780_000_000), duration: 60)))
        XCTAssertTrue(phone.addTerm("TrailMap"))
        await phoneSync.syncNow(companion: phone, httpClient: relayA, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        let onA = relayA.allBlobs().count
        XCTAssertGreaterThan(onA, 0)

        // „Relay übernehmen“: same vault, relay B.
        let uri = SyncPairing(key: key, relay: URL(string: "https://relay-b.test")!).uri
        XCTAssertTrue(phoneSync.preparePairing(from: uri))
        let pending = try XCTUnwrap(phoneSync.pendingPairing)
        XCTAssertTrue(pending.isSameVault && pending.changesRelay)
        XCTAssertTrue(phoneSync.confirmPairing(expected: pending))
        XCTAssertEqual(phoneSync.relayURLString, "https://relay-b.test")
        await phoneSync.syncNow(companion: phone, httpClient: relayB, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        XCTAssertEqual(relayB.allBlobs().count, onA, "the empty relay B gets every blob relay A has")

        // A device that only knows relay B gets everything.
        let otherDir = dir.appendingPathComponent("other")
        let otherSync = try makeSync(in: otherDir)
        XCTAssertTrue(otherSync.preparePairing(from: uri))
        XCTAssertTrue(otherSync.confirmPairing(expected: try XCTUnwrap(otherSync.pendingPairing)))
        let other = try makeCompanion(in: otherDir, sync: otherSync)
        await otherSync.syncNow(companion: other, httpClient: relayB, discoverSeconds: 0)
        XCTAssertNil(otherSync.errorMessage, otherSync.errorMessage ?? "")
        XCTAssertTrue(other.meetings.contains { $0.id == "s1" })
        XCTAssertTrue(other.words.contains { $0.written == "TrailMap" })
        XCTAssertEqual(try String(contentsOf: TellSyncController.relayStateBindingURL(in: phoneSync.store.dir), encoding: .utf8),
                       "https://relay-b.test")
    }
}

private final class FakeSecureItem: TellSecureItem, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    private var failure: Error?
    private var writeCount = 0
    var data: Data? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    var readError: Error? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }
    var writes: Int { lock.withLock { writeCount } }

    func read() throws -> Data? {
        try lock.withLock {
            if let failure { throw failure }
            return stored
        }
    }

    func write(_ data: Data?) throws {
        lock.withLock {
            writeCount += 1
            stored = data
        }
    }
}


/// Lets a rotation pull from the relay but fails the old-vault wipe, so the pending-wipe
/// retry path can be exercised without blocking the pull. An empty relay has nothing to
/// delete, so its second list (the wipe's) advertises one blob until DELETE fails.
private final class DeleteFailingHTTPClient: SyncHTTPClient, @unchecked Sendable {
    let relay: RecordingRelay
    private let injectEmptyListAfterFirst: Bool
    private let lock = NSLock()
    private var listCalls = 0

    init(relay: RecordingRelay, injectEmptyListAfterFirst: Bool = true) {
        self.relay = relay
        self.injectEmptyListAfterFirst = injectEmptyListAfterFirst
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.httpMethod == "DELETE" { throw URLError(.badServerResponse) }
        let response = try await relay.send(request)
        guard injectEmptyListAfterFirst,
              request.httpMethod == "GET",
              request.url?.path.hasSuffix("/blobs") == true else { return response }
        let call = lock.withLock { listCalls += 1; return listCalls }
        guard call >= 2,
              let object = try? JSONSerialization.jsonObject(with: response.0) as? [String: Any],
              let items = object["items"] as? [Any], items.isEmpty else { return response }
        let body: [String: Any] = [
            "items": [["name": "0123456789abcdef0123456789abcdef.tsb", "size": 1, "seq": "1"]],
            "next": "1",
            "more": false,
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        return (data, response.1)
    }
}
