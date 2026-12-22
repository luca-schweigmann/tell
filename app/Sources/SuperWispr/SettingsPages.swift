import SwiftUI
import TellMCP
import TellCore

// MARK: - Allgemein

struct GeneralPage: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings
    @ObservedObject var sync: DeviceSync

    /// Nur was wirklich fehlt; nil = alles erlaubt, dann gibt es keine Zeile
    static func missing(mic: Bool?, keyboard: Bool, screen: ScreenCaptureStatus, needsScreen: Bool) -> String? {
        let parts = [mic == false ? "Mikrofon" : nil, keyboard ? nil : "Tastatur",
                     needsScreen && (screen == .missing || screen == .requested) ? "Bildschirm" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : "Fehlt noch: " + parts.joined(separator: ", ")
    }

    private var missing: String? {
        Self.missing(mic: state.micAuthorized, keyboard: state.hotkeyActive && state.accessibility, screen: state.previewScreenCapture ?? state.settingsSurface.screen ?? .allowed,
                     needsScreen: settings.triggers.t3Quick != nil && settings.t3ScreenshotDefault)
    }

    var body: some View {
        TellPage(title: SettingsTab.general.title) {
            TellSection(title: nil) {
                if let missing {
                    TellRow(title: "Mikrofon, Tastatur und Bildschirm erlauben", subtitle: missing, subtitleColor: DS.warning) {
                        Button("Erlauben …") {
                            if state.needsPermission { state.onShowPermissions() } else { ScreenCaptureAccess.requestAndOpenSettings() }
                        }
                        .buttonStyle(TellSecondaryButtonStyle())
                    }
                    .settingsTarget(.permissions)
                    TellDivider()
                }
                VStack(spacing: 0) {
                    LaunchAtLoginRow(surface: state.settingsSurface)
                }
                .settingsTarget(.login)
                TellDivider()
                ToggleRow(title: "Töne abspielen", isOn: $settings.soundEffects)
                    .settingsTarget(.sounds)
                TellDivider()
                ToggleRow(title: "Verlauf speichern", subtitle: "Sonst verwirft Tell Text und Ton nach dem Einfügen.",
                          isOn: Binding(get: { !settings.incognitoMode }, set: { settings.incognitoMode = !$0 }))
                    .settingsTarget(.history)
            }
            TellSection(title: nil) {
                DeviceSyncRow(sync: sync) { state.deviceSyncPresented = true }
                    .disabled(sync.deviceOnly)
                    .settingsTarget(.sync)
                if let updater = state.updater, updater.isAvailable {
                    TellDivider()
                    UpdateRow(updater: updater)
                        .settingsTarget(.updates)
                }
            }
            TellSection(title: nil) {
                TellRow(title: "Tell unterstützen",
                        subtitle: "Tell ist kostenlos und Open Source. Wenn es dir hilft, spendier gern einen Kaffee.") {
                    Button("Kaffee spendieren ↗") { NSWorkspace.shared.open(AboutTell.supportURL) }
                        .buttonStyle(TellSecondaryButtonStyle())
                }
                .settingsTarget(.support)
            }
        }
    }
}

// MARK: - Diktieren

struct DictationPage: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings
    let editing: ProfileEditing

    /// Wie die Taste funktioniert, in einem Satz
    static func hint(_ mode: ActivationMode) -> String {
        switch mode {
        case .hold: return "Halten, sprechen, loslassen."
        case .toggle: return "Einmal drücken startet, noch einmal drücken stoppt."
        case .auto: return "Antippen oder halten, beides geht."
        }
    }

    private var micSubtitle: String? {
        if state.inputFellBack || state.inputAvoidedBluetooth != nil { return "Gerade: \(state.micText)" }
        guard settings.inputDeviceUID.isEmpty else { return nil }
        return "Gerade: \(state.inputInUse ?? "kein Mikrofon")"
    }

    private var cohere: Bool { settings.asrEngine == .cohereNano && state.cohereInstalled }

    private var recognitionProblem: String? {
        guard !state.statusIsHealthy || state.statusNote != nil else { return nil }
        let line = state.statusNote ?? state.recognitionText
        return line.prefix(1).uppercased() + line.dropFirst()
    }

    var body: some View {
        TellPage(title: SettingsTab.dictation.title) {
            ProfileSettings(sync: state.deviceSync, editing: editing)
            TellSection(title: nil) {
                if let recognitionProblem {
                    TellRow(title: "Spracherkennung", subtitle: recognitionProblem, subtitleColor: DS.warning) { EmptyView() }
                    TellDivider()
                }
                TriggerRecorder(label: "Taste zum Diktieren", trigger: settings.triggers.primary.trigger,
                                hint: Self.hint(settings.triggers.primary.mode), state: state) { t in
                    TriggerAssign.assign(t, role: .primary, settings: settings)
                }
                .settingsTarget(.dictationKey)
                TellDivider()
                TellRow(title: "Mikrofon", subtitle: micSubtitle,
                        subtitleColor: state.inputFellBack ? DS.warning : DS.detail, namedControl: true) { microphone }
                    .settingsTarget(.microphone)
                if state.settingsSurface.testsMic {
                    TellDivider()
                    MicLevelRow(meter: state.micMeter, bluetooth: selectedIsBluetooth) { state.onMicTest() }
                }
            }
            if cohere {
                TellSection(title: nil) {
                    TellRow(title: "Sprache", namedControl: true) {
                        Picker("Sprache", selection: $settings.cohereLanguage) {
                            ForEach(CohereLanguage.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    .settingsTarget(.language)
                    TellDivider()
                    ToggleRow(title: "Füllwörter weglassen", subtitle: "Ohne „äh“ und doppelte Wörter.",
                              isOn: Binding(get: { settings.cohereMode == .clean }, set: { settings.cohereMode = $0 ? .clean : .verbatim }))
                        .settingsTarget(.fillers)
                }
            }
            TellSection(title: nil) {
                ToggleRow(title: "Aus meinen Korrekturen lernen", isOn: $settings.autoLearn)
                    .settingsTarget(.learn)
                TellDivider()
                ToggleRow(title: "Diktat in Zwischenablage behalten",
                          subtitle: settings.incognitoMode ? "Geht nur, solange „Verlauf speichern“ an ist."
                              : "Jedes Diktat bleibt nach dem Einfügen auch in der Zwischenablage.",
                          isOn: $settings.keepInClipboard)
                    .disabled(settings.incognitoMode)
                    .settingsTarget(.keepInClipboard)
            }
        }
        .onDisappear { state.dismissMicTest() }
    }

    private var microphone: some View {
        Menu(settings.inputDeviceUID.isEmpty ? "Automatisch" : micName) {
            Picker("Mikrofon", selection: $settings.inputDeviceUID) {
                Text(AppState.micChoiceLabel(automatic: true, active: state.inputInUse)).tag("")
                ForEach(state.inputDevices) { Text($0.name).tag($0.uid) }
                if missingMic { Text(micName).tag(settings.inputDeviceUID) }
            }
            .pickerStyle(.inline).labelsHidden()
            Divider()
            Button("Mikrofon testen …") { state.settingsSurface.testsMic = true; state.onMicTest() }
        }
        .frame(maxWidth: 250)
        .fixedSize()
        .accessibilityLabel("Mikrofon")
        .accessibilityValue(micName)
        .help(micName)
    }

    private var missingMic: Bool {
        !settings.inputDeviceUID.isEmpty && !state.inputDevices.contains { $0.uid == settings.inputDeviceUID }
    }

    private var micName: String {
        if settings.inputDeviceUID.isEmpty {
            return AppState.micChoiceLabel(automatic: true, active: state.inputInUse)
        }
        return state.inputDevices.first { $0.uid == settings.inputDeviceUID }?.name
            ?? "\(settings.inputDeviceName.isEmpty ? "Gewähltes Mikrofon" : settings.inputDeviceName) (nicht angeschlossen)"
    }

    private var selectedIsBluetooth: Bool {
        if let d = state.inputDevices.first(where: { $0.uid == settings.inputDeviceUID }) { return d.bluetooth }
        return state.inputDevices.first { $0.name == state.inputInUse }?.bluetooth ?? false
    }
}

// MARK: - Aufnehmen

/// „App-Shot geht an“: eine Wahl über den beiden gespeicherten Werten `t3DeliveryMode` und `appShotToLastAgent`
enum AppShotTarget: String, CaseIterable, Identifiable {
    case lastAgent, clipboard, t3, t3Send

    var id: String { rawValue }
    var title: String {
        switch self {
        case .lastAgent: return "Zuletzt benutzten KI-Agent"
        case .clipboard: return "Zwischenablage"
        case .t3: return "T3 Code"
        case .t3Send: return "T3 Code, gleich absenden"
        }
    }

    static func choices(t3Installed: Bool) -> [AppShotTarget] { t3Installed ? allCases : [.lastAgent, .clipboard] }

    @MainActor
    static func current(_ s: Settings, t3Installed: Bool) -> AppShotTarget {
        if t3Installed, s.t3DeliveryMode != .clipboard { return s.t3DeliveryMode == .composer ? .t3 : .t3Send }
        return s.appShotToLastAgent ? .lastAgent : .clipboard
    }

    @MainActor
    func apply(_ s: Settings) {
        switch self {
        case .lastAgent: s.t3DeliveryMode = .clipboard; s.appShotToLastAgent = true
        case .clipboard: s.t3DeliveryMode = .clipboard; s.appShotToLastAgent = false
        case .t3: s.t3DeliveryMode = .composer
        case .t3Send: s.t3DeliveryMode = .directSend
        }
    }
}

extension MeetingPrivacyProfile {
    /// Schalter „nur auf diesem Mac“: ein schon lokales Etikett bleibt, wie es heißt
    func local(_ on: Bool) -> MeetingPrivacyProfile { on == isLocalOnly ? self : on ? .kunde : .privat }
}

struct CapturePage: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings

    private var installed: Bool? { state.previewT3Installed ?? state.settingsSurface.t3Installed }

    var body: some View {
        TellPage(title: SettingsTab.capture.title) {
            TellSection(title: nil) {
                TriggerRecorder(label: "Taste für App-Shots", trigger: settings.triggers.t3Quick?.trigger,
                                hint: "Ein Bild deines Fensters mit dem, was du dazu sagst.", state: state,
                                onRecord: { TriggerAssign.assign($0, role: .t3Quick, settings: settings) },
                                onClear: { settings.triggers.t3Quick = nil })
                    .settingsTarget(.shotKey)
                if settings.triggers.t3Quick != nil {
                    if settings.t3ScreenshotDefault { ScreenCaptureAccessRows(state: state) }
                    TellDivider()
                    TellRow(title: "App-Shot geht an", subtitle: targetNote, namedControl: true) {
                        if let installed {
                            Picker("App-Shot geht an", selection: Binding(
                                get: { AppShotTarget.current(settings, t3Installed: installed) },
                                set: { $0.apply(settings) }
                            )) {
                                ForEach(AppShotTarget.choices(t3Installed: installed)) { Text($0.title).tag($0) }
                            }
                            .labelsHidden().fixedSize()
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .settingsTarget(.shotTarget)
                }
                TellDivider()
                TriggerRecorder(label: "Taste für Videos", trigger: settings.triggers.video, state: state,
                                onRecord: { TriggerAssign.assign($0, role: .video, settings: settings) },
                                onClear: { settings.triggers.video = nil })
                    .settingsTarget(.videoKey)
            }
            TellSection(title: nil, footer: "An heißt: kein Abgleich und kein Teilen. KI-Agents sehen keine Meetings oder Videos.") {
                ToggleRow(title: "Neue Videos nur auf diesem Mac",
                          isOn: Binding(get: { settings.clipsDefaultProfile.isLocalOnly },
                                        set: { settings.clipsDefaultProfile = settings.clipsDefaultProfile.local($0) }))
                    .settingsTarget(.localVideos)
                TellDivider()
                ToggleRow(title: "Neue Meetings nur auf diesem Mac",
                          isOn: Binding(get: { settings.meetingsDefaultProfile.isLocalOnly },
                                        set: { settings.meetingsDefaultProfile = settings.meetingsDefaultProfile.local($0) }))
                    .settingsTarget(.localMeetings)
                TellDivider()
                ToggleRow(title: "Diktate nicht im Meeting mitschreiben",
                          subtitle: "Während eines Diktats bleibt die Meeting-Mikrofonspur für genau diese Länge still.",
                          isOn: $settings.leaveDictationOutOfMeetings)
                    .settingsTarget(.muteDictation)
            }
        }
    }

    private var targetNote: String? {
        guard let installed, AppShotTarget.current(settings, t3Installed: installed) == .lastAgent else { return nil }
        if state.deviceSync.deviceOnly { return "Geht in die Zwischenablage, weil alles auf diesem Mac bleibt." }
        return state.lastCodingAgent.map { "Gerade: \($0)" }
    }
}

// MARK: - KI-Agents

extension AgentAccess.Area {
    var title: String {
        switch self {
        case .dictations: return "Diktate"
        case .meetings: return "Meetings"
        case .captures: return "App-Shots und Videos"
        case .words: return "Wörter"
        }
    }
}

struct AgentsPage: View {
    @ObservedObject var agents: AgentSettings
    @ObservedObject var settings: Settings

    static let title = "KI-Agents dürfen Tell lesen"

    private var connectLine: String {
        if let note = agents.connectNote { return note }
        let here = agents.available.map(\.title).joined(separator: ", ")
        let there = agents.connected.formatted(.list(type: .and).locale(Locale(identifier: "de")))
        let parts = [agents.connected.isEmpty ? nil : "\(there) \(agents.connected.count == 1 ? "ist" : "sind") verbunden.",
                     here.isEmpty ? nil : "Gefunden: \(here)"].compactMap { $0 }
        return parts.isEmpty ? "Kein bekanntes Programm gefunden. Der Befehl geht überall." : parts.joined(separator: " ")
    }

    var body: some View {
        TellPage(title: SettingsTab.agents.title) {
            TellSection(title: nil, footer: agents.failure
                ?? (agents.access.enabled ? nil : "Mit KI-Agents sind Programme wie Claude Code, Codex oder Cursor gemeint.")) {
                ToggleRow(title: Self.title, subtitle: agents.access.enabled ? nil : "Im Moment sieht kein Agent etwas.",
                          isOn: Binding(get: { agents.access.enabled }, set: { agents.setEnabled($0, settings: settings) }))
                    .settingsTarget(.agents)
            }
            if agents.access.enabled {
                TellSection(title: "Das dürfen sie lesen", footer: agents.deviceOnly
                    ? "„Alles nur auf diesem Mac“ ist an. KI-Agents haben keinen Zugriff."
                    : "Ausgenommene Apps, lokale Videos und lokale Meetings bleiben gesperrt.") {
                    ForEach(AgentAccess.Area.allCases, id: \.self) { area in
                        if area != AgentAccess.Area.allCases.first { TellDivider() }
                        ToggleRow(title: area.title, subtitle: agents.note(area),
                                  isOn: Binding(get: { agents.access[area] == .on }, set: { agents.set(area, on: $0, settings: settings) }))
                            .settingsTarget(.access(area))
                    }
                }
                TellSection(title: nil) {
                    TellRow(title: "Agent verbinden", subtitle: connectLine) {
                        HStack(spacing: DS.Clip.gap) {
                            Button("Befehl kopieren") { agents.copyCommand() }
                                .buttonStyle(TellSecondaryButtonStyle())
                            if !agents.available.isEmpty {
                                Button(agents.busy ? "Verbindet …" : "Verbinden") { agents.connect() }
                                    .buttonStyle(TellSecondaryButtonStyle())
                                    .disabled(agents.busy)
                            }
                        }
                    }
                    .settingsTarget(.connect)
                }
            }
        }
        .task {
            await agents.refreshForDisplay()
            if !Task.isCancelled { await agents.scanClients() }
        }
    }
}
