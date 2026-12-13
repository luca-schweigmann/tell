import SwiftUI

/// Genau eine Zeile im Reiter Datenschutz: Titel, Zustand als Text, rechts `Verbinden` mit den unterstützten Agents.
/// Keine Token-Felder, keine Ports, keine Pfade (D-006, D-009). Die Logik hängt am Hook `state.onConnectAgent`.
struct AgentAPIRow: View {
    @ObservedObject var state: AppState

    /// Reihenfolge im Menü
    static let agents = ["Claude Code", "Codex", "Hermes", "Cursor", "Antigravity"]

    var body: some View {
        TellRow(title: "Agent & API", subtitle: state.agentAPIStatus) {
            Menu("Verbinden") {
                ForEach(Self.agents, id: \.self) { name in
                    Button(name) { state.onConnectAgent(name) }
                }
            }
            .menuStyle(.button)
            .fixedSize()
            .accessibilityLabel("Agent verbinden")
        }
    }
}

/// Eine Zeile direkt unter „Agent & API“: 1 Klick legt den fertigen `tell-mcp`-Schnipsel (JSON) in die Zwischenablage,
/// kurz „Kopiert“ als Rückmeldung. Darunter ein Satz, was Agents lesen und was gesperrt bleibt.
struct MCPConfigRow: View {
    static let title = "tell-mcp für deine Agents"
    static let subtitle = "Agents lesen Wörter und freigegebene Einträge. Lokale Meetings erlauben nur bestätigte Ausschnitte, ausgeschlossene Apps bleiben gesperrt."
    static let copyLabel = "MCP-Konfiguration kopieren"
    static let copiedLabel = "Kopiert"
    static let missing = "tell-mcp fehlt in diesem Build."
    /// so lange steht „Kopiert“ auf dem Knopf (s)
    static let feedbackSeconds: Double = 1.6

    @State private var copied = false
    @State private var failed = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        TellRow(title: Self.title, subtitle: failed ? Self.missing : Self.subtitle, subtitleColor: failed ? DS.warning : .secondary) {
            Button(action: copy) {
                HStack(spacing: DS.Onboard.gapXS + DS.Onboard.gapHair) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    Text(copied ? Self.copiedLabel : Self.copyLabel)
                }
                .contentTransition(.opacity)
            }
            .buttonStyle(TellSecondaryButtonStyle())
            .animation(DS.Motion.respecting(DS.Motion.snappy), value: copied)
            .accessibilityLabel(Self.copyLabel)
            .accessibilityValue(copied ? Self.copiedLabel : "")
        }
        .onDisappear { resetTask?.cancel() }
    }

    private func copy() {
        failed = !AgentConnect.copyConfig()
        copied = !failed
        resetTask?.cancel()
        guard copied else { return }
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.feedbackSeconds))
            if !Task.isCancelled { copied = false }
        }
    }
}

/// D-014: genau eine ruhige Zeile direkt unter `Agent & API`: der Schalter legt `~/.local/bin/tell` als Symlink auf die
/// echte CLI im Bundle (`Contents/Helpers/tell`) an oder entfernt nur genau diesen eigenen Verweis. Fremde Dateien und
/// Symlinks an der Stelle fasst Tell nie an. Standard aus.
struct TellCLIRow: View {
    static let title = "Tell CLI (Terminal & KI-Agents)"
    /// Offscreen-Render: fester Zustand statt Dateisystem
    var previewState: CLIInstaller.State?
    @State private var installState: CLIInstaller.State = .missing
    @State private var failure: String?

    private var link: URL { CLIInstaller.userBin.appendingPathComponent("tell") }
    private var target: String { CLIInstaller.target(executable: TellCLI.executablePath()) }
    private var shown: CLIInstaller.State { previewState ?? installState }

    static func subtitle(_ s: CLIInstaller.State) -> String {
        switch s {
        case .installed: return "Der Befehl tell liegt in ~/.local/bin."
        case .missing: return "Der Befehl tell im Terminal, für Skripte und KI-Agents."
        case .blocked: return "Unter ~/.local/bin/tell liegt schon ein anderer Befehl."
        }
    }

    var body: some View {
        Group {
            if shown == .blocked {
                TellRow(title: Self.title, subtitle: Self.subtitle(.blocked), subtitleColor: DS.warning) {
                    TellSwitch(isOn: false).opacity(0.5)
                }
            } else {
                ToggleRow(title: Self.title, subtitle: failure ?? Self.subtitle(shown),
                          isOn: Binding(get: { shown == .installed }, set: { set($0) }))
            }
        }
        .onAppear { refresh() }
    }

    private func refresh() {
        guard previewState == nil else { return }
        installState = CLIInstaller.state(link: link, target: target)
    }

    private func set(_ on: Bool) {
        guard previewState == nil else { return }
        do {
            if on { try CLIInstaller.install(link: link, target: target) } else { try CLIInstaller.uninstall(link: link, target: target) }
            failure = nil
        } catch {
            failure = on ? "Ließ sich nicht einschalten." : "Ließ sich nicht ausschalten."
        }
        refresh()
    }
}
