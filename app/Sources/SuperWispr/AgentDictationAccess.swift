import SwiftUI
import TellMCP
import TellCore

struct DevicePrivacyRow: View {
    @ObservedObject var sync: DeviceSync
    @ObservedObject var meetings: MeetingsController
    @State private var failed = false

    var body: some View {
        ToggleRow(title: "Alles nur auf diesem Mac",
                  subtitle: failed ? "Änderung konnte nicht gespeichert werden."
                      : "Kein Abgleich und kein Zugriff durch KI-Agents.",
                  isOn: Binding(get: { sync.deviceOnly }, set: { on in
                      do {
                          try sync.setDeviceOnly(on)
                          if on, !meetings.isFinished, !meetings.profile.isLocalOnly { meetings.setProfile(.kunde) }
                          if !on { WebhookService.shared.resumeIfNeeded() }
                          failed = false
                      } catch { failed = true }
                  }))
    }
}


/// Spiegel für `<TellHome>/mcp-access.json`: die Sperrliste (ausgeschlossene Apps, eigene Lokal-Etiketten) und ob Diktate
/// oder App-Shots überhaupt lesbar sein dürfen. `AgentGate` verlangt beides, die Wahl in `agent-access.json` und diese Datei.
@MainActor
enum AgentDictationAccess {
    static var isEnabled: Bool { MCPAccessSettings.load().dictations }

    /// Einschalten nur mit lesbarer Sperrliste: ist eine der Listen in den Defaults unlesbar, stünde in `settings` nur der
    /// leere Ersatz. Dann wird nichts mit `[]` gespeichert, der Zugang geht aus und `false` kommt zurück (fail-closed).
    @discardableResult
    static func set(_ on: Bool, appShots: Bool? = nil, settings: Settings) -> Bool {
        if on || appShots == true || AgentPrivacyStore().load().syncDictations == true, !settings.protectionListsReadable {
            disable()
            return false
        }
        let access = MCPAccessSettings(dictations: on, protectedApps: settings.excludedApps, protectedLabels: settings.customLocalLabels,
                                       appShots: appShots)
        return (try? access.save()) != nil
    }

    /// Die Wahl aus `agent-access.json` hierher spiegeln
    @discardableResult
    static func mirror(_ a: AgentAccess, settings: Settings) -> Bool {
        set(a.enabled && a.dictations != .off, appShots: a.enabled && a.captures != .off, settings: settings)
    }

    /// Nach geänderten ausgeschlossenen Apps oder Labels (auch per Live-Reload): nur ein eingeschalteter Zugang wird
    /// nachgezogen. Sperrliste unlesbar oder nicht speicherbar: Zugang aus, damit nie eine veraltete Liste gilt.
    static func refresh(_ settings: Settings) {
        let now = MCPAccessSettings.load()
        guard now.dictations || now.appShots == true || AgentPrivacyStore().load().syncDictations == true, !set(now.dictations, appShots: now.appShots, settings: settings) else { return }
        disable()
    }

    /// Zugang sicher aus: Datei mit `dictations: false`, sonst Datei entfernen (fehlt sie, bleibt der Zugang aus)
    static func disable() {
        if AgentPrivacyStore().load().syncDictations == true {
            try? AgentPrivacyStore().update { $0.syncDictations = false }
        }
        if (try? MCPAccessSettings(dictations: false).save()) == nil {
            try? FileManager.default.removeItem(at: MCPAccessSettings.defaultURL)
        }
    }

    /// Ehrlicher Grund, warum das Umschalten nicht gespeichert wurde
    static func failure(_ settings: Settings) -> String {
        settings.protectionListsReadable ? "Ließ sich nicht speichern."
            : "Liste der ausgenommenen Apps unlesbar. Bleibt gesperrt."
    }
}

/// Getrennte Datenbank und Spool. Auch nach Ausschalten des Modus liest der Agent
/// ausschließlich den normalen Verlauf. Wiederholungen übernehmen den Schutz der Aufnahme.
enum DeviceHistory {
    static var directory: URL { TellHome.url.appendingPathComponent("data/device-recordings", isDirectory: true) }
    static var history: DictationHistory { DictationHistory(url: TellHome.url.appendingPathComponent("data/device-history.db"), excludedFromBackup: true) }
    static var backup: DictationStore { DictationStore(url: TellHome.url.appendingPathComponent("data/device-dictations.jsonl"), excludedFromBackup: true) }

    /// Im Geräteordner nur mit nachgewiesenem Backup-Ausschluss, sonst wirft es, bevor Ton auf die Platte kommt.
    static func spool(in dir: URL) throws -> RecordingSpool {
        try RecordingSpool(directory: dir, requireBackupExclusion: dir.standardizedFileURL.path == directory.standardizedFileURL.path)
    }

    static func protected(_ recording: URL?) -> Bool {
        recording?.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path
    }

    static var recordings: [RecordingStore.Recording] {
        (RecordingStore.list() + RecordingStore.list(in: directory)).sorted { $0.date > $1.date }
    }

    static func timeline(limit: Int) -> [DictationHistory.Row] {
        let normal = DictationHistory.shared.search(limit: limit)
        let local = history
        guard FileManager.default.fileExists(atPath: local.url.path) else { return normal }
        // Nur für die UI. Positive SQLite-IDs bleiben der Standard-Datenbank vorbehalten.
        let protectedRows = local.search(limit: limit).map { row in
            var item = row
            item.id = -item.id
            return item
        }
        return Array((normal + protectedRows).sorted { $0.ts > $1.ts }.prefix(limit))
    }
}
