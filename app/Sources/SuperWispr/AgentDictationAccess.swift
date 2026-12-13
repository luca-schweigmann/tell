import SwiftUI
import TellMCP
import TellCore

struct DevicePrivacyRow: View {
    @ObservedObject var sync: DeviceSync
    @ObservedObject var meetings: MeetingsController
    @State private var failed = false

    var body: some View {
        ToggleRow(title: PrivacyMode.local.title,
                  subtitle: failed ? "Änderung konnte nicht gespeichert werden." :
                    "Lokale Erkennung, getrennter Diktatverlauf, neue Meetings und Videos geschützt. Sync und Webhooks pausieren. Nur einzeln freigegebene Ausschnitte sind für Agents lesbar.",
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


/// Opt-in für den Diktatverlauf in `tell-mcp` (D-022). Einzige Quelle ist `<TellHome>/mcp-access.json`, die `tell-mcp` bei
/// jedem Aufruf frisch liest: aus ist der Standard, fehlt oder bricht die Datei, bleibt der Verlauf gesperrt. Ausgeschlossene
/// Apps und eigene Lokal-Labels wandern mit, damit `tell-mcp` deren Diktate zusätzlich zu POINT und Kunde zurückhält.
@MainActor
enum AgentDictationAccess {
    static var isEnabled: Bool { MCPAccessSettings.load().dictations }

    /// Einschalten nur mit lesbarer Sperrliste: ist eine der Listen in den Defaults unlesbar, stünde in `settings` nur der
    /// leere Ersatz. Dann wird nichts mit `[]` gespeichert, der Zugang geht aus und `false` kommt zurück (fail-closed).
    @discardableResult
    static func set(_ on: Bool, settings: Settings) -> Bool {
        if on, !settings.protectionListsReadable {
            disable()
            return false
        }
        let access = MCPAccessSettings(dictations: on, protectedApps: settings.excludedApps, protectedLabels: settings.customLocalLabels)
        return (try? access.save()) != nil
    }

    /// Nach geänderten ausgeschlossenen Apps oder Labels (auch per Live-Reload): nur ein eingeschalteter Zugang wird
    /// nachgezogen. Sperrliste unlesbar oder nicht speicherbar: Zugang aus, damit nie eine veraltete Liste gilt.
    static func refresh(_ settings: Settings) {
        guard isEnabled, !set(true, settings: settings) else { return }
        disable()
    }

    /// Diktatzugang sicher aus: Datei mit `dictations: false`, sonst Datei entfernen (fehlt sie, bleibt der Zugang aus)
    static func disable() {
        if (try? MCPAccessSettings(dictations: false).save()) == nil {
            try? FileManager.default.removeItem(at: MCPAccessSettings.defaultURL)
        }
    }
}

/// Eine Zeile unter `Tell CLI`: Diktatverlauf für Agents, Standard aus
struct AgentDictationsRow: View {
    static let title = "Diktatverlauf für Agents"
    @ObservedObject var settings: Settings
    /// Offscreen-Render: fester Zustand statt Datei
    var previewOn: Bool?
    @State private var isOn = false
    @State private var individual = false
    @State private var failed = false

    /// Eine ruhige Zeile: was gesperrt bleibt (der Schalter zeigt selbst an oder aus)
    static func subtitle(_ on: Bool) -> String {
        "Ausgeschlossene Apps und lokale Etiketten bleiben gesperrt."
    }

    /// Ehrlicher Grund, warum das Umschalten nicht gespeichert wurde
    static func failure(_ settings: Settings) -> String {
        settings.protectionListsReadable ? "Ließ sich nicht speichern."
            : "Sperrliste unlesbar, der Verlauf bleibt gesperrt."
    }

    var body: some View {
        let shown = previewOn ?? isOn
        ToggleRow(title: Self.title, subtitle: failed ? Self.failure(settings) : Self.subtitle(shown),
                  isOn: Binding(get: { shown }, set: { set($0) }))
            .onAppear {
                if previewOn == nil {
                    isOn = AgentDictationAccess.isEnabled
                    individual = AgentPrivacyStore().load().selectedDictations != nil
                }
            }
        if previewOn == nil {
            ToggleRow(title: "Nur einzeln freigegebene Diktate", subtitle: "Auswahl im Kontextmenü des Verlaufs. Ausgeschlossene Apps und Etiketten bleiben gesperrt.",
                      isOn: Binding(get: { individual }, set: { on in
                          do {
                              try AgentPrivacyStore().update { $0.selectedDictations = on ? [] : nil }
                              individual = on
                              failed = false
                          } catch { failed = true }
                      }))
        }
    }

    private func set(_ on: Bool) {
        guard previewOn == nil else { return }
        failed = !AgentDictationAccess.set(on, settings: settings)
        isOn = AgentDictationAccess.isEnabled
    }
}

/// Getrennte Datenbank und Spool. Auch nach Ausschalten des Modus liest der Agent
/// ausschließlich den normalen Verlauf. Wiederholungen übernehmen den Schutz der Aufnahme.
enum DeviceHistory {
    static var directory: URL { TellHome.url.appendingPathComponent("data/device-recordings", isDirectory: true) }
    static var history: DictationHistory { DictationHistory(url: TellHome.url.appendingPathComponent("data/device-history.db")) }
    static var backup: DictationStore { DictationStore(url: TellHome.url.appendingPathComponent("data/device-dictations.jsonl")) }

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
