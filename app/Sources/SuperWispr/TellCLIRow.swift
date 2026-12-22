import SwiftUI

/// D-014: genau eine ruhige Zeile im Fenster „Für Entwickler“: der Schalter legt `~/.local/bin/tell` als Symlink auf die
/// echte CLI im Bundle (`Contents/Helpers/tell`) an oder entfernt nur genau diesen eigenen Verweis. Fremde Dateien und
/// Symlinks an der Stelle fasst Tell nie an. Standard aus.
struct TellCLIRow: View {
    static let title = "Befehl tell im Terminal"
    /// Offscreen-Render: fester Zustand statt Dateisystem
    var previewState: CLIInstaller.State?
    @State private var installState: CLIInstaller.State = .missing
    @State private var failure: String?

    private var link: URL { CLIInstaller.userBin.appendingPathComponent("tell") }
    private var target: String { CLIInstaller.target(executable: TellCLI.executablePath()) }
    private var shown: CLIInstaller.State { previewState ?? installState }

    static func subtitle(_ s: CLIInstaller.State) -> String {
        switch s {
        case .installed: return "Liegt in ~/.local/bin. Es gelten die unter „KI-Agents“ freigegebenen Bereiche."
        case .missing: return "Für Skripte und KI-Agents."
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
