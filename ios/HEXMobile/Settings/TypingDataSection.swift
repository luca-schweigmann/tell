import SwiftUI

/// Erweitert › Tippdaten: what Tell keeps about how you type, all of it on this iPhone, and the
/// typing logs you can record to export.
struct TypingDataSection: View {
    @State private var learnTyping = TypingJournalSettings().isEnabled
    @State private var showsLearned = false
    #if DEBUG
    @State private var typingLogs = TypingLogSettings().isEnabled
    @State private var showTypingLogs = false
    @State private var confirmingTypingLogs = SettingsSnapshotFixture.confirmsTypingLogs
    /// Log files are on disk, whether the switch is on or off: they can always be deleted for good.
    @State private var hasTypingLogFiles = false
    @State private var confirmingTypingLogDelete = false
    /// Deleting or listing the logs failed; shown instead of pretending there are none.
    @State private var typingLogError: String?
    #endif

    var body: some View {
        SettingsSectionHeader(title: "Tippdaten")

        withTypingLogUI(
            SettingsCard {
                // On until turned off (`TypingJournalSettings`); also learns from dictations.
                SettingsToggleRow(
                    title: String(localized: "Learn how I type"),
                    detail: "Bleibt auf diesem iPhone",
                    isOn: $learnTyping
                )

                // Stays reachable with learning off: what was learned before can always be seen and deleted.
                SettingsDivider()
                Button {
                    showsLearned = true
                } label: {
                    SettingsLinkLabel(title: "Gelerntes ansehen")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("typing-learned-open")
            }
        )
        .navigationDestination(isPresented: $showsLearned) {
            SettingsPageScaffold(title: "Gelerntes") {
                SettingsCard {
                    TypingInsightsView()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
            }
        }
        .onChange(of: learnTyping) { _, enabled in
            TypingJournalSettings().isEnabled = enabled
        }
        .onAppear {
            learnTyping = TypingJournalSettings().isEnabled
            #if DEBUG
            typingLogs = TypingLogSettings().isEnabled
            refreshTypingLogFiles()
            #endif
        }

        #if DEBUG
        // Last on the page: only for whoever reports a typing problem.
        SettingsSectionHeader(title: "Troubleshooting")

        SettingsCard {
            // Apart from Learn how I type: this keeps everything, to export and train on.
            // Turning it on asks first (App Review 2.5.14); turning it off doesn't.
            SettingsToggleRow(
                title: String(localized: "Record typing logs"),
                detail: "14 Tage, nur auf diesem iPhone",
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
                SettingsDeleteRow(title: "Tipp-Protokolle löschen") {
                    confirmingTypingLogDelete = true
                }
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

        Text("Only needed when you report a typing problem.")
            .font(.footnote)
            .foregroundStyle(HexTheme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
        #endif
    }

    private func withTypingLogUI<Content: View>(_ content: Content) -> some View {
        #if DEBUG
        return content
            .sheet(isPresented: $showTypingLogs, onDismiss: refreshTypingLogFiles) {
                TypingLogsView()
            }
            .onChange(of: typingLogs) { _, enabled in
                TypingLogSettings().isEnabled = enabled
                refreshTypingLogFiles()
            }
        #else
        return content
        #endif
    }

    #if DEBUG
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
    #endif
}
