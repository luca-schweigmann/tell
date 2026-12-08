import SwiftUI

/// Settings › Privacy: what Tell keeps about how you type, all of it on this iPhone, and
/// under Advanced the typing logs you can record to export.
struct PrivacySettingsPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var learnTyping = TypingJournalSettings().isEnabled
    @State private var typingLogs = TypingLogSettings().isEnabled
    @State private var showTypingLogs = false
    @State private var confirmingTypingLogs = SettingsSnapshotFixture.confirmsTypingLogs
    /// Log files are on disk, whether the switch is on or off: they can always be deleted for good.
    @State private var hasTypingLogFiles = false
    @State private var confirmingTypingLogDelete = false
    /// Deleting or listing the logs failed; shown instead of pretending there are none.
    @State private var typingLogError: String?

    var body: some View {
        SettingsPageScaffold(title: "Privacy") {
            HStack(spacing: 7) {
                Image(systemName: "lock.fill")
                    .font(.caption.weight(.medium))
                Text("Everything stays on this iPhone")
                    .font(.subheadline)
            }
            .foregroundStyle(HexTheme.textMuted)
            .padding(.horizontal, 16)
            .padding(.bottom, 2)

            SettingsCard {
                // Not only for the full keyboard: it also learns from dictations the
                // dictation bar inserts. On until turned off (`TypingJournalSettings`).
                SettingsToggleRow(
                    title: String(localized: "Learn how I type"),
                    detail: String(localized: "Learns on this iPhone from your taps and the words you fix in Tell"),
                    isOn: $learnTyping
                )

                if learnTyping {
                    SettingsDivider()
                    TypingInsightsView()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                }
            }

            SettingsSectionHeader(title: "Advanced")

            SettingsCard {
                // Apart from Learn how I type: this keeps everything, to export and train on.
                // Turning it on asks first (App Review 2.5.14); turning it off doesn't.
                SettingsToggleRow(
                    title: String(localized: "Record typing logs"),
                    detail: String(localized: "Keeps 14 days of taps and typed text on this iPhone, to export"),
                    isOn: Binding(
                        get: { typingLogs },
                        set: { on in
                            if on {
                                confirmingTypingLogs = true
                            } else {
                                typingLogs = false
                            }
                        }
                    )
                )
                .alert("Tipp-Protokolle aufzeichnen?", isPresented: $confirmingTypingLogs) {
                    Button("Abbrechen", role: .cancel) {}
                    Button("Einschalten") {
                        typingLogs = true
                    }
                } message: {
                    Text("Die Tell-Tastatur zeichnet jeden Tipp und den Text rund um den Cursor für 14 Tage auf. Protokolle bleiben auf diesem iPhone. Passwort-, Code- und Kartenfelder werden nie aufgezeichnet.")
                }

                if typingLogs {
                    SettingsDivider()
                    Button {
                        showTypingLogs = true
                    } label: {
                        SettingsLinkLabel(title: String(localized: "Tipp-Protokolle"))
                    }
                    .buttonStyle(.plain)
                }

                if hasTypingLogFiles {
                    SettingsDivider()
                    Button(role: .destructive) {
                        confirmingTypingLogDelete = true
                    } label: {
                        HStack {
                            Text("Tipp-Protokolle löschen")
                                .font(.body)
                                .foregroundStyle(HexTheme.danger)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(minHeight: 50)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("typing-logs-delete")
                    .alert("Tipp-Protokolle löschen?", isPresented: $confirmingTypingLogDelete) {
                        Button("Abbrechen", role: .cancel) {}
                        Button("Löschen", role: .destructive) {
                            deleteTypingLogs()
                        }
                    } message: {
                        Text("Alle aufgezeichneten Tipp-Protokolle werden von diesem iPhone gelöscht. Das lässt sich nicht rückgängig machen.")
                    }
                }

                if let typingLogError {
                    SettingsDivider()
                    Text(typingLogError)
                        .font(.footnote)
                        .foregroundStyle(HexTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .accessibilityIdentifier("typing-logs-error")
                }
            }

            SettingsCard {
                Button {
                    SafariSheet.present(HexLinks.privacyPolicy)
                } label: {
                    SettingsLinkLabel(title: String(localized: "Datenschutzerklärung"), trailingIcon: "arrow.up.right")
                }
                .buttonStyle(.plain)
            }

            // The only two requests Tell makes, both started by the user.
            Text("Deine Sprache wird nur auf diesem iPhone zu Text. Ins Netz geht Tell, wenn du ein Parakeet-Sprachmodell von Hugging Face lädst oder den verschlüsselten Geräte-Sync einrichtest.")
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
        }
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: learnTyping)
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: typingLogs)
        .sheet(isPresented: $showTypingLogs, onDismiss: refreshTypingLogFiles) {
            TypingLogsView()
        }
        .onChange(of: learnTyping) { _, enabled in
            TypingJournalSettings().isEnabled = enabled
        }
        .onChange(of: typingLogs) { _, enabled in
            TypingLogSettings().isEnabled = enabled
            refreshTypingLogFiles()
        }
        .onAppear {
            learnTyping = TypingJournalSettings().isEnabled
            typingLogs = TypingLogSettings().isEnabled
            refreshTypingLogFiles()
        }
    }

    private func refreshTypingLogFiles() {
        let state = Self.typingLogState()
        hasTypingLogFiles = state.hasFiles
        typingLogError = state.error
    }

    private func deleteTypingLogs() {
        let error = Self.deleteTypingLogs()
        refreshTypingLogFiles()
        if let error { typingLogError = error }
    }

    static let typingLogsUnreadable = "Tell kann die Tipp-Protokolle gerade nicht lesen. Bitte später noch einmal versuchen."
    static let typingLogsNotDeleted = "Nicht alle Tipp-Protokolle ließen sich löschen. Bitte noch einmal versuchen."

    /// Whether log files exist. A folder that can't be listed is reported, never shown as „no logs“; the delete
    /// action stays then, so it can be retried.
    static func typingLogState(in directory: URL? = TypingLogStore.defaultDirectory) -> (hasFiles: Bool, error: String?) {
        do {
            return (!(try TypingLogStore.listDays(in: directory)).isEmpty, nil)
        } catch {
            return (true, typingLogsUnreadable)
        }
    }

    /// `nil` when every log is gone, otherwise what to tell the person.
    static func deleteTypingLogs(in directory: URL? = TypingLogStore.defaultDirectory) -> String? {
        do {
            try TypingLogStore.deleteAll(in: directory)
            return nil
        } catch {
            return typingLogsNotDeleted
        }
    }
}
