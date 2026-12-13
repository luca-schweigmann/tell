import CryptoKit
import Foundation
import Testing
@testable import TellClips
@testable import TellCore
@testable import TellMCP
@testable import TellMeetings

/// JSON-RPC-Client über echte Pipes: schreibt eine Zeile in stdin des Servers und liest genau eine Antwortzeile aus stdout
final class StdioMCPClient: @unchecked Sendable {
    let toServer = Pipe(), fromServer = Pipe()
    var lines: AsyncStream<String>.Iterator
    private var nextID = 0

    /// Antworten auf demselben Weg wie der Server seine Eingabe liest (eigener Lese-Thread, nur `\n` trennt)
    init() { lines = MCPServer.lines(from: fromServer.fileHandleForReading).makeAsyncIterator() }

    func send(_ msg: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: msg)
        data.append(0x0A)
        try toServer.fileHandleForWriting.write(contentsOf: data)
    }

    func readLine() async throws -> String {
        try #require(await lines.next(), "Server hat stdout geschlossen")
    }

    func rpc(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        nextID += 1
        try send(["jsonrpc": "2.0", "id": nextID, "method": method, "params": params])
        let line = try await readLine()
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(obj["id"] as? Int == nextID, "Antwort gehört zur Anfrage")
        return obj
    }

    /// `tools/call` → (structuredContent, isError, Rohtext)
    func call(_ tool: String, _ args: [String: Any] = [:]) async throws -> (structured: [String: Any], isError: Bool, text: String) {
        let r = try await rpc("tools/call", ["name": tool, "arguments": args])
        let result = try #require(r["result"] as? [String: Any])
        let text = (result["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
        return (result["structuredContent"] as? [String: Any] ?? [:], result["isError"] as? Bool ?? false, text)
    }

    func close() throws { try toServer.fileHandleForWriting.close() }
}

/// Opt-in-Schalter, den in Wirklichkeit nur Tell schreibt (`mcp-access.json`)
final class AccessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = MCPAccessSettings()
    private(set) var dictationReads = 0
    var settings: MCPAccessSettings {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
    func countRead() { lock.withLock { dictationReads += 1 } }
}

/// Wave 4A (D-022): echter MCP-Server über stdio (Pipes, JSON-RPC 2.0) mit echtem verschlüsseltem Journal, echten Clips,
/// echter Verlaufsdatenbank und dem In-Memory-Index
@Suite("Wave 4A · tell-mcp über stdio: O(1)-Index, POINT/Kunde-Schloss, Clips, Bausteine, Diktat-Opt-in", .serialized)
struct Wave4AMCPStdioE2ETests {
    struct World {
        var archive: MeetingArchive
        var keys: InMemoryJournalKey
        var index: MeetingIndex
        var shares: AgentShareStore
        var clips: ClipMCPFixture.Clips
        var access: AccessBox
        var history: DictationHistory
        var server: MCPServer
    }

    static func world() async throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-w4a-\(UUID().uuidString)", isDirectory: true)
        let keys = InMemoryJournalKey()
        let archive = MeetingArchive(dir: root.appendingPathComponent("meetings", isDirectory: true), keys: keys)
        var a = SyntheticMeeting.make(profile: .privat); a.id = "privat-1"; a.title = "Podcast Vorbesprechung"
        var b = SyntheticMeeting.make(profile: .privat); b.id = "privat-2"; b.title = "Budget Yoga Kurse"
        b.startedAt = a.startedAt.addingTimeInterval(-600)
        var c = SyntheticMeeting.make(profile: .point); c.id = "point-1"; c.title = "Jour fixe Trainerteam"
        c.startedAt = a.startedAt.addingTimeInterval(-1200)
        for m in [a, b, c] { #expect(archive.save(m)) }
        let shares = AgentShareStore(url: root.appendingPathComponent("agent-shares.json"))
        _ = shares.share(a)
        _ = shares.share(b)
        try MCPServerTests.forceShare(shares, c)   // manipulierte Freigabe für POINT: bleibt trotzdem unsichtbar

        let history = DictationHistory(url: root.appendingPathComponent("history.db"))
        let t0 = 1_800_000_000.0
        history.record(app: "com.apple.Notes", mode: "notes", raw: "budget für yoga kurs planen", text: "Budget für Yoga-Kurs planen.",
                       sttMs: 40, polishMs: 1, ts: t0)
        history.record(app: "com.apple.mail", mode: "mail", raw: "mail an point team", text: "Mail an das POINT-Team wegen Schichtplan.",
                       sttMs: 40, polishMs: 1, ts: t0 + 1)
        history.record(app: "com.apple.mail", mode: "mail", raw: "angebot kunde", text: "Angebot für den Kunde Müller, Rabatt 12 Prozent.",
                       sttMs: 40, polishMs: 1, ts: t0 + 2)
        history.record(app: "com.bank.app", mode: "default", raw: "überweisung", text: "Überweisung an Yoga-Studio freigeben.",
                       sttMs: 40, polishMs: 1, ts: t0 + 3)
        history.record(app: "com.apple.Notes", mode: "notes", raw: "phoenix", text: "Projekt Phoenix Yoga Zahlen.",
                       sttMs: 40, polishMs: 1, ts: t0 + 4)

        let index = MeetingIndex(archive: archive)
        let clips = try await ClipMCPFixture.make()
        let access = AccessBox()
        let clipStore = clips.store
        let server = MCPServer(config: .init(
            meetings: { index.load() }, glossary: { LocalGlossaryData(terms: ["TellSync"], aliases: [:]) }, shares: shares,
            clips: { clipStore.list() }, enricher: ExtractiveEnricher(),
            snippets: { [MCPSnippet(id: "s1", trigger: "Kalender-Link", text: "https://cal.com/luca/30min"),
                         MCPSnippet(id: "s2", trigger: "WLAN", text: "Passwort: hunter2-example"),
                         MCPSnippet(id: "s3", trigger: "Schlüssel", text: "sk-" + "proj-8f7a6c5b4e3d2c1b0a9f")] },
            access: { access.settings }, privacy: { var p = AgentPrivacy(); p.clips = [clips.privat.id]; return p },
            dictations: { q, r, n in access.countRead(); return history.search(q, range: r, limit: n) }))
        return World(archive: archive, keys: keys, index: index, shares: shares, clips: clips, access: access, history: history, server: server)
    }

    static func ids(_ s: [String: Any], _ key: String = "meetings") -> [String] {
        (s[key] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    /// Läuft als Test der serialisierten Suite `MCPClipToolsTests` (siehe unten), damit die synthetischen Clip-Aufnahmen
    /// der Fixtures nacheinander laufen statt gleichzeitig.
    static func fullSession() async throws {
        let w = try await Self.world()
        let client = StdioMCPClient()
        let server = w.server
        let serving = Task { await server.serve(input: client.toServer.fileHandleForReading, output: client.fromServer.fileHandleForWriting) }

        // Handshake
        let hello = try await client.rpc("initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "e2e"]])
        #expect(((hello["result"] as? [String: Any])?["serverInfo"] as? [String: Any])?["name"] as? String == "tell-mcp")
        try client.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        let tools = ((try await client.rpc("tools/list"))["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        #expect(Set(tools.compactMap { $0["name"] as? String }).isSuperset(of: ["tell_get_clip", "tell_list_snippets", "tell_search_dictations"]))

        // 1. O(1)-Index: der erste Aufruf öffnet jede Datei einmal, der zweite keine
        let first = try await client.call("tell_list_meetings")
        #expect(Self.ids(first.structured) == ["privat-1", "privat-2"])
        #expect(w.index.stats.opened == 3)
        let second = try await client.call("tell_list_meetings")
        #expect(Self.ids(second.structured) == ["privat-1", "privat-2"])
        #expect(try await client.call("tell_search_meetings", ["query": "Kurse", "fields": ["title"]]).structured["count"] as? Int == 1)
        #expect(w.index.stats.opened == 3, "unveränderte .sealed-Dateien werden nicht neu entschlüsselt")
        #expect(w.index.stats.hits >= 6)

        // 2. Bearbeiten: genau diese Datei wird neu gelesen, die Änderung ist sofort sichtbar
        var edited = try #require(w.archive.meeting("privat-1"))
        edited.title = "Podcast Planung neu"
        #expect(w.archive.save(edited))
        let afterEdit = try await client.call("tell_list_meetings")
        #expect((afterEdit.structured["meetings"] as? [[String: Any]])?.first?["title"] as? String == "Podcast Planung neu")
        #expect(w.index.stats.opened == 4)

        // 3. Auf POINT schützen: sofort weg, auch im Einzelabruf und in der Suche
        var protectedMeeting = try #require(w.archive.meeting("privat-2"))
        protectedMeeting.profile = .point
        #expect(w.archive.save(protectedMeeting))
        #expect(Self.ids(try await client.call("tell_list_meetings").structured) == ["privat-1"])
        let gone = try await client.call("tell_get_meeting", ["id": "privat-2"])
        #expect(gone.isError && gone.structured["error"] as? String == "not_found")
        #expect(try await client.call("tell_search_meetings", ["query": "Kurse", "fields": ["title"]]).structured["count"] as? Int == 0)
        #expect(w.index.stats.opened == 5)

        // 4. POINT mit manipulierter Freigabe: nie sichtbar
        let point = try await client.call("tell_get_meeting", ["id": "point-1"])
        #expect(point.isError && point.structured["error"] as? String == "not_found")
        #expect(!point.text.contains("Jour fixe"))

        // 5. Löschen: sofort weg
        try w.archive.remove("privat-1")
        #expect(Self.ids(try await client.call("tell_list_meetings").structured).isEmpty)
        #expect(try await client.call("tell_get_meeting", ["id": "privat-1"]).structured["error"] as? String == "not_found")

        // 6. Clips: nur der private Clip, ohne Pfad; POINT und Kunde gibt es nicht
        let clips = try await client.call("tell_list_clips")
        #expect(Self.ids(clips.structured, "clips") == [w.clips.privat.id.uuidString])
        let clip = try await client.call("tell_get_clip", ["clip_id": w.clips.privat.id.uuidString])
        #expect(!clip.isError && clip.structured["title"] as? String == "Landingpage Review")
        let lines = (clip.structured["transcript_segments"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        #expect(lines == ["Hier oben ist der Kaufen-Knopf.", "Der Preis springt zurück."])
        #expect(!clip.text.contains(w.clips.store.root.path) && !clip.text.contains("clip.mp4") && !clip.text.contains(".tellclip"))
        for p in [w.clips.point, w.clips.kunde] {
            let locked = try await client.call("tell_get_clip", ["playback": "tell://clip/\(p.id.uuidString)"])
            #expect(locked.isError && locked.structured["error"] as? String == "not_found")
            #expect(!locked.text.contains("Nord"))
        }
        // Schnitt: ein Abschnitt über den neuen Anfang fällt ganz weg, der Rest beginnt bei 0,5 s
        try w.clips.store.modify(w.clips.privat) { m in m.trim.setStart(0.5) }
        let trimmed = try await client.call("tell_get_clip", ["clip_id": w.clips.privat.id.uuidString])
        let cut = trimmed.structured["transcript_segments"] as? [[String: Any]] ?? []
        #expect(cut.compactMap { $0["text"] as? String } == ["Der Preis springt zurück."])
        #expect(cut.first?["t"] as? Double == 0.5)

        // 7. Textbausteine ohne Zugangsdaten
        let snippets = try await client.call("tell_list_snippets")
        #expect(snippets.structured["count"] as? Int == 1 && snippets.structured["withheld"] as? Int == 2)
        #expect(!snippets.text.contains("hunter2") && !snippets.text.contains("sk-proj"))
        #expect(try await client.call("tell_get_glossary").structured["terms"] as? [String] == ["TellSync"])

        // 8. Diktatverlauf: aus = 0 Einträge und ehrlicher Hinweis, die Datenbank wird nicht einmal gelesen
        let off = try await client.call("tell_search_dictations", ["query": "Yoga"])
        #expect(off.structured["enabled"] as? Bool == false && off.structured["count"] as? Int == 0)
        #expect((off.structured["hint"] as? String)?.contains("ist aus") == true)
        #expect(w.access.dictationReads == 0)

        // Firmenname kommt als eigenes Lokal-Label aus Tell, nicht fest eingebaut
        w.access.settings = MCPAccessSettings(dictations: true, protectedApps: ["com.bank.app"], protectedLabels: ["Phoenix", "POINT"])
        let recent = try await client.call("tell_search_dictations")
        let texts = (recent.structured["dictations"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        #expect(texts == ["Budget für Yoga-Kurs planen."], "POINT, Kunde, geschützte App und eigenes Label fehlen: \(texts)")
        #expect(try await client.call("tell_search_dictations", ["query": "yoga"]).structured["count"] as? Int == 1)
        for q in ["Schichtplan", "Müller", "Überweisung", "Phoenix"] {
            #expect(try await client.call("tell_search_dictations", ["query": q]).structured["count"] as? Int == 0, "\(q)")
        }
        w.access.settings = MCPAccessSettings()
        #expect(try await client.call("tell_search_dictations", ["query": "Yoga"]).structured["count"] as? Int == 0)

        // 9. Schlüssel weg: der Index verwirft alles, nichts bleibt lesbar
        w.keys.revoke()
        #expect(Self.ids(try await client.call("tell_list_meetings").structured).isEmpty)

        // EOF auf stdin beendet den Server; danach stdout schließen, damit auch der Lese-Thread des Clients endet
        try client.close()
        await serving.value
        try client.fromServer.fileHandleForWriting.close()
        #expect(await client.lines.next() == nil)
    }

    /// Schlüsselbund, dessen Schlüssel sich tauschen lässt (wie ein neu angelegter Journal-Schlüssel)
    final class SwapKey: JournalKeyStore, @unchecked Sendable {
        let lock = NSLock()
        var current: SymmetricKey? = SymmetricKey(size: .bits256)
        func key() -> SymmetricKey? { lock.withLock { current } }
    }

    @Test("Index: Schlüsselwechsel verwirft den Cache, unlesbare Dateien zählen nicht und kosten nur einmal")
    func indexKeyChangeAndCorrupt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-idx-\(UUID().uuidString)", isDirectory: true)
        let k1 = SwapKey()
        let archive = MeetingArchive(dir: dir, keys: k1)
        var m = SyntheticMeeting.make(profile: .privat); m.id = "m-1"
        #expect(archive.save(m))
        try Data("kaputt".utf8).write(to: archive.url("m-2"))
        let index = MeetingIndex(archive: archive)
        #expect(index.load().map(\.id) == ["m-1"])
        #expect(index.load().map(\.id) == ["m-1"])
        #expect(index.stats.opened == 2, "die kaputte Datei wird nicht bei jedem Aufruf neu geprüft")

        // neuer Schlüssel: der Index verwirft alles, prüft jede Datei neu und liefert nichts mit dem alten Schlüssel Gelesene
        k1.lock.withLock { k1.current = SymmetricKey(size: .bits256) }
        #expect(index.load().isEmpty)
        #expect(index.stats.opened == 4)
        // Schlüssel entzogen: maßgeblich wie `loadAll`, nichts lesbar, nichts im Cache
        k1.lock.withLock { k1.current = nil }
        #expect(index.load().isEmpty)
    }
}


extension MCPClipToolsTests {
    @Test("Wave 4A · echter stdio-Lauf: Index-Treffer, sofortige Aktualisierung, Schloss, Clips, Bausteine, Diktat-Opt-in")
    func wave4AStdioSession() async throws {
        try await Wave4AMCPStdioE2ETests.fullSession()
    }
}
