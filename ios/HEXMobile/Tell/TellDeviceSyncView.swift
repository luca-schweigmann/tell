import SwiftUI
import UIKit

/// `Geräte-Sync` (`D-017`, no iCloud): End-to-end encrypted sync over Tell Relay & Bonjour Wi-Fi.
/// Supports new 12-word BIP39 vault creation, pairing (12 words, `tell-sync://v1/…` URI, or QR scan),
/// Relay URL configuration, Bonjour toggle, showing/copying/rotating the SyncKey, and immediate sync.
struct TellDeviceSyncView: View {
    @Bindable var companion: TellCompanionStore
    var initiallyShowsWords = false

    @State private var pairingInput = ""
    @State private var showManualPairing = false
    @State private var advanced = false
    @State private var showWords = false
    @State private var showQRScanner = false
    @State private var showRotateConfirm = false
    @State private var showDisconnectConfirm = false
    @State private var showRelayDeleteConfirm = false
    @State private var copiedWords = false
    @State private var copiedLink = false

    private var sync: TellSyncController { companion.sync }

    var body: some View {
        SettingsPageScaffold(title: "Geräte-Sync") {

            if sync.isConnected {
                statusCard
                connectedActionsCard
                pairAnotherCard
                if let message = sync.statusMessage {
                    feedbackRow(message, isError: false)
                }
                if let error = sync.errorMessage {
                    feedbackRow(error, isError: true)
                }
                advancedSection
            } else {
                setupCard
                manualPairingCard
                if let message = sync.statusMessage {
                    feedbackRow(message, isError: false)
                }
                if let error = sync.errorMessage {
                    feedbackRow(error, isError: true)
                }
            }

            // 1.0.2: the quiet way from sync to `tell-mcp` on the desktop.
            SettingsCard {
                NavigationLink(value: TellSettingsDestination.agents) {
                    SettingsLinkLabel(title: String(localized: "Mit Coding-Agents nutzen (tell-mcp)"), icon: "terminal")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sync-agents-link")
            }

            Text("Gekoppelte Geräte gleichen dein Wörterbuch, deine Snippets und Standard-Meetings verschlüsselt ab.")
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.top, 2)
                .padding(.bottom, 20)
        }
        .onAppear {
            if initiallyShowsWords {
                advanced = true
                showWords = true
            }
        }
        .sheet(isPresented: $showQRScanner) {
            // A scan only shows what it would pair with; the alert below asks first.
            TellQRScannerSheet { scanned in
                if sync.preparePairing(from: scanned) {
                    pairingInput = ""
                }
            }
        }
        .alert(
            pairingDialog?.title ?? "Koppeln?",
            isPresented: Binding(
                get: { sync.pendingPairing != nil && !showQRScanner },
                set: { if !$0 { sync.cancelPairing() } }
            ),
            presenting: sync.pendingPairing
        ) { pending in
            // `pending` is exactly the request this dialog shows; a newer link or scan is never applied by it.
            let shown = dialog(for: pending)
            if let confirm = shown.confirmTitle {
                Button("Abbrechen", role: .cancel) { sync.cancelPairing() }
                Button(confirm, role: shown.isDestructive ? .destructive : nil) { sync.confirmPairing(expected: pending) }
            } else {
                Button("OK", role: .cancel) { sync.cancelPairing() }
            }
        } message: { pending in
            Text(dialog(for: pending).message)
        }
        .alert("Sync-Schlüssel wechseln?", isPresented: $showRotateConfirm) {
            Button("Abbrechen", role: .cancel) {}
            Button("Schlüssel wechseln", role: .destructive) {
                Task { await sync.rotateKey() }
            }
        } message: {
            Text("Erzeugt 12 neue Sync-Wörter in einem neuen Tresor und leert den alten Relay-Tresor. Andere Geräte müssen danach neu gekoppelt werden.")
        }
        .alert("Vom Tell Relay löschen?", isPresented: $showRelayDeleteConfirm) {
            Button("Abbrechen", role: .cancel) {}
            Button("Vom Relay löschen", role: .destructive) {
                Task { await sync.deleteFromRelay() }
            }
        } message: {
            Text("Löscht alle verschlüsselten Daten dieses Tresors vom Tell Relay und schaltet Relay auf diesem iPhone aus. Auf diesem iPhone bleibt alles erhalten. Andere gekoppelte Geräte (z. B. dein Mac) können erneut hochladen, solange Relay dort aktiv bleibt.")
        }
        .alert("Geräte-Sync trennen?", isPresented: $showDisconnectConfirm) {
            Button("Abbrechen", role: .cancel) {}
            Button("Trennen", role: .destructive) {
                sync.disconnect()
                showWords = false
            }
        } message: {
            Text("Dein Wörterbuch, deine Snippets, dein Verlauf und alle Meetings bleiben lokal auf diesem iPhone erhalten.")
        }
    }

    private var statusCard: some View {
        SettingsCard {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: sync.isConnected ? "checkmark.circle.fill" : "pause.circle")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(sync.isConnected ? HexTheme.success : HexTheme.textMuted)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Geräte-Sync aktiv")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                    HStack(spacing: 6) {
                        Text("Ende-zu-Ende verschlüsselt")

                    }
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                }
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            if let lastSync = sync.lastSyncAt {
                SettingsDivider()
                HStack {
                    Text("Letzter Abgleich")
                        .font(.subheadline)
                        .foregroundStyle(HexTheme.textMuted)
                    Spacer()
                    Text(lastSync, format: .relative(presentation: .named))
                        .font(.subheadline)
                        .foregroundStyle(HexTheme.textBase)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            }
        }
    }

    private var setupCard: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Mit deinem Mac verbinden")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                    Text("Öffne auf dem Mac Einstellungen → Geräte-Sync und scanne den QR-Code.")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button { showQRScanner = true } label: {
                    Label("Mit Mac koppeln", systemImage: "qrcode.viewfinder")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(HexTheme.textContrast)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(HexTheme.bgContrast, in: Capsule())
                }
                .buttonStyle(.plain)

                Button { sync.setupNewVault() } label: {
                    Text("Neuen Sync auf diesem iPhone starten")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(HexTheme.textBase)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(HexTheme.surfaceMuted, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(16)
        }
    }

    private var manualPairingCard: some View {
        SettingsCard {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showManualPairing.toggle()
                }
            } label: {
                HStack(spacing: 12) {
                    SettingsRowLabel(
                        title: "Stattdessen 12 Wörter oder Link eingeben",
                        detail: "Falls keine Kamera verfügbar ist"
                    )
                    Spacer(minLength: 8)
                    Image(systemName: showManualPairing ? "chevron.up" : "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(HexTheme.textMuted)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showManualPairing {
                SettingsDivider()
                VStack(alignment: .leading, spacing: 12) {
                    TextField("12 Sync-Wörter oder Link", text: $pairingInput, axis: .vertical)
                        .font(.callout.monospaced())
                        .lineLimit(2...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(HexTheme.textBase)
                        .padding(12)
                        .background(
                            HexTheme.layer01,
                            in: RoundedRectangle(cornerRadius: HexTheme.controlRadius, style: .continuous)
                        )

                    Button {
                        if sync.preparePairing(from: pairingInput) {
                            pairingInput = ""
                        }
                    } label: {
                        Text("Koppeln")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(HexTheme.textContrast)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(HexTheme.bgContrast, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(pairingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(pairingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
                }
                .padding(16)
            }
        }
    }

    private var connectedActionsCard: some View {
        SettingsCard {
            Button {
                Task { await sync.syncNow(companion: companion) }
            } label: {
                HStack(spacing: 12) {
                    if sync.isSyncing {
                        ProgressView()
                            .frame(width: 24)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.body)
                            .foregroundStyle(HexTheme.textBase)
                            .frame(width: 24)
                    }
                    SettingsRowLabel(
                        title: sync.isSyncing ? "Abgleich läuft…" : "Jetzt abgleichen",
                        detail: "Wörterbuch, Snippets & Standard-Meetings"
                    )
                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sync.isSyncing)

        }
    }

    private var pairAnotherCard: some View {
        SettingsCard {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Weiteres Gerät koppeln")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                    Text("Scanne diesen QR-Code auf deinem anderen Gerät oder kopiere den Link.")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let uri = sync.pairingURI {
                    TellQRCodeView(payload: uri, size: 176)

                    Button {
                        UIPasteboard.general.setItems(
                            [[UIPasteboard.typeAutomatic: uri]],
                            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                        )
                        copiedLink = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            copiedLink = false
                        }
                    } label: {
                        Label(
                            copiedLink ? "Link kopiert" : "Kopplungs-Link kopieren",
                            systemImage: copiedLink ? "checkmark" : "link"
                        )
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(copiedLink ? HexTheme.success : HexTheme.textBase)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(HexTheme.surfaceMuted, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private var advancedSection: some View {
        SettingsCard {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    advanced.toggle()
                }
            } label: {
                HStack(spacing: 12) {
                    SettingsRowLabel(
                        title: "Erweitert",
                        detail: "Wiederherstellungswörter, Relay & Schlüssel"
                    )
                    Spacer(minLength: 8)
                    Image(systemName: advanced ? "chevron.up" : "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(HexTheme.textMuted)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }

        if advanced {
            SettingsCard {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showWords.toggle()
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsRowLabel(
                            title: "Wiederherstellungswörter",
                            detail: "12 Wörter für manuelles Koppeln"
                        )
                        Spacer(minLength: 8)
                        Image(systemName: showWords ? "chevron.up" : "chevron.down")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(HexTheme.textMuted)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(minHeight: 54)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showWords {
                    SettingsDivider()
                    wordsPanel
                }
            }

            transportCard
            securityCard
        }
    }

    private var wordsPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8),
                ],
                spacing: 8
            ) {
                ForEach(Array(sync.words.enumerated()), id: \.offset) { index, word in
                    HStack(spacing: 4) {
                        Text("\(index + 1).")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(HexTheme.textFaint)
                            .frame(width: 18, alignment: .trailing)
                        Text(word)
                            .font(.footnote.monospaced().weight(.medium))
                            .foregroundStyle(HexTheme.textBase)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .background(
                        HexTheme.layer01,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                }
            }

            HStack(spacing: 10) {
                Button {
                    // Local only and gone after 2 minutes: the master key never travels over Universal Clipboard.
                    UIPasteboard.general.setItems(
                        [[UIPasteboard.typeAutomatic: sync.phraseText]],
                        options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                    )
                    copiedWords = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        copiedWords = false
                    }
                } label: {
                    Label(copiedWords ? "Kopiert" : "12 Wörter kopieren", systemImage: copiedWords ? "checkmark" : "doc.on.doc")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(copiedWords ? HexTheme.success : HexTheme.textBase)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(HexTheme.surfaceMuted, in: Capsule())
                }
                .buttonStyle(.plain)


            }
        }
        .padding(16)
    }

    private var transportCard: some View {
        SettingsCard {
            SettingsToggleRow(
                title: "Tell Relay",
                detail: "Zero-Knowledge-Relay für Abgleich unterwegs",
                isOn: Binding(
                    get: { sync.relayEnabled },
                    set: { sync.relayEnabled = $0 }
                )
            )

            if sync.relayEnabled {
                SettingsDivider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Relay-URL")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(HexTheme.textMuted)
                    TextField(
                        TellSyncController.defaultRelayURLString,
                        text: Binding(
                            get: { sync.relayURLString },
                            set: { sync.relayURLString = $0 }
                        )
                    )
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .foregroundStyle(HexTheme.textBase)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        HexTheme.layer01,
                        in: RoundedRectangle(cornerRadius: HexTheme.controlRadius, style: .continuous)
                    )
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }


            SettingsDivider()

            SettingsToggleRow(
                title: "Direkt im WLAN",
                detail: "Gleicht Geräte im selben WLAN ab.",
                isOn: Binding(
                    get: { sync.bonjourEnabled },
                    set: { sync.bonjourEnabled = $0 }
                )
            )
        }
    }

    private var pairingDialog: PairingDialog? {
        sync.pendingPairing.map(dialog(for:))
    }

    private func dialog(for pending: TellSyncController.PendingPairing) -> PairingDialog {
        Self.pairingDialog(
            for: pending,
            currentVault: sync.vaultIDPrefix,
            activeRelayHost: sync.relayEnabled ? sync.validRelayURL?.host : nil
        )
    }

    /// What the pairing confirmation says and offers.
    struct PairingDialog: Equatable {
        let title: String
        let message: String
        /// `nil`: nothing to apply, the dialog only has „OK“.
        let confirmTitle: String?
        let isDestructive: Bool
    }

    static let ownMacWarning = "Kopple nur, wenn Link oder QR-Code von deinem eigenen Mac stammen."

    /// `activeRelayHost` is the relay this iPhone syncs over now, `nil` while the relay is off.
    static func pairingDialog(
        for pending: TellSyncController.PendingPairing,
        currentVault: String?,
        activeRelayHost: String?
    ) -> PairingDialog {
        // The relay line only when a relay is in use or the link sets one; a new host is named as such.
        let relayLine: String? = if pending.changesRelay, let host = pending.relayHost {
            "Neuer Relay-Server: \(host)."
        } else if let activeRelayHost {
            "Relay: \(activeRelayHost)."
        } else {
            nil
        }
        func message(_ parts: String?...) -> String { parts.compactMap { $0 }.joined(separator: " ") }

        if pending.isSameVault {
            guard pending.changesRelay else {
                return PairingDialog(
                    title: "Schon gekoppelt",
                    message: message("Dieses iPhone gleicht schon mit Tresor \(pending.vaultPrefix) ab. Es ändert sich nichts.", relayLine),
                    confirmTitle: nil,
                    isDestructive: false
                )
            }
            return PairingDialog(
                title: "Neuen Relay-Server übernehmen?",
                message: message("Dieses iPhone gleicht schon mit Tresor \(pending.vaultPrefix) ab.", relayLine, ownMacWarning),
                confirmTitle: "Relay übernehmen",
                isDestructive: false
            )
        }
        if pending.alreadyConnected {
            let current = currentVault.map { " (Tresor \($0))" } ?? ""
            return PairingDialog(
                title: "Bestehenden Sync ersetzen?",
                message: message(
                    "Der bisherige Sync-Schlüssel\(current) wird ersetzt. Wörterbuch, Snippets und Standard-Meetings dieses iPhones werden künftig mit dem neuen Tresor \(pending.vaultPrefix) abgeglichen.",
                    relayLine,
                    ownMacWarning
                ),
                confirmTitle: "Bestehenden Sync ersetzen",
                isDestructive: true
            )
        }
        return PairingDialog(
            title: "Mit diesem Tresor koppeln?",
            message: message("Tresor \(pending.vaultPrefix).", relayLine, ownMacWarning),
            confirmTitle: "Koppeln",
            isDestructive: false
        )
    }

    private var securityCard: some View {
        SettingsCard {
            if sync.hasUnwipedOldVault {
                Button {
                    Task { await sync.retryOldVaultWipe() }
                } label: {
                    SettingsLinkLabel(title: "Alten Tresor auf dem Relay leeren", icon: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .disabled(sync.isSyncing)

                SettingsDivider(leading: 50)
            }

            Button {
                showRotateConfirm = true
            } label: {
                SettingsLinkLabel(title: "Sync-Schlüssel wechseln", icon: "arrow.triangle.2.circlepath.circle")
            }
            .buttonStyle(.plain)
            .disabled(sync.isSyncing)

            if sync.validRelayURL != nil {
                SettingsDivider(leading: 50)

                Button(role: .destructive) {
                    showRelayDeleteConfirm = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "trash")
                            .font(.body)
                            .foregroundStyle(HexTheme.danger)
                            .frame(width: 24)
                        Text("Vom Relay löschen")
                            .font(.body)
                            .foregroundStyle(HexTheme.danger)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(minHeight: 54)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(sync.isSyncing || sync.validRelayURL == nil)
                .accessibilityIdentifier("sync-relay-delete")
            }

            SettingsDivider(leading: 50)

            Button(role: .destructive) {
                showDisconnectConfirm = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "link.badge.plus")
                        .font(.body)
                        .foregroundStyle(HexTheme.danger)
                        .frame(width: 24)
                    Text("Geräte-Sync trennen")
                        .font(.body)
                        .foregroundStyle(HexTheme.danger)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sync.isSyncing)
        }
    }

    private func feedbackRow(_ text: String, isError: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(isError ? HexTheme.danger : HexTheme.success)
            Text(text)
                .font(.footnote)
                .foregroundStyle(HexTheme.textBase)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            isError ? HexTheme.dangerSurface : HexTheme.bgBase,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }
}
