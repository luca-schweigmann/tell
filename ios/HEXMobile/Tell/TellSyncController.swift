import Foundation
import Observation
import Security
import TellShared

/// End-to-end encrypted device sync controller (`D-017`, zero iCloud/CloudKit).
///
/// Uses `TellSyncStore` + `TellRelayTransport` (`https://sync.usetell.app` by default) +
/// `BonjourSyncTransport` (`_tell-sync._tcp` over local Wi-Fi).
/// Hard invariant: `Lokal` meetings (`POINT`, `Kunde`, custom local labels) NEVER enter
/// `SyncSnapshot`, `TellSyncStore`, or any transport.
@MainActor
@Observable
final class TellSyncController {
    static let defaultRelayURLString = "https://sync.usetell.app"

    private enum Key {
        static let deviceID = "tell.sync.deviceID"
        static let relayEnabled = "tell.sync.relayEnabled"
        static let relayURL = "tell.sync.relayURL"
        static let bonjourEnabled = "tell.sync.bonjourEnabled"
        static let lastSyncAt = "tell.sync.lastSyncAt"
    }

    private static let locksUnreadable = "Abgleich pausiert: Tell kann die gespeicherten Meetings gerade nicht vollständig lesen. Es wird nichts gelöscht."

    private static let wordsUnreadable = "Abgleich pausiert: Tell kann die gespeicherten Wörter oder Snippets gerade nicht lesen. Es wird nichts gelöscht."

    private(set) var profiles: [DictationProfile] = []
    private(set) var syncProfiles = false
    func reloadProfiles() {
        let source = ProfileStore(directory: store.dir)
        do {
            profiles = try source.profiles()
            syncProfiles = source.enabled
            let mobile = MobileProfiles(store.dir == Self.defaultDirectory ? TellAppGroup.sharedGroupDefaults : defaults)
            try mobile.publish(profiles)
        } catch { operationError = String(localized: "Couldn’t load dictation profiles.") }
    }

    func setProfileSync(_ enabled: Bool) {
        do {
            try ProfileStore(directory: store.dir).enable(enabled)
            reloadProfiles()
        } catch { operationError = String(localized: "Couldn’t change profile sync.") }
    }

    let store: TellSyncStore
    private let defaults: UserDefaults

    private(set) var isConnected = false
    private(set) var isSyncing = false
    private(set) var words: [String] = []
    private(set) var vaultIDPrefix: String?
    private(set) var lastSyncAt: Date?
    private(set) var statusMessage: String?
    private var operationError: String?
    private var backupWarning: String?

    var errorMessage: String? {
        guard let backupWarning else { return operationError }
        guard let operationError else { return backupWarning }
        return "\(operationError)\n\(backupWarning)"
    }

    /// What kept the last round from a transport (Relay unreachable, no Mac in Wi-Fi), in plain German.
    private(set) var transportErrors: [String] = []
    /// A pairing from a link, a QR code or typed words, waiting for the person's explicit confirmation.
    /// Nothing about the current vault or relay changes until `confirmPairing(expected:)`.
    private(set) var pendingPairing: PendingPairing?
    /// Old vaults whose relay wipe after a key change isn't confirmed yet, each bound to the relay it lived on.
    /// Kept in the Keychain (this device only) until the wipe on exactly that relay succeeded, across relaunches.
    private(set) var pendingVaultWipes: [PendingVaultWipe] = []
    /// The job list couldn't be read (anything but „no item“): it is never overwritten, and the retry stays offered.
    private(set) var vaultWipesUnreadable = false
    var hasUnwipedOldVault: Bool { !pendingVaultWipes.isEmpty || vaultWipesUnreadable }
    @ObservationIgnored private let wipeJobs: any TellSecureItem
    @ObservationIgnored private var debouncedSync: Task<Void, Never>?
    @ObservationIgnored private var lastAutoAttemptAt: Date?

    /// A parsed pairing shown for confirmation before anything is applied.
    struct PendingPairing: Equatable, Sendable {
        /// Unique per request: a second link that arrives while the first is shown is a different request.
        let id: UUID
        let key: SyncKey
        let relay: URL?
        /// First 8 hex characters of the vault ID, as the Mac shows them.
        let vaultPrefix: String
        let relayHost: String?
        /// This iPhone already syncs a vault: confirming replaces it.
        let alreadyConnected: Bool
        /// It is the vault this iPhone already syncs.
        let isSameVault: Bool
        /// The link brings a relay other than the one this iPhone uses now (or turns the relay on).
        let changesRelay: Bool
    }

    /// An old vault to empty on the relay it lived on, after a key change.
    struct PendingVaultWipe: Codable, Equatable, Sendable {
        var id: String
        var relayURL: String
        var oldKeyRoot: Data
        var vaultPrefix: String
    }

    var relayEnabled: Bool {
        didSet { defaults.set(relayEnabled, forKey: Key.relayEnabled) }
    }

    var relayURLString: String {
        didSet { defaults.set(relayURLString, forKey: Key.relayURL) }
    }

    var bonjourEnabled: Bool {
        didSet { defaults.set(bonjourEnabled, forKey: Key.bonjourEnabled) }
    }

    init(
        directory: URL = TellSyncController.defaultDirectory,
        defaults: UserDefaults = .standard,
        wipeJobs: (any TellSecureItem)? = nil
    ) {
        self.defaults = defaults
        // One job list per sync folder (the app has one; tests and previews never share the app's).
        self.wipeJobs = wipeJobs ?? TellKeychainItem(
            service: "app.usetell.tell.sync",
            account: directory == Self.defaultDirectory ? "pending-vault-wipes" : "pending-vault-wipes:\(directory.path)"
        )
        let deviceID: String
        if let saved = defaults.string(forKey: Key.deviceID), !saved.isEmpty {
            deviceID = saved
        } else {
            deviceID = "iPhone-\(UUID().uuidString.prefix(8))"
            defaults.set(deviceID, forKey: Key.deviceID)
        }
        let sharingFile = directory.appendingPathComponent("sharing.json")
        self.store = TellSyncStore(dir: directory, device: deviceID, deviceOnly: { MobileSharing.read(sharingFile).locked })
        self.relayEnabled = defaults.object(forKey: Key.relayEnabled) as? Bool ?? true
        self.relayURLString = defaults.string(forKey: Key.relayURL) ?? Self.defaultRelayURLString
        self.bonjourEnabled = defaults.object(forKey: Key.bonjourEnabled) as? Bool ?? true
        let ts = defaults.double(forKey: Key.lastSyncAt)
        self.lastSyncAt = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        refreshKeyState()
        _ = try? reloadVaultWipes()
        reloadProfiles()
    }

    static var defaultDirectory: URL {
        TellHistoryStore.defaultDirectory.appendingPathComponent("TellSync", isDirectory: true)
    }

    /// What the sync honestly knows, never more: a key on this iPhone alone is not „Geräte verbunden“.
    enum SyncState: Equatable, Sendable {
        /// No key on this iPhone.
        case off
        /// A key exists here, but no round has succeeded yet: nothing proves another device.
        case setUpOnThisIPhone
        /// At least one round went through.
        case synced(lastSyncAt: Date)
    }

    nonisolated static func syncState(hasKey: Bool, lastSyncAt: Date?) -> SyncState {
        guard hasKey else { return .off }
        guard let lastSyncAt else { return .setUpOnThisIPhone }
        return .synced(lastSyncAt: lastSyncAt)
    }

    var syncState: SyncState {
        Self.syncState(hasKey: isConnected, lastSyncAt: lastSyncAt)
    }

    /// User-facing status line in Settings & Geräte-Sync.
    var statusSummary: String {
        // The way (Tell Relay, WLAN) is under Geräte › Erweitert; the first level only says whether it syncs.
        let transportReady = relayEnabled && validRelayURL != nil || bonjourEnabled
        return Self.statusSummary(for: syncState, transportReady: transportReady)
    }

    nonisolated static func statusSummary(for state: SyncState, transportReady: Bool, now: Date = Date()) -> String {
        let base: String
        switch state {
        case .off:
            return String(localized: "Off")
        case .setUpOnThisIPhone:
            base = String(localized: "Set up on this iPhone")
        case .synced(let lastSyncAt):
            let ago = RelativeDateTimeFormatter().localizedString(for: lastSyncAt, relativeTo: now)
            base = String(format: String(localized: "Last synced %@"), ago)
        }
        return transportReady ? base : String(format: String(localized: "%@ · Sync paused"), base)
    }

    var validRelayURL: URL? {
        let trimmed = relayURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else {
            return nil
        }
        return url
    }

    /// `tell-sync://v1/<w1-…-w12>[?relay=…]` URI for QR pairing with Mac or another device.
    var pairingURI: String? {
        guard let key = currentSyncKey() else { return nil }
        let customRelay: URL? = {
            guard relayEnabled, let url = validRelayURL,
                  url.absoluteString != Self.defaultRelayURLString,
                  url.scheme?.lowercased() == "https" else {
                return nil
            }
            return url
        }()
        return SyncPairing(key: key, relay: customRelay).uri
    }

    var phraseText: String {
        words.joined(separator: " ")
    }

    /// Generates a new 12-word BIP39 SyncKey and enables the encrypted vault.
    func setupNewVault() {
        clearMessages()
        do {
            try enableVault(.random())
            statusMessage = "Neuer Tresor mit 12 Wörtern eingerichtet."
        } catch {
            operationError = "Sync-Tresor konnte nicht angelegt werden."
        }
    }

    /// Reads 12 BIP39 words (space/dash/newline separated) OR a `tell-sync://v1/…` URI (clipboard, deep link,
    /// QR code) into `pendingPairing`. Applies nothing: the vault, its key and the relay URL stay as they are
    /// until the person confirms with `confirmPairing()`.
    @discardableResult
    func preparePairing(from rawInput: String) -> Bool {
        clearMessages()
        pendingPairing = nil
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            operationError = "Bitte die 12 Sync-Wörter eingeben oder den QR-Code vom Mac scannen."
            return false
        }

        do {
            let key: SyncKey
            var relay: URL?
            if trimmed.lowercased().hasPrefix("\(SyncPairing.scheme)://") {
                let pairing = try SyncPairing(uri: trimmed)
                key = pairing.key
                relay = pairing.relay
            } else {
                key = try SyncKey(phrase: trimmed)
            }
            let current = currentSyncKey()
            let activeRelay = relayEnabled ? validRelayURL?.absoluteString : nil
            pendingPairing = PendingPairing(
                id: UUID(),
                key: key,
                relay: relay,
                vaultPrefix: String(key.vaultID.prefix(8)),
                relayHost: relay?.host,
                alreadyConnected: current != nil,
                isSameVault: current?.vaultID == key.vaultID,
                changesRelay: relay.map { $0.absoluteString != activeRelay } ?? false
            )
            return true
        } catch SyncKey.Failure.wrongWordCount(let count) {
            operationError = "Es werden genau 12 Sync-Wörter benötigt (gefunden: \(count))."
            return false
        } catch SyncKey.Failure.unknownWord(let word) {
            operationError = "Unbekanntes Sync-Wort: „\(word)“."
            return false
        } catch SyncKey.Failure.checksum {
            operationError = "Die 12 Wörter passen nicht zusammen. Bitte die Schreibweise prüfen."
            return false
        } catch {
            operationError = "Dieser Kopplungs-Link oder diese Sync-Wörter sind ungültig."
            return false
        }
    }

    /// Applies exactly the pairing the person saw and confirmed (`expected`, the one the dialog showed). Returns
    /// `false` when nothing was pending, another request replaced it meanwhile (a second link or scan), or the key
    /// could not be saved; then the current vault and relay are exactly as before.
    @discardableResult
    func confirmPairing(expected: PendingPairing) -> Bool {
        guard let pending = pendingPairing else { return false }
        // Checked right before anything is written: same request, same key, same relay as shown.
        guard pending.id == expected.id, pending.key.rootData == expected.key.rootData, pending.relay == expected.relay else {
            pendingPairing = nil
            operationError = "Die Kopplungsanfrage hat sich geändert. Bitte Link oder QR-Code noch einmal öffnen."
            return false
        }
        guard !isSyncing else {
            operationError = "Gerade läuft ein Abgleich. Bitte gleich noch einmal versuchen."
            return false
        }
        clearMessages()
        do {
            try enableVault(pending.key)
        } catch {
            pendingPairing = nil
            operationError = "Die Kopplung ließ sich nicht sichern. Bitte freien Speicher prüfen."
            return false
        }
        if let relay = pending.relay {
            relayURLString = relay.absoluteString
            relayEnabled = true
        }
        if !pending.isSameVault {
            defaults.removeObject(forKey: Key.lastSyncAt)
            lastSyncAt = nil
        }
        pendingPairing = nil
        statusMessage = "Gerät gekoppelt. Bereit für den verschlüsselten Abgleich."
        return true
    }

    /// Drops `pendingPairing`; the current vault and relay stay untouched.
    func cancelPairing() {
        pendingPairing = nil
    }

    /// Tell left the foreground (`scenePhase` went from `.active` to anything else): a pairing shown before is
    /// dropped, so nobody confirms a request they no longer see in context.
    func sceneLeftForeground() {
        pendingPairing = nil
    }

    static let keyRotationPullFailedMessage = "Der Schlüsselwechsel wurde abgebrochen: Der Abgleich mit den anderen Geräten ist fehlgeschlagen. Deine bisherigen Sync-Wörter gelten weiter, es wurde nichts gelöscht."
    static let keyRotationFailedMessage = "Der Schlüsselwechsel hat nicht geklappt. Deine bisherigen Sync-Wörter gelten weiter."

    /// Rotates the SyncKey (`rotateKey`): pulls every active remote of the old vault first,
    /// creates a fresh 12-word vault containing a clean snapshot of all synced items and wipes
    /// the old vault on the relay. A failed pull aborts the rotation with the old key still
    /// active; a wipe that fails is reported, never claimed.
    func rotateKey(
        httpClient: any SyncHTTPClient = URLSessionHTTPClient(),
        discoverSeconds: TimeInterval = 1.5
    ) async {
        guard isConnected, !isSyncing else { return }
        clearMessages()
        isSyncing = true
        defer { isSyncing = false }

        guard let current = currentSyncKey() else {
            operationError = Self.keyRotationFailedMessage
            return
        }
        let relayURL: URL? = relayEnabled ? validRelayURL : nil

        // The wipe job is on disk before the key changes: bound to the relay the old vault lives on now.
        var job: PendingVaultWipe?
        if let url = relayURL {
            let wipe = PendingVaultWipe(id: UUID().uuidString, relayURL: url.absoluteString, oldKeyRoot: current.rootData,
                                        vaultPrefix: String(current.vaultID.prefix(8)))
            do {
                try updateVaultWipes { $0.append(wipe) }
            } catch {
                operationError = Self.keyRotationFailedMessage
                return
            }
            job = wipe
        }

        // Bonjour peers are not one SyncTransport: pull them into the old vault's mirror first.
        // Any peer that couldn't be synced aborts before the key changes so nothing is lost.
        if bonjourEnabled {
            let bonjour = BonjourSyncTransport(key: current, mirror: store.blobs)
            let results = await bonjour.syncWithPeers(discoverSeconds: discoverSeconds)
            if results.contains(where: { if case .failure = $0 { true } else { false } }) {
                if let job { try? updateVaultWipes { $0.removeAll { $0.id == job.id } } }
                operationError = Self.keyRotationPullFailedMessage
                return
            }
        }

        var remotes: [(id: String, transport: any SyncTransport)] = []
        if let url = relayURL {
            do {
                try bindRelayState(to: url)
            } catch {
                if let job { try? updateVaultWipes { $0.removeAll { $0.id == job.id } } }
                operationError = Self.keyRotationPullFailedMessage
                return
            }
            remotes.append(("relay", TellRelayTransport(baseURL: url, key: current, client: httpClient)))
        }

        do {
            try await store.rotateKey(to: .random(), remotes: remotes)
        } catch {
            // Rotation can fail installing the replica after committing the new key.
            if let committed = store.key(), committed.vaultID != current.vaultID {
                refreshKeyState()
                operationError = "Die neuen Sync-Wörter gelten bereits. Öffne Tell erneut, um den Tresorwechsel abzuschließen."
                return
            }
            if let job {
                try? updateVaultWipes { $0.removeAll { $0.id == job.id } }
            }
            operationError = remotes.isEmpty ? Self.keyRotationFailedMessage : Self.keyRotationPullFailedMessage
            return
        }
        refreshKeyState()
        defaults.removeObject(forKey: Key.lastSyncAt)
        lastSyncAt = nil
        guard job != nil else {
            statusMessage = "Neue Sync-Wörter sind aktiv. Andere Geräte bitte mit den neuen 12 Wörtern koppeln."
            return
        }
        await runVaultWipes(httpClient: httpClient)
    }

    /// Retries emptying old vaults after a key change whose wipe failed, each on the relay it lived on (never the
    /// relay URL set now).
    func retryOldVaultWipe(httpClient: any SyncHTTPClient = URLSessionHTTPClient()) async {
        guard hasUnwipedOldVault, !isSyncing else { return }
        clearMessages()
        isSyncing = true
        defer { isSyncing = false }
        await runVaultWipes(httpClient: httpClient)
    }

    private func runVaultWipes(httpClient: any SyncHTTPClient) async {
        let jobs: [PendingVaultWipe]
        do {
            jobs = try reloadVaultWipes()
        } catch {
            operationError = Self.wipeJobsUnreadable
            return
        }
        var failed = false
        var keptActiveVault = false
        for job in jobs {
            guard let url = URL(string: job.relayURL), let key = try? SyncKey(rootData: job.oldKeyRoot) else {
                // Can't ever run: nothing to wipe with.
                try? updateVaultWipes { $0.removeAll { $0.id == job.id } }
                continue
            }
            // Right before each wipe: the vault in use now is never emptied. An unreadable key stops everything.
            let active: SyncKey?
            do {
                active = try store.activeKey()
            } catch {
                operationError = Self.wipeJobsUnreadable
                return
            }
            if active?.vaultID == key.vaultID {
                // Tell stopped before the key changed: this is still the vault in use, the job never applied.
                keptActiveVault = true
                try? updateVaultWipes { $0.removeAll { $0.id == job.id } }
                continue
            }
            do {
                _ = try await SyncReplicator.wipe(TellRelayTransport(baseURL: url, key: key, client: httpClient))
                _ = try await SyncReplicator.wipe(TellRelayTransport(baseURL: url, key: key.dictationKey, client: httpClient))
                _ = try await SyncReplicator.wipe(TellRelayTransport(baseURL: url, key: key.profileKey, client: httpClient))
                // A job that stays because this write failed only wipes an empty vault once more.
                try? updateVaultWipes { $0.removeAll { $0.id == job.id } }
            } catch {
                failed = true
            }
        }
        if failed {
            operationError = "Neue Sync-Wörter sind aktiv. Der alte Tresor auf dem Tell Relay ließ sich aber nicht leeren. Bitte später noch einmal versuchen, der Auftrag bleibt auch nach einem Neustart erhalten."
        } else if keptActiveVault {
            statusMessage = "Der Schlüsselwechsel wurde nicht abgeschlossen. Deine bisherigen Sync-Wörter gelten weiter, auf dem Tell Relay wurde nichts gelöscht."
        } else {
            statusMessage = "Neue Sync-Wörter sind aktiv und der alte Tresor auf dem Tell Relay ist geleert. Andere Geräte bitte mit den neuen 12 Wörtern koppeln."
        }
    }

    private static let wipeJobsUnreadable = "Tell kann die Löschaufträge für alte Tresore oder den Sync-Schlüssel gerade nicht lesen. Es wurde nichts gelöscht, bitte nach dem Entsperren noch einmal versuchen."

    /// Reads the job list from the Keychain. Only „no item“ is an empty list; any other Keychain or decoding error
    /// throws and marks the list unreadable, so nothing is written over it.
    @discardableResult
    private func reloadVaultWipes() throws -> [PendingVaultWipe] {
        do {
            let jobs = try wipeJobs.read().map { try JSONDecoder().decode([PendingVaultWipe].self, from: $0) } ?? []
            pendingVaultWipes = jobs
            vaultWipesUnreadable = false
            return jobs
        } catch {
            vaultWipesUnreadable = true
            throw error
        }
    }

    /// Every change starts from a fresh, successful read (fail closed): a list that can't be read is never replaced.
    private func updateVaultWipes(_ change: (inout [PendingVaultWipe]) -> Void) throws {
        var jobs = try reloadVaultWipes()
        change(&jobs)
        try wipeJobs.write(jobs.isEmpty ? nil : JSONEncoder().encode(jobs))
        pendingVaultWipes = jobs
    }

    /// „Vom Relay löschen“ (Oracle 2nd Audit P2.1):
    /// 1. Turns Tell Relay OFF on this iPhone BEFORE awaiting the network DELETE so a lost HTTP
    ///    response never leaves this iPhone silently re-uploading.
    /// 2. Deletes every sealed blob of this vault from the Tell Relay and resets `remotes/relay.json`.
    /// 3. Keeps local data untouched, clearly states scope (this iPhone off; other paired devices may
    ///    re-upload while Relay remains enabled there), and stays retryable even while Relay is off.
    @discardableResult
    func deleteFromRelay(httpClient: any SyncHTTPClient = URLSessionHTTPClient()) async -> Bool {
        guard !isSyncing else { return false }
        clearMessages()
        guard let key = store.key() else {
            operationError = "Geräte-Sync ist nicht eingerichtet."
            return false
        }
        guard let url = validRelayURL else {
            operationError = "Keine gültige Relay-URL eingetragen."
            return false
        }
        isSyncing = true
        defer { isSyncing = false }

        // Persist local Relay OFF before the network call so a lost response never leaves this iPhone
        // re-uploading automatically; the delete button remains available for retries while off.
        relayEnabled = false

        do {
            var deleted = try await SyncReplicator.wipe(TellRelayTransport(baseURL: url, key: key, client: httpClient))
            deleted += try await SyncReplicator.wipe(TellRelayTransport(baseURL: url, key: key.dictationKey, client: httpClient))
            deleted += try await SyncReplicator.wipe(TellRelayTransport(baseURL: url, key: key.profileKey, client: httpClient))
            // `TellSyncStore` keeps the relay's cursor and known names in `remotes/relay.json`; without it the
            // next relay round lists from zero and pushes the whole local mirror again.
            try? FileManager.default.removeItem(at: Self.relayStateURL(in: store.dir))
            statusMessage = deleted == 0
                ? "Auf dem Tell Relay lag nichts. Relay auf diesem iPhone ist aus. Andere gekoppelte Geräte können erneut hochladen, solange Relay dort aktiv ist."
                : "\(deleted) verschlüsselte Blöcke vom Tell Relay gelöscht. Lokale Daten bleiben erhalten; Relay auf diesem iPhone ist aus. Andere gekoppelte Geräte können erneut hochladen, solange Relay dort aktiv ist."
            return true
        } catch {
            operationError = "Das Löschen vom Tell Relay ist nicht bestätigt. Relay ist auf diesem iPhone schon aus, du kannst das Löschen noch einmal versuchen."
            return false
        }
    }

    nonisolated static func relayStateURL(in syncDirectory: URL) -> URL {
        syncDirectory
            .appendingPathComponent("remotes", isDirectory: true)
            .appendingPathComponent("relay.json")
    }

    /// The relay URL `relay.json` belongs to. Lives beside it, so a vault change drops both together.
    nonisolated static func relayStateBindingURL(in syncDirectory: URL) -> URL {
        relayStateURL(in: syncDirectory).deletingPathExtension().appendingPathExtension("url")
    }

    /// The relay's cursor and known blob names hold only for the relay they came from. Before a round against another
    /// URL („Relay übernehmen“, a URL typed in Settings) they go, so an empty relay B gets every blob instead of none.
    /// Throws when the old state can't be removed; the relay then sits this round out.
    private func bindRelayState(to url: URL) throws {
        let bindingURL = Self.relayStateBindingURL(in: store.dir)
        let bound = try? String(contentsOf: bindingURL, encoding: .utf8)
        guard bound != url.absoluteString else { return }
        try DictationRecordings.removeIfPresent(Self.relayStateURL(in: store.dir))
        try FileManager.default.createDirectory(at: bindingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(url.absoluteString.utf8).write(to: bindingURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Turns sync off locally (keeps all local words, snippets, history, and meetings untouched).
    func disconnect() {
        guard !isSyncing else { return }
        store.disable()
        defaults.removeObject(forKey: Key.lastSyncAt)
        lastSyncAt = nil
        refreshKeyState()
        clearMessages()
    }

    /// Last successful round older than this: opening Tell syncs on its own.
    static let autoSyncInterval: TimeInterval = 5 * 60

    /// Whether opening Tell should start a round now: connected, idle, last success over 5 minutes ago and no
    /// automatic try in the last minute (an offline iPhone doesn't retry on every app switch).
    func shouldAutoSync(now: Date = Date()) -> Bool {
        guard isConnected, fixtureKey == nil, !isSyncing, pendingPairing == nil else { return false }
        if let lastAutoAttemptAt, now.timeIntervalSince(lastAutoAttemptAt) < 60 { return false }
        guard let lastSyncAt else { return true }
        return now.timeIntervalSince(lastSyncAt) > Self.autoSyncInterval
    }

    /// Foreground auto-sync (`.active`).
    func autoSyncIfDue(companion: TellCompanionStore, now: Date = Date()) {
        guard shouldAutoSync(now: now) else { return }
        lastAutoAttemptAt = now
        Task { await syncNow(companion: companion) }
    }

    /// Pushes local edits a little later; a newer edit restarts the wait. `allowed` is asked when it fires
    /// (e.g. no sync while a meeting records).
    func scheduleDebouncedSync(
        companion: TellCompanionStore,
        delay: TimeInterval = 20,
        allowed: @escaping @MainActor () -> Bool = { true }
    ) {
        guard isConnected, fixtureKey == nil else { return }
        debouncedSync?.cancel()
        debouncedSync = Task { [weak self, weak companion] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, let companion, allowed(), !self.isSyncing else { return }
            await self.syncNow(companion: companion)
        }
    }

    /// Runs a full E2EE sync round over Tell Relay and/or Bonjour Wi-Fi, syncing
    /// Wörterbuch, Snippets, and Standard (non-Lokal) Meetings.
    func syncNow(
        companion: TellCompanionStore,
        httpClient: any SyncHTTPClient = URLSessionHTTPClient(),
        discoverSeconds: TimeInterval = 1.5
    ) async {
        guard !isSyncing, store.transferAllowed else { return }
        guard let key = store.key() else {
            operationError = "Geräte-Sync ist nicht eingerichtet."
            return
        }
        clearMessages()
        transportErrors = []
        guard let syncableMeetings = companion.meetingsForSync() else {
            operationError = Self.locksUnreadable
            return
        }
        guard companion.wordsReadyForSync() else {
            operationError = Self.wordsUnreadable
            return
        }
        isSyncing = true
        defer { isSyncing = false }

        let baselineGlossary = companion.glossary.syncData
        let baselineSnippets = Self.syncSnippets(from: companion.snippets)
        // The replica's last merged state fills in Mac note IDs and segment ends for meetings stored before Build 22.
        let replicaBase = SyncExport.snapshot(of: store.loadReplica(key: key).replica)
        let localSnapshot = Self.buildSyncSnapshot(
            glossary: companion.glossary,
            snippets: companion.snippets,
            meetings: syncableMeetings,
            base: replicaBase
        )

        do {
            // 1. Stage local changes into the local encrypted blob mirror (TSB1).
            let staged = try store.stage(
                local: localSnapshot,
                includesMeetings: true,
                includesDocuments: false
            )

            var pushedTotal = 0
            var pulledTotal = 0
            var errors: [String] = []
            var anyTransportRan = false
            var anyTransportSucceeded = false

            // 2. Tell Relay (HTTPS Zero-Knowledge E2EE).
            if relayEnabled, let url = validRelayURL {
                anyTransportRan = true
                let relay = TellRelayTransport(baseURL: url, key: key, client: httpClient)
                do {
                    try bindRelayState(to: url)
                    let copied = try await store.replicate(with: relay, id: "relay")
                    pushedTotal += copied.pushed
                    pulledTotal += copied.pulled
                    do {
                        let profiles = ProfileStore(directory: store.dir)
                        try await profiles.transfer(store: store, pairedKey: key,
                            remote: TellRelayTransport(baseURL: url, key: key.profileKey, client: httpClient))
                        reloadProfiles()
                    } catch {
                        errors.append(String(localized: "Couldn’t sync dictation profiles."))
                    }
                    let file = companion.agents.file
                    let sync = DictationSync(store: store, pairedKey: key, syncDictations: {
                        let settings = MobileSharing.read(file)
                        return settings.syncDictations && !settings.locked
                    })
                    let history = companion.historyStore
                    let dictations = TellRelayTransport(baseURL: url, key: sync.key, client: httpClient)
                    pushedTotal += try await sync.push(to: dictations) { value in
                        MobileAgents.match(value.id.uuidString, history: history)?.text == value.text
                    }
                    anyTransportSucceeded = true
                } catch {
                    errors.append("Tell Relay nicht erreichbar")
                }
            }

            // 3. Bonjour LAN peer sync (`_tell-sync._tcp`, zero server).
            if bonjourEnabled && store.transferAllowed {
                anyTransportRan = true
                let bonjour = BonjourSyncTransport(key: key, mirror: store.blobs)
                let results = await bonjour.syncWithPeers(discoverSeconds: discoverSeconds)
                var failedPeers = 0
                for result in results {
                    switch result {
                    case .success(let exchange):
                        pushedTotal += exchange.pushed
                        pulledTotal += exchange.pulled
                        anyTransportSucceeded = true
                    case .failure:
                        failedPeers += 1
                    }
                }
                if failedPeers > 0 {
                    errors.append("WLAN-Abgleich mit dem Mac unterbrochen")
                } else if results.isEmpty {
                    errors.append("kein Mac im WLAN gefunden")
                }
            }
            transportErrors = errors

            // 4. Receive and merge into the companion store without ever touching Lokal meetings.
            let round = try store.receive(after: staged) { received in
                // Meetings booked as received but not applied would count as deleted here in the next round.
                guard companion.meetingsForSync() != nil else { throw TellMeetingStoreError.localStorageUnavailable }
                let mergedGlossary = GlossarySync.applyingPeerChanges(
                    from: baselineGlossary,
                    to: received.glossary,
                    onto: companion.glossary.syncData
                )
                let mergedSnippets = SyncExport.applyingPeerChanges(
                    from: baselineSnippets,
                    to: received.snippets,
                    onto: Self.syncSnippets(from: companion.snippets),
                    id: \.id
                )
                // Throws when it isn't on disk: the replica then stays where it was and the round repeats.
                try companion.applySyncedData(
                    glossary: mergedGlossary,
                    snippets: mergedSnippets,
                    meetings: received.meetings,
                    meetingNotes: received.notes,
                    baseline: syncableMeetings
                )
            }

            // Push compacted snapshot if compaction ran.
            if (round.compacted > 0 || round.report.pruned > 0),
               relayEnabled, let url = validRelayURL, anyTransportSucceeded, (try? bindRelayState(to: url)) != nil {
                let relay = TellRelayTransport(baseURL: url, key: key, client: httpClient)
                _ = try? await store.replicate(with: relay, id: "relay")
            }

            if !anyTransportRan {
                statusMessage = "Auf diesem iPhone gesichert. Tell Relay und WLAN-Abgleich sind aus."
            } else if !anyTransportSucceeded {
                operationError = "Kein Abgleich möglich: \(errors.joined(separator: ", ")). Alles bleibt auf diesem iPhone gesichert und geht beim nächsten Abgleich mit."
            } else {
                let now = Date()
                lastSyncAt = now
                defaults.set(now.timeIntervalSince1970, forKey: Key.lastSyncAt)
                statusMessage = pushedTotal == 0 && pulledTotal == 0
                    ? "Abgeglichen. Alles war schon auf dem neuesten Stand."
                    : "Abgeglichen: \(pushedTotal) gesendet, \(pulledTotal) empfangen."
            }
        } catch {
            operationError = "Der Abgleich hat nicht geklappt. Deine Daten auf diesem iPhone bleiben unverändert."
        }
    }

    // MARK: - Hard Privacy Invariant (Lokal / POINT / Kunde never enter SyncSnapshot)

    /// Pure builder enforcing the hard invariant: `Lokal` meetings (`POINT`, `Kunde`, custom local labels)
    /// are filtered out BEFORE entering `TellSync` (and refused again inside `SyncExport.stage`).
    nonisolated static func buildSyncSnapshot(
        glossary: TellGlossary,
        snippets: TellSnippetBook,
        meetings: [TellMeeting],
        base: SyncSnapshot? = nil
    ) -> SyncSnapshot {
        var syncableMeetings: [SyncMeeting] = []
        var syncableNotes: [SyncMeetingNote] = []
        for stored in meetings {
            guard !stored.isLocalOnly, stored.localLabel == nil, SyncReplica.isSyncable(stored.syncProfile) else { continue }
            // Adopted first: a meeting stored before Build 22 gets the Mac's profile from the replica, so a `genai`
            // meeting never goes back as `privat`.
            let meeting = TellMeetingSync.adoptingBase(stored, from: base)
            // A Standard meeting keeps the syncable profile the Mac gave it (`privat`, `genai`).
            let profile = meeting.syncProfile.flatMap { SyncReplica.isSyncable($0) ? $0 : nil } ?? meeting.privacyProfile
            guard SyncReplica.isSyncable(profile) else { continue }
            syncableMeetings.append(
                SyncMeeting(
                    id: meeting.id,
                    title: meeting.title,
                    started: TellMeetingSync.started(for: meeting),
                    profile: profile,
                    segments: TellMeetingSync.segments(for: meeting),
                    meta: meeting.syncMeta ?? meeting.agentMeeting.flatMap { MeetingDatabase.record($0).meta }
                )
            )
            syncableNotes += TellMeetingSync.notes(for: meeting, profile: profile)
        }
        return SyncSnapshot(
            glossary: glossary.syncData,
            snippets: syncSnippets(from: snippets),
            notes: syncableNotes,
            documents: [],
            meetings: syncableMeetings
        )
    }

    nonisolated static func syncSnippets(from book: TellSnippetBook) -> [SyncSnippet] {
        book.snippets.map { snippet in
            SyncSnippet(
                id: snippet.id.uuidString,
                trigger: snippet.trigger,
                text: snippet.text,
                updated: snippet.updatedAt.timeIntervalSince1970
            )
        }
    }

    // MARK: - Fixture Support (In-Memory Preview Only)

    private var fixtureKey: SyncKey?

    func applySnapshotFixture(key: SyncKey, syncedAt: Date) {
        fixtureKey = key
        isConnected = true
        words = key.words
        vaultIDPrefix = String(key.vaultID.prefix(8))
        relayEnabled = true
        relayURLString = Self.defaultRelayURLString
        bonjourEnabled = true
        lastSyncAt = syncedAt
        // The status card already says „Ende-zu-Ende verschlüsselt“; a feedback row would repeat it.
        statusMessage = nil
        operationError = nil
    }

    private func currentSyncKey() -> SyncKey? {
        fixtureKey ?? store.key()
    }

    private func enableVault(_ key: SyncKey) throws {
        // Even a late failure can leave a newly committed key on disk.
        defer { refreshKeyState() }
        try store.enable(key: key)
    }

    private func setBackupExclusion(_ excluded: Bool, for url: URL) throws {
        // Fresh resource values after atomic key replacement.
        var file = URL(fileURLWithPath: url.path)
        do {
            // The backup flag alone can return false even for a missing key after disconnect.
            let values = try file.resourceValues(forKeys: [.fileResourceTypeKey, .isExcludedFromBackupKey])
            let wasExcluded = values.isExcludedFromBackup ?? false
            guard wasExcluded != excluded else { return }
        } catch CocoaError.fileReadNoSuchFile {
            return
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        try file.setResourceValues(values)
    }

    private func refreshKeyState() {
        do {
            try setBackupExclusion(true, for: store.dir.appendingPathComponent("sync.key"))
            // Repair a folder exclusion only after protecting the key. The sibling
            // sharing.json carries the device-only and incognito locks across restores.
            try setBackupExclusion(false, for: store.dir)
            backupWarning = nil
        } catch {
            backupWarning = "Tell konnte die Backup-Einstellungen für den Sync-Schlüssel und die Datenschutzsperren nicht speichern."
        }
        if let key = currentSyncKey() {
            isConnected = true
            words = key.words
            vaultIDPrefix = String(key.vaultID.prefix(8))
        } else {
            isConnected = false
            words = []
            vaultIDPrefix = nil
        }
    }

    private func clearMessages() {
        statusMessage = nil
        operationError = nil
    }
}

/// A small secret that survives relaunches (the Keychain in the app, a stand-in in tests).
nonisolated protocol TellSecureItem: Sendable {
    /// `nil` only when there is no item; every other failure throws.
    func read() throws -> Data?
    /// `nil` removes the item.
    func write(_ data: Data?) throws
}

/// One generic-password Keychain item, readable after the first unlock and never leaving this device.
nonisolated struct TellKeychainItem: TellSecureItem {
    let service: String
    let account: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    /// `nil` only for `errSecItemNotFound`; a locked Keychain or any other status throws.
    func read() throws -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure(status: status) }
        return data
    }

    /// `nil` removes the item.
    func write(_ data: Data?) throws {
        guard let data else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    struct Failure: Error { let status: OSStatus }
}
