import Combine
import Foundation
import TellCore
import TellSync
import TellMCP

/// Geräte-Sync für Wörterbuch, Snippets und Standard-Meetings (opt-in, Standard aus). Ende-zu-Ende verschlüsselt über
/// `TellSync` (D-017). Meetings kommen aus `<home>/data/tell.db` (nur Standard); `tell-protected.db` daneben (POINT,
/// Kunde) öffnet der Sync nie, er arbeitet nur im Sync-Kontext (`SyncDatabaseBridge.openStandard`).
/// Der Schlüssel sind 12 Wörter (BIP39, 128 Bit), er liegt nur in `<home>/sync/sync.key` (0600). Transporte, alle mit
/// denselben versiegelten TSB1-Blobs: Tell Relay (wenn eine Relay-Adresse eingetragen ist), ein eigener Ordner
/// (`SUPERWISPR_SYNC_FOLDER` bzw. Einstellung; Syncthing, NAS, USB) und auf Wunsch direkt im WLAN (Bonjour).
/// Kein iCloud Drive mehr. Ohne Einschalten: kein Ordner, kein Listener, keine Verbindung. POINT/Kunde nimmt der Sync nie mit.
@MainActor
final class DeviceSync: ObservableObject {
    enum Phase: Equatable { case off, idle, syncing, failed(String), rotationFailed(String) }

    @Published private(set) var phase: Phase = .off
    @Published private(set) var lastSync: Date?
    @Published private(set) var lastSummary = ""
    /// Alte Tresore, deren Leerung nach einem Schlüsselwechsel noch nicht bestätigt ist (überlebt Neustarts).
    @Published private(set) var pendingVaultWipes: [PendingVaultWipe] = []
    /// Auftragsliste war nicht lesbar (z. B. beschädigte Datei): sie wird niemals überschrieben, der Retry bleibt sichtbar.
    @Published private(set) var vaultWipesUnreadable = false
    /// Letzter sichtbarer Löschfehler eines alten Tresors (nil, sobald alles geleert ist).
    @Published private(set) var vaultWipeFailure: String?
    @Published private(set) var retryingVaultWipes = false
    var hasUnwipedOldVault: Bool { !pendingVaultWipes.isEmpty || vaultWipesUnreadable }
    /// Klarer deutscher Hinweis für das Sync-Sheet, solange ein alter Tresor nicht bestätigt geleert ist.
    var oldVaultWipeNotice: String? {
        if vaultWipesUnreadable { return Self.oldVaultWipeUnreadableHint }
        guard hasUnwipedOldVault else { return nil }
        return vaultWipeFailure ?? Self.oldVaultWipeHint
    }
    nonisolated static let oldVaultWipeHint = "Neue Sync-Wörter sind aktiv. Der alte Tresor ließ sich noch nicht überall leeren. Solange er nicht geleert ist, können andere Geräte mit den bisherigen 12 Wörtern noch alte Daten lesen. Der Auftrag bleibt gespeichert und wird beim nächsten Abgleich oder Neustart wiederholt. Bitte versuche es später noch einmal."
    nonisolated static let oldVaultWipeUnreadableHint = "Tell kann die offenen Löschaufträge für alte Tresore gerade nicht lesen. Es wurde nichts gelöscht. Bitte versuche es später noch einmal."
    nonisolated static let retryOldVaultWipeTitle = "Jetzt erneut versuchen"
    nonisolated static let pendingWipeFileName = "pending-vault-wipes.json"
    /// Tell Relay (nur https). Kommt aus dem Kopplungs-Link oder der Einstellung, `TELL_RELAY_URL` überschreibt.
    @Published private(set) var relayURL: URL?
    /// Zusätzlich im WLAN mit anderen Tell-Geräten abgleichen (Bonjour). Braucht die Freigabe „Lokales Netzwerk“.
    @Published var lanEnabled: Bool {
        didSet {
            defaults.set(lanEnabled, forKey: Self.lanKey)
            updateListener()
            if !lanEnabled, inFlight != nil {
                cancelSync()
                phase = .idle
                scheduleSync(after: 0)
            }
        }
    }

    static let lanKey = "deviceSyncLAN"
    nonisolated static let relayKey = "deviceSyncRelayURL"
    nonisolated static let folderKey = "deviceSyncFolder"
    nonisolated static let folderOverrideKey = "SUPERWISPR_SYNC_FOLDER"
    nonisolated static let relayOverrideKey = "TELL_RELAY_URL"

    let store: TellSyncStore
    let privacy: AgentPrivacyStore
    let wipeJobs: any PendingVaultWipeStore
    @Published private(set) var deviceOnly: Bool

    @Published private(set) var syncDictations: Bool
    private var incognitoObservation: AnyCancellable?
    private let settings: Settings
    private let scheduleInitialSync: Bool
    private let wakeupSession: URLSession?
    private(set) var wakeups: [RelayWakeupListener] = []

    func setProfileSync(_ enabled: Bool) throws {
        try ProfileStore(directory: store.dir).enable(enabled)
        updateWakeups()
        scheduleSync(after: 0)
    }

    func setDictationSync(_ on: Bool) {
        do {
            if on {
                let settings = Settings.shared
                guard settings.protectionListsReadable else { throw CocoaError(.fileReadCorruptFile) }
                let old = MCPAccessSettings.load()
                guard AgentDictationAccess.set(old.dictations, appShots: old.appShots, settings: settings)
                else { throw CocoaError(.fileWriteUnknown) }
            }
            try privacy.update { $0.syncDictations = on }
            syncDictations = on
            updateWakeups()
            scheduleSync(after: 0)
        } catch { phase = .failed("Diktatfreigabe konnte nicht gespeichert werden.") }
    }

    func shareDictation(id: Int) {
        guard syncDictations, !deviceOnly, !Settings.shared.incognitoMode, Settings.shared.protectionListsReadable,
              let key = store.key(), let row = DictationHistory.shared.row(id: id) else { return }
        do {
            try AgentDictationBridge(home: databaseDir.deletingLastPathComponent(), store: store,
                                     key: key, incognito: { UserDefaults.standard.bool(forKey: "incognitoMode") }).enqueue(row)
            scheduleSync()
        } catch { phase = .failed("Diktat nur auf diesem Mac gespeichert.") }
    }

    func setDeviceOnly(_ on: Bool) throws {
        try privacy.update { $0.deviceOnly = on }
        deviceOnly = on
        if on {
            cancelSync()
            stopListener()
            phase = .off
        } else {
            phase = isEnabled ? .idle : .off
            start()
        }
    }
    /// eigener Sync-Ordner (BYO). nil = keiner. Selftests setzen einen Temp-Ordner.
    let folderURL: URL?
    private let defaults: UserDefaults
    private let relayClient: any SyncHTTPClient
    /// lokale Dateien (Selftest: Temp-Dateien statt `.shared`)
    let glossary: LocalGlossaryStore
    let snippets: SnippetStore
    /// Ordner mit `tell.db` (Selftest: Temp-Ordner je Gerät)
    let databaseDir: URL
    private var server: BonjourSyncServer?
    private var pending: Task<Void, Never>?
    private var followUp = false
    private var generation = 0
    private var inFlight: Work<Outcome>?

    private struct Work<Value: Sendable> {
        let task: Task<Value, Error>
        let gate: SyncTransferGate

        func cancel() {
            task.cancel()
            gate.cancel()
        }
    }
    /// nach einem Abgleich: Glossar/Snippets neu laden (AppState/AppController)
    var onApplied: () -> Void = {}
    /// nach einem Abgleich: in `tell.db` geänderte und gelöschte Standard-Meetings (MeetingsController übernimmt sie)
    var onMeetingsApplied: (SyncDatabaseBridge.MeetingChanges) -> Void = { _ in }
    /// in der Sync-Transaktion, vor dem Commit: gelöschte Meetings dauerhaft als Nacharbeit merken (`MeetingCleanup`).
    /// Wirft es, rollt die Transaktion zurück; so kann kein Absturz zwischen Commit und `onMeetingsApplied` das Löschen verlieren.
    var recordMeetingDeletes: ([String]) throws -> Void = { _ in }

    init(home: URL = SuperWisprHome.url, folder: URL?? = nil, relay: URL?? = nil,
         relayClient: any SyncHTTPClient = URLSessionHTTPClient(), device: String = SnippetStore.localDevice,
         defaults: UserDefaults = .standard, glossary: LocalGlossaryStore = .shared, snippets: SnippetStore = .shared,
         wipeJobs: (any PendingVaultWipeStore)? = nil,
         settings: Settings = .shared, wakeupSession: URLSession? = nil, scheduleInitialSync: Bool = true) {
        self.scheduleInitialSync = scheduleInitialSync
        self.settings = settings
        self.wakeupSession = wakeupSession ?? (relayClient is URLSessionHTTPClient && home.path == SuperWisprHome.url.path ? .shared : nil)
        let policy = AgentPrivacyStore(home: home)
        privacy = policy
        deviceOnly = policy.load().deviceOnly
        syncDictations = policy.load().syncDictations == true
        let syncStore = TellSyncStore(dir: home.appendingPathComponent("sync", isDirectory: true), device: device,
                                      deviceOnly: { policy.load().deviceOnly || UserDefaults.standard.bool(forKey: "incognitoMode") })
        store = syncStore
        self.wipeJobs = wipeJobs ?? FilePendingVaultWipeStore(
            url: syncStore.dir.appendingPathComponent(Self.pendingWipeFileName))
        databaseDir = home.appendingPathComponent("data", isDirectory: true)
        self.defaults = defaults
        folderURL = folder ?? Self.defaultFolder(defaults: defaults)
        relayURL = relay ?? Self.defaultRelay(defaults: defaults)
        self.relayClient = relayClient
        self.glossary = glossary
        self.snippets = snippets
        lanEnabled = defaults.bool(forKey: Self.lanKey)
        pairedForDisplay = store.isEnabled
        phase = !deviceOnly && pairedForDisplay ? .idle : .off
        _ = try? reloadVaultWipes()
        incognitoObservation = settings.$incognitoMode.dropFirst().sink { [weak self] enabled in
            self?.updateWakeups(incognito: enabled)
        }
    }

    /// eigener Ordner: `SUPERWISPR_SYNC_FOLDER` (Tests) oder Einstellung. Nie automatisch iCloud Drive.
    nonisolated static func defaultFolder(defaults: UserDefaults = .standard) -> URL? {
        if let o = ProcessInfo.processInfo.environment[folderOverrideKey], !o.isEmpty { return URL(fileURLWithPath: o, isDirectory: true) }
        guard let p = defaults.string(forKey: folderKey), !p.isEmpty else { return nil }
        return URL(fileURLWithPath: p, isDirectory: true)
    }

    nonisolated static let builtInRelayURL = URL(string: "https://sync.usetell.app")!

    nonisolated static func defaultRelay(defaults: UserDefaults = .standard) -> URL? {
        if let env = ProcessInfo.processInfo.environment[relayOverrideKey], !env.isEmpty {
            return validRelay(env)
        }
        if let stored = defaults.string(forKey: relayKey) {
            return stored.isEmpty ? nil : validRelay(stored)
        }
        return builtInRelayURL
    }

    nonisolated static func validRelay(_ s: String) -> URL? {
        guard let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)), u.scheme == "https", u.host != nil else { return nil }
        return u
    }

    var isEnabled: Bool { store.isEnabled }
    /// Der Zeilenaufbau darf die Schlüsseldatei nicht öffnen. Nur für die Darstellung.
    @Published private(set) var pairedForDisplay = false
    func refreshPairing() {
        let paired = isEnabled
        if pairedForDisplay != paired { pairedForDisplay = paired }
    }
    var isListening: Bool { server != nil }
    /// Die 12 Wörter dieses Tresors (zum Koppeln weiterer Geräte)
    var phrase: String? { store.key()?.phrase }
    /// Kopplungs-Link `tell-sync://v1/…` (für QR), enthält die Relay-Adresse, falls gesetzt
    var pairingURI: String? { store.key().map { SyncPairing(key: $0, relay: relayURL).uri } }
    /// Vor D-017 eingeschaltet (Passphrase + iCloud): alter Schlüssel ist ungültig, neu koppeln
    var needsRepairing: Bool {
        guard !isEnabled, let d = try? Data(contentsOf: store.dir.appendingPathComponent("sync.key")) else { return false }
        return d.count == 32
    }

    // MARK: Ein / Aus

    enum EnableError: Error, Equatable {
        case wrongWordCount(Int), unknownWord(String), checksum, invalidLink, failed(String)
    }

    /// Erstes Gerät: neuen Schlüssel erzeugen. Rückgabe: die 12 Wörter (einmal anzeigen, auf anderen Geräten eingeben).
    @discardableResult
    func createKey() async -> String? {
        let key = SyncKey.random()
        guard await enable(key: key, relay: nil) == nil else { return nil }
        return key.phrase
    }

    /// Weiteres Gerät: 12 Wörter (auch 4-Buchstaben-Kürzel) oder Kopplungs-Link `tell-sync://v1/…`
    func enable(words input: String) async -> EnableError? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.lowercased().hasPrefix(SyncPairing.scheme + ":") {
                let p = try SyncPairing(uri: trimmed)
                return await enable(key: p.key, relay: p.relay)
            }
            return await enable(key: try SyncKey(phrase: trimmed), relay: nil)
        } catch SyncKey.Failure.wrongWordCount(let n) {
            return .wrongWordCount(n)
        } catch SyncKey.Failure.unknownWord(let w) {
            return .unknownWord(w)
        } catch SyncKey.Failure.checksum {
            return .checksum
        } catch SyncKey.Failure.invalidURI {
            return .invalidLink
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func enable(key: SyncKey, relay: URL?) async -> EnableError? {
        guard !deviceOnly else { return .failed("Nur auf diesem Gerät") }
        guard !isEnabled else { return nil }
        do { try store.enable(key: key) } catch { return .failed(error.localizedDescription) }
        refreshPairing()
        if let relay { setRelay(relay) }
        phase = .idle
        updateListener()
        await syncNow()
        return nil
    }

    /// Relay-Adresse setzen oder entfernen (nil). Nur https.
    func setRelay(_ url: URL?) {
        relayURL = url
        updateWakeups()
        defaults.set(url?.absoluteString ?? "", forKey: Self.relayKey)
        scheduleSync(after: 0)
    }

    /// „Sync-Key wechseln“ (Gerät entfernen): neuer Tresor mit allen Einträgen. Vorher werden alle aktiven Transporte
    /// des alten Schlüssels vollständig geholt und gemergt; scheitert das, bleibt der alte Schlüssel aktiv. Danach wird
    /// die Leerung jedes alten Transports als dauerhafter Auftrag gespeichert und sofort versucht.
    /// Rückgabe: die neuen 12 Wörter (nil bei Abbruch).
    @discardableResult
    func rotateKey() async -> String? {
        guard !deviceOnly, isEnabled else { return nil }
        cancelSync()
        stopListener()
        let old: SyncKey
        do {
            guard let active = try store.activeKey() else {
                phase = .rotationFailed("Geräte-Sync ist nicht eingerichtet.")
                updateListener()
                return nil
            }
            old = active
        } catch {
            phase = .rotationFailed("Tell kann den Sync-Schlüssel gerade nicht lesen. Es wurde nichts geändert.")
            updateListener()
            return nil
        }
        let wipe = PendingVaultWipe(id: UUID().uuidString, oldKeyRoot: old.rootData,
                                    vaultPrefix: String(old.vaultID.prefix(8)), remotes: pendingWipeRemotes(for: old))
        // Auftrag vor dem Schlüsseltausch sichern: stürzt Tell dazwischen ab, räumt der nächste Start den alten Tresor auf.
        do {
            try updateVaultWipes { $0.append(wipe) }
        } catch {
            phase = .rotationFailed(Self.rotationStorageFailureMessage)
            updateListener()
            return nil
        }
        let oldRemotes = remotes(for: old)
        let newKey = SyncKey.random()
        var rotated = false
        do {
            _ = try await store.rotateKey(to: newKey, remotes: oldRemotes)
            rotated = true
        } catch {
            let stillOld: Bool
            do { stillOld = try store.activeKey()?.vaultID == old.vaultID } catch { stillOld = true }
            if stillOld {
                try? updateVaultWipes { $0.removeAll { $0.id == wipe.id } }
                phase = .rotationFailed(Self.rotationFailureMessage(error))
                updateListener()
                return nil
            }
            // Schlüssel wurde trotz Fehler gesetzt: Auftrag bleibt und wird sofort versucht.
        }
        let activePhrase = store.key()?.phrase ?? newKey.phrase
        await runPendingVaultWipes()
        guard !deviceOnly else { return activePhrase }
        if rotated {
            phase = .idle
        } else {
            phase = .rotationFailed("Die neuen 12 Wörter sind aktiv. Der alte Stand ließ sich nicht sauber abschließen, Tell versucht das weiter. Bitte prüfe, ob alles angekommen ist.")
        }
        updateListener()
        await syncNow()
        return activePhrase
    }

    nonisolated static let rotationStorageFailureMessage = "Der Schlüsselwechsel wurde abgebrochen, weil der Löschauftrag für den alten Tresor nicht gespeichert werden konnte. Deine bisherigen 12 Wörter gelten weiter."

    nonisolated static func rotationFailureMessage(_ error: Error) -> String {
        if let failure = error as? TellSyncStore.Failure {
            switch failure {
            case .rotationInProgress, .syncInProgress:
                return "Es läuft gerade noch ein Abgleich. Bitte kurz warten und dann noch einmal versuchen. Deine bisherigen 12 Wörter gelten weiter."
            case .notEnabled:
                return "Nur auf diesem Gerät. Der Schlüsselwechsel wurde nicht ausgeführt."
            case .rotationVerificationFailed:
                return "Der neue Tresor ließ sich nicht vollständig prüfen. Deine bisherigen 12 Wörter gelten weiter."
            case .vaultChangeUnresolved:
                return "Der letzte Tresorwechsel ist noch nicht abgeschlossen. Bitte Tell neu starten und noch einmal versuchen. Deine bisherigen 12 Wörter gelten weiter."
            default:
                break
            }
        }
        return "Der Schlüsselwechsel wurde abgebrochen, weil sich Änderungen von einem anderen Gerät nicht holen ließen. Deine bisherigen 12 Wörter gelten weiter. Bitte prüfe die Verbindung und versuche es noch einmal."
    }

    nonisolated static func wipeFailureMessage(_ kinds: [PendingVaultWipe.RemoteKind]) -> String {
        var names: [String] = []
        if kinds.contains(.relay) { names.append("Tell Relay") }
        if kinds.contains(.folder) { names.append("Sync-Ordner") }
        let whereText = names.isEmpty ? "" : " (\(names.joined(separator: " und ")))"
        return "Der alte Tresor ließ sich nicht überall leeren\(whereText). Der Auftrag bleibt gespeichert und wird beim nächsten Abgleich oder Neustart wiederholt. Bitte versuche es später noch einmal."
    }

    private enum VaultWipeError: Error { case folderStillHasBlobs }

    private func pendingWipeRemotes(for key: SyncKey) -> [PendingVaultWipe.Remote] {
        var out: [PendingVaultWipe.Remote] = []
        if let relayURL { out.append(.init(kind: .relay, location: relayURL.absoluteString)) }
        if let folderURL {
            out.append(.init(kind: .folder,
                             location: Self.folderTransportURL(folderURL, key: key).standardizedFileURL.path))
        }
        return out
    }

    private func wipeTransport(for remote: PendingVaultWipe.Remote, key: SyncKey) -> (any SyncTransport)? {
        switch remote.kind {
        case .relay:
            guard let url = URL(string: remote.location), url.scheme == "https", url.host != nil else { return nil }
            return TellRelayTransport(baseURL: url, key: key, client: relayClient)
        case .folder:
            guard !remote.location.isEmpty else { return nil }
            return BYOStorageTransport(.folder(URL(fileURLWithPath: remote.location, isDirectory: true)))
        }
    }

    @discardableResult
    private func reloadVaultWipes() throws -> [PendingVaultWipe] {
        do {
            let jobs: [PendingVaultWipe]
            if let data = try wipeJobs.read() {
                jobs = try JSONDecoder().decode([PendingVaultWipe].self, from: data)
            } else {
                jobs = []
            }
            pendingVaultWipes = jobs
            vaultWipesUnreadable = false
            return jobs
        } catch {
            vaultWipesUnreadable = true
            throw error
        }
    }

    /// Jede Änderung beginnt mit frischem, erfolgreichem Lesen (fail closed): eine unlesbare Liste wird nie ersetzt.
    private func updateVaultWipes(_ change: (inout [PendingVaultWipe]) -> Void) throws {
        var jobs = try reloadVaultWipes()
        change(&jobs)
        let data: Data? = jobs.isEmpty ? nil : try JSONEncoder().encode(jobs)
        try wipeJobs.write(data)
        pendingVaultWipes = jobs
        vaultWipesUnreadable = false
    }

    /// Wiederholt alle offenen Löscheinträge für alte Tresore und löscht einen Auftrag erst, wenn jeder seiner
    /// Transporte bestätigt leer ist. Bei Fehlern bleibt er gespeichert und der Hinweis sichtbar.
    @discardableResult
    func retryOldVaultWipes() async -> Bool {
        guard !deviceOnly else { return false }
        return await runPendingVaultWipes()
    }

    @discardableResult
    private func runPendingVaultWipes() async -> Bool {
        guard !retryingVaultWipes, !deviceOnly else { return false }
        retryingVaultWipes = true
        defer { retryingVaultWipes = false }
        let jobs: [PendingVaultWipe]
        do {
            jobs = try reloadVaultWipes()
        } catch {
            vaultWipeFailure = Self.oldVaultWipeUnreadableHint
            return false
        }
        guard !jobs.isEmpty else {
            vaultWipeFailure = nil
            return true
        }
        let active: SyncKey?
        do {
            active = try store.activeKey()
        } catch {
            vaultWipeFailure = Self.oldVaultWipeUnreadableHint
            return false
        }
        var failedKinds: [PendingVaultWipe.RemoteKind] = []
        var keptActive = false
        for job in jobs {
            guard let key = try? SyncKey(rootData: job.oldKeyRoot) else {
                // Unbrauchbarer Auftrag kann nie mehr ausgeführt werden und wird nicht endlos wiederholt.
                try? updateVaultWipes { $0.removeAll { $0.id == job.id } }
                continue
            }
            if let active, active.vaultID == key.vaultID {
                // Schlüsselwechsel kam nicht zustande: der aktive Tresor wird niemals geleert.
                keptActive = true
                try? updateVaultWipes { $0.removeAll { $0.id == job.id } }
                continue
            }
            var jobFailedKinds: [PendingVaultWipe.RemoteKind] = []
            for remote in job.remotes {
                if Task.isCancelled { return false }
                guard let transport = wipeTransport(for: remote, key: key) else {
                    if !jobFailedKinds.contains(remote.kind) { jobFailedKinds.append(remote.kind) }
                    continue
                }
                do {
                    try await store.wipeAfterRotation(transport)
                    if remote.kind == .relay, let dictations = wipeTransport(for: remote, key: key.dictationKey) {
                        try await store.wipeAfterRotation(dictations)
                        if let profiles = wipeTransport(for: remote, key: key.profileKey) {
                            try await store.wipeAfterRotation(profiles)
                        }
                    }
                    if remote.kind == .folder {
                        // FolderSyncTransport.delete ignoriert fehlende Schreibrechte: nachprüfen statt Erfolg behaupten.
                        let folder = URL(fileURLWithPath: remote.location, isDirectory: true)
                        let remaining = try FolderSyncTransport(dir: folder).list()
                        if !remaining.isEmpty { throw VaultWipeError.folderStillHasBlobs }
                    }
                } catch is CancellationError {
                    return false
                } catch {
                    if Task.isCancelled { return false }
                    if !jobFailedKinds.contains(remote.kind) { jobFailedKinds.append(remote.kind) }
                }
            }
            if jobFailedKinds.isEmpty {
                do {
                    try updateVaultWipes { $0.removeAll { $0.id == job.id } }
                } catch {
                    jobFailedKinds.append(contentsOf: job.remotes.map(\.kind))
                }
            }
            for kind in jobFailedKinds where !failedKinds.contains(kind) { failedKinds.append(kind) }
        }
        if !failedKinds.isEmpty {
            vaultWipeFailure = Self.wipeFailureMessage(failedKinds)
        } else if keptActive {
            vaultWipeFailure = "Der Schlüsselwechsel wurde nicht abgeschlossen. Deine bisherigen 12 Wörter gelten weiter."
        } else if pendingVaultWipes.isEmpty && !vaultWipesUnreadable {
            vaultWipeFailure = nil
        }
        return failedKinds.isEmpty && !keptActive && !vaultWipesUnreadable
    }

    private func cancelSync() {
        generation += 1
        pending?.cancel()
        pending = nil
        inFlight?.cancel()
        inFlight = nil
        followUp = false
    }

    func disable() {
        cancelSync()
        stopListener()
        store.disable()
        refreshPairing()
        phase = .off
        lastSync = nil
        lastSummary = ""
    }

    /// App-Start: nur wenn eingeschaltet (sonst passiert nichts, auch kein Listener). Offene Löscheinträge alter
    /// Tresore werden sofort wiederholt, auch bevor der erste Abgleich läuft.
    func start() {
        guard !deviceOnly, isEnabled else { return }
        updateListener()
        if hasUnwipedOldVault {
            Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                _ = await self.retryOldVaultWipes()
            }
        }
        if scheduleInitialSync { scheduleSync(after: 2) }
    }

    /// Mac aufgewacht: einmal holen, was die anderen Geräte in der Zwischenzeit geändert haben (WLAN braucht ein paar
    /// Sekunden nach dem Aufwachen)
    func syncAfterWake() {
        updateWakeups()
        guard !deviceOnly, !settings.incognitoMode, isEnabled else { return }
        scheduleSync(after: 5)
    }

    // MARK: Transporte

    /// Ordner je Tresor getrennt (`tell-<vault>`), damit ein Schlüsselwechsel oder ein zweiter Tresor nichts vermischt
    nonisolated static func folderTransportURL(_ folder: URL, key: SyncKey) -> URL {
        folder.appendingPathComponent("tell-" + key.vaultID.prefix(12), isDirectory: true)
    }

    func remotes(for key: SyncKey) -> [(id: String, transport: any SyncTransport)] {
        guard !deviceOnly else { return [] }
        var out: [(id: String, transport: any SyncTransport)] = []
        if let relayURL { out.append(("relay", TellRelayTransport(baseURL: relayURL, key: key, client: relayClient))) }
        if let folderURL { out.append(("folder", BYOStorageTransport(.folder(Self.folderTransportURL(folderURL, key: key))))) }
        return out
    }

    // MARK: Abgleich

    /// nach lokalen Änderungen gebündelt abgleichen
    func scheduleSync(after seconds: Double = 3) {
        guard !deviceOnly, isEnabled else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            if self.inFlight != nil {
                self.followUp = true
            } else {
                await self.syncNow()
            }
        }
    }

    struct Outcome: Equatable {
        var pulled = 0, pushed = 0, changed = 0, peers = 0
        var recovered = false
        /// Transporte, die in dieser Runde nicht erreichbar waren (der Rest lief trotzdem; nächste Runde holt nach)
        var unreachable: [String] = []
        /// eigene Einträge über der Blob-Grenze: bleiben lokal, die Outbox wird dafür nicht quittiert
        var oversized = 0
        /// empfangene Blobs, die diese Version noch nicht lesen kann (Quarantäne bis zum Update)
        var quarantined = 0
        /// empfangene Blobs über der Blob-Grenze (übersprungen)
        var tooLarge = 0
    }

    /// Ein voller Durchgang: lokalen Stand buchen, Relay/Ordner und (falls an) WLAN-Peers, Ergebnis lokal anwenden.
    @discardableResult
    func syncNow(beforeTransfer: (@Sendable () async -> Void)? = nil) async -> Outcome? {
        guard !deviceOnly, store.transferAllowed, let key = store.key(), inFlight == nil else { return nil }
        phase = .syncing
        let local: SyncSnapshot
        let staged: TellSyncStore.Round
        let db: TellDatabase
        let outbox: Int64?
        do {
            db = try SyncDatabaseBridge.openStandard(in: databaseDir)
            outbox = try db.pendingChanges(limit: Int(Int32.max)).last?.seq
            let meetings = try SyncDatabaseBridge.meetings(of: db)
            local = try SyncSnapshot(glossary: glossary.loadForSync(), snippets: snippets.syncExport(), notes: meetings.notes,
                                     meetings: meetings.meetings)
            staged = try store.stage(local: local, includesMeetings: true)
        } catch {
            phase = .failed(error.localizedDescription)
            return nil
        }

        let started = generation
        let remotes = remotes(for: key), lan = lanEnabled
        let store = self.store, mirror = store.blobs, own = server?.serviceName
        let gate = SyncTransferGate()
        let profileRelay = relayURL.map { TellRelayTransport(baseURL: $0, key: key.profileKey, client: relayClient) }
        let dictationRelay = relayURL.map { TellRelayTransport(baseURL: $0, key: key.dictationKey, client: relayClient) }
        let bridge = AgentDictationBridge(home: databaseDir.deletingLastPathComponent(), store: store, key: key,
                                         incognito: { UserDefaults.standard.bool(forKey: "incognitoMode") })
        let task = Task.detached(priority: .utility) {
            var out = Outcome()
            await beforeTransfer?()
            try Task.checkCancellation()
            for r in remotes {
                do {
                    let copied = try await store.replicate(with: r.transport, id: r.id, gate: gate)
                    out.pulled += copied.pulled
                    out.pushed += copied.pushed
                    out.quarantined += copied.quarantined
                    out.tooLarge += copied.tooLarge
                    // einzelne Downloads gescheitert: Cursor wartet davor, der Transport gilt diese Runde als gestört
                    if !copied.failed.isEmpty { out.unreachable.append(r.id) }
                } catch {
                    try Task.checkCancellation()
                    out.unreachable.append(r.id)
                }
            }
            try Task.checkCancellation()
            if let profileRelay {
                do {
                    try await ProfileStore(directory: store.dir).transfer(store: store, pairedKey: key, remote: profileRelay)
                } catch { out.unreachable.append("profiles") }
            }
            if let dictationRelay {
                do {
                    try await bridge.transfer(via: dictationRelay, push: true,
                        cursor: store.dir.appendingPathComponent("dictations/" + key.vaultID + "/cursor")) { row in
                        Task { @MainActor in WebhookService.shared.emitDictation(id: row.id) }
                    }
                } catch { out.unreachable.append("relay") }
            }
            if lan {
                let transport = BonjourSyncTransport(key: key, mirror: mirror, ownServiceName: own, gate: gate)
                for case .success(let exchange) in await transport.syncWithPeers() {
                    out.pulled += exchange.pulled
                    out.pushed += exchange.pushed
                    out.peers += 1
                }
            }
            try Task.checkCancellation()
            return out
        }
        inFlight = Work(task: task, gate: gate)
        let result = await task.result
        guard generation == started else { return nil }
        inFlight = nil
        defer {
            if followUp {
                followUp = false
                scheduleSync(after: 0)
            }
        }
        do {
            var out = try result.get()
            var meetings = SyncDatabaseBridge.MeetingChanges()
            let round = try store.receive(after: staged) { snapshot in
                try glossary.replaceForSync {
                    GlossarySync.applyingPeerChanges(from: local.glossary, to: snapshot.glossary, onto: $0)
                }
                try snippets.applySynced(snapshot.snippets, comparedTo: local.snippets)
                // lokal seit Rundenbeginn geänderte Meetings bleiben (Baseline) und gehen in der nächsten Runde mit
                let recordDeletes = recordMeetingDeletes
                meetings = try TellDatabase.$syncEngineContext.withValue(true) {
                    try db.applyingRemote {
                        let changes = try SyncDatabaseBridge.applyMeetings(snapshot, to: db, baseline: local)
                        try recordDeletes(changes.deleted)
                        return changes
                    }
                }
            }
            out.oversized = round.report.oversized.count
            // übergroße Einträge sind nicht synchronisiert: Outbox nur ohne sie quittieren
            if let outbox, out.oversized == 0 { try db.acknowledgeChanges(through: outbox) }
            out.changed = round.report.changed
            out.recovered = round.recovered
            // verdichtet: Snapshot gleich hinterherschicken und abgedeckte Blobs auf den Transporten löschen
            if round.compacted > 0 || round.report.pruned > 0 { followUp = true }
            MacProfiles.shared.reload()
            lastSync = Date()
            lastSummary = Self.summary(out)
            phase = .idle
            onApplied()
            if !meetings.isEmpty { onMeetingsApplied(meetings) }
            if hasUnwipedOldVault, !retryingVaultWipes { _ = await runPendingVaultWipes() }
            return out
        } catch {
            phase = .failed(error.localizedDescription)
            if hasUnwipedOldVault, !retryingVaultWipes { _ = await runPendingVaultWipes() }
            return nil
        }
    }

    nonisolated static func summary(_ o: Outcome) -> String {
        var parts: [String] = []
        if o.pulled > 0 { parts.append("\(o.pulled) empfangen") }
        if o.pushed > 0 { parts.append("\(o.pushed) gesendet") }
        if o.peers > 0 { parts.append(o.peers == 1 ? "1 Gerät im WLAN" : "\(o.peers) Geräte im WLAN") }
        if o.recovered { parts.append("Sync-Stand neu aufgebaut") }
        for id in o.unreachable { parts.append("\(transportName(id)) nicht erreichbar") }
        if o.oversized > 0 { parts.append(o.oversized == 1 ? "1 Eintrag zu groß, bleibt nur hier" : "\(o.oversized) Einträge zu groß, bleiben nur hier") }
        if o.tooLarge > 0 { parts.append(o.tooLarge == 1 ? "1 empfangener Eintrag zu groß" : "\(o.tooLarge) empfangene Einträge zu groß") }
        if o.quarantined > 0 { parts.append(o.quarantined == 1 ? "1 Eintrag braucht ein Tell-Update" : "\(o.quarantined) Einträge brauchen ein Tell-Update") }
        return parts.isEmpty ? "aktuell" : parts.joined(separator: ", ")
    }

    nonisolated static func transportName(_ id: String) -> String {
        switch id {
        case "relay": return "Tell Relay"
        case "folder": return "Sync-Ordner"
        default: return id
        }
    }

    // MARK: Statuszeile

    var transportLine: String {
        var parts: [String] = []
        if relayURL != nil { parts.append("Tell Relay") }
        if folderURL != nil { parts.append("eigenen Ordner") }
        if lanEnabled { parts.append("WLAN") }
        switch parts.count {
        case 0: return "keinen Weg (WLAN einschalten oder Relay eintragen)"
        case 1: return parts[0]
        default: return parts.dropLast().joined(separator: ", ") + " und " + parts.last!
        }
    }

    /// Ehrliche Zeitzeile fürs Sync-Sheet: ein lokaler Schlüssel allein ist kein verbundenes Gerät.
    nonisolated static func lastSyncedText(_ last: Date?, now: Date = Date()) -> String {
        guard let last else { return "Noch nicht abgeglichen" }
        let seconds = max(0, Int(now.timeIntervalSince(last)))
        if seconds < 60 { return "Zuletzt abgeglichen gerade eben" }
        if seconds < 3_600 {
            let m = seconds / 60
            return "Zuletzt abgeglichen vor \(m) \(m == 1 ? "Minute" : "Minuten")"
        }
        if seconds < 86_400 {
            let h = seconds / 3_600
            return "Zuletzt abgeglichen vor \(h) \(h == 1 ? "Stunde" : "Stunden")"
        }
        let d = seconds / 86_400
        return d == 1 ? "Zuletzt abgeglichen gestern" : "Zuletzt abgeglichen vor \(d) Tagen"
    }

    var statusLine: String {
        if deviceOnly { return "Nur auf diesem Gerät. Sync pausiert." }
        switch phase {
        case .off:
            if needsRepairing { return "Neu koppeln: Tell Sync nutzt jetzt 12 Wörter statt Passphrase und iCloud." }
            return "Aus. Mit denselben 12 Wörtern auf jedem Gerät, Ende-zu-Ende verschlüsselt."
        case .syncing: return "Gleicht ab über \(transportLine) …"
        case .failed(let m): return "Abgleich fehlgeschlagen: \(m)"
        case .rotationFailed(let m): return m
        case .idle:
            guard let lastSync else { return "An, Ende-zu-Ende verschlüsselt (\(transportLine))." }
            return "An (\(transportLine)). Zuletzt \(lastSync.formatted(date: .omitted, time: .shortened)): \(lastSummary)."
        }
    }

    // MARK: WLAN-Listener (nur wenn eingeschaltet und gewünscht)

    private func updateWakeups(incognito: Bool? = nil) {
        wakeups.forEach { $0.stop() }
        wakeups = []
        guard !(incognito ?? settings.incognitoMode), !deviceOnly, isEnabled, let relayURL, let key = store.key(),
              let wakeupSession else { return }
        var keys = syncDictations ? [key, key.dictationKey] : [key]
        if ProfileStore(directory: store.dir).enabled { keys.append(key.profileKey) }
        wakeups = keys.map { key in
            let listener = RelayWakeupListener { [weak self] event in
                if case .new = event { Task { @MainActor in self?.scheduleSync(after: 0.3) } }
            }
            listener.start(relay: TellRelayTransport(baseURL: relayURL, key: key), session: wakeupSession)
            return listener
        }
    }

    private func updateListener() {
        updateWakeups()
        guard !deviceOnly, isEnabled, lanEnabled, let key = store.key() else { server?.stop(); server = nil; return }
        guard server == nil else { return }
        let s = BonjourSyncServer(key: key, mirror: store.blobs)
        server = s
        Task { [weak self] in
            do { _ = try await s.start() } catch { await MainActor.run { if self?.server === s { self?.server = nil } } }
        }
    }

    private func stopListener() {
        wakeups.forEach { $0.stop() }
        wakeups = []
        server?.stop()
        server = nil
    }
}
