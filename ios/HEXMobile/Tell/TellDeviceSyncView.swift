import SwiftUI
import TellShared
import UIKit

/// `Geräte-Sync` (`D-017`, no iCloud): End-to-end encrypted sync over Tell Relay & Bonjour Wi-Fi.
/// Supports new 12-word BIP39 vault creation, pairing (12 words, `tell-sync://v1/…` URI, or QR scan),
/// Relay URL configuration, Bonjour toggle, showing/copying/rotating the SyncKey, and immediate sync.
struct TellDeviceSyncView: View {
    @Bindable var companion: TellCompanionStore
    var initiallyShowsWords = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
    /// The pairing QR shows only after „Gerät hinzufügen“, never on its own.
    @State private var showsPairingCode = false

    private var sync: TellSyncController { companion.sync }
    /// „Alles nur auf diesem iPhone“ or Incognito: `TellSyncStore` moves nothing while either is on.
    private var isLocked: Bool { companion.agents.settings.locked }

    var body: some View {
        SettingsPageScaffold(title: "Devices") {

            if sync.isConnected {
                statusCard
                if isLocked {
                    // „Jetzt synchronisieren“ would otherwise do nothing without a word.
                    feedbackRow(String(localized: "Sync is paused: everything stays on this iPhone."), isError: false, icon: "lock.fill")
                        .accessibilityIdentifier("sync-paused-notice")
                }
                SettingsCard {
                    SettingsToggleRow(
                        title: String(localized: "Sync dictation profiles"),
                        detail: String(localized: "Your Mac’s profiles appear in History and in the keyboard."),
                        isOn: Binding(
                            get: { sync.syncProfiles },
                            set: { enabled in
                                sync.setProfileSync(enabled)
                                if enabled { sync.scheduleDebouncedSync(companion: companion, delay: 0) }
                            }
                        )
                    )
                    .disabled(isLocked)
                    .accessibilityIdentifier("sync-profiles-toggle")
                }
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

            AgentSettingsCard(agents: companion.agents, isPaired: sync.isConnected)

            // „Ende-zu-Ende verschlüsselt“ appears once: in the status card when connected, here otherwise.
            Text(sync.isConnected
                ? "Your dictionary, snippets and standard meetings stay the same on every paired device."
                : "Pair your Mac and your dictionary, snippets and standard meetings stay the same on both. End-to-end encrypted.")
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
            pairingDialog?.title ?? String(localized: "Pair?"),
            isPresented: Binding(
                get: { sync.pendingPairing != nil && !showQRScanner },
                set: { if !$0 { sync.cancelPairing() } }
            ),
            presenting: sync.pendingPairing
        ) { pending in
            // `pending` is exactly the request this dialog shows; a newer link or scan is never applied by it.
            let shown = dialog(for: pending)
            if let confirm = shown.confirmTitle {
                Button("Cancel", role: .cancel) { sync.cancelPairing() }
                Button(confirm, role: shown.isDestructive ? .destructive : nil) { sync.confirmPairing(expected: pending) }
            } else {
                Button("OK", role: .cancel) { sync.cancelPairing() }
            }
        } message: { pending in
            Text(dialog(for: pending).message)
        }
        .alert("Change sync key?", isPresented: $showRotateConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Change key", role: .destructive) {
                Task { await sync.rotateKey() }
            }
        } message: {
            Text("Creates 12 new sync words in a new vault and clears the old relay vault. Other devices must be paired again afterwards.")
        }
        .alert("Delete from Tell Relay?", isPresented: $showRelayDeleteConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Delete from relay", role: .destructive) {
                Task { await sync.deleteFromRelay() }
            }
        } message: {
            Text("Deletes all encrypted data of this vault from Tell Relay and turns relay off on this iPhone. Everything stays on this iPhone. Other paired devices (e.g. your Mac) can upload again as long as relay stays on there.")
        }
        .alert("Disconnect this iPhone?", isPresented: $showDisconnectConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive) {
                sync.disconnect()
                showWords = false
            }
        } message: {
            Text("Your dictionary, snippets, history and all meetings stay locally on this iPhone.")
        }
    }

    private var statusCard: some View {
        SettingsCard {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: hasSynced ? "checkmark.circle.fill" : "iphone")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(hasSynced ? HexTheme.success : HexTheme.textMuted)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(hasSynced ? "Synced" : "Set up on this iPhone")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                        .accessibilityIdentifier("sync-status-title")
                    HStack(spacing: 6) {
                        Text("End-to-end encrypted")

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
                    Text("Last synced")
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
                    Text("Connect to your Mac")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                    Text("On your Mac, open Settings › General › Handoff & Continuity and scan the QR code.")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button { showQRScanner = true } label: {
                    Label("Pair with Mac", systemImage: "qrcode.viewfinder")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(HexTheme.textContrast)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(HexTheme.bgContrast, in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button { sync.setupNewVault() } label: {
                    Text("Start here, pair other devices later")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(HexTheme.textBase)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(HexTheme.surfaceMuted, in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(16)
        }
    }

    private var manualPairingCard: some View {
        SettingsCard {
            Button {
                withAnimation(HexMotion.trayAnimation(reduceMotion: reduceMotion)) {
                    showManualPairing.toggle()
                }
            } label: {
                HStack(spacing: 12) {
                    SettingsRowLabel(
                        title: String(localized: "Enter 12 words or a link instead"),
                        detail: String(localized: "If no camera is available")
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
                    TextField("12 sync words or link", text: $pairingInput, axis: .vertical)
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
                        Text("Pair")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(HexTheme.textContrast)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(HexTheme.bgContrast, in: Capsule())
                            .contentShape(Rectangle())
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
                        title: sync.isSyncing ? String(localized: "Syncing…") : String(localized: "Sync now"),
                        detail: String(localized: "Dictionary, snippets and standard meetings")
                    )
                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sync.isSyncing || isLocked)
            .opacity(isLocked ? 0.45 : 1)
        }
    }

    private var hasSynced: Bool {
        if case .synced = sync.syncState { return true }
        return false
    }

    private var pairAnotherCard: some View {
        SettingsCard {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pair another device")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                    // Two literal keys, so both resolve in the String Catalog (a ternary would yield an
                    // unlocalized `String`, which showed English under „Weiteres Gerät koppeln“ in Build 39).
                    Group {
                        if showsPairingCode {
                            Text("Scan this QR code on your other device or copy the link.")
                                .transition(TellPairingCardLayout.swap)
                        } else {
                            Text("Your Mac or another device gets the same dictionary, snippets and standard meetings.")
                                .transition(TellPairingCardLayout.swap)
                        }
                    }
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !showsPairingCode {
                    Button {
                        withAnimation(HexMotion.trayAnimation(reduceMotion: reduceMotion)) {
                            showsPairingCode = true
                        }
                    } label: {
                        Label("Add device", systemImage: "plus")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(HexTheme.textBase)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(HexTheme.surfaceMuted, in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("sync-add-device")
                    .transition(TellPairingCardLayout.swap)
                } else if let uri = sync.pairingURI {
                    VStack(spacing: 14) {
                        TellQRCodeView(payload: uri, size: TellPairingCardLayout.qrSize)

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
                                copiedLink ? String(localized: "Link copied") : String(localized: "Copy pairing link"),
                                systemImage: copiedLink ? "checkmark" : "link"
                            )
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(copiedLink ? HexTheme.success : HexTheme.textBase)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(HexTheme.surfaceMuted, in: Capsule())
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("sync-copy-pairing-link")
                    }
                    // Unfolds from under the text: the code grows into the card, never over „Erweitert“.
                    .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .top)),
                                            removal: .identity))
                }
            }
            .padding(.horizontal, TellPairingCardLayout.inset)
            .padding(.top, TellPairingCardLayout.inset)
            .padding(.bottom, TellPairingCardLayout.bottomInset)
        }
        // The card grows with the code; whatever is still on its way in stays inside it.
        .clipShape(RoundedRectangle(cornerRadius: HexTheme.cardRadius, style: .continuous))
    }

    @ViewBuilder
    private var advancedSection: some View {
        SettingsCard {
            Button {
                withAnimation(HexMotion.trayAnimation(reduceMotion: reduceMotion)) {
                    advanced.toggle()
                }
            } label: {
                HStack(spacing: 12) {
                    SettingsRowLabel(
                        title: String(localized: "Advanced"),
                        detail: String(localized: "Recovery words and connection")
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
                    withAnimation(HexMotion.trayAnimation(reduceMotion: reduceMotion)) {
                        showWords.toggle()
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsRowLabel(
                            title: String(localized: "Recovery words"),
                            detail: String(localized: "12 words for manual pairing")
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
                            .foregroundStyle(HexTheme.textMuted)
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
                    Label(copiedWords ? String(localized: "Copied") : String(localized: "Copy 12 words"), systemImage: copiedWords ? "checkmark" : "doc.on.doc")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(copiedWords ? HexTheme.success : HexTheme.textBase)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(HexTheme.surfaceMuted, in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)


            }
        }
        .padding(16)
    }

    private var transportCard: some View {
        SettingsCard {
            SettingsToggleRow(
                title: String(localized: "Tell Relay"),
                detail: String(localized: "Encrypted sync over the internet"),
                isOn: Binding(
                    get: { sync.relayEnabled },
                    set: { sync.relayEnabled = $0 }
                )
            )

            if sync.relayEnabled {
                SettingsDivider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Relay URL")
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
                title: String(localized: "Directly over Wi-Fi"),
                detail: String(localized: "Syncs devices on the same Wi-Fi network."),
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

    static let ownMacWarning = String(localized: "Only pair when the link or QR code comes from your own Mac.")

    /// `activeRelayHost` is the relay this iPhone syncs over now, `nil` while the relay is off.
    static func pairingDialog(
        for pending: TellSyncController.PendingPairing,
        currentVault: String?,
        activeRelayHost: String?
    ) -> PairingDialog {
        // The relay line only when a relay is in use or the link sets one; a new host is named as such.
        let relayLine: String? = if pending.changesRelay, let host = pending.relayHost {
            String(format: String(localized: "New relay server: %@."), host)
        } else if let activeRelayHost {
            String(format: String(localized: "Relay: %@."), activeRelayHost)
        } else {
            nil
        }
        func message(_ parts: String?...) -> String { parts.compactMap { $0 }.joined(separator: " ") }

        if pending.isSameVault {
            guard pending.changesRelay else {
                return PairingDialog(
                    title: String(localized: "Already paired"),
                    message: message(
                        String(
                            format: String(localized: "This iPhone already syncs with vault %@. Nothing changes."),
                            pending.vaultPrefix
                        ),
                        relayLine
                    ),
                    confirmTitle: nil,
                    isDestructive: false
                )
            }
            return PairingDialog(
                title: String(localized: "Use a new relay server?"),
                message: message(
                    String(
                        format: String(localized: "This iPhone already syncs with vault %@."),
                        pending.vaultPrefix
                    ),
                    relayLine,
                    ownMacWarning
                ),
                confirmTitle: String(localized: "Use relay"),
                isDestructive: false
            )
        }
        if pending.alreadyConnected {
            let current = currentVault.map { String(format: String(localized: " (vault %@)"), $0) } ?? ""
            return PairingDialog(
                title: String(localized: "Replace existing sync?"),
                message: message(
                    String(
                        format: String(
                            localized: "The previous sync key%@ is replaced. This iPhone's dictionary, snippets and standard meetings will sync with the new vault %@ from now on."
                        ),
                        current,
                        pending.vaultPrefix
                    ),
                    relayLine,
                    ownMacWarning
                ),
                confirmTitle: String(localized: "Replace existing sync"),
                isDestructive: true
            )
        }
        return PairingDialog(
            title: String(localized: "Pair with this vault?"),
            message: message(
                String(format: String(localized: "Vault %@."), pending.vaultPrefix),
                relayLine,
                ownMacWarning
            ),
            confirmTitle: String(localized: "Pair"),
            isDestructive: false
        )
    }

    private var securityCard: some View {
        SettingsCard {
            if sync.hasUnwipedOldVault {
                Button {
                    Task { await sync.retryOldVaultWipe() }
                } label: {
                    SettingsLinkLabel(title: String(localized: "Clear old vault on relay"), icon: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .disabled(sync.isSyncing)

                SettingsDivider(leading: 50)
            }

            Button {
                showRotateConfirm = true
            } label: {
                SettingsLinkLabel(title: String(localized: "Change sync key"), icon: "arrow.triangle.2.circlepath.circle")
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
                        Text("Delete from relay")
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
                    Text("Disconnect this iPhone")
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

    private func feedbackRow(_ text: String, isError: Bool, icon: String? = nil) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon ?? (isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                .font(.subheadline)
                .foregroundStyle(isError ? HexTheme.danger : icon == nil ? HexTheme.success : HexTheme.textMuted)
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

/// „Weiteres Gerät koppeln“ with its QR code: „Kopplungs-Link kopieren“ keeps clear air under it
/// (Build 42 sat it on the card's lower edge), the code stays inside the card as it opens.
@MainActor enum TellPairingCardLayout {
    static let qrSize: CGFloat = 176
    static let inset: CGFloat = 16
    static let bottomInset: CGFloat = 20
    /// „Gerät hinzufügen“ and the old subtitle leave at once, so they never show through the QR
    /// code and the new subtitle while those fade in.
    static let swap: AnyTransition = .asymmetric(insertion: .opacity, removal: .identity)
}

/// Privacy switches, shared dictations and the optional agent webhook, in the Tell V2 cards.
struct AgentSettingsCard: View {
    let agents: MobileAgents
    /// Shared dictations travel over TellSync: without a paired device the switch has nothing to do.
    var isPaired = true
    @State private var url = ""
    @State private var privateNetwork = false
    @State private var showsWebhook = false
    @State private var showSecret = false
    @State private var copiedSecret = false
    @State private var confirmsNewKey = false
    @State private var confirmsRemoval = false
    @State private var isTesting = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var locked: Bool { agents.settings.locked }
    private var trimmedURL: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func toggle(_ key: WritableKeyPath<MobileSharing, Bool>) -> Binding<Bool> {
        Binding(get: { agents.settings[keyPath: key] }, set: { value in
            agents.update { $0[keyPath: key] = value }
            agents.resume()
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsSectionHeader(title: "Privacy")
            SettingsCard {
                SettingsToggleRow(
                    title: String(localized: "Everything only on this iPhone"),
                    detail: String(localized: "No sync, no shared dictations, no webhook."),
                    isOn: toggle(\.deviceOnly)
                )
                .accessibilityIdentifier("agents-device-only")
                SettingsDivider()
                SettingsToggleRow(
                    title: String(localized: "Incognito"),
                    detail: String(localized: "Sync and the webhook pause while it’s on."),
                    isOn: toggle(\.incognito)
                )
                .accessibilityIdentifier("agents-incognito")
            }

            SettingsSectionHeader(title: "Agents")
            SettingsCard {
                SettingsToggleRow(
                    title: String(localized: "Share dictations with your Mac"),
                    detail: isPaired
                        ? String(localized: "New app dictations as text, end-to-end encrypted. No audio, keyboard dictations or password fields.")
                        : String(localized: "Pair your Mac above first."),
                    isOn: toggle(\.syncDictations)
                )
                .disabled(locked || !isPaired)
                .accessibilityIdentifier("agents-share-dictations")
                SettingsDivider()
                webhookHeader
                if showsWebhook {
                    SettingsDivider()
                    webhook
                }
            }
            .disabled(locked)
            .opacity(locked ? 0.55 : 1)
            .clipShape(RoundedRectangle(cornerRadius: HexTheme.cardRadius, style: .continuous))

            if locked {
                Label("Paused while “Everything only on this iPhone” or Incognito is on.", systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .accessibilityIdentifier("agents-locked-notice")
            }
        }
        .onAppear {
            url = agents.settings.endpoint?.url ?? ""
            privateNetwork = agents.settings.privateNetwork
            showsWebhook = agents.settings.endpoint != nil
        }
        .onDisappear { agents.status = nil }
        .onChange(of: phase) { if phase != .active { showSecret = false } }
        .onChange(of: agents.settings.locked) { if agents.settings.locked { showSecret = false } }
        .sensoryFeedback(.success, trigger: copiedSecret) { _, copied in copied }
        .alert("Create a new key?", isPresented: $confirmsNewKey) {
            Button("Cancel", role: .cancel) {}
            Button("New key", role: .destructive) { save() }
        } message: {
            Text("The current key stops working right away. Enter the new key where the webhook arrives.")
        }
        .alert("Remove webhook?", isPresented: $confirmsRemoval) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { remove() }
        } message: {
            Text("Tell stops sending to this address and deletes its key from this iPhone.")
        }
    }

    private var webhookHeader: some View {
        Button {
            withAnimation(HexMotion.trayAnimation(reduceMotion: reduceMotion)) { showsWebhook.toggle() }
        } label: {
            HStack(spacing: 12) {
                SettingsRowLabel(
                    title: String(localized: "Agent webhook"),
                    detail: webhookSummary
                )
                Spacer(minLength: 8)
                Image(systemName: showsWebhook ? "chevron.up" : "chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(HexTheme.textMuted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("agents-webhook")
    }

    private var webhookSummary: String {
        guard let endpoint = agents.settings.endpoint else { return String(localized: "Optional, for your own agents") }
        let host = URL(string: endpoint.url)?.host() ?? endpoint.url
        return agents.settings.push ? String(localized: "On · \(host)") : String(localized: "Off · \(host)")
    }

    private var webhook: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sends new app dictations and standard meetings with transcript to your HTTPS address. Local, POINT and client meetings stay on this iPhone.")
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
                .fixedSize(horizontal: false, vertical: true)

            TextField("https://…" as String, text: $url)
                .font(.callout.monospaced())
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit { if canSave { requestSave() } }
                .foregroundStyle(HexTheme.textBase)
                .padding(12)
                .frame(minHeight: 44)
                .background(HexTheme.layer01, in: RoundedRectangle(cornerRadius: HexTheme.controlRadius, style: .continuous))
                .accessibilityLabel("Webhook address")
                .accessibilityIdentifier("agents-webhook-url")

            if trimmedURL.lowercased().hasPrefix("http://") {
                Label("Only HTTPS addresses are allowed.", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle(isOn: $privateNetwork) {
                SettingsRowLabel(
                    title: String(localized: "Allow private network or tailnet"),
                    detail: String(localized: "Only for addresses you run yourself.")
                )
            }
            .tint(HexTheme.success)
            .frame(minHeight: 44)

            capsule(saveTitle, prominent: agents.settings.endpoint == nil) { requestSave() }
                .disabled(!canSave)
                .opacity(canSave ? 1 : 0.45)
                .accessibilityIdentifier("agents-webhook-save")

            if let endpoint = agents.settings.endpoint {
                SettingsDivider(leading: 0)
                endpointControls(endpoint)
            }

            if let status = agents.status {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textBase)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("agents-webhook-status")
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private func endpointControls(_ endpoint: WebhookEndpoint) -> some View {
        Toggle(isOn: toggle(\.push)) {
            SettingsRowLabel(title: String(localized: "Send to this address"))
        }
        .tint(HexTheme.success)
        .frame(minHeight: 44)
        .accessibilityIdentifier("agents-webhook-send")

        if showSecret, phase == .active, !locked, let data = agents.secrets.secret(for: endpoint.secretRef) {
            let secret = String(decoding: data, as: UTF8.self)
            VStack(alignment: .leading, spacing: 8) {
                Text("Signing key for the X-Tell-Signature-256 header")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                Text(secret)
                    .font(.caption.monospaced())
                    .foregroundStyle(HexTheme.textBase)
                    .textSelection(.enabled)
                    .privacySensitive()
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(HexTheme.layer01, in: RoundedRectangle(cornerRadius: HexTheme.controlRadius, style: .continuous))
                HStack(spacing: 10) {
                    capsule(String(localized: "Hide key"), prominent: false) { showSecret = false }
                    Button {
                        UIPasteboard.general.setItems(
                            [[UIPasteboard.typeAutomatic: secret]],
                            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                        )
                        copiedSecret = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedSecret = false }
                    } label: {
                        Label(copiedSecret ? String(localized: "Copied") : String(localized: "Copy key"),
                              systemImage: copiedSecret ? "checkmark" : "doc.on.doc")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(copiedSecret ? HexTheme.success : HexTheme.textBase)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(HexTheme.surfaceMuted, in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("agents-webhook-copy-key")
                }
                Text("Copied keys clear from the clipboard after 2 minutes.")
                    .font(.caption)
                    .foregroundStyle(HexTheme.textMuted)
            }
        } else {
            capsule(String(localized: "Show key"), prominent: false) {
                // A locked keychain gives no key: say so instead of a button that does nothing.
                if agents.secrets.secret(for: endpoint.secretRef) == nil {
                    agents.status = String(localized: "The keychain is locked. Unlock your iPhone and try again.")
                } else {
                    showSecret = true
                }
            }
                .accessibilityIdentifier("agents-webhook-show-key")
        }

        VStack(alignment: .leading, spacing: 6) {
            Button {
                isTesting = true
                Task {
                    let result = await agents.dispatcher.sendTestEvent(to: endpoint.id)
                    agents.status = MobileAgents.testMessage(ok: result.ok, httpCode: result.httpCode, error: result.error)
                    isTesting = false
                }
            } label: {
                HStack(spacing: 8) {
                    if isTesting { ProgressView().controlSize(.small) }
                    Text(isTesting ? String(localized: "Sending test…") : String(localized: "Send test"))
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HexTheme.textBase)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(HexTheme.surfaceMuted, in: Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!agents.settings.push || isTesting)
            .opacity(agents.settings.push ? 1 : 0.45)
            .accessibilityIdentifier("agents-webhook-test")
            if !agents.settings.push {
                Text("Turn on sending to test the address.")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
            }
        }

        if let last = agents.last, last.endpointID == endpoint.id {
            Text(Self.deliveryLine(last))
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
                .accessibilityIdentifier("agents-webhook-last")
        }

        Button(role: .destructive) {
            confirmsRemoval = true
        } label: {
            Text("Remove webhook")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HexTheme.danger)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(HexTheme.dangerSurface, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("agents-webhook-remove")
    }

    /// The last delivery, as a person reads it: what happened, and when.
    static func deliveryLine(_ entry: WebhookOutbox.Entry) -> String {
        let when = Date(timeIntervalSince1970: entry.updatedAt).formatted(.relative(presentation: .named))
        switch entry.status {
        case .delivered: return String(localized: "Last event delivered \(when).")
        case .pending: return String(localized: "Last event waiting to be sent again (\(when)).")
        case .dead: return String(localized: "Last event stopped after several failed attempts (\(when)).")
        case .cancelled: return String(localized: "Last event held back for privacy (\(when)).")
        }
    }

    private var canSave: Bool { !trimmedURL.isEmpty }

    private var saveTitle: String {
        guard let endpoint = agents.settings.endpoint else { return String(localized: "Save and create key") }
        return trimmedURL == endpoint.url && privateNetwork == agents.settings.privateNetwork
            ? String(localized: "Create new key…")
            : String(localized: "Save new address…")
    }

    /// A first address saves at once; changing one replaces the key, so that asks first.
    private func requestSave() {
        if agents.settings.endpoint == nil { save() } else { confirmsNewKey = true }
    }

    private func save() {
        url = trimmedURL
        showSecret = agents.configure(url: trimmedURL, privateNetwork: privateNetwork)
        if showSecret { showsWebhook = true }
    }

    private func remove() {
        showSecret = false
        agents.removeTarget()
        if agents.settings.endpoint == nil {
            url = ""
            privateNetwork = false
        }
    }

    private func capsule(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(prominent ? HexTheme.textContrast : HexTheme.textBase)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(prominent ? HexTheme.bgContrast : HexTheme.surfaceMuted, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
