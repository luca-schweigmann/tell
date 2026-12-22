import AppKit
import CoreImage
import SwiftUI

/// Geräte-Sync-Sheet (Einstellungen › Datenschutz › Geräte & Verbindungen). Vorbild WhatsApp Web und AirPods:
/// aus = ein Satz und ein Knopf; an = Status und ein QR-Code zum Koppeln. Alles Technische (Wörter, Relay, WLAN,
/// Schlüssel wechseln, Trennen) liegt eingeklappt unter „Erweitert“. Kein iCloud-Wording.
struct DeviceSyncSheet: View {
    @ObservedObject var sync: DeviceSync
    /// Render: feste Statuszeile statt der echten (kein Netz, keine Uhrzeit vom Render-Lauf)
    var statusOverride: String? = nil
    var onClose: () -> Void
    @State private var showAdvanced: Bool
    @State private var showPairing: Bool
    @State private var showWords: Bool
    @State private var showDeviceAdder: Bool

    /// `showAdvanced`, `showPairing`, `showWords`, `showDeviceAdder`: Startzustand (Render), im Alltag alles eingeklappt
    init(sync: DeviceSync, statusOverride: String? = nil, showAdvanced: Bool = false, showPairing: Bool = false,
         showWords: Bool = false, showDeviceAdder: Bool = false, onClose: @escaping () -> Void) {
        self.sync = sync
        self.statusOverride = statusOverride
        self.onClose = onClose
        _showAdvanced = State(initialValue: showAdvanced)
        _showPairing = State(initialValue: showPairing)
        _showWords = State(initialValue: showWords)
        _showDeviceAdder = State(initialValue: showDeviceAdder)
    }

    var body: some View {
        TellSheet(title: DeviceSyncSection.title, width: DS.Sync.sheetWidth, onClose: onClose) {
            DeviceSyncSection(sync: sync, statusOverride: statusOverride, showAdvanced: $showAdvanced, showPairing: $showPairing,
                              showWords: $showWords, showDeviceAdder: $showDeviceAdder)
        }
    }
}

/// Inhalt des Sync-Sheets. Aus: Einführung, „Geräte-Sync aktivieren“, eingeklappt „Mit bestehendem Gerät koppeln“.
/// An: „Auf diesem Mac eingerichtet“, QR-Code erst nach „Gerät hinzufügen“, eingeklappt „Erweitert“.
struct DeviceSyncSection: View {
    @ObservedObject var sync: DeviceSync
    var statusOverride: String? = nil
    @Binding var showAdvanced: Bool
    @Binding var showPairing: Bool
    @Binding var showWords: Bool
    @Binding var showDeviceAdder: Bool
    @State private var words = ""
    @State private var relay = ""
    @State private var problem: String?
    @State private var busy = false
    @State private var copied: CopyTarget?
    @State private var confirm: Confirm?

    static let title = "Geräte-Sync"
    static let intro = "Wörterbuch, Snippets, Diktierprofile und Standard-Meetings Ende-zu-Ende verschlüsselt mit deinem iPhone oder einem zweiten Mac abgleichen. Diktate nur, wenn du es einschaltest. Lokale Meetings bleiben immer auf diesem Mac."
    static let pairingHint = "Öffne Tell auf dem iPhone, tippe auf „Mit Mac koppeln“ und scanne diesen Code."
    /// Ein einzelner lokaler Schlüssel ist eingerichtet, aber noch kein verbundenes Gerät.
    static let statusTitle = "Auf diesem Mac eingerichtet"
    static let addDeviceTitle = "Gerät hinzufügen"
    static let pairingSectionTitle = "Weiteres Gerät koppeln"
    static let dictationTitle = "Diktate zwischen iPhone und Mac abgleichen"
    static let dictationSubtitle = "Nur der Text neuer Diktate, Ende-zu-Ende verschlüsselt. Ob KI-Agents ihn lesen dürfen, stellst du unter „KI-Agents“ ein."

    /// QR-Code und Kopplungsschlüssel erscheinen nur nach bewusstem Klick auf „Gerät hinzufügen“.
    static func showsPairingCode(isEnabled: Bool, requested: Bool) -> Bool { isEnabled && requested }

    enum CopyTarget { case link, words }
    enum Confirm: Identifiable {
        case rotate, disconnect
        var id: Self { self }
    }

    static func message(_ e: DeviceSync.EnableError) -> String {
        switch e {
        case .wrongWordCount(let n): return "Es braucht genau 12 Wörter, hier sind es \(n)."
        case .unknownWord(let w): return "„\(w)“ steht nicht in der Wortliste. Bitte prüfen."
        case .checksum: return "Die Wörter passen nicht zusammen. Reihenfolge und Schreibweise prüfen."
        case .invalidLink: return "Der Kopplungs-Link ist ungültig."
        case .failed(let m): return "Einschalten ging nicht: \(m)"
        }
    }

    private var failed: Bool {
        switch sync.phase {
        case .failed, .rotationFailed: return true
        default: return false
        }
    }

    var body: some View {
        Group {
            if let notice = sync.oldVaultWipeNotice {
                VStack(alignment: .leading, spacing: DS.Sheet.gap) {
                    oldVaultWipeCard(notice)
                    if sync.isEnabled { enabled } else { disabled }
                }
            } else if sync.isEnabled {
                enabled
            } else {
                disabled
            }
        }
        .alert(item: $confirm) { c in
            switch c {
            case .rotate:
                return Alert(title: Text("Schlüssel wechseln?"),
                             message: Text("Tell legt einen neuen Schlüssel an und leert den alten Tresor. Alle anderen Geräte müssen danach neu koppeln."),
                             primaryButton: .destructive(Text("Schlüssel wechseln"), action: rotate),
                             secondaryButton: .cancel(Text("Abbrechen")))
            case .disconnect:
                return Alert(title: Text("Sync auf diesem Mac trennen?"),
                             message: Text("Löscht nur den Sync-Schlüssel auf diesem Mac. Wörterbuch, Snippets und Meetings bleiben."),
                             primaryButton: .destructive(Text("Trennen")) { sync.disable(); showWords = false; showAdvanced = false },
                             secondaryButton: .cancel(Text("Abbrechen")))
            }
        }
    }

    private func oldVaultWipeCard(_ notice: String) -> some View {
        TellCard {
            VStack(alignment: .leading, spacing: DS.Sync.innerGap) {
                Text(notice)
                    .font(DS.Typo.rowSubtitle)
                    .foregroundStyle(DS.warning)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer(minLength: 0)
                    Button(sync.retryingVaultWipes ? "Wird versucht …" : DeviceSync.retryOldVaultWipeTitle) {
                        Task { await sync.retryOldVaultWipes() }
                    }
                    .buttonStyle(TellSecondaryButtonStyle())
                    .fixedSize()
                    .disabled(sync.retryingVaultWipes || sync.phase == .syncing)
                }
            }
            .padding(DS.rowInset)
        }
    }

    // MARK: Aus

    private var disabled: some View {
        VStack(alignment: .leading, spacing: DS.Sheet.gap) {
            TellCard {
                VStack(spacing: DS.Sync.innerGap) {
                    Image(systemName: "laptopcomputer.and.iphone")
                        .font(DS.Sync.heroGlyph)
                        .foregroundStyle(DS.detail)
                        .accessibilityHidden(true)
                    Text(Self.intro)
                        .font(DS.Sync.heroText)
                        .foregroundStyle(DS.detail)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if sync.needsRepairing {
                        Text(sync.statusLine).font(DS.Typo.rowSubtitle).foregroundStyle(DS.warning)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button(busy && !showPairing ? "Wird eingerichtet …" : "Geräte-Sync aktivieren", action: activate)
                        .buttonStyle(TellPrimaryButtonStyle())
                        .fixedSize()
                        .disabled(busy)
                        .padding(.top, DS.Clip.tight)
                    if let problem, !showPairing {
                        Text(problem).font(DS.Typo.rowSubtitle).foregroundStyle(DS.warning)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(DS.Sheet.padding)
            }

            TellCard {
                DisclosureRow(title: "Bereits eingerichtet? Mit bestehendem Gerät koppeln", isExpanded: $showPairing)
                if showPairing {
                    TellDivider()
                    VStack(alignment: .leading, spacing: DS.Sync.innerGap) {
                        Text("Kopplungs-Link oder die 12 Wiederherstellungs-Wörter von deinem anderen Gerät.")
                            .font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                            .fixedSize(horizontal: false, vertical: true)
                        TextField("12 Wörter oder Link", text: $words, prompt: Text("tell-sync://… oder 12 Wörter"))
                            .tellField()
                            .frame(maxWidth: .infinity)
                            .onSubmit(join)
                        HStack(alignment: .firstTextBaseline, spacing: DS.Sync.innerGap) {
                            if let problem {
                                Text(problem).font(DS.Typo.rowSubtitle).foregroundStyle(DS.warning)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: DS.Clip.gap)
                            Button(busy ? "Koppelt …" : "Koppeln", action: join)
                                .buttonStyle(TellSecondaryButtonStyle())
                                .fixedSize()
                                .disabled(words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
                        }
                    }
                    .padding(DS.rowInset)
                    .transition(.opacity)
                }
            }
        }
    }

    // MARK: An

    private var enabled: some View {
        VStack(alignment: .leading, spacing: DS.Sheet.gap) {
            TellCard {
                TellRow(title: Self.statusTitle,
                        subtitle: failed ? (statusOverride ?? sync.statusLine) : "Ende-zu-Ende verschlüsselt",
                        subtitleColor: failed ? DS.warning : DS.detail) {
                    Button(sync.phase == .syncing ? "Gleicht ab …" : "Jetzt abgleichen") { Task { await sync.syncNow() } }
                        .buttonStyle(TellSecondaryButtonStyle())
                        .disabled(sync.phase == .syncing || busy)
                }
                TellDivider()
                Text(statusOverride ?? DeviceSync.lastSyncedText(sync.lastSync))
                    .font(DS.Typo.rowSubtitle)
                    .foregroundStyle(DS.detail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DS.rowInset)
                    .padding(.vertical, DS.Clip.gap)
            }

            TellCard {
                if Self.showsPairingCode(isEnabled: sync.isEnabled, requested: showDeviceAdder) {
                    VStack(alignment: .leading, spacing: DS.Sync.innerGap) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(Self.pairingSectionTitle).font(DS.Typo.rowTitle)
                            Spacer(minLength: DS.Clip.gap)
                            Button("Verbergen") {
                                withAnimation(DS.Motion.respecting(DS.Motion.gentle)) { showDeviceAdder = false }
                            }
                            .buttonStyle(TellSecondaryButtonStyle())
                            .fixedSize()
                        }
                        HStack(alignment: .center, spacing: DS.Sheet.padding) {
                            SyncQRCode(payload: sync.pairingURI ?? "")
                            VStack(alignment: .leading, spacing: DS.Sync.innerGap) {
                                Text(Self.pairingHint)
                                    .font(DS.Typo.rowTitle)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("Oder den Link auf dem anderen Gerät einfügen.")
                                    .font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                                    .fixedSize(horizontal: false, vertical: true)
                                Button(copied == .link ? "Kopiert" : "Link kopieren") {
                                    copy(sync.pairingURI, as: .link)
                                }
                                .buttonStyle(TellSecondaryButtonStyle())
                                .fixedSize()
                                .disabled(sync.pairingURI == nil)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(DS.rowInset)
                    .transition(.opacity)
                } else {
                    TellRow(title: Self.pairingSectionTitle, subtitle: "QR-Code und Kopplungs-Link nur auf Wunsch anzeigen.") {
                        Button(Self.addDeviceTitle) {
                            withAnimation(DS.Motion.respecting(DS.Motion.gentle)) { showDeviceAdder = true }
                        }
                        .buttonStyle(TellSecondaryButtonStyle())
                        .fixedSize()
                    }
                }
            }

            // Handy → Agents: sichtbar statt unter „Erweitert“, damit der Weg vom iPhone-Diktat zum Agenten ein Schalter ist
            TellCard {
                ToggleRow(title: Self.dictationTitle, subtitle: Self.dictationSubtitle,
                          isOn: Binding(get: { sync.syncDictations }, set: sync.setDictationSync))
            }

            TellCard {
                DisclosureRow(title: "Erweitert", summary: showAdvanced ? nil : "Wiederherstellungs-Wörter und Verbindung",
                              isExpanded: $showAdvanced)
                if showAdvanced {
                    TellDivider()
                    advanced.transition(.opacity)
                }
            }
        }
    }

    @ViewBuilder private var advanced: some View {
        // Wiederherstellungs-Wörter: standardmäßig verborgen, sichtbar als ruhiges 3×4-Gitter in eigenem Kasten
        TellRow(title: "Wiederherstellungs-Wörter", subtitle: "Wer sie kennt, kann mitlesen.") {
            HStack(spacing: DS.Clip.gap) {
                if showWords {
                    Button(copied == .words ? "Kopiert" : "Kopieren") { copy(sync.phrase, as: .words) }
                        .buttonStyle(TellSecondaryButtonStyle())
                }
                Button(showWords ? "Verbergen" : "Anzeigen") { showWords.toggle() }
                    .buttonStyle(TellSecondaryButtonStyle())
            }
        }
        if showWords, let phrase = sync.phrase {
            RecoveryWordsGrid(words: phrase.split(separator: " ").map(String.init))
                .padding(.horizontal, DS.rowInset)
                .padding(.bottom, DS.rowInset)
        }
        TellDivider()

        // Relay: Label oben, Feld in eigener voller Zeile darunter (nie neben einer langen Unterzeile gequetscht)
        VStack(alignment: .leading, spacing: DS.Sync.innerGap) {
            TellRowLabel(title: "Relay-Server", subtitle: relaySubtitle)
            HStack(spacing: DS.Clip.gap) {
                TextField("Relay-Adresse", text: $relay, prompt: Text(DeviceSync.builtInRelayURL.absoluteString))
                    .tellField()
                    .frame(maxWidth: .infinity)
                    .onSubmit(saveRelay)
                Button("Sichern", action: saveRelay)
                    .buttonStyle(TellSecondaryButtonStyle())
                    .fixedSize()
                    .disabled(DeviceSync.validRelay(relay) == nil)
                if sync.relayURL != DeviceSync.builtInRelayURL {
                    Button("Zurücksetzen") { relay = ""; sync.setRelay(DeviceSync.builtInRelayURL) }
                        .buttonStyle(TellSecondaryButtonStyle())
                        .fixedSize()
                }
            }
        }
        .padding(.horizontal, DS.rowInset)
        .padding(.vertical, DS.Sync.innerGap)
        TellDivider()

        ToggleRow(title: "Direkt im WLAN", subtitle: "Gleicht im selben Netz auch ohne Server ab.", isOn: $sync.lanEnabled)
        TellDivider()

        TellRow(title: "Schlüssel wechseln", subtitle: "Andere Geräte koppeln danach neu.") {
            Button(busy ? "Wechselt …" : "Wechseln …") { confirm = .rotate }
                .buttonStyle(TellSecondaryButtonStyle())
                .disabled(busy || sync.phase == .syncing)
        }
        TellDivider()
        TellRow(title: "Sync auf diesem Mac trennen", subtitle: "Löscht nur den Schlüssel, deine Daten bleiben.") {
            Button("Trennen …") { confirm = .disconnect }
                .buttonStyle(TellSecondaryButtonStyle())
                .disabled(busy)
        }
    }

    private var relaySubtitle: String {
        guard let url = sync.relayURL else { return "Aus, nur WLAN und eigener Ordner." }
        let host = url.host ?? url.absoluteString
        return url == DeviceSync.builtInRelayURL ? "\(host) (Standard). Sieht nur verschlüsselte Blöcke." : "\(host). Sieht nur verschlüsselte Blöcke."
    }

    // MARK: Aktionen

    private func activate() {
        guard !busy else { return }
        busy = true
        problem = nil
        // Standard im WLAN an: iPhone und Mac im selben Netz finden sich auch ohne Server
        sync.lanEnabled = true
        Task {
            let phrase = await sync.createKey()
            problem = phrase == nil ? "Einrichten ging nicht. Bitte noch einmal versuchen." : nil
            busy = false
        }
    }

    private func join() {
        let input = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !busy else { return }
        busy = true
        problem = nil
        sync.lanEnabled = true
        Task {
            let e = await sync.enable(words: input)
            problem = e.map(Self.message)
            if e == nil { words = ""; showPairing = false }
            busy = false
        }
    }

    private func rotate() {
        busy = true
        Task {
            _ = await sync.rotateKey()
            busy = false
        }
    }

    private func saveRelay() {
        guard let url = DeviceSync.validRelay(relay) else { return }
        sync.setRelay(url)
        relay = ""
    }

    private func copy(_ text: String?, as target: CopyTarget) {
        guard let text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = target
        Task {
            try? await Task.sleep(for: .seconds(DS.Sync.copiedHold))
            if copied == target { copied = nil }
        }
    }
}

/// Die 12 Wiederherstellungs-Wörter als 3×4-Gitter (Lesereihenfolge zeilenweise), nummeriert, auswählbar.
struct RecoveryWordsGrid: View {
    let words: [String]

    var body: some View {
        let columns = DS.Sync.wordColumns
        let rows = stride(from: 0, to: words.count, by: columns).map { Array(words.indices[$0..<min($0 + columns, words.count)]) }
        Grid(alignment: .leading, horizontalSpacing: DS.Sync.wordColumnGap, verticalSpacing: DS.Sync.wordRowGap) {
            ForEach(rows, id: \.self) { row in
                GridRow {
                    ForEach(row, id: \.self) { i in
                        HStack(alignment: .firstTextBaseline, spacing: DS.Clip.tight) {
                            Text("\(i + 1)").font(DS.Sync.wordIndexFont).foregroundStyle(DS.detail)
                                .frame(width: DS.Sync.wordIndexWidth, alignment: .trailing)
                            Text(words[i]).font(DS.Sync.wordFont)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DS.Sync.wordsPadding)
        .background(RoundedRectangle(cornerRadius: DS.Sync.wordsRadius, style: .continuous).fill(DS.inset))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Wiederherstellungs-Wörter")
        .accessibilityValue(words.joined(separator: " "))
    }
}

/// QR-Code des Kopplungs-Links: nativ über CoreImage, ganze Pixel je Modul, ohne Glättung auf weißem Quadrat
/// (auch im Dunkelmodus schwarz auf weiß, damit jede Kamera ihn sofort liest).
struct SyncQRCode: View {
    let payload: String

    var body: some View {
        Group {
            if let image = Self.image(for: payload) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: DS.Sync.qrSize, height: DS.Sync.qrSize)
                    .clipped()
            } else {
                Image(systemName: "qrcode").font(DS.Sync.heroGlyph).foregroundStyle(DS.detail)
                    .frame(width: DS.Sync.qrSize, height: DS.Sync.qrSize)
            }
        }
        .padding(DS.Sync.qrQuietZone)
        .background(RoundedRectangle(cornerRadius: DS.Sync.qrRadius, style: .continuous).fill(DS.Sync.qrBackground))
        .overlay(RoundedRectangle(cornerRadius: DS.Sync.qrRadius, style: .continuous).strokeBorder(DS.Sync.qrRim, lineWidth: DS.Clip.hair))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("QR-Code zum Koppeln")
    }

    /// Schwarz-weißes Bitmap mit `DS.Sync.qrModuleScale` Pixeln je Modul (Fehlerkorrektur M), nil bei leerem Text.
    static func image(for payload: String) -> NSImage? {
        guard !payload.isEmpty, let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scale = DS.Sync.qrModuleScale
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = CIContext(options: [.useSoftwareRenderer: false]).createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
