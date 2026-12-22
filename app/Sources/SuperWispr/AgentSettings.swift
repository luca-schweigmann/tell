import Foundation
import SwiftUI
import TellCore
import TellMCP
import TellMeetings

/// Zustand der Seite „KI-Agents“ und der einzige Schreiber der Freigaben in der App. Gelesen wird immer die Datei, damit
/// Seite, Kontextmenüs, MCP, CLI und Webhooks dasselbe sehen.
@MainActor
final class AgentSettings: ObservableObject {
    @Published private(set) var access = AgentAccess()
    @Published private(set) var deviceOnly = false
    @Published private(set) var singles = Singles()
    @Published private(set) var failure: String?
    @Published private(set) var connected: [String] = []
    @Published private(set) var available: [MCPClient] = []
    @Published private(set) var connectNote: String?
    @Published private(set) var busy = false
    /// Nach jeder Änderung: Meeting-Menü, Verlauf und Webhooks lesen neu
    var onChange: () -> Void = {}
    private let preview: Bool

    /// Einzeln Freigegebenes je Art
    struct Singles: Equatable {
        var dictations = 0, meetings = 0, appShots = 0, videos = 0
    }

    init() { preview = false }

    /// Fester Beispielzustand für Bilder und Oberflächentests
    init(preview access: AgentAccess, singles: Singles = Singles(), connected: [String] = [], available: [MCPClient] = [], deviceOnly: Bool = false) {
        preview = true
        self.access = access; self.singles = singles; self.connected = connected; self.available = available; self.deviceOnly = deviceOnly
    }

    #if DEBUG
    func setPreviewEnabled(_ enabled: Bool) {
        precondition(preview)
        access.enabled = enabled
    }
    #endif

    /// Beim Start der App: den Stand von vor den Bereichen einmal festhalten. Wer nichts angebunden hat, startet mit „aus“.
    static func settle() {
        _ = try? AgentAccessStore().settle {
            !AgentConnect.connected().isEmpty
                || CLIInstaller.state(link: CLIInstaller.userBin.appendingPathComponent("tell"),
                                      target: CLIInstaller.target(executable: TellCLI.executablePath())) == .installed
        }
    }

    private var revision = 0
    private struct Snapshot: Sendable {
        let access: AgentAccess
        let deviceOnly: Bool
        let singles: Singles
    }

    nonisolated private static func readSnapshot() -> Snapshot {
        let access = AgentAccessStore().load()
        let privacy = AgentPrivacyStore().load()
        let keys = privacy.selectedDictations ?? []
        let shots = keys.count { Self.isAppShot($0, policy: privacy) }
        let singles = Singles(dictations: keys.count - shots,
                              meetings: Set(AgentShareStore().all().filter(\.isActive).map(\.meetingID)).count,
                              appShots: shots, videos: privacy.clips.count)
        return Snapshot(access: access, deviceOnly: privacy.deviceOnly, singles: singles)
    }

    private func apply(_ value: Snapshot) {
        if access != value.access { access = value.access }
        if deviceOnly != value.deviceOnly { deviceOnly = value.deviceOnly }
        if singles != value.singles { singles = value.singles }
    }

    func refresh() {
        guard !preview else { return }
        revision += 1
        apply(Self.readSnapshot())
    }

    func refreshForDisplay() async {
        guard !preview else { return }
        revision += 1
        let expected = revision
        let value = await Task.detached { Self.readSnapshot() }.value
        if !Task.isCancelled, revision == expected { apply(value) }
    }

    /// Welche Clients gibt es hier? Fragt die Login-Shell, deshalb nebenher.
    func scanClients() async {
        guard !preview else { return }
        let (known, here) = await Task.detached { (AgentConnect.connected(), AgentConnect.installed()) }.value
        guard !Task.isCancelled else { return }
        connected = known
        available = here.filter { !known.contains($0.title) }
    }

    func connect() {
        guard !preview, !busy else { return }
        busy = true
        Task {
            connectNote = await AgentConnect.connect(available)
            await scanClients()
            busy = false
        }
    }

    func copyCommand() {
        guard !preview else { return }
        connectNote = AgentConnect.copyCommand() ? "Befehl kopiert. Trag ihn in deinem Programm als MCP-Server ein."
            : "Der Helfer für KI-Agents fehlt in diesem Build."
    }

    // MARK: Schalten

    func setEnabled(_ on: Bool, settings: Settings) {
        change(settings) { try AgentAccessStore().update { $0.enabled = on } }
    }

    func set(_ area: AgentAccess.Area, on: Bool, settings: Settings) {
        change(settings) { try AgentAccessStore().set(area, on: on, isAppShot: Self.isAppShot) }
    }

    private func change(_ settings: Settings, _ body: () throws -> Void) {
        guard !preview else { return }
        do {
            try body()
            failure = AgentDictationAccess.mirror(AgentAccessStore().load(), settings: settings) ? nil : AgentDictationAccess.failure(settings)
        } catch { failure = "Ließ sich nicht speichern." }
        refresh()
        onChange()
    }

    /// Verlaufs-ID eines App-Shots (ältere stehen nur im Verlauf selbst)
    nonisolated static func isAppShot(_ key: String) -> Bool {
        isAppShot(key, policy: AgentPrivacyStore().load())
    }

    nonisolated private static func isAppShot(_ key: String, policy: AgentPrivacy) -> Bool {
        guard let id = key.split(separator: "-").first.flatMap({ Int($0) }) else { return false }
        if let ts = policy.appShots[id], AgentPrivacy.historyID(id, ts) == key { return true }
        return DictationHistory.shared.row(id: id)?.mode == "appshot"
    }

    // MARK: Einzelfreigaben (Kontextmenüs)

    /// Einen Bereich für eine Einzelfreigabe öffnen. Verlauf und Videos brauchen dazu eine lesbare Sperrliste.
    static func openForSingle(_ area: AgentAccess.Area) throws {
        try AgentAccessStore().openForSingle(area)
        guard area == .dictations || area == .captures else { return }
        guard AgentDictationAccess.mirror(AgentAccessStore().load(), settings: .shared) else { throw CocoaError(.fileReadCorruptFile) }
    }

    static func setClip(_ id: UUID, shared: Bool) throws {
        if shared { try openForSingle(.captures) }
        let whole = AgentAccessStore().load().captures == .on
        try AgentPrivacyStore().update { p in
            if shared {
                p.hiddenClips?.remove(id)
                if !whole { p.clips.insert(id) }
            } else {
                p.clips.remove(id)
                p.hiddenClips = (p.hiddenClips ?? []).union([id])
            }
        }
    }

    static func setHistory(_ key: String, appShot: Bool, shared: Bool) throws {
        let area: AgentAccess.Area = appShot ? .captures : .dictations
        if shared { try openForSingle(area) }
        let level = AgentAccessStore().load()[area]
        try AgentPrivacyStore().update { p in
            if shared {
                p.hiddenDictations.remove(key)
                if level == .selected { p.selectedDictations = (p.selectedDictations ?? []).union([key]) }
            } else {
                p.hiddenDictations.insert(key)
                p.selectedDictations?.remove(key)
            }
        }
    }

    // MARK: Text

    /// Unterzeile eines Bereichs, nur wenn der Schalter allein nicht die ganze Wahrheit sagt
    func note(_ area: AgentAccess.Area) -> String? {
        guard access[area] == .selected else { return nil }
        func only(_ n: Int) -> String? { n == 0 ? nil : n == 1 ? "Nur 1 einzeln freigegebenes." : "Nur die \(n) einzeln freigegebenen." }
        switch area {
        case .dictations: return only(singles.dictations)
        case .meetings: return only(singles.meetings) ?? (access.meetingEvents ? "Nur Meldungen an deine Adressen unter Erweitert." : nil)
        case .captures:
            if access.appShotsFollow {
                return singles.videos == 0 ? "App-Shots ja, Videos nein." : "Alle App-Shots und \(singles.videos) einzeln freigegebene\(singles.videos == 1 ? "s Video" : " Videos")."
            }
            return only(singles.appShots + singles.videos) ?? (access.clipEvents ? "Nur Meldungen an deine Adressen unter Erweitert." : nil)
        case .words: return nil
        }
    }
}

extension AgentPrivacy {
    /// Für das Kontextmenü im Verlauf: dieselbe Prüfstelle wie für die Agents
    func permitsHistory(_ key: String) -> Bool { AgentGate.load().history(key, appShot: AgentSettings.isAppShot(key)) }
}
