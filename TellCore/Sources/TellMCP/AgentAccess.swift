import Foundation
import TellClips
import TellCore
import TellMeetings

// MARK: - Was KI-Agents lesen dürfen: eine Datei, eine Prüfstelle
//
// `AgentAccess` ist die Wahl des Menschen (Hauptschalter und vier Bereiche), `AgentGate` die einzige Stelle, die daraus mit
// Geräteschutz, Sperrliste und Einzelfreigaben ein Ja oder Nein macht. MCP (`tell-mcp`), CLI (`tell`) und API (Webhooks)
// fragen nur sie.

/// `<TellHome>/agent-access.json`: nur die App schreibt, alle anderen lesen bei jedem Aufruf frisch.
public struct AgentAccess: Codable, Sendable, Equatable {
    public enum Level: String, Codable, Sendable {
        case off
        /// nur einzeln Freigegebenes
        case selected
        case on
    }

    public enum Area: String, CaseIterable, Sendable {
        case dictations, meetings
        /// App-Shots und Videos
        case captures
        /// Wörterbuch und Textbausteine
        case words
    }

    /// Hauptschalter „KI-Agents dürfen Tell lesen“
    public var enabled = false
    public var dictations = Level.off
    public var meetings = Level.off
    public var captures = Level.off
    public var words = Level.off
    /// Nur bei `captures == .selected`, aus der Zeit vor den Bereichen: App-Shots hingen am Diktatverlauf und bleiben lesbar,
    /// Videos weiter nur einzeln.
    public var appShotsFollow = false
    /// Nur bei `.selected`, aus der Zeit vor den Bereichen: schon eingerichtete Webhooks laufen weiter.
    public var meetingEvents = false
    public var clipEvents = false

    public init() {}

    public subscript(area: Area) -> Level {
        get {
            switch area { case .dictations: dictations; case .meetings: meetings; case .captures: captures; case .words: words }
        }
        set {
            switch area {
            case .dictations: dictations = newValue
            case .meetings: meetings = newValue
            case .captures: captures = newValue
            case .words: words = newValue
            }
            guard newValue == .off else { return }
            if area == .captures { appShotsFollow = false; clipEvents = false }
            if area == .meetings { meetingEvents = false }
        }
    }

    /// Der Stand von vor den Bereichen in heutigen Begriffen: genau so viel wie bisher, nie mehr.
    /// `connected`: ein Agent, der Terminal-Befehl oder ein Webhook nutzt Tell schon.
    public static func inherited(access: MCPAccessSettings, privacy: AgentPrivacy, sharedMeetings: Bool = true,
                                 meetingEvents: Bool = true, clipEvents: Bool = true, connected: Bool = true) -> AgentAccess {
        var a = AgentAccess()
        let single = sharedMeetings || !privacy.excerptMeetings.isEmpty || !privacy.clips.isEmpty
        guard connected || access.dictations || single || meetingEvents || clipEvents else { return a }
        a.enabled = true
        a.words = .on   // bisher immer lesbar
        a.dictations = !access.dictations ? .off : privacy.selectedDictations == nil ? .on : .selected
        a.meetings = sharedMeetings || !privacy.excerptMeetings.isEmpty || meetingEvents ? .selected : .off
        a.captures = access.dictations || !privacy.clips.isEmpty || clipEvents ? .selected : .off
        a.appShotsFollow = access.dictations && privacy.selectedDictations == nil
        a.meetingEvents = meetingEvents
        a.clipEvents = clipEvents
        return a
    }
}

/// Liest und schreibt die Wahl. Fehlt die Datei, gilt der Altstand (`inherited`); ist sie kaputt, ist alles aus.
public struct AgentAccessStore: Sendable {
    public static let fileName = "agent-access.json"
    public let home: URL
    public var url: URL { home.appendingPathComponent(Self.fileName) }
    private var privacy: AgentPrivacyStore { AgentPrivacyStore(home: home) }
    private var shares: AgentShareStore { AgentShareStore(url: home.appendingPathComponent("data/meetings/agent-shares.json")) }

    public init(home: URL = TellHome.url) { self.home = home }

    /// nil = die Datei gibt es noch nicht
    public func recorded() -> AgentAccess? {
        do { return try JSONDecoder().decode(AgentAccess.self, from: Data(contentsOf: url)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        catch { return AgentAccess() }
    }

    /// Was gilt. Vor dem ersten Start der neuen App fragt nur jemand, der schon angebunden ist.
    public func load() -> AgentAccess {
        recorded() ?? .inherited(access: MCPAccessSettings.load(from: home.appendingPathComponent(MCPAccessSettings.fileName)),
                                 privacy: privacy.load())
    }

    /// Einmal beim Start der App: den Altstand festhalten. Neu installiert: alles aus. Ist eine der alten Dateien da, aber
    /// unlesbar: ebenfalls aus. `connected` wird nur gefragt, wenn es noch nichts Festgehaltenes gibt.
    @discardableResult
    public func settle(connected: () -> Bool) throws -> AgentAccess {
        if let known = recorded() { return known }
        let a = old(connected: connected) ?? AgentAccess()
        try write(a)
        return a
    }

    private func old(connected: () -> Bool) -> AgentAccess? {
        /// `.some(nil)` = fehlt, `nil` = unlesbar
        func read<T: Decodable>(_ url: URL, _ decode: (Data) throws -> T) -> T?? {
            do { return .some(try decode(Data(contentsOf: url))) }
            catch CocoaError.fileReadNoSuchFile { return .some(nil) }
            catch { return nil }
        }
        guard let access = read(home.appendingPathComponent(MCPAccessSettings.fileName), { try JSONDecoder().decode(MCPAccessSettings.self, from: $0) }),
              let policy = read(privacy.url, { try JSONDecoder().decode(AgentPrivacy.self, from: $0) }),
              let shared = read(shares.url, { try MeetingArchive.decoder.decode(AgentShareStore.File.self, from: $0) }),
              let hooks = read(home.appendingPathComponent(WebhookConfig.fileName), { try JSONDecoder().decode(WebhookConfig.self, from: $0) })
        else { return nil }
        let live = (hooks?.endpoints ?? []).filter(\.enabled)
        func subscribed(_ events: [WebhookEvent]) -> Bool { live.contains { e in events.contains(where: e.subscribes(to:)) } }
        return .inherited(access: access ?? MCPAccessSettings(), privacy: policy ?? AgentPrivacy(),
                          sharedMeetings: shared?.shares.contains(where: \.isActive) ?? false,
                          meetingEvents: subscribed([.meetingStarted, .meetingCompleted, .transcriptReady]),
                          clipEvents: subscribed([.clipCreated]), connected: connected())
    }

    public func write(_ a: AgentAccess) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        try e.encode(a).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func update(_ change: (inout AgentAccess) -> Void) throws {
        var a = load()
        change(&a)
        try write(a)
    }

    /// Einen Bereich schalten. Aus sperrt zuerst und beendet dann auch alle Einzelfreigaben darin; ausdrücklich
    /// Ausgenommenes bleibt ausgenommen.
    /// `isAppShot`: ordnet eine einzeln freigegebene Verlaufs-ID den App-Shots zu.
    public func set(_ area: AgentAccess.Area, on: Bool, isAppShot: (String) -> Bool = { _ in false }) throws {
        try update { $0[area] = on ? .on : .off }
        guard !on else { return }
        switch area {
        case .dictations: try privacy.update { p in p.selectedDictations = p.selectedDictations?.filter { p.isAppShot($0) || isAppShot($0) } }
        case .captures:
            try privacy.update { p in
                p.clips = []
                p.selectedDictations = p.selectedDictations?.filter { !p.isAppShot($0) && !isAppShot($0) }
            }
        case .meetings:
            try privacy.update { p in p.excerptMeetings.forEach { p.revokeExcerpts($0) } }
            guard shares.endAll() else { throw CocoaError(.fileWriteUnknown) }
        case .words: break
        }
    }

    /// Etwas einzeln freigeben: ein ausgeschalteter Bereich wird zu „nur einzeln Freigegebenes“
    public func openForSingle(_ area: AgentAccess.Area) throws {
        guard load()[area] == .off else { return }
        try update { $0[area] = .selected }
    }
}

/// Die eine Prüfstelle für MCP, CLI und API
public struct AgentGate: Sendable, Equatable {
    public let agents: AgentAccess
    public let privacy: AgentPrivacy
    /// Sperrliste (Apps, Etiketten) samt Nachweis, dass sie beim Einschalten lesbar war
    public let lists: MCPAccessSettings

    public init(agents: AgentAccess? = nil, privacy: AgentPrivacy, lists: MCPAccessSettings) {
        self.agents = agents ?? .inherited(access: lists, privacy: privacy)
        self.privacy = privacy
        self.lists = lists
    }

    public static func load(home: URL = TellHome.url) -> AgentGate {
        AgentGate(agents: AgentAccessStore(home: home).load(), privacy: AgentPrivacyStore(home: home).load(),
                  lists: .load(from: home.appendingPathComponent(MCPAccessSettings.fileName)))
    }

    /// Ist im Bereich überhaupt etwas lesbar? Lokale Ausschnitte zählen nicht, siehe `excerpt`.
    public func isOpen(_ area: AgentAccess.Area) -> Bool {
        guard agents.enabled, !privacy.deviceOnly, agents[area] != .off else { return false }
        switch area {
        case .dictations: return lists.dictations
        case .captures, .meetings, .words: return true
        }
    }

    /// App-Shots stehen im Diktatverlauf und brauchen dieselbe Sperrliste
    private var appShotsOpen: Bool { isOpen(.captures) && (lists.appShots ?? lists.dictations) }
    public var readsHistory: Bool { isOpen(.dictations) || appShotsOpen }

    /// `key` = `AgentPrivacy.historyID`
    public func history(_ key: String, appShot: Bool) -> Bool {
        guard appShot ? appShotsOpen : isOpen(.dictations), !privacy.hiddenDictations.contains(key) else { return false }
        switch agents[appShot ? .captures : .dictations] {
        case .off: return false
        case .on: return true
        case .selected: return (appShot && agents.appShotsFollow) || privacy.selectedDictations?.contains(key) == true
        }
    }

    /// Ganzes Meeting. Lokale Meetings nie.
    public func meeting(_ m: Meeting, _ share: AgentShare?) -> Bool {
        guard isOpen(.meetings), AgentShareStore.canShare(m) else { return false }
        return agents.meetings == .on ? share?.isExcluded != true : share?.isActive == true
    }

    /// Ausdrücklich freigegebener Ausschnitt, auch aus einem lokalen Meeting und bei „Nur auf diesem Mac“
    public func excerpt(_ m: Meeting, _ s: TranscriptSegment) -> Bool { excerptMeetings.contains(m.id) && privacy.permits(m, s) }
    public var excerptMeetings: Set<String> { agents.enabled && agents.meetings != .off ? privacy.excerptMeetings : [] }

    public func clip(_ id: UUID) -> Bool {
        guard isOpen(.captures) else { return false }
        return agents.captures == .on ? privacy.hiddenClips?.contains(id) != true : privacy.clips.contains(id)
    }

    /// Webhook-Ereignis. `key`: Verlaufs-ID des Diktats, fehlt nur bei Zustellungen aus sehr alten Versionen.
    func event(_ resource: WebhookPermit.Resource, id: String, key: String?) -> Bool {
        switch resource {
        case .dictation:
            guard let key else { return isOpen(.dictations) && agents.dictations == .on && privacy.hiddenDictations.isEmpty }
            return history(key, appShot: privacy.isAppShot(key))
        case .meeting: return isOpen(.meetings) && (agents.meetings == .on || agents.meetingEvents)
        case .clip:
            guard isOpen(.captures) else { return false }
            return agents.captures == .on ? UUID(uuidString: id).map(clip) ?? false : agents.clipEvents
        }
    }
}
