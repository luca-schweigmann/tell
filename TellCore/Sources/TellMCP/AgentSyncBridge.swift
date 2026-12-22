import Foundation
import TellCore
import TellMeetings
import TellSync

/// Both the app and headless reader import into the same history. No backfill from history.
public struct AgentDictationBridge: Sendable {
    let home: URL
    let store: TellSyncStore
    let key: SyncKey
    let incognito: @Sendable () -> Bool

    public init(home: URL, store: TellSyncStore, key: SyncKey, incognito: @escaping @Sendable () -> Bool) {
        self.home = home
        self.store = store
        self.key = key
        self.incognito = incognito
    }

    private var access: MCPAccessSettings? {
        let privacy = AgentPrivacyStore(home: home).load()
        guard !incognito(), !privacy.deviceOnly, privacy.syncDictations == true else { return nil }
        let url = home.appendingPathComponent(MCPAccessSettings.fileName)
        guard let bytes = try? Data(contentsOf: url),
              var lists = try? JSONDecoder().decode(MCPAccessSettings.self, from: bytes) else { return nil }
        lists.protectedLabels += ["POINT", "Lokal"]
        return lists
    }

    private var channel: DictationSync {
        DictationSync(store: store, pairedKey: key, syncDictations: { access != nil })
    }

    public func enqueue(_ row: DictationHistory.Row) throws {
        guard !AgentDictations.isPrivateMode(row.mode), !["appshot", "sync"].contains(row.mode?.lowercased() ?? ""),
              let lists = access, !AgentDictations.ProtectionFilter(access: lists).blocks(row),
              let value = SyncDictation(id: UUID(), text: row.corrected ?? row.text ?? "", createdAt: row.ts,
                                        sourceDevice: .mac, context: .standard) else { return }
        try channel.enqueue(value)
    }

    public func transfer(via remote: any SyncTransport, push: Bool, cursor: URL,
                         imported: @Sendable (DictationHistory.Row) -> Void) async throws {
        let history = DictationHistory(url: home.appendingPathComponent("data/history.db"))
        if push {
            try await channel.push(to: remote) { value in
                guard let lists = access else { return false }
                var range = DictationHistory.TimeRange()
                range.since = Date(timeIntervalSince1970: value.createdAt)
                range.until = range.since
                return history.search(range: range, limit: 10).contains { row in
                    (row.corrected ?? row.text)?.trimmingCharacters(in: .whitespacesAndNewlines) == value.text
                        && !AgentDictations.ProtectionFilter(access: lists).blocks(row)
                }
            }
        }
        try await channel.pull(from: remote, cursorURL: cursor) { value in
            guard value.sourceDevice == .iPhone, let lists = access,
                  !AgentDictations.ProtectionFilter(access: lists).isProtected(value.text) else { return }
            if let id = try history.importText(id: value.id, text: value.text, source: value.sourceDevice.rawValue, ts: value.createdAt),
               let row = history.row(id: id) { imported(row) }
        }
    }
}

#if os(macOS)
/// A separate encrypted replica prevents an HTTP reader from staging deletions or publishing snapshots.
struct AgentSyncBridge: Sendable {
    let home: URL
    let api: LocalAPI
    let store: TellSyncStore
    let locked: @Sendable () -> Bool
    let hooks: WebhookDispatcher

    init(home: URL = TellHome.url, api: LocalAPI, locked: @escaping @Sendable () -> Bool = {
        TellHome.isShipped && UserDefaults(suiteName: "app.usetell.Tell")?.bool(forKey: "incognitoMode") != false
    }) {
        self.home = home
        self.api = api
        let privacy = AgentPrivacyStore(home: home)
        self.locked = { locked() || privacy.load().deviceOnly }
        // The Mac replica is authenticated with the app's device ID. Only read its privacy locks.
        let device = TellHome.isShipped ? UserDefaults(suiteName: "app.usetell.Tell")?.string(forKey: "tellSnippetDeviceID") : nil
        store = TellSyncStore(dir: home.appendingPathComponent("sync"), device: device ?? "http-reader", deviceOnly: self.locked)
        hooks = WebhookDispatcher(outbox: WebhookOutbox(url: home.appendingPathComponent("data/webhooks-outbox.db")),
            config: { WebhookConfig.load(from: home.appendingPathComponent(WebhookConfig.fileName)) },
            access: { AgentGate.load(home: home).lists }, privacy: {
                var p = privacy.load()
                if locked() { p.deviceOnly = true }
                return p
            }, archive: api.archive, agents: { AgentAccessStore(home: home).recorded() ?? AgentAccess() },
            history: DictationHistory(url: home.appendingPathComponent("data/history.db")))
    }

    func pullMeetings(key: SyncKey, remote: any SyncTransport) async throws {
        guard !locked(), store.key() == key else { return }
        let scope = (remote as? TellRelayTransport)?.cursorScope ?? "local"
        let reader = TellSyncStore(dir: store.dir.appendingPathComponent("bridge/" + key.vaultID + "/" + scope), device: "reader")
        let cursorURL = reader.dir.appendingPathComponent("cursor")
        var replica = reader.loadReplica(key: key).replica
        let baseline = try SyncExport.snapshotStrict(of: replica)
        var page = try await SyncReplicator.ImportPage(from: remote, cursorURL: cursorURL, reset: replica.records.isEmpty)
        guard !page.names.isEmpty else { return }
        let local = store.loadReplica(key: key)
        guard !local.recovered else { throw TellSyncStore.Failure.unreadableKey }
        var locks = replica.privacyLocks
        locks.meetings.merge(local.replica.privacyLocks.meetings) { _, new in new }
        locks.documents.merge(local.replica.privacyLocks.documents) { _, new in new }
        for name in page.names {
            guard !locked(), store.key() == key else { return }
            guard let data = try await page.download(name) else { continue }
            guard !locked(), store.key() == key else { return }
            switch SyncReplicator.inspectPull(data, key: key, privacyLocks: locks) {
            case .accepted(let bundle):
                replica.apply(bundle)
            case .privacyBlocked(let safe, _):
                replica.merge(safe)
            case .quarantined:
                page.quarantine.insert(name)
                continue
            case .tooLarge, .rejected:
                continue
            }
            replica.seenBlobs.insert(name)
        }
        guard !locked(), store.key() == key else { return }
        var snapshot = try SyncExport.snapshotStrict(of: replica)
        let cleanup = api.cleanup
        let held = try cleanup.heldFromMirroring()
        var excluded = held
        for m in snapshot.meetings {
            if try cleanup.database.hasProtectedCopy(m.id) { excluded.insert(m.id) }
        }
        snapshot.meetings.removeAll { excluded.contains($0.id) }
        var previous = baseline
        previous.meetings.removeAll { excluded.contains($0.id) }
        let db = try SyncDatabaseBridge.openStandard(in: home.appendingPathComponent("data"))
        let changes = try TellDatabase.$syncEngineContext.withValue(true) {
            try db.applyingRemote {
                let changes = try SyncDatabaseBridge.applyMeetings(snapshot, to: db, baseline: previous)
                for id in changes.upserted {
                    guard !locked(), store.key() == key, try !cleanup.database.hasProtectedCopy(id),
                          let record = try db.meeting(id), let m = MeetingDatabase.meeting(record)
                    else { throw SyncTransportError.forbidden }
                    try api.archive.saveSynced(m)
                }
                try cleanup.recordSyncDeletes(changes.deleted, exportFolder: nil)
                return changes
            }
        }
        for id in changes.deleted { _ = cleanup.applySyncDelete(id, exportFolder: nil) }
        for id in changes.upserted {
            guard !locked(), let m = api.archive.exportableMeeting(id) else { continue }
            for event in [WebhookEvent.meetingCompleted, .transcriptReady] {
                if let permit = WebhookPermit.meeting(m, event: event) { hooks.emit(permit) }
            }
        }
        try reader.saveReplica(replica, key: key)
        try page.commit()
    }

    func run() async {
        let (stream, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let timer = Task {
            while !Task.isCancelled {
                wake.yield()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        var listeners: [RelayWakeupListener] = []
        var binding = ""
        defer { timer.cancel(); listeners.forEach { $0.stop() } }
        for await _ in stream {
            let raw = ProcessInfo.processInfo.environment["TELL_RELAY_URL"]
                ?? UserDefaults(suiteName: "app.usetell.Tell")?.string(forKey: "deviceSyncRelayURL") ?? "https://sync.usetell.app"
            guard !locked(), let key = store.key(), let url = URL(string: raw), url.scheme == "https", url.host != nil else {
                listeners.forEach { $0.stop() }
                binding = ""
                continue
            }
            let relay = TellRelayTransport(baseURL: url, key: key)
            let dictations = TellRelayTransport(baseURL: url, key: key.dictationKey)
            let enabled = AgentPrivacyStore(home: home).load().syncDictations == true
            let current = raw + key.vaultID + String(enabled)
            if current != binding {
                listeners.forEach { $0.stop() }
                listeners = (enabled ? [relay, dictations] : [relay]).map { transport in
                    let listener = RelayWakeupListener { if case .new = $0 { wake.yield() } }
                    listener.start(relay: transport)
                    return listener
                }
                binding = current
            }
            do {
                let bridge = AgentDictationBridge(home: home, store: store, key: key, incognito: locked)
                try await bridge.transfer(via: dictations, push: false,
                    cursor: store.dir.appendingPathComponent("bridge/" + key.vaultID + "/dictations")) { row in
                    if let permit = WebhookPermit.dictation(row, access: AgentGate.load(home: home).lists) { hooks.emit(permit) }
                }
            } catch { logRetry() }
            do { try await pullMeetings(key: key, remote: relay) } catch { logRetry() }
        }
    }

    private func logRetry() {
        FileHandle.standardError.write(Data("TellSync: Abgleich unvollständig. Neuer Versuch folgt.\n".utf8))
    }
}
#endif
