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
    private var controller: SPUStandardUpdaterController?
    private var reminders: GentleReminders?
    private let preview: Bool

    var isAvailable: Bool { controller != nil || preview }
    /// Nur für den Selftest: ob Sparkle in diesem Prozess wirklich läuft
    var sparkleStarted: Bool { controller != nil }
    var checkTitle: String { Self.checkTitle(availableVersion: availableVersion) }

    init() {
        preview = false
        guard Self.shouldStart(info: Bundle.main.infoDictionary, arguments: CommandLine.arguments) else { return }
        // Sparkle hält den Delegate nur schwach, deshalb gehört er dem Updater
        let reminders = GentleReminders()
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: reminders)
        reminders.owner = self
        self.reminders = reminders
        self.controller = controller
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
    }

    /// Nur für Offscreen-Renderer und Selftest: zeigt die Oberfläche des öffentlichen Builds, ohne Sparkle zu starten.
    init(previewAvailable: Bool, availableVersion: String? = nil) {
        preview = previewAvailable
        canCheckForUpdates = previewAvailable
        self.availableVersion = availableVersion
    }

    /// Menüleisten-App: erst nach vorn, sonst landet Sparkles Fenster hinter dem aktiven Programm.
    /// Mit wartender Erinnerung holt derselbe Aufruf das gefundene Update in den Vordergrund.
    func checkForUpdates() {
        guard let controller else { return }
        NSApp.activate()
        controller.checkForUpdates(nil)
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
        immediateFocus
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if owner?.updateFound(version: update.displayVersionString, userInitiated: state.userInitiated) == true {
            NSApp.activate()
        }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) { owner?.reminderDone() }

    func standardUserDriverWillFinishUpdateSession() { owner?.reminderDone() }
}
