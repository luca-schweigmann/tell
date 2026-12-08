import SwiftUI
import UIKit

/// What the iPhone hands to coding agents: nothing directly. Synced words, snippets and standard
/// meetings (with their notes) land in Tell on Mac, Windows or Linux (`SyncSnapshot`; iPhone
/// dictations stay on the iPhone, `documents: []`), where `tell-mcp` (stdio, no port, no
/// token) lets Claude Code, Codex, Cursor & Co. read them. Same server name and JSON shape as
/// the desktop's `MCPClient.setup` (TellCore/TellMCP), so a pasted snippet matches what
/// Tell Desktop’s Datenschutz › Agent & API › Verbinden writes.
enum TellAgentSetup {
    /// The server name every client config uses (`MCPClient.serverName`).
    static let serverName = "tell"
    /// The command on the desktop's PATH (Tell Desktop › Agent & API puts it there).
    static let command = "tell-mcp"

    /// The read-only tools `tell-mcp` offers, in plain German.
    static let tools: [(name: String, detail: String)] = [
        ("tell_search_dictations", "Diktate vom Desktop durchsuchen"),
        ("tell_list_meetings · tell_get_meeting", "Meetings, auch die vom iPhone synchronisierten"),
        ("tell_get_glossary · tell_list_snippets", "Deine Wörter und Snippets, geräteübergreifend"),
        ("tell_list_clips · tell_get_clip", "Clips vom Desktop"),
    ]

    /// One block to paste into a desktop terminal or config: Claude Code, Codex, then the
    /// `mcpServers` JSON Cursor, Antigravity and others read.
    static var snippet: String {
        """
        # Tell → Coding-Agents (auf Mac, Windows oder Linux mit Tell Desktop)
        claude mcp add --scope user \(serverName) -- \(command)
        codex mcp add \(serverName) -- \(command)

        # Cursor, Antigravity & Co. (mcp.json):
        {"mcpServers":{"\(serverName)":{"args":[],"command":"\(command)"}}}
        """
    }
}

/// Settings › Coding-Agents: a quiet explainer with one copy button. Nothing here connects
/// anything or opens a port; the iPhone only syncs end-to-end encrypted to the paired desktop.
struct TellAgentsInfoView: View {
    @State private var copied = false

    var body: some View {
        SettingsPageScaffold(title: "Coding-Agents") {
            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label {
                        Text("Deine Meetings, Wörter und Diktate für Claude Code, Codex & Co.")
                            .font(.body.weight(.medium))
                            .foregroundStyle(HexTheme.textBase)
                    } icon: {
                        Image(systemName: "terminal")
                            .foregroundStyle(HexTheme.textMuted)
                    }
                    Text("Das iPhone spricht nie direkt mit einem Agent. Über Geräte-Sync landen deine Wörter, Snippets und Standard-Meetings Ende-zu-Ende-verschlüsselt in Tell auf Mac, Windows oder Linux. Dort liest `tell-mcp` sie lokal aus, zusammen mit den Diktaten vom Desktop, ohne Port und ohne Token. Diktate vom iPhone und lokale Meetings (POINT, Kunde) bleiben auf dem iPhone.")
                        .font(.subheadline)
                        .foregroundStyle(HexTheme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
            }

            SettingsSectionHeader(title: "So geht's")

            SettingsCard {
                VStack(alignment: .leading, spacing: 12) {
                    step(1, "iPhone und Desktop unter Geräte-Sync koppeln (QR-Code).")
                    step(2, "Auf dem Desktop: Tell › Einstellungen › Datenschutz › Agent & API › Verbinden. Oder das Snippet unten einfügen.")
                    step(3, "Im Agent fragen, z. B. „Was hab ich gestern zum Release diktiert?“")
                }
                .padding(16)
            }

            SettingsSectionHeader(title: "Setup-Snippet für den Desktop")

            SettingsCard {
                VStack(alignment: .leading, spacing: 12) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(verbatim: TellAgentSetup.snippet)
                            .font(.caption.monospaced())
                            .foregroundStyle(HexTheme.textBase)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true)
                    }
                    Button {
                        UIPasteboard.general.string = TellAgentSetup.snippet
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(HexMotion.reducedFade) { copied = true }
                    } label: {
                        Label(copied ? "Kopiert" : "Snippet kopieren",
                              systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc")
                            .font(.body.weight(.medium))
                            .foregroundStyle(HexTheme.textBase)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(TellTheme.surfaceMuted, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("agents-copy-snippet")
                }
                .padding(16)
            }

            SettingsSectionHeader(title: "Was Agents lesen können")

            SettingsCard {
                ForEach(Array(TellAgentSetup.tools.enumerated()), id: \.offset) { index, tool in
                    if index > 0 { SettingsDivider() }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tool.detail)
                            .font(.body)
                            .foregroundStyle(HexTheme.textBase)
                        Text(verbatim: tool.name)
                            .font(.caption.monospaced())
                            .foregroundStyle(HexTheme.textMuted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
            }

            Text("Nur lesend. Agents ändern nichts an deinen Diktaten oder Meetings.")
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
                .padding(.horizontal, 4)
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            withAnimation(HexMotion.reducedFade) { copied = false }
        }
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: "\(number)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(HexTheme.textContrast)
                .frame(width: 22, height: 22)
                .background(HexTheme.bgContrast, in: Circle())
            Text(text)
                .font(.subheadline)
                .foregroundStyle(HexTheme.textBase)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
