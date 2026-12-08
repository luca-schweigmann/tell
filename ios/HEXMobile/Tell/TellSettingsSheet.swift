import SwiftUI
import UIKit

/// Navigation route inside the `Einstellungen` sheet: Hex's 4 core pages plus Tell's `Geräte-Sync` (`D-017`).
enum TellSettingsDestination: Hashable {
    case page(SettingsPage)
    case deviceSync(showWords: Bool)
    /// 1.0.2: how synced dictations, meetings and words reach coding agents via `tell-mcp`.
    case agents
}

/// Settings sheet opened from the quiet gear icon across `Verlauf`, `Meetings`, and `Wörter`.
/// Contains Hex's 4 settings pages (`Diktat · Tastatur · Datenschutz · Labor`), `Geräte-Sync` (`D-017`),
/// `iOS-Einstellungen`, `Einrichtung wiederholen`, `Neuigkeiten`, and `Lizenzen & Hinweise`.
struct TellSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @Bindable var dictation: DictationController
    @Bindable var companion: TellCompanionStore
    var setupMonitor: KeyboardSetupMonitor
    @Binding var path: [TellSettingsDestination]
    @Binding var dictationOpensAtSpeechModel: Bool
    let onRepeatOnboarding: () -> Void

    @State private var showAcknowledgements = false
    @State private var showFeedback = false
    @State private var copiedDiagnostics = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    SettingsCard {
                        ForEach(Array(SettingsPage.allCases.enumerated()), id: \.element) { index, page in
                            if index > 0 {
                                SettingsDivider(leading: 50)
                            }
                            NavigationLink(value: TellSettingsDestination.page(page)) {
                                SettingsLinkLabel(title: page.title, icon: page.icon)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    SettingsCard {
                        NavigationLink(value: TellSettingsDestination.deviceSync(showWords: false)) {
                            HStack(spacing: 12) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.body)
                                    .foregroundStyle(HexTheme.textMuted)
                                    .frame(width: 24)
                                SettingsRowLabel(
                                    title: "Geräte-Sync",
                                    detail: companion.sync.statusSummary
                                )
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(HexTheme.textMuted)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .frame(minHeight: 54)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        SettingsDivider(leading: 50)

                        NavigationLink(value: TellSettingsDestination.agents) {
                            HStack(spacing: 12) {
                                Image(systemName: "terminal")
                                    .font(.body)
                                    .foregroundStyle(HexTheme.textMuted)
                                    .frame(width: 24)
                                SettingsRowLabel(
                                    title: "Coding-Agents",
                                    detail: "Synchronisiertes über tell-mcp am Desktop"
                                )
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(HexTheme.textMuted)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .frame(minHeight: 54)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings-agents")
                    }

                    SettingsCard {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                openURL(url)
                            }
                        } label: {
                            SettingsLinkLabel(
                                title: String(localized: "iOS-Einstellungen"),
                                icon: "gearshape",
                                trailingIcon: "arrow.up.right"
                            )
                        }
                        .buttonStyle(.plain)

                        SettingsDivider(leading: 50)

                        Button {
                            dismiss()
                            onRepeatOnboarding()
                        } label: {
                            SettingsLinkLabel(
                                title: String(localized: "Einrichtung wiederholen"),
                                icon: "arrow.counterclockwise"
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    SettingsCard {
                        Button { showFeedback = true } label: {
                            SettingsLinkLabel(title: "Problem oder Idee melden", icon: "ladybug")
                        }.buttonStyle(.plain)
                    }

                    SettingsCard {
                        Button {
                            showAcknowledgements = true
                        } label: {
                            SettingsLinkLabel(
                                title: String(localized: "Lizenzen & Hinweise"),
                                icon: "doc.text"
                            )
                        }
                        .buttonStyle(.plain)

                        SettingsDivider(leading: 50)

                        Button {
                            copyDiagnostics()
                        } label: {
                            SettingsLinkLabel(
                                title: copiedDiagnostics
                                    ? String(localized: "Diagnose kopiert")
                                    : String(localized: "Diagnose kopieren"),
                                icon: copiedDiagnostics ? "checkmark.circle.fill" : "stethoscope",
                                trailingIcon: "doc.on.doc"
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings-copy-diagnostics")
                    }
                    buildInfo
                }
                .frame(maxWidth: 500)
                .padding(.horizontal, HexTheme.pageMargin)
                .padding(.top, 12)
                .padding(.bottom, 28)
                .containerRelativeFrame(.horizontal)
            }
            .background(HexTheme.bgDeep.ignoresSafeArea())
            .navigationTitle("Einstellungen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(HexTheme.bgDeep, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Problem oder Idee melden", systemImage: "ladybug") { showFeedback = true }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                        .foregroundStyle(HexTheme.textBase)
                }
            }
            .navigationDestination(for: TellSettingsDestination.self) { destination in
                switch destination {
                case .page(.dictation):
                    DictationSettingsPage(
                        dictation: dictation,
                        opensAtSpeechModel: dictationOpensAtSpeechModel
                    )
                case .page(.keyboard):
                    KeyboardSettingsPage(
                        fullAccessOn: setupMonitor.fullAccessOn,
                        needsAllowPasteSetting: setupMonitor.needsAllowPasteSetting,
                        onDismissAllowPasteSetting: { setupMonitor.dismissAllowPasteSetting() }
                    )
                case .page(.privacy):
                    PrivacySettingsPage()
                case .deviceSync(let showWords):
                    TellDeviceSyncView(companion: companion, initiallyShowsWords: showWords)
                case .agents:
                    TellAgentsInfoView()
                }
            }
        }
        .tint(HexTheme.textBase)
        .sheet(isPresented: $showFeedback) {
            TellFeedbackSheet(diagnostics: diagnostics)
        }
        .sheet(isPresented: $showAcknowledgements) {
            AcknowledgementsView()
        }
        .onChange(of: path) { _, newPath in
            if newPath.isEmpty {
                dictationOpensAtSpeechModel = false
            }
        }
    }

    private var buildInfo: some View {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let keyboard = KeyboardBridge().keyboardBuildInfo
        return Text("Tell \(version) (\(build)) · Tastatur (\(keyboard?.build ?? "?"))")
            .font(.footnote.monospaced())
            .foregroundStyle(keyboard.map { $0.build != build } == true ? Color.orange : HexTheme.textMuted)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("settings-build-info")
    }

    private var diagnostics: TellFeedbackDiagnostics {
        .current(speechReady: dictation.speechModelOnDevice, syncConnected: companion.sync.isConnected)
    }

    private func copyDiagnostics() {
        UIPasteboard.general.string = diagnostics.text
        copiedDiagnostics = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            copiedDiagnostics = false
        }
    }
}
