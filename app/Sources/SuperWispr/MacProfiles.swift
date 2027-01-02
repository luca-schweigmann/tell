import AppKit
import Carbon.HIToolbox
import SwiftUI
import TellCore
import TellSync

@MainActor
final class MacProfiles: ObservableObject {
    static let shared = MacProfiles()
    let store = ProfileStore(directory: TellHome.url.appendingPathComponent("sync"))
    @Published var profiles: [DictationProfile] = []
    @Published var selected = UserDefaults.standard.string(forKey: "manualProfile").flatMap(UUID.init) {
        didSet { UserDefaults.standard.set(selected?.uuidString, forKey: "manualProfile") }
    }
    @Published var problem: String?
    @Published var syncEnabled = false
    var start: ((UUID) -> Void)?
    private var keys: [EventHotKeyRef] = []
    private var ids: [UInt32: UUID] = [:]
    private var serial: UInt32 = 1
    nonisolated static let signature: UInt32 = 0x5450464C

    func reload() {
        do {
            profiles = try store.profiles()
            LocalHook.removeOrphans(profiles: profiles)
            syncEnabled = store.enabled
            if !profiles.contains(where: { $0.id == selected }) { selected = nil }
            problem = nil
            register()
        } catch { problem = error.localizedDescription }
    }

    func press(_ serial: UInt32) {
        if let id = ids[serial] { start?(id) }
    }

    private func register() {
        keys.forEach { UnregisterEventHotKey($0) }
        keys.removeAll()
        ids.removeAll()
        let codes = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                     kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        for p in profiles.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            guard let digit = p.hotkey, (1...9).contains(digit) else { continue }
            serial &+= 1
            var key: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: serial)
            guard RegisterEventHotKey(UInt32(codes[digit - 1]), UInt32(controlKey | optionKey), id,
                                      GetApplicationEventTarget(), 0, &key) == noErr, let key else {
                problem = "⌃⌥\(digit) für \(p.name) ist belegt."
                continue
            }
            keys.append(key)
            ids[serial] = p.id
        }
    }
}

struct LocalHook: Codable, Sendable {
    let profile: DictationProfile
    let path: String

    static func configured(for profile: DictationProfile, defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: "localHook." + profile.id.uuidString),
              let hook = try? JSONDecoder().decode(Self.self, from: data), hook.profile == profile else { return nil }
        return hook
    }

    static func set(_ path: String?, for profile: DictationProfile, defaults: UserDefaults = .standard) throws {
        let data = try path.map { try JSONEncoder().encode(Self(profile: profile, path: $0)) }
        defaults.set(data, forKey: "localHook." + profile.id.uuidString)
    }

    static func removeOrphans(profiles: [DictationProfile], defaults: UserDefaults = .standard) {
        let keys = Set(profiles.map { "localHook." + $0.id.uuidString })
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("localHook.") && !keys.contains(key) {
            defaults.removeObject(forKey: key)
        }
    }

    var valid: Bool {
        path.hasPrefix("/") && URL(fileURLWithPath: path).standardizedFileURL.path == path
            && FileManager.default.isExecutableFile(atPath: path)
            && (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static let slots = DispatchSemaphore(value: 4)

    func launch(_ text: String, timeout: TimeInterval = 30) throws {
        guard valid else { throw CocoaError(.fileReadNoSuchFile) }
        guard Self.slots.wait(timeout: .now()) == .success else { throw CocoaError(.executableLoad) }
        let process = Process()
        let allowed = ["PATH", "HOME", "USER", "LANG", "TMPDIR"]
        process.environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        process.executableURL = URL(fileURLWithPath: path)
        let input = Pipe()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // Dispatch erlaubt cancel() aus dem terminationHandler auch während der Ausführung.
        nonisolated(unsafe) let deadline = DispatchWorkItem { [weak process] in
            guard let process, process.isRunning else { return }
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak process] in
                guard let process, process.isRunning else { return }
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.terminationHandler = { _ in
            deadline.cancel()
            Self.slots.signal()
        }
        do {
            try process.run()
            try? input.fileHandleForReading.close()
        } catch {
            Self.slots.signal()
            throw error
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        DispatchQueue.global().async {
            defer { try? input.fileHandleForWriting.close() }
            try? input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        }
    }
}

extension DeliveryAction {
    /// Wohin der fertige Text eines Profils geht, in Alltagssprache
    var title: String {
        switch self {
        case .pasteAndCopy: return "Ins Textfeld einfügen"
        case .clipboardOnly: return "Nur in die Zwischenablage"
        case .webhookEvent: return "An meine Webhooks melden"
        case .localCommand: return "An ein eigenes Programm geben"
        }
    }

    /// Ein Satz unter der Wahl: was passiert, was nicht, und was bei einem Fehler bleibt
    var explanation: String {
        switch self {
        case .pasteAndCopy:
            return "Tell fügt den Text dort ein, wo du gerade schreibst."
        case .clipboardOnly:
            return "Tell fügt nichts ein. Du setzt den Text selbst mit ⌘V ein."
        case .webhookEvent:
            return "Tell fügt nichts ein und meldet das Diktat signiert an deine Webhooks (Erweitert › Für Entwickler). Klappt das nicht, liegt der Text sicher in der Rettung."
        case .localCommand:
            return "Tell startet das Programm auf diesem Mac und gibt ihm den Text über die Standardeingabe. Es läuft mit deinen Rechten: nimm nur Programme, denen du vertraust. Nie in privaten Apps oder wenn alles auf diesem Mac bleibt."
        }
    }
}

extension DictationProfile.Engine {
    var title: String {
        switch self {
        case .standard: return "Wie in den Einstellungen"
        case .parakeet: return "Parakeet"
        case .cohere: return "Cohere"
        case .appleSpeech: return "Apple (ab macOS 26)"
        }
    }
}

@MainActor @Observable
final class ProfileEditing {
    var profile: DictationProfile?
    private(set) var availableHeight = SettingsWindowController.minSize.height

    func create() { edit(DictationProfile(name: "")) }

    func edit(_ profile: DictationProfile) {
        // Vor dem Öffnen ist noch das Einstellungsfenster das Schlüsselfenster.
        let window = NSApp.keyWindow
        let height = window?.frame.height ?? SettingsWindowController.minSize.height
        availableHeight = min(height, window?.screen?.visibleFrame.height ?? height)
        self.profile = profile
    }
}

struct ProfileSettings: View {
    @ObservedObject private var model = MacProfiles.shared
    @ObservedObject var sync: DeviceSync
    let editing: ProfileEditing

    static let title = "Diktierprofile"
    static let footer = "Ein Profil bündelt Erkennung, eigene Wörter und Ziel. Tell wechselt automatisch, sobald du in einer zugeordneten App oder Website diktierst."
    static let emptyHint = "Noch keine Profile. Tell nutzt deine normalen Einstellungen."
    static let fileTitle = "Audio- und Videodateien transkribieren"
    static let fileHint = "MP3, M4A, WAV, MOV oder MP4 in den Verlauf ziehen oder dort „Datei transkribieren …“ wählen. Tell nutzt das gewählte Profil."

    /// Eine ruhige Zeile je Profil: Kurztaste, wo es automatisch greift, und ein Ziel, wenn es nicht Einfügen ist
    @MainActor
    static func summary(_ p: DictationProfile) -> String? {
        var parts: [String] = []
        if let key = p.hotkey { parts.append("⌃⌥\(key)") }
        let places = p.domains + p.bundleIDs.map { ExcludedApps.name(for: $0) }
        if !places.isEmpty {
            let shown = places.prefix(3).joined(separator: ", ")
            parts.append("Automatisch in \(shown)" + (places.count > 3 ? " und \(places.count - 3) weiteren" : ""))
        }
        if p.delivery != .pasteAndCopy { parts.append(p.delivery.title) }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Warum Sichern nicht geht, konkret statt „nicht verfügbar“
    static func taken(_ profile: DictationProfile, in profiles: [DictationProfile]) -> String {
        if profile.name.isEmpty { return "Gib dem Profil einen Namen." }
        let others = profiles.filter { $0.id != profile.id }
        if let twin = others.first(where: { $0.name.caseInsensitiveCompare(profile.name) == .orderedSame }) {
            return "Es gibt schon ein Profil „\(twin.name)“."
        }
        if let key = profile.hotkey, let other = others.first(where: { $0.hotkey == key }) {
            return "⌃⌥\(key) gehört schon zu „\(other.name)“."
        }
        return "Name oder Kurztaste ist schon vergeben."
    }

    static let notExecutable = "Diese Datei lässt sich nicht starten. Wähle ein ausführbares Programm oder Skript."

    private var sorted: [DictationProfile] {
        model.profiles.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        TellSection(title: Self.title, footer: Self.footer) {
            TellRow(title: "Diktierprofil", subtitle: model.profiles.isEmpty ? Self.emptyHint : nil, namedControl: !model.profiles.isEmpty) {
                if !model.profiles.isEmpty {
                    Picker("Diktierprofil", selection: $model.selected) {
                        Text("Automatisch").tag(UUID?.none)
                        ForEach(sorted) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("„Automatisch“ wählt das Profil nach App oder Website.")
                }
            }
            .settingsTarget(.profiles)
            ForEach(sorted) { p in
                TellDivider()
                TellRow(title: p.name, subtitle: Self.summary(p)) {
                    Button("Bearbeiten …") { editing.edit(p) }
                        .buttonStyle(TellSecondaryButtonStyle())
                        .accessibilityLabel("\(p.name) bearbeiten")
                }
            }
            if let problem = model.problem {
                TellDivider()
                TellRow(title: "Kurztaste oder Profil", subtitle: problem, subtitleColor: DS.warning) { EmptyView() }
            }
            TellDivider()
            ToggleRow(title: "Diktierprofile mit dem iPhone abgleichen",
                      subtitle: sync.deviceOnly ? "Aus, weil alles nur auf diesem Mac bleibt." : "Ende-zu-Ende verschlüsselt über Geräte-Sync.",
                      isOn: Binding(get: { model.syncEnabled }, set: { value in
                do { try sync.setProfileSync(value); model.reload() }
                catch { model.problem = error.localizedDescription }
            }))
                .disabled(sync.deviceOnly)
                .settingsTarget(.profileSync)
            TellDivider()
            TellRow(title: Self.fileTitle, subtitle: Self.fileHint) { EmptyView() }
                .settingsTarget(.fileTranscription)
        }
        .task(id: model.profiles.flatMap(\.bundleIDs)) {
            await ExcludedApps.resolve(model.profiles.flatMap(\.bundleIDs))
        }
    }
}

/// Diktiersprachen: automatisch, eine oder mehrere
struct LanguageMenu: View {
    @Binding var languages: LanguageSelection

    var body: some View {
        Menu(languages.title) {
            Toggle(CohereLanguage.auto.title, isOn: Binding(get: { languages.codes.isEmpty }, set: { _ in languages = LanguageSelection() }))
            Divider()
            ForEach(CohereLanguage.allCases.filter { $0 != .auto }) { language in
                Toggle(language.title, isOn: Binding(get: { languages.codes.contains(language.rawValue) },
                                                     set: { _ in languages = languages.toggling(language.rawValue) }))
            }
        }
        .fixedSize()
        .accessibilityLabel("Sprache")
        .accessibilityValue(languages.title)
    }
}

struct ProfileEditor: View {
    @State var profile: DictationProfile
    @State var hook: String
    let availableHeight: CGFloat
    let saved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var webhooks = WebhookService.shared
    @State private var problem: String?
    @State private var deleting = false

    // Platz für die vereinheitlichte Symbolleiste und etwas Abstand zum unteren Fensterrand.
    nonisolated static func sheetHeight(availableHeight: CGFloat) -> CGFloat {
        min(520, max(420, availableHeight - 60))
    }

    private var exists: Bool { MacProfiles.shared.profiles.contains { $0.id == profile.id } }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $profile.name, prompt: Text("z. B. Mail, Code oder Notizen"))
                }
                Section("Erkennung") {
                    Picker("Spracherkennung", selection: $profile.sttEngine) {
                        ForEach(DictationProfile.Engine.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    LabeledContent("Sprache") {
                        LanguageMenu(languages: Binding(get: { LanguageSelection(profile.language) }, set: { profile.language = $0.stored }))
                    }
                    list("Eigene Wörter", $profile.vocabularySet, "Leer lassen für dein Wörterbuch")
                    Toggle("Füllwörter weglassen", isOn: $profile.fillersOff)
                    Toggle(isOn: $profile.formatting) {
                        Text("Text glätten")
                        Text("Wörterbuch, Schreibweisen und Satzzeichen anwenden")
                    }
                }
                Section {
                    LabeledContent("Apps") {
                        FlowLayout(spacing: DS.Clip.rowPadding) {
                            ForEach(profile.bundleIDs, id: \.self) { id in
                                RemovableChip(title: ExcludedApps.name(for: id), help: id, removeLabel: "\(ExcludedApps.name(for: id)) entfernen") {
                                    profile.bundleIDs.removeAll { $0 == id }
                                }
                            }
                            Button("App wählen …") {
                                let picked = ExcludedApps.pick(title: "Apps für dieses Profil", prompt: "Hinzufügen",
                                                               message: "Diktierst du in diesen Apps, nimmt Tell dieses Profil.")
                                profile.bundleIDs = ExcludedApps.adding(picked, to: profile.bundleIDs)
                            }
                        }
                    }
                    .task(id: profile.bundleIDs) { await ExcludedApps.resolve(profile.bundleIDs) }
                    list("Websites", $profile.domains, "github.com, linear.app")
                } header: {
                    Text("Automatisch wechseln")
                } footer: {
                    Text("Eine passende Website zählt vor der App. Ohne Eintrag wählst du das Profil von Hand oder per Kurztaste.")
                }
                Section {
                    Picker("Kurztaste", selection: $profile.hotkey) {
                        Text("Keine").tag(Int?.none)
                        ForEach(1...9, id: \.self) { Text("⌃⌥\($0)").tag(Optional($0)) }
                    }
                    Picker("Fertiger Text", selection: $profile.delivery) {
                        ForEach(DeliveryAction.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    if profile.delivery == .localCommand {
                        LabeledContent("Programm") {
                            HStack(spacing: DS.Clip.gap) {
                                Text(hook.isEmpty ? "Keins gewählt" : URL(fileURLWithPath: hook).lastPathComponent)
                                    .foregroundStyle(hook.isEmpty ? DS.detail : Color.primary)
                                    .lineLimit(1).truncationMode(.middle)
                                    .help(hook)
                                Button("Wählen …", action: chooseProgram)
                            }
                        }
                    }
                } header: {
                    Text("Start und Ziel")
                } footer: {
                    VStack(alignment: .leading, spacing: DS.Clip.tight) {
                        Text(profile.delivery.explanation)
                        if profile.delivery == .webhookEvent, webhooks.endpoints.isEmpty {
                            Text("Noch keine Webhook-Adresse eingerichtet.").foregroundStyle(DS.warning)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let problem {
                    Section { Text(problem).foregroundStyle(DS.warning) }
                }
            }
            .formStyle(.grouped)
            HStack {
                if exists {
                    Button("Löschen …", role: .destructive) { deleting = true }
                        .confirmationDialog("„\(profile.name)“ löschen?", isPresented: $deleting) {
                            Button("Profil löschen", role: .destructive) { commit(remove: true) }
                            Button("Abbrechen", role: .cancel) {}
                        } message: {
                            Text("Deine Diktate bleiben. Auf gekoppelten Geräten verschwindet das Profil beim nächsten Abgleich.")
                        }
                }
                Spacer()
                Button("Abbrechen") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(exists ? "Sichern" : "Anlegen") { commit(remove: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, DS.Sheet.padding)
            .padding(.vertical, DS.Sheet.gap)
        }
        .frame(width: 520, height: Self.sheetHeight(availableHeight: availableHeight))
    }

    private func list(_ title: String, _ values: Binding<[String]>, _ hint: String) -> some View {
        TextField(title, text: Binding(get: { values.wrappedValue.joined(separator: ",") }, set: {
            values.wrappedValue = $0.components(separatedBy: ",")
        }), prompt: Text(hint))
    }

    private func chooseProgram() {
        let panel = NSOpenPanel()
        panel.title = "Programm für dieses Profil"
        panel.prompt = "Wählen"
        panel.message = "Tell gibt dem Programm den Text über die Standardeingabe. Nimm nur Programme, denen du vertraust."
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        hook = url.standardizedFileURL.path
        if !LocalHook(profile: profile, path: hook).valid { problem = ProfileSettings.notExecutable } else { problem = nil }
    }

    private func commit(remove: Bool) {
        func clean(_ list: [String]) -> [String] {
            list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let model = MacProfiles.shared
        do {
            if remove { try model.store.delete(profile.id) }
            else {
                profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
                hook = hook.trimmingCharacters(in: .whitespacesAndNewlines)
                profile.normalizeRules()
                profile.vocabularySet = clean(profile.vocabularySet)
                guard !profile.name.isEmpty, !model.profiles.contains(where: {
                    $0.id != profile.id && ($0.name.caseInsensitiveCompare(profile.name) == .orderedSame ||
                        (profile.hotkey != nil && $0.hotkey == profile.hotkey))
                }) else { problem = ProfileSettings.taken(profile, in: model.profiles); return }
                if profile.delivery == .localCommand, !LocalHook(profile: profile, path: hook).valid {
                    problem = ProfileSettings.notExecutable; return
                }
                try model.store.save(profile)
            }
            try LocalHook.set(!remove && profile.delivery == .localCommand ? hook : nil, for: profile)
            saved()
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}
