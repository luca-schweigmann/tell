import CryptoKit
import Foundation
import TellCore
import TellMeetings

/// Die Erkennung bleibt lokal. Sync setzt zusätzlich einen gekoppelten Tresor voraus.
/// Ein Freigabebeleg öffnet nur die lokale Leseschnittstelle und ändert nie das Profil.
public struct AgentPrivacy: Codable, Sendable, Equatable {
    public var deviceOnly = false
    public var recognition: String { "on_device" }
    public var sync: String { deviceOnly ? "disabled" : "optional_e2ee" }
    public var agentAccess: String { deviceOnly ? "explicit_excerpts" : "by_permission" }

    public var clips: Set<UUID> = []
    public var hiddenDictations: Set<String> = []
    /// Einzeln freigegebene Verlaufseinträge (Diktate und App-Shots). Ob sie zählen, entscheidet `AgentGate`.
    public var selectedDictations: Set<String>?
    /// Ausgenommene Videos, solange der ganze Bereich an ist
    public var hiddenClips: Set<UUID>?
    public var appShots: [Int: Double] = [:]
    private var excerpts: [String: Set<String>] = [:]
    public var excerptMeetings: Set<String> { Set(excerpts.keys) }

    public init() {}

    func isAppShot(_ key: String) -> Bool { appShots.contains { Self.historyID($0.key, $0.value) == key } }

    // SQLite kann eine gelöschte ID erneut vergeben.
    public static func historyID(_ id: Int, _ ts: Double) -> String { "\(id)-\(ts.bitPattern)" }

    /// Kein Transkript in der Freigabedatei. Auch eine Korrektur bei gleicher Segment-ID
    /// braucht eine neue Freigabe. Das Journal speichert den Start als ganze UTC-Sekunde.
    private static func digest(_ m: Meeting, _ s: TranscriptSegment) -> String? {
        guard m.endedAt != nil, m.profile.capabilities.networkAllowlist.isEmpty,
              s.t0.isFinite, s.t1.isFinite, s.t0 >= 0, s.t1 >= s.t0 else { return nil }
        let fields = [m.id, m.profile.rawValue, String(floor(m.startedAt.timeIntervalSince1970)),
                      s.id, String(s.t0.bitPattern), String(s.t1.bitPattern), s.text]
        guard let bytes = try? JSONEncoder().encode(fields) else { return nil }
        return Data(SHA256.hash(data: bytes)).base64EncodedString()
    }

    public func permits(_ m: Meeting, _ s: TranscriptSegment) -> Bool {
        guard let grants = excerpts[m.id], let key = Self.digest(m, s) else { return false }
        return grants.contains(key)
    }

    public enum Failure: Error { case invalidExcerpt }

    public mutating func revoke(_ m: Meeting, _ s: TranscriptSegment) {
        guard let key = Self.digest(m, s) else { return }
        excerpts[m.id]?.remove(key)
        if excerpts[m.id]?.isEmpty == true { revokeExcerpts(m.id) }
    }

    public mutating func grant(_ m: Meeting, _ s: TranscriptSegment) throws {
        guard m.segment(s.id) == s, let key = Self.digest(m, s) else { throw Failure.invalidExcerpt }
        excerpts[m.id, default: []].insert(key)
    }

    public mutating func revokeExcerpts(_ id: String) { excerpts[id] = nil }
}

/// Die App ist der einzige Schreiber. MCP und CLI lesen vor jedem Aufruf erneut.
/// Unlesbare Datei sperrt auch den Sync. Ein Schreibfehler wird nie als Widerruf quittiert.
public struct AgentPrivacyStore: Sendable {
    public let url: URL
    public init(home: URL = TellHome.url) {
        url = home.appendingPathComponent("agent-privacy.json")
    }

    private func read() throws -> AgentPrivacy {
        do { return try JSONDecoder().decode(AgentPrivacy.self, from: Data(contentsOf: url)) }
        catch CocoaError.fileReadNoSuchFile { return AgentPrivacy() }
    }

    public func load() -> AgentPrivacy {
        do { return try read() }
        catch {
            var locked = AgentPrivacy()
            locked.deviceOnly = true
            return locked
        }
    }

    public func update(_ change: (inout AgentPrivacy) throws -> Void) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(url.path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { flock(fd, LOCK_UN) }
        var state = try read()
        try change(&state)
        let bytes = try JSONEncoder().encode(state)
        let tmp = dir.appendingPathComponent(".\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: bytes, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        guard rename(tmp.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
