import CryptoKit
import Foundation
import TellCore

/// Freigabe einzelner Meetings für den eigenen Agenten (D-006, Astra 29.11. Abschnitt 2).
///
/// Ein Agent sieht über `tell-mcp` nur Meetings, die Luca ausdrücklich freigegeben hat. Alles andere ist für ihn
/// nicht vorhanden: nicht in Listen, nicht in der Suche, nicht in Zählern. Ein Widerruf gilt sofort, weil jeder
/// Zugriff die Datei frisch liest (auch ein schon laufender `tell-mcp`-Prozess). Bereits gelesener Klartext bleibt
/// beim Empfänger, das kann Tell nicht zurückholen.
///
/// POINT und Kunde (leere Host-Liste) lassen sich hier nicht freigeben. Selbst ein von Hand eingetragener Eintrag
/// zählt für sie nur, wenn der Mensch den Server mit `--include-protected` (Empfänger bleibt lokal) gestartet hat.
///
/// Datei: `<TellHome>/data/meetings/agent-shares.json`, 0600, nur IDs, Zeiten, Revision und Prüfsumme. Kein Inhalt.
public struct AgentShare: Codable, Sendable, Hashable {
    public var meetingID: String
    public var sharedAt: Date
    public var revokedAt: Date?
    /// Inhaltsrevision ab 1. Steigt, sobald sich der Inhalt des freigegebenen Meetings ändert.
    public var revision: Int
    /// SHA-256 (gekürzt) über Titel, Notizen, Segmente und Marker der Revision
    public var fingerprint: String

    /// Beendet, weil der ganze Bereich ausging, nicht weil dieses Meeting ausgenommen wurde
    public var endedWithArea: Bool?
    public var revokedByDeletion: Bool?

    public var isActive: Bool { revokedAt == nil }
    /// Ausdrücklich ausgenommen: bleibt auch bei eingeschaltetem Bereich unsichtbar
    public var isExcluded: Bool { revokedAt != nil && endedWithArea != true }
}

public enum AgentShareState: Sendable, Equatable {
    case shared(AgentShare)
    case revoked(at: Date)
    case never
}

public enum AgentShareError: Error, Sendable, Equatable {
    /// POINT/Kunde bleiben lokal
    case protectedProfile
    case saveFailed
}

public final class AgentShareStore: @unchecked Sendable {
    public static let defaultURL = TellHome.url.appendingPathComponent("data/meetings/agent-shares.json")
    public static let linkScheme = "tell"

    public let url: URL
    private let lock = NSLock()

    public init(url: URL = AgentShareStore.defaultURL) { self.url = url }

    /// Stabile Lock-Datei neben der Freigabedatei (0600). Sie wird nie ersetzt oder gelöscht, damit App, CLI und jeder
    /// `tell-mcp`-Prozess dieselbe Datei sperren (die Freigabedatei selbst wird beim Schreiben per Umbenennen ausgetauscht).
    public var lockURL: URL { url.deletingLastPathComponent().appendingPathComponent(".agent-shares.lock") }

    /// Read-Modify-Write prozessübergreifend exklusiv: `flock(LOCK_EX)` auf `lockURL`, dazu das `NSLock` für Threads.
    /// So überschreibt ein MCP-Abruf (`revision`) nie einen gleichzeitigen Widerruf aus der App. `nil` = Sperre nicht zu
    /// bekommen (Ordner oder Lock-Datei nicht anlegbar): dann wird nichts geschrieben.
    private func exclusive<T>(_ body: () -> T) -> T? {
        lock.withLock {
            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
                else { return nil }
            }
            let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            _ = fchmod(fd, 0o600)
            while flock(fd, LOCK_EX) != 0 {
                guard errno == EINTR else { return nil }
            }
            defer { flock(fd, LOCK_UN) }
            return body()
        }
    }

    // MARK: Lesen (jedes Mal frisch von der Platte, damit ein Widerruf sofort gilt)

    public struct File: Codable { var schema = 1; public var shares: [AgentShare] = [] }

    /// Nur eine fehlende Datei heißt „nie freigegeben“. Lese- oder Rechtefehler und eine kaputte Datei werden geworfen:
    /// Lesende behandeln sie fail-closed (nichts sichtbar), Schreibende (`share`, `revoke`) melden Misserfolg, damit ein
    /// Widerruf nie still als erledigt gilt.
    private func read() throws -> [String: AgentShare] {
        let data: Data
        do { data = try Data(contentsOf: url) } catch where GranolaBundleExporter.isMissing(error) { return [:] }
        let f = try MeetingArchive.decoder.decode(File.self, from: data)
        guard f.schema == 1, Set(f.shares.map(\.meetingID)).count == f.shares.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Dictionary(uniqueKeysWithValues: f.shares.map { ($0.meetingID, $0) })
    }

    /// Lesen für Abfragen: unlesbar = nichts freigegeben (fail-closed)
    private func visible() -> [String: AgentShare] { (try? read()) ?? [:] }

    /// Nur innerhalb von `exclusive` aufrufen (Ordner existiert dort schon)
    private func write(_ all: [String: AgentShare]) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let f = File(shares: all.values.sorted { $0.meetingID < $1.meetingID })
        guard let data = try? MeetingArchive.encoder.encode(f) else { return false }
        let tmp = dir.appendingPathComponent(".agent-shares.tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        if fm.fileExists(atPath: url.path) {
            return (try? fm.replaceItemAt(url, withItemAt: tmp)) != nil
        }
        return (try? fm.moveItem(at: tmp, to: url)) != nil
    }

    public func all() -> [AgentShare] { lock.withLock { visible().values.sorted { $0.sharedAt < $1.sharedAt } } }

    /// Ein konsistenter Stand für den ganzen Abruf. Eine defekte Sperrliste ist ein Fehler.
    public func checkedRecords() throws -> [String: AgentShare] { try lock.withLock { try read() } }

    public func records() -> [String: AgentShare] { lock.withLock { visible() } }
    /// Bei pauschaler Freigabe ist eine unlesbare Ausschlussliste kein leerer Altbestand.
    public func isNotExcluded(_ meetingID: String) throws -> Bool {
        try lock.withLock { try read()[meetingID]?.isExcluded != true }
    }

    public func record(_ meetingID: String) -> AgentShare? { records()[meetingID] }

    public func state(_ meetingID: String) -> AgentShareState {
        guard let s = lock.withLock({ visible()[meetingID] }) else { return .never }
        if let r = s.revokedAt { return .revoked(at: r) }
        return .shared(s)
    }

    public func isShared(_ meetingID: String) -> Bool {
        if case .shared = state(meetingID) { return true }
        return false
    }

    /// Darf dieses Meeting überhaupt freigegeben werden? POINT/Kunde nie (Profil mit leerer Host-Liste).
    public static func canShare(_ m: Meeting) -> Bool { !MeetingAgentJSON.isProtected(m.profile) }

    /// Auch eine alte Freigabe darf den aktuellen Profilschutz nicht überstimmen.
    public func isVisible(_ m: Meeting, includeProtected _: Bool) -> Bool {
        Self.canShare(m) && isShared(m.id)
    }

    // MARK: Schreiben (nur die App und die CLI, nie ein MCP-Tool)

    @discardableResult
    public func share(_ m: Meeting, at now: Date = Date()) -> Result<AgentShare, AgentShareError> {
        guard Self.canShare(m) else { return .failure(.protectedProfile) }
        return exclusive { () -> Result<AgentShare, AgentShareError> in
            guard var all = try? read() else { return .failure(.saveFailed) }
            let fp = Self.fingerprint(m)
            var s = all[m.id] ?? AgentShare(meetingID: m.id, sharedAt: now, revokedAt: nil, revision: 1, fingerprint: fp)
            if s.revokedAt != nil {
                s.sharedAt = now
                s.revokedAt = nil
                s.endedWithArea = nil
                s.revokedByDeletion = nil
            }
            if s.fingerprint != fp { s.revision += 1; s.fingerprint = fp }
            all[m.id] = s
            return write(all) ? .success(s) : .failure(.saveFailed)
        } ?? .failure(.saveFailed)
    }

    /// Sofort-Widerruf. true = ab jetzt liefert jeder Abruf `access_revoked`.
    @discardableResult
    public func revoke(_ meetingID: String, at now: Date = Date(), deletion: Bool = false) -> Bool {
        exclusive {
            // unlesbar ist nicht „nie freigegeben“: Misserfolg, `MeetingCleanup` behält die Aufgabe
            guard var all = try? read() else { return false }
            guard var s = all[meetingID] else { return true }
            guard s.revokedAt == nil else { return true }
            s.revokedAt = now
            s.revokedByDeletion = deletion ? true : nil
            all[meetingID] = s
            return write(all)
        } ?? false
    }

    /// Ein Meeting ausnehmen, auch wenn es nie einzeln freigegeben war (der ganze Bereich ist an)
    @discardableResult
    public func exclude(_ m: Meeting, at now: Date = Date()) -> Bool {
        exclusive {
            guard var all = try? read() else { return false }
            var s = all[m.id] ?? AgentShare(meetingID: m.id, sharedAt: now, revokedAt: nil, revision: 1, fingerprint: Self.fingerprint(m))
            s.revokedByDeletion = nil
            if !s.isExcluded { s.revokedAt = now; s.endedWithArea = nil }
            all[m.id] = s
            return write(all)
        } ?? false
    }

    /// Der ganze Bereich geht aus: alle Einzelfreigaben enden, Ausgenommenes bleibt ausgenommen
    public func endAll(at now: Date = Date()) -> Bool {
        exclusive {
            guard var all = try? read() else { return false }
            guard all.values.contains(where: \.isActive) else { return true }
            for (id, s) in all where s.isActive { all[id]?.revokedAt = now; all[id]?.endedWithArea = true }
            return write(all)
        } ?? false
    }

    /// Aktuelle Revision eines freigegebenen Meetings. Hat sich der Inhalt geändert, steigt sie (und wird gesichert).
    /// nil = nicht (mehr) freigegeben.
    /// Läuft unter derselben prozessübergreifenden Sperre wie `revoke`: ein Widerruf, der während dieses Abrufs gesichert
    /// wird, kommt entweder vorher (dann `nil`) oder bleibt nach dem Schreiben erhalten. Ohne Sperre: `nil` (fail-closed).
    /// `wholeArea`: alle Meetings sind freigegeben, ein noch unbekanntes bekommt hier seinen Eintrag.
    public func revision(for m: Meeting, wholeArea: Bool = false) -> Int? {
        exclusive { () -> Int? in
            guard var all = try? read() else { return nil }
            let fp = Self.fingerprint(m)
            if wholeArea, Self.canShare(m), all[m.id]?.isExcluded != true, all[m.id]?.isActive != true {
                var s = all[m.id] ?? AgentShare(meetingID: m.id, sharedAt: Date(), revokedAt: nil, revision: 1, fingerprint: fp)
                s.revokedAt = nil; s.endedWithArea = nil
                all[m.id] = s
                guard write(all) else { return nil }
            }
            guard var s = all[m.id], s.revokedAt == nil else { return nil }
            if s.fingerprint != fp {
                s.revision += 1; s.fingerprint = fp; all[m.id] = s
                _ = write(all)
            }
            return s.revision
        } ?? nil
    }

    // MARK: Prüfsumme und Zitat-Adresse

    public static func fingerprint(_ m: Meeting) -> String {
        var h = SHA256()
        func add(_ s: String) { h.update(data: Data(s.utf8)); h.update(data: Data([0])) }
        add(m.id); add(m.title)
        for n in m.notes { add(n.id); add(n.text) }
        for s in m.segments { add(s.id); add(s.text); add(String(s.t0)); add(String(s.t1)) }
        for k in m.markers { add(k.kind.rawValue); add(String(k.t)); add(k.detail) }
        return h.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// `tell://meeting/<id>/<seg>?rev=<n>`: öffnet in Tell genau diese Stelle. Enthält keine Zugangsdaten.
    public static func quoteLink(meeting: String, segment: String, revision: Int) -> String {
        "\(linkScheme)://meeting/\(escape(meeting))/\(escape(segment))?rev=\(revision)"
    }

    public struct Link: Sendable, Equatable {
        public var meeting: String
        public var segment: String?
        public var revision: Int?
    }

    /// Liest `tell://meeting/<id>[/<seg>][?rev=<n>]`. nil = keine Meeting-Adresse.
    public static func parse(_ url: URL) -> Link? {
        guard url.scheme == linkScheme, url.host == "meeting" else { return nil }
        // percentEncodedPath: erst teilen, dann je Teil einmal dekodieren (`url.path` würde „%2F“ und „%25“ vorher auflösen)
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let parts = (comps?.percentEncodedPath ?? "").split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
        guard let id = parts.first, !id.isEmpty else { return nil }
        let rev = comps?.queryItems?.first { $0.name == "rev" }?.value.flatMap(Int.init)
        return Link(meeting: id, segment: parts.count > 1 ? parts[1] : nil, revision: rev)
    }

    static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? s
    }
}

// MARK: Zitat-Antwort (Astra-Vertrag `meeting.quote`)

extension MeetingAgentJSON {
    public static let quoteSchema = 1

    /// `mic` / `system` / `room`: Herkunft des Audios, nicht der Sprecher
    public static func channel(_ s: TranscriptSegment) -> String {
        switch s.source { case .microphone: "mic"; case .system: "system"; case .room: "room" }
    }

    /// Ein wörtliches Zitat mit Zeit, Spur, Sprecher-Label und Adresse, die die Stelle in Tell öffnet.
    /// `revision` kommt aus `AgentShareStore.revision(for:)`.
    public static func quote(_ m: Meeting, segment s: TranscriptSegment, revision: Int) -> [String: Any] {
        guard AgentShareStore.canShare(m), m.segment(s.id) == s else { return [:] }
        return [
            "schema": quoteSchema, "kind": "meeting.quote", "meeting": m.id, "revision": revision, "segment": s.id,
            "start_ms": Int((s.t0 * 1000).rounded()), "end_ms": Int((s.t1 * 1000).rounded()),
            "channel": channel(s), "speaker_label": speaker(s), "text": s.text, "source": "transcript",
            "playback": AgentShareStore.quoteLink(meeting: m.id, segment: s.id, revision: revision),
        ]
    }
}
