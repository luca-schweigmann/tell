import Foundation
import TellCore
import TellSync
import XCTest
@testable import Tell

/// „Vom Relay löschen“ in `Geräte-Sync`: deletes every blob of the current vault from the Tell Relay,
/// keeps every local item, switches the relay off and lets a later relay round re-upload cleanly.
@MainActor
final class TellRelayDeleteTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var suites: [String] = []

    override func tearDown() async throws {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        tempDirs.removeAll()
        suites.removeAll()
    }

    private func makeCompanion() throws -> TellCompanionStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-relay-delete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        let suite = "tell.relay-delete.\(UUID().uuidString)"
        suites.append(suite)
        let sync = TellSyncController(
            directory: dir.appendingPathComponent("sync", isDirectory: true),
            defaults: try XCTUnwrap(UserDefaults(suiteName: suite))
        )
        sync.bonjourEnabled = false
        sync.relayURLString = "https://relay.example.com"
        return TellCompanionStore(
            historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
            meetingStore: TellMeetingStore(directory: dir),
            glossaryStore: TellGlossaryStore(directory: dir),
            snippetStore: TellSnippetStore(directory: dir),
            sync: sync
        )
    }

    func testDeleteFromRelayWipesVaultKeepsLocalDataAndReuploadsCleanlyAfterReEnable() async throws {
        let companion = try makeCompanion()
        let sync = companion.sync
        sync.setupNewVault()
        _ = companion.addTerm("TellSync")
        _ = companion.addSnippet(trigger: "mfg", text: "Mit freundlichen Grüßen")
        companion.addMeeting(TellMeeting(id: "std", title: "Team Sync", start: Date(), duration: 600, isLocalOnly: false, notes: ["Notiz"]))

        let relay = RelayDeleteHTTPClient()
        await sync.syncNow(companion: companion, httpClient: relay, discoverSeconds: 0)
        let vaultID = try XCTUnwrap(sync.store.key()?.vaultID)
        let uploaded = relay.blobCount(vault: vaultID)
        XCTAssertGreaterThan(uploaded, 0, "Precondition: the relay holds this vault's blobs")
        let localMirror = try sync.store.blobs.list()
        XCTAssertFalse(localMirror.isEmpty)

        let ok = await sync.deleteFromRelay(httpClient: relay)

        XCTAssertTrue(ok)
        XCTAssertNil(sync.errorMessage)
        XCTAssertEqual(relay.blobCount(vault: vaultID), 0, "Every blob of this vault must be gone from the relay")
        let deletes = relay.requests.filter { $0.method == "DELETE" }
        XCTAssertEqual(deletes.count, 1)
        XCTAssertEqual(deletes.first?.path, "/v1/vault/\(vaultID)/blobs")
        XCTAssertEqual(deletes.first?.names.count, uploaded)
        XCTAssertFalse(sync.relayEnabled, "Relay is switched off so the next sync does not upload everything again")
        XCTAssertTrue(sync.isConnected, "Deleting from the relay keeps the 12-word pairing")
        XCTAssertEqual(try sync.store.blobs.list(), localMirror, "The local encrypted mirror stays untouched")
        XCTAssertTrue(companion.glossary.terms.contains("TellSync"))
        XCTAssertEqual(companion.snippets.snippets.first?.trigger, "mfg")
        XCTAssertTrue(companion.meetings.contains(where: { $0.id == "std" }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: TellSyncController.relayStateURL(in: sync.store.dir).path))
        XCTAssertEqual(sync.statusMessage?.contains("\(uploaded) verschlüsselte Blöcke vom Tell Relay gelöscht"), true)

        // A sync with the relay off sends nothing to it.
        let requestsBefore = relay.requests.count
        await sync.syncNow(companion: companion, httpClient: relay, discoverSeconds: 0)
        XCTAssertEqual(relay.requests.count, requestsBefore)

        // Switching the relay back on re-uploads the whole local mirror (no stale "already known" names).
        sync.relayEnabled = true
        await sync.syncNow(companion: companion, httpClient: relay, discoverSeconds: 0)
        XCTAssertEqual(relay.blobCount(vault: vaultID), try sync.store.blobs.list().count)
        XCTAssertGreaterThan(relay.blobCount(vault: vaultID), 0)
    }

    func testDeleteFromRelayUnconfirmedDisablesLocalRelayImmediatelyAndAllowsRetryWhileOff() async throws {
        let companion = try makeCompanion()
        let sync = companion.sync
        sync.setupNewVault()
        _ = companion.addTerm("TellSync")
        let relay = RelayDeleteHTTPClient()
        await sync.syncNow(companion: companion, httpClient: relay, discoverSeconds: 0)
        let vaultID = try XCTUnwrap(sync.store.key()?.vaultID)
        let uploaded = relay.blobCount(vault: vaultID)
        relay.failDeletes = true

        // Oracle 2nd Audit P2.1: local Relay turns OFF BEFORE the network DELETE so a lost response
        // never leaves this iPhone silently re-uploading; user sees "nicht bestätigt" and can retry while OFF.
        let ok = await sync.deleteFromRelay(httpClient: relay)

        XCTAssertFalse(ok)
        XCTAssertTrue(sync.errorMessage?.contains("nicht bestätigt") == true)
        XCTAssertFalse(sync.relayEnabled, "P2.1: local Relay must turn off immediately before awaiting DELETE")
        XCTAssertFalse(sync.isSyncing)
        XCTAssertEqual(relay.blobCount(vault: vaultID), uploaded)
        XCTAssertTrue(companion.glossary.terms.contains("TellSync"))

        // Retrying delete while relayEnabled == false MUST still work cleanly!
        relay.failDeletes = false
        let retried = await sync.deleteFromRelay(httpClient: relay)
        XCTAssertTrue(retried, "P2.1: user must be able to retry deleteFromRelay while Relay is off")
        XCTAssertEqual(relay.blobCount(vault: vaultID), 0)
        XCTAssertFalse(sync.relayEnabled)
        XCTAssertTrue(sync.statusMessage?.contains("auf diesem iPhone") == true)
    }

    func testDeleteFromRelayWithoutVaultOrValidURLSendsNothing() async throws {
        let companion = try makeCompanion()
        let sync = companion.sync
        let relay = RelayDeleteHTTPClient()

        let withoutVault = await sync.deleteFromRelay(httpClient: relay)
        XCTAssertFalse(withoutVault)
        XCTAssertEqual(sync.errorMessage, "Geräte-Sync ist nicht eingerichtet.")

        sync.setupNewVault()
        sync.relayURLString = "kein link"
        let withoutURL = await sync.deleteFromRelay(httpClient: relay)
        XCTAssertFalse(withoutURL)
        XCTAssertEqual(sync.errorMessage, "Keine gültige Relay-URL eingetragen.")
        XCTAssertTrue(relay.requests.isEmpty)
    }
}

/// In-memory Tell Relay (`contract/relay-api.md` subset) that records every request.
private final class RelayDeleteHTTPClient: SyncHTTPClient, @unchecked Sendable {
    struct Request: Equatable {
        var method: String
        var path: String
        var names: [String]
    }

    private let lock = NSLock()
    private var blobs: [String: [String: Data]] = [:]
    private var order: [String: [(name: String, seq: Int)]] = [:]
    private var seq = 0
    private var recorded: [Request] = []
    private var failing = false

    var requests: [Request] { lock.withLock { recorded } }
    var failDeletes: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }

    func blobCount(vault: String) -> Int {
        lock.withLock { blobs[vault]?.count ?? 0 }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw SyncTransportError.invalidResponse }
        let parts = url.pathComponents.filter { $0 != "/" }
        let method = request.httpMethod ?? "GET"
        var names: [String] = []
        if method == "DELETE", let body = request.httpBody,
           let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            names = obj["names"] as? [String] ?? []
        }
        return lock.withLock {
            recorded.append(Request(method: method, path: url.path, names: names))
            guard parts.count >= 4, parts[0] == "v1", parts[1] == "vault", parts[3] == "blobs" else {
                return (Data(), response(url, 404))
            }
            let vault = parts[2]
            switch (method, parts.count) {
            case ("GET", 4):
                let after = Int(URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "after" })?.value ?? "0") ?? 0
                let items = (order[vault] ?? [])
                    .filter { $0.seq > after && blobs[vault]?[$0.name] != nil }
                    .map { ["name": $0.name, "size": blobs[vault]?[$0.name]?.count ?? 0, "seq": String($0.seq)] as [String: Any] }
                let next = items.last?["seq"] as? String ?? String(after)
                let body = (try? JSONSerialization.data(withJSONObject: ["items": items, "next": next, "more": false])) ?? Data()
                return (body, response(url, 200))
            case ("GET", 5):
                guard let data = blobs[vault]?[parts[4]] else { return (Data(), response(url, 404)) }
                return (data, response(url, 200))
            case ("PUT", 5):
                seq += 1
                blobs[vault, default: [:]][parts[4]] = request.httpBody ?? Data()
                order[vault, default: []].append((parts[4], seq))
                return (Data(), response(url, 201))
            case ("DELETE", 4):
                guard !failing else { return (Data(), response(url, 500)) }
                for name in names { blobs[vault]?.removeValue(forKey: name) }
                return (Data(), response(url, 200))
            default:
                return (Data(), response(url, 405))
            }
        }
    }

    private func response(_ url: URL, _ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }
}
