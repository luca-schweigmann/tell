import SwiftUI
import TellMCP

/// Ein Fenster je Thema hinter „Erweitert“
enum AdvancedTopic: String, CaseIterable, Identifiable {
    case keys, recognition, capture, privacy, look, developer

    var id: String { rawValue }
    var title: String {
        switch self {
        case .keys: return "Tasten"
        case .recognition: return "Spracherkennung"
        case .capture: return "App-Shots und Videos"
        case .privacy: return "Privatsphäre"
        case .look: return "Aussehen und Klang"
        case .developer: return "Für Entwickler"
        }
    }
    var summary: String {
        switch self {
        case .keys: return "Zweite Taste, gleich absenden, halten oder antippen"
        case .recognition: return "Modell, eigene Wörter, Textglättung"
        case .capture: return "Bild, Stift, Lupe, Zoom"
        case .privacy: return "Alles nur auf diesem Mac, ausgenommene Apps"
        case .look: return "Aufnahme-Anzeige, Menüleiste, Klang"
        case .developer: return "Terminal-Befehl, MCP, HTTP-API, Webhooks"
        }
    }
}

struct AdvancedPage: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    var body: some View {
        TellPage(title: SettingsTab.advanced.title) {
            TellSection(title: nil, footer: "Alles hier ist gut voreingestellt. Du musst nichts ändern.") {
                ForEach(AdvancedTopic.allCases) { t in
                    if t != AdvancedTopic.allCases.first { TellDivider() }
                    TellRow(title: t.title, subtitle: t.summary) {
                        Button(t == .developer ? "Öffnen …" : "Ändern …") { state.settingsSurface.topic = t }
                            .buttonStyle(TellSecondaryButtonStyle())
                            .accessibilityLabel("\(t.title) öffnen")
                    }
                    .settingsTarget(.advanced(t))
                }
            }
        }
    }
}

struct AdvancedSheet: View {
    let topic: AdvancedTopic
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings
    var onClose: () -> Void

    var body: some View {
        TellSheet(title: topic.title, onClose: onClose) {
            switch topic {
            case .keys: KeySettings(state: state, settings: settings)
            case .recognition: RecognitionSettings(state: state, settings: settings)
            case .capture: CaptureDetails(settings: settings)
            case .privacy:
                TellCard { DevicePrivacyRow(sync: state.deviceSync, meetings: state.meetings) }
                ExcludedAppsSection(settings: settings)
                LocalLabelsSection(settings: settings)
            case .look: LookSettings(state: state, settings: settings)
            case .developer:
                TellCard {
                    TellCLIRow(previewState: state.previewCLIState)
                    TellDivider()
                    MCPConfigRow()
                    TellDivider()
                    LocalAPIRow()
                }
                WebhooksSection(service: WebhookService.shared)
            }
        }
    }
}

// MARK: - Tasten

private struct KeySettings: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    private func mode(_ title: String, _ selection: Binding<ActivationMode>) -> some View {
        TellRow(title: title, namedControl: true) {
            Picker(title, selection: selection) {
                ForEach(ActivationMode.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden().fixedSize()
        }
    }

    var body: some View {
        TellSection(title: "Diktieren") {
            mode("So reagiert die Taste", $settings.triggers.primary.mode)
            TellDivider()
            TriggerRecorder(label: "Zweite Taste", trigger: settings.triggers.secondary?.trigger, state: state,
                            onRecord: { TriggerAssign.assign($0, role: .secondary, settings: settings) },
                            onClear: { settings.triggers.secondary = nil })
            if settings.triggers.secondary != nil {
                TellDivider()
                mode("So reagiert die zweite Taste", $settings.triggers.secondaryMode)
            }
        }
        TellSection(title: "Gleich absenden", footer: state.hotkeyActive && !state.tapActive
            ? "Ohne Bedienungshilfen kommen die Tasten auch in der App vorne an." : nil) {
            TriggerRecorder(label: "Taste zum Absenden", trigger: settings.triggers.send, state: state,
                            onRecord: { TriggerAssign.assign($0, role: .send, settings: settings) },
                            onClear: { settings.triggers.send = nil })
            TellDivider()
            ToggleRow(title: "Mit Umschalttaste stoppen sendet ab", isOn: $settings.triggers.shiftSends)
            TellDivider()
            ToggleRow(title: "Eingabetaste beim Diktieren sendet ab", isOn: $settings.triggers.enterSends)
        }
    }
}

// MARK: - Spracherkennung

private struct RecognitionSettings: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    private var polishNote: String {
        if settings.polishEngine == .appleIntelligence, !state.appleIntelligenceAvailable {
            return "Apple Intelligence ist hier nicht bereit. Bis dahin der schnelle Weg."
        }
        return settings.polishEngine.helper
    }

    var body: some View {
        TellCard {
            CohereRows(state: state, settings: settings)
            // Wirkt nur bei Parakeet: bei Cohere keinen Schalter zeigen, der nichts tut
            if settings.asrEngine == .parakeet {
                TellDivider()
                ToggleRow(title: "Eigene Wörter genauer erkennen",
                          subtitle: state.ctcDownloadProgress.map { "Lädt, \(AppState.percent($0))" }, isOn: $settings.vocabularyBoost)
            }
            TellDivider()
            TellRow(title: "Text glätten", subtitle: polishNote, namedControl: true) {
                Picker("Text glätten", selection: $settings.polishEngine) {
                    ForEach(PolishEngine.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            TellDivider()
            ToggleRow(title: "Text neben dem Cursor beachten", subtitle: "Trifft Namen besser. Nie in Passwortfeldern.",
                      isOn: $settings.contextEnabled)
            TellDivider()
            ToggleRow(title: "AirPods-Ton schützen", subtitle: "Nimmt dann das Mikrofon im Mac.", isOn: $settings.avoidBluetoothMic)
        }
    }
}

// MARK: - App-Shots und Videos

private struct CaptureDetails: View {
    @ObservedObject var settings: Settings

    var body: some View {
        TellSection(title: "App-Shots") {
            ToggleRow(title: "Bild mitschicken", subtitle: "Die Taste S schaltet es für einen App-Shot um.", isOn: $settings.t3ScreenshotDefault)
            if settings.t3ScreenshotDefault {
                TellDivider()
                TellRow(title: "Bild zeigt", namedControl: true) {
                    Picker("Bild zeigt", selection: $settings.t3ShotScope) {
                        ForEach(T3ShotScope.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                TellDivider()
                ToggleRow(title: "Beim Sprechen zeichnen", subtitle: AppShotLegend.text, isOn: $settings.t3DrawEnabled)
                TellDivider()
                ToggleRow(title: "Markierte Stelle vergrößert anhängen", isOn: $settings.t3AutoZoom)
                TellDivider()
                ToggleRow(title: "Mauszeiger markieren", isOn: $settings.t3CursorMarker)
            }
            TellDivider()
            ToggleRow(title: "Adresse und Datei mitschicken", subtitle: "Nie Passwortfelder.", isOn: $settings.t3RichContext)
        }
        TellSection(title: "Videos") {
            ToggleRow(title: "Auf Klicks zoomen", subtitle: "Beim Teilen.", isOn: $settings.clipsDefaultAutoZoom)
        }
    }
}

// MARK: - Aussehen und Klang

private struct LookSettings: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    var body: some View {
        TellCard {
            HStack(alignment: .center, spacing: DS.cardGap) {
                VStack(alignment: .leading, spacing: DS.Clip.rowGap + DS.Clip.tight) {
                    TellRowLabel(title: "Platz der Aufnahme-Anzeige", subtitle: settings.hudAnchor.title)
                        .accessibilityElement(children: .combine)
                    ScreenMenu(selection: $settings.hudScreenName)
                        .onChange(of: settings.hudScreenName) { _, _ in state.onPreviewHUD() }
                    Button("Zeigen") { state.onPreviewHUD() }
                        .buttonStyle(TellSecondaryButtonStyle())
                        .fixedSize()
                        .accessibilityLabel("Aufnahme-Anzeige zeigen")
                    if ScreenMenu.isMissing(settings.hudScreenName) {
                        Text("Bildschirm nicht angeschlossen, bis dahin der aktive.")
                            .font(DS.Typo.rowSubtitle).foregroundStyle(DS.warning)
                    }
                }
                Spacer(minLength: DS.Clip.gap)
                AnchorPicker(selection: $settings.hudAnchor) { state.onPreviewHUD() }
            }
            .padding(.horizontal, DS.rowInset)
            .padding(.vertical, DS.Clip.section)
            TellDivider()
            ToggleRow(title: "In der Menüleiste zeigen",
                      subtitle: settings.showMenuBarIcon ? nil : "Tell öffnest du dann über Spotlight.", isOn: $settings.showMenuBarIcon)
            if settings.soundEffects {
                TellDivider()
                TellRow(title: "Klang", namedControl: true) {
                    Picker("Klang", selection: $settings.soundTheme) {
                        ForEach(SoundTheme.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            TellDivider()
            ToggleRow(title: "Pfeil ins Textfeld",
                      subtitle: DS.reducedMotion ? "Pausiert, solange „Bewegung reduzieren“ an ist." : "Zeigt, wo dein Text erscheint.",
                      isOn: $settings.arrowShot)
                .onChange(of: settings.arrowShot) { _, on in if on { state.onPreviewArrow() } }
        }
        .onChange(of: settings.soundTheme) { _, theme in TellSounds.shared.preview(theme, settings: settings) }
    }
}

// MARK: - Für Entwickler

/// Fertige Einrichtung für Programme, die Tell nicht selbst verbindet
struct MCPConfigRow: View {
    @State private var copied: Bool?

    var body: some View {
        TellRow(title: "MCP-Konfiguration", subtitle: copied.map { $0 ? "Kopiert." : "tell-mcp fehlt in diesem Build." }, namedControl: true) {
            Menu("Kopieren") {
                Button("JSON") { copied = AgentConnect.copyConfig() }
                Button("Für Hermes") { copied = AgentConnect.copyConfig(for: .hermes) }
                Button("Für Antigravity") { copied = AgentConnect.copyConfig(for: .antigravity) }
            }
            .fixedSize()
            .accessibilityLabel("MCP-Konfiguration kopieren")
        }
    }
}

/// Lokale HTTP-API (REST und MCP über HTTP): die Befehle mit Erklärung kopieren, statt eine Doku suchen zu müssen
struct LocalAPIRow: View {
    @State private var copied: Bool?

    static let title = "Über HTTP verbinden (REST und MCP)"
    static let subtitle = "Für Agents, die Tell nicht selbst starten können. Eigener Schlüssel mit festen Rechten, nur auf diesem Mac und nur, solange der Server läuft."

    var body: some View {
        TellRow(title: Self.title, subtitle: copied.map { $0 ? "Kopiert. Im Terminal einfügen, jeder Schritt ist erklärt." : "tell-mcp fehlt in diesem Build." } ?? Self.subtitle,
                subtitleColor: copied == false ? DS.warning : DS.detail) {
            Button("Befehle kopieren") { copied = AgentConnect.copyHTTPCommands() }
                .buttonStyle(TellSecondaryButtonStyle())
                .accessibilityLabel("Befehle für die HTTP-Verbindung kopieren")
        }
    }
}
