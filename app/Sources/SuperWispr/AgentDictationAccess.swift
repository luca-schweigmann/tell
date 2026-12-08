import SwiftUI
import TellMCP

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
            .onAppear { if previewOn == nil { isOn = AgentDictationAccess.isEnabled } }
    }

    private func set(_ on: Bool) {
        guard previewOn == nil else { return }
        failed = !AgentDictationAccess.set(on, settings: settings)
        isOn = AgentDictationAccess.isEnabled
    }
}
