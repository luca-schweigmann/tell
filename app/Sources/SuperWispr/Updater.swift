import AppKit
import Combine
import Foundation
import Sparkle

/// Auto-Update über Sparkle 2. Läuft nur im öffentlichen Build, dem `scripts/package-dmg.sh` Feed und
/// EdDSA-Schlüssel mitgibt. Ohne beides (Lucas Build) und in allen CLI-Modi entsteht Sparkle gar nicht erst:
/// kein Netzaufruf, kein Dialog.
@MainActor
final class AppUpdater: ObservableObject {
    /// false, solange Sparkle gerade prüft (oder gar nicht läuft)
    @Published private(set) var canCheckForUpdates = false
    /// Sanfte Erinnerung: Version eines gefundenen Updates, das noch niemand angesehen hat
    @Published private(set) var availableVersion: String?
    private var sparkle: SPUUpdater?
    private let installation = UpdateCheck.Installation()
    private var deferredInstall: Task<Void, Never>?
    var blocksTermination: Bool { installation.blockTermination(busy: captureBusy()) }
    private var reminders: GentleReminders?
    private let preview: Bool
    private var observation: AnyCancellable?
    private var pending: UpdateCheck.Pending?
    private var readingFeed = false
    var captureBusy: () -> Bool = { false }
    @Published private(set) var checkStatus: String?
    @Published private(set) var pendingAction: String?

    var isAvailable: Bool { sparkle != nil || preview || checkStatus != nil }
    /// Nur für den Selftest: ob Sparkle in diesem Prozess wirklich läuft
    var sparkleStarted: Bool { sparkle != nil }
    var checkTitle: String { Self.checkTitle(availableVersion: availableVersion) }

    init() {
        preview = false
        guard Self.shouldStart(info: Bundle.main.infoDictionary, arguments: CommandLine.arguments) else { return }
        UpdateCheck.registerDefaults(in: .standard, info: Bundle.main.infoDictionary ?? [:])
        startUpdater()
    }

    private func startUpdater() {
        // Sparkle hält den Delegate nur schwach, deshalb gehört er dem Updater
        let reminders = GentleReminders()
        reminders.owner = self
        let driver = UpdateDriver(hostBundle: .main, delegate: reminders)
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: reminders)
        do { try updater.start() } catch {
            checkStatus = "Updateprüfung konnte nicht starten."
            canCheckForUpdates = false
            return
        }
        self.reminders = reminders
        sparkle = updater
        observeUpdater()
    }

    private func observeUpdater() {
        observation = sparkle?.publisher(for: \.canCheckForUpdates).sink { [weak self] value in
            self?.canCheckForUpdates = value
        }
    }

    /// Nur für Offscreen-Renderer und Selftest: zeigt die Oberfläche des öffentlichen Builds, ohne Sparkle zu starten.
    init(previewAvailable: Bool, availableVersion: String? = nil) {
        preview = previewAvailable
        canCheckForUpdates = previewAvailable
        self.availableVersion = availableVersion
    }

    /// Sparkle nimmt auch bei einer manuellen Suche einen früheren Download wieder auf.
    /// Bei vorgemerkten Versionen lesen wir daher den Feed vorab ohne URL-Cache.
    func checkForUpdates() {
        guard sparkle != nil, !readingFeed else { return }
        guard !captureBusy() else { checkStatus = "Nach der Aufnahme erneut prüfen"; return }
        checkStatus = nil
        pendingAction = nil
        guard let pending else { showSparkle(); return }
        compareFeed(for: pending, alreadyShowing: false)
    }

    func showPendingUpdate() {
        guard pendingAction != nil, pending != nil, !readingFeed else { return }
        showSparkle()
    }

    private func showSparkle() {
        guard !captureBusy(), sparkle?.canCheckForUpdates == true else { return }
        NSApp.activate(ignoringOtherApps: true)
        sparkle?.checkForUpdates()
    }

    private func compareFeed(for snapshot: UpdateCheck.Pending, alreadyShowing: Bool) {
        guard !readingFeed, let updater = sparkle,
              let url = updater.feedURL, url.absoluteString == "https://usetell.app/appcast.xml",
              let raw = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, let build = Int(raw) else {
            checkStatus = snapshot.status + ". Neueste Version nicht bestätigt."
            if !alreadyShowing { pendingAction = "Version \(snapshot.version.name) ansehen …" }
            return
        }
        checkStatus = "Prüfe verfügbare Version …"
        readingFeed = true
        Task { [weak self, weak updater] in
            let latest = await Self.readFeed(url, build: build)
            guard let self else { return }
            readingFeed = false
            guard updater != nil, updater === sparkle, pending == snapshot else {
                checkStatus = nil
                return
            }
            let name = snapshot.version.name
            let state = snapshot.status
            switch UpdateCheck.decide(pending: pending, latest: latest, sessionActive: sparkle?.sessionInProgress != false, capturing: captureBusy()) {
            case .waitForCapture:
                checkStatus = "Nach der Aufnahme erneut prüfen"
            case .keepPending:
                if let latest, latest.build > snapshot.version.build {
                    checkStatus = "\(state). Im Feed steht \(latest.name)."
                } else {
                    checkStatus = "\(state). Neueste Version nicht bestätigt."
                }
                if !alreadyShowing { pendingAction = "Version \(name) ansehen …" }
            case .showPending:
                checkStatus = state
                if !alreadyShowing { showSparkle() }
            case .fresh:
                // KVO hält den Updater fest. Erst nach Freigabe darf eine zweite Instanz entstehen.
                observation = nil
                guard UpdateCheck.releaseIfIdle(&sparkle) else {
                    observeUpdater()
                    checkStatus = "\(state). Wechsel zu \(latest?.name ?? "einer neueren Version") derzeit nicht möglich."
                    if !alreadyShowing { pendingAction = "Version \(name) ansehen …" }
                    return
                }
                checkStatus = nil
                pending = nil
                availableVersion = nil
                startUpdater()
                showSparkle()
            }
        }
    }

    private nonisolated static func readFeed(_ url: URL, build: Int) async -> UpdateCheck.Version? {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 512 * 1024 else { return nil }
                data.append(byte)
            }
            #if arch(arm64)
            let arm64 = true
            #else
            let arm64 = false
            #endif
            return UpdateCheck.newest(in: data, system: ProcessInfo.processInfo.operatingSystemVersion,
                                      currentBuild: build, arm64: arm64)
        } catch { return nil }
    }

    fileprivate func remember(_ item: SUAppcastItem, stage: UpdateCheck.Stage, manual: Bool = false) {
        guard let build = Int(item.versionString) else { return }
        let version = UpdateCheck.Version(build: build, name: item.displayVersionString)
        let staysOnQuit = pending?.version == version && pending?.stage == .onQuit
            && stage == .installing && !installation.terminating
        let next = UpdateCheck.Pending(version: version, stage: staysOnQuit ? .onQuit : stage)
        let changed = pending != next
        pending = next
        if changed { pendingAction = nil; checkStatus = nil }
        // Ein externer Installer kann bereits vor dem Start dieser Tell-Instanz laufen.
        if manual && changed && stage == .installing && !readingFeed { compareFeed(for: next, alreadyShowing: true) }
    }

    fileprivate func forgetPending() { pending = nil; checkStatus = nil; pendingAction = nil }

    fileprivate func postponeIfBusy(_ handler: @escaping () -> Void) -> Bool {
        guard installation.postpone(ifBusy: captureBusy(), handler: handler) else { return false }
        guard deferredInstall == nil else { return true }
        checkStatus = "Installation wartet auf das Ende der Aufnahme und die Sicherung."
        deferredInstall = Task { [weak self] in
            while self?.captureBusy() == true {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            deferredInstall = nil
            checkStatus = nil
            installation.continueIfIdle(busy: captureBusy())
        }
        return true
    }

    fileprivate func willInstall() { installation.willInstall() }

    fileprivate func didAbort() {
        deferredInstall?.cancel()
        deferredInstall = nil
        installation.cancel()
        if pending?.stage == .installing { forgetPending() }
        else { checkStatus = nil }
    }

    /// Sparkle zeigt gleich ein Update an oder überlässt uns die Erinnerung. true = Tell muss nach vorn.
    @discardableResult
    func updateFound(version: String, userInitiated: Bool) -> Bool {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        availableVersion = trimmed.isEmpty ? nil : trimmed
        return userInitiated
    }

    /// Nutzer hat das Update gesehen oder die Sitzung ist vorbei (installiert, übersprungen, später).
    func reminderDone() { availableVersion = nil }

    nonisolated static func checkTitle(availableVersion: String?) -> String {
        guard let version = availableVersion, !version.isEmpty else { return "Nach Updates suchen …" }
        return "Update verfügbar (\(version)) …"
    }

    /// Feed ist nur vollständig mit https-Adresse und echtem Ed25519-Schlüssel (32 Byte, Base64).
    nonisolated static func isFeedConfigured(info: [String: Any]?) -> Bool {
        guard let feed = info?["SUFeedURL"] as? String, let url = URL(string: feed),
              url.scheme?.lowercased() == "https", url.host()?.isEmpty == false,
              let key = info?["SUPublicEDKey"] as? String,
              !key.contains("REPLACE"), !key.contains("TODO") else { return false }
        return Data(base64Encoded: key)?.count == 32
    }

    /// Jeder `--…`-Aufruf (Selftest, Renderer, Messläufe) ist ein CLI-Lauf.
    nonisolated static func shouldStart(info: [String: Any]?, arguments: [String]) -> Bool {
        isFeedConfigured(info: info) && !arguments.dropFirst().contains { $0.hasPrefix("--") }
    }
}

/// Sparkles Standarddialoge, nur „kein Update“ in Tells Worten: Sparkle nennt sonst die Version aus dem Feed als die
/// neueste, auch wenn schon eine neuere installiert ist.
final class UpdateDriver: SPUStandardUserDriver {
    override func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        super.showUpdateNotFoundWithError(Self.upToDate(error as NSError, version: version), acknowledgement: acknowledgement)
    }

    /// Andere Gründe (macOS zu alt, Feed nicht lesbar) behalten Sparkles Text.
    nonisolated static func upToDate(_ error: NSError, version: String) -> NSError {
        let reason = (error.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)?.int32Value
        guard reason == SPUNoUpdateFoundReason.onLatestVersion.rawValue
                || reason == SPUNoUpdateFoundReason.onNewerThanLatestVersion.rawValue else { return error }
        var info = error.userInfo
        info[NSLocalizedDescriptionKey] = "Tell ist aktuell"
        info[NSLocalizedRecoverySuggestionErrorKey] = "Version \(version)"
        return NSError(domain: error.domain, code: error.code, userInfo: info)
    }
}

/// Sparkles „gentle reminders“ für eine Menüleisten-App ohne Dock-Icon: ein geplant gefundenes Update öffnet kein
/// Fenster mitten im Diktat (das nähme der Ziel-App den Fokus), sondern wird ruhig in Menü und Einstellungen angezeigt.
/// Nur kurz nach dem Start oder wenn Tell ohnehin vorn ist, zeigt Sparkle selbst an.
@MainActor
final class GentleReminders: NSObject {
    weak var owner: AppUpdater?
}

extension GentleReminders: @preconcurrency SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus && owner?.captureBusy() != true
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        let stage: UpdateCheck.Stage = state.stage == .installing ? .installing : (state.stage == .downloaded ? .downloaded : .offered)
        owner?.remember(update, stage: stage, manual: state.userInitiated)
        if owner?.updateFound(version: update.displayVersionString, userInitiated: state.userInitiated) == true, owner?.captureBusy() != true {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) { owner?.reminderDone() }

    func standardUserDriverWillFinishUpdateSession() { owner?.reminderDone() }
}

extension GentleReminders: @preconcurrency SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        if owner?.captureBusy() == true { throw CancellationError() }
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        owner?.remember(item, stage: .downloaded)
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        owner?.remember(item, stage: .onQuit)
        return false // Sparkle behält die Kontrolle über seinen Updatezyklus.
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        owner?.willInstall()
        owner?.remember(item, stage: .installing)
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        owner?.didAbort()
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .skip || (choice == .dismiss && state.stage == .notDownloaded) { owner?.forgetPending() }
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        owner?.postponeIfBusy(installHandler) ?? false
    }
}
