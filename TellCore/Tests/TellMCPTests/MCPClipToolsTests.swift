import CoreGraphics
import Foundation
import Testing
@testable import TellClips
@testable import TellCore
@testable import TellMCP
@testable import TellMeetings

/// Echte, synthetisch aufgenommene Clips (H.264) für privat, POINT und Kunde
enum ClipMCPFixture {
    struct Clips {
        var store: ClipStore
        var privat: ClipPackage
        var point: ClipPackage
        var kunde: ClipPackage
    }

    static func record(_ profile: MeetingPrivacyProfile, title: String, segments: [ClipTranscriptSegment], created: Date,
                       store: ClipStore) async throws -> ClipPackage {
        var s = ClipSynth.Script()
        s.seconds = 2.5
        s.camera = nil
        s.flashes = []
        s.profile = profile
        s.title = title
        s.clicks = [(0.9, CGPoint(x: 0.62, y: 0.34))]
        s.marks = [(1.2, [.arrow(start: CGPoint(x: 0.3, y: 0.3), end: CGPoint(x: 0.55, y: 0.42))])]
        var p = try await ClipSynth.record(s, store: store)
        try store.saveTranscript(segments, for: p)
        p.manifest.markers = ClipTranscript.annotate(p.manifest.markers, with: segments)
        p.manifest.transcript = .ready
        p.manifest.createdAt = created
        try store.update(p)
        return p
    }

    static func make() async throws -> Clips {
        let store = ClipStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("tell-mcp-clips-\(UUID().uuidString)", isDirectory: true), keys: InMemoryJournalKey())
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let privat = try await record(.privat, title: "Landingpage Review",
                                      segments: [ClipTranscriptSegment(start: 0.2, end: 1.0, text: "Hier oben ist der Kaufen-Knopf."),
                                                 ClipTranscriptSegment(start: 1.0, end: 2.0, text: "Der Preis springt zurück.")],
                                      created: now, store: store)
        let point = try await record(.point, title: "Trainerplan Standort Nord Geheim",
                                     segments: [ClipTranscriptSegment(start: 0.2, end: 2.0, text: "Gehalt Trainer Müller Standort Nord")],
                                     created: now.addingTimeInterval(-60), store: store)
        let kunde = try await record(.kunde, title: "Angebot Kunde Nord",
                                     segments: [ClipTranscriptSegment(start: 0.2, end: 2.0, text: "Rabatt Kunde Nord vertraulich")],
                                     created: now.addingTimeInterval(-120), store: store)
        return Clips(store: store, privat: privat, point: point, kunde: kunde)
    }

    static func server(_ f: Clips, protected: Bool = false, clips: (@Sendable () -> [ClipPackage])? = nil) -> MCPServer {
        let store = f.store
        return MCPServer(config: .init(includeProtected: protected, meetings: { [] }, glossary: { LocalGlossaryData(terms: [], aliases: [:]) },
                                       shares: MCPServerTests.tempShares(), clips: clips ?? { store.list() },
                                       privacy: { var p = AgentPrivacy(); p.clips = [f.privat.id, f.point.id, f.kunde.id]; return p }))
    }
}

@Suite("tell-mcp: Clip-Tools mit POINT/Kunde-Schloss", .serialized)
struct MCPClipToolsTests {
    static func raw(_ s: MCPServer, _ tool: String, _ args: [String: Any]) async throws -> (String, [String: Any]) {
        let msg: [String: Any] = ["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": tool, "arguments": args]]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: msg), as: UTF8.self)
        let reply = try #require(await s.handle(line: line))
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
        return (reply, try #require(obj["result"] as? [String: Any]))
    }

    static func structured(_ s: MCPServer, _ tool: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let (_, r) = try await raw(s, tool, args)
        #expect(r["isError"] as? Bool == false)
        return try #require(r["structuredContent"] as? [String: Any])
    }

    @Test("Schemas: Pflichtfelder, nur lesend, kein Schalter für geschützte Profile")
    func schemas() throws {
        let tools = MCPServer.clipTools
        #expect(tools.compactMap { $0["name"] as? String } == ["tell_list_clips", "tell_search_clips", "tell_get_clip_frame"])
        let frame = try #require(tools.first { $0["name"] as? String == "tell_get_clip_frame" })
        let schema = try #require(frame["inputSchema"] as? [String: Any])
        #expect(schema["required"] as? [String] == ["clip_id", "timestamp_s"])
        let props = try #require(schema["properties"] as? [String: Any])
        #expect(props.keys.allSatisfy { !$0.contains("protected") && !$0.contains("profile") })
        #expect(tools.allSatisfy { ($0["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true })
    }

    @Test("Clip-Freigabe gilt für alle Tools, Widerruf auch für Bild und gemeinsame Suche")
    func clipGrant() async throws {
        let f = try await ClipMCPFixture.make()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentPrivacyStore(home: root)
        var config = ClipMCPFixture.server(f, protected: true).config
        config.privacy = { store.load() }
        let server = MCPServer(config: config)
        let id = f.privat.id.uuidString
        let args = ["type": "clip", "query": "Preis"]
        #expect(try await Self.structured(server, "tell_search", args)["count"] as? Int == 0)
        try store.update { $0.clips.insert(f.privat.id) }
        let result = try await Self.structured(server, "tell_search", args)
        let hits = try #require(result["hits"] as? [[String: Any]])
        #expect(hits.count == 1 && hits.first?["at_unix"] as? Double == f.privat.manifest.createdAt.timeIntervalSince1970 + 1)
        #expect((hits.first?["id"] as? String)?.hasPrefix("clip/\(id)/segment/") == true)
        try store.update { $0.clips.remove(f.privat.id) }
        #expect(try await Self.structured(server, "tell_search", args)["count"] as? Int == 0)
        #expect(try await Self.structured(server, "tell_list_clips")["total"] as? Int == 0)
        #expect(try await MCPServerTests.callError(server, "tell_get_clip", ["clip_id": id])["error"] as? String == "not_found")
        #expect(try await MCPServerTests.callError(server, "tell_get_clip_frame", ["clip_id": id, "timestamp_s": 1])["error"] as? String == "not_found")
    }

    @Test("list_clips: privat mit Titel, Dauer, Markern und Zitat; POINT/Kunde fehlen ganz (kein Zähler, keine ID)")
    func listDefault() async throws {
        let f = try await ClipMCPFixture.make()
        let s = ClipMCPFixture.server(f)
        let (reply, r) = try await Self.raw(s, "tell_list_clips", [:])
        let d = try #require(r["structuredContent"] as? [String: Any])
        #expect(d["total"] as? Int == 1)
        let clips = try #require(d["clips"] as? [[String: Any]])
        #expect(clips.count == 1)
        let c = clips[0]
        #expect(c["id"] as? String == f.privat.id.uuidString && c["title"] as? String == "Landingpage Review")
        #expect(c["marker_count"] as? Int == 1 && c["click_count"] as? Int == 1 && c["profile"] as? String == "privat")
        #expect(abs((c["duration_s"] as? Double ?? 0) - 2.5) < 0.11)
        let markers = try #require(c["markers"] as? [[String: Any]])
        #expect(markers.first?["quote"] as? String == "Der Preis springt zurück.")
        for secret in [f.point.id.uuidString, f.kunde.id.uuidString, "Standort Nord", "Kunde Nord"] {
            #expect(!reply.contains(secret), "\(secret) taucht auf")
        }
    }

    @Test("list_clips mit --include-protected: auch keine Metadaten lokaler Clips")
    func listProtectedStillHidden() async throws {
        let f = try await ClipMCPFixture.make()
        let (reply, r) = try await Self.raw(ClipMCPFixture.server(f, protected: true), "tell_list_clips", [:])
        let d = try #require(r["structuredContent"] as? [String: Any])
        let clips = try #require(d["clips"] as? [[String: Any]])
        #expect(clips.count == 1)
        #expect(!reply.contains(f.point.id.uuidString) && !reply.contains(f.kunde.id.uuidString))
        for secret in ["Standort Nord", "Kunde Nord", "Gehalt", "vertraulich"] { #expect(!reply.contains(secret), "\(secret)") }
        let only = try await Self.structured(ClipMCPFixture.server(f, protected: true), "tell_list_clips", ["profile": "point"])
        #expect((only["clips"] as? [[String: Any]])?.count == 0)
    }

    @Test("search_clips: findet Transkript, Titel und Marker-Zitat im privaten Clip; POINT/Kunde nie, auch nicht mit Startflag")
    func search() async throws {
        let f = try await ClipMCPFixture.make()
        let s = ClipMCPFixture.server(f)
        let hits = try await Self.structured(s, "tell_search_clips", ["query": "preis ZURUCK"])
        let list = try #require(hits["hits"] as? [[String: Any]])
        #expect(Set(list.compactMap { $0["field"] as? String }) == ["transcript", "marker"])
        let tr = try #require(list.first { $0["field"] as? String == "transcript" })
        #expect(tr["clip_id"] as? String == f.privat.id.uuidString && tr["quote"] as? String == "Der Preis springt zurück.")
        #expect((tr["playback"] as? String)?.hasPrefix("tell://clip/\(f.privat.id.uuidString)?t=") == true)
        #expect((try await Self.structured(s, "tell_search_clips", ["query": "landingpage", "fields": ["title"]])["count"] as? Int) == 1)
        for protected in [false, true] {
            let srv = ClipMCPFixture.server(f, protected: protected)
            for q in ["Standort Nord", "Gehalt", "Kunde Nord", "vertraulich", "Trainerplan"] {
                let (reply, r) = try await Self.raw(srv, "tell_search_clips", ["query": q])
                #expect((r["structuredContent"] as? [String: Any])?["count"] as? Int == 0, "\(q)")
                #expect(!reply.contains(f.point.id.uuidString) && !reply.contains(f.kunde.id.uuidString))
            }
        }
    }

    @Test("get_clip_frame: echtes JPEG/PNG mit Markierung, Zitat und Marker an der Stelle, max_width eingehalten")
    func frame() async throws {
        let f = try await ClipMCPFixture.make()
        let s = ClipMCPFixture.server(f)
        let (_, r) = try await Self.raw(s, "tell_get_clip_frame", ["clip_id": f.privat.id.uuidString, "timestamp_s": 1.4, "max_width": 640])
        #expect(r["isError"] as? Bool == false)
        let content = try #require(r["content"] as? [[String: Any]])
        let img = try #require(content.first { $0["type"] as? String == "image" })
        #expect(img["mimeType"] as? String == "image/jpeg")
        let data = try #require(Data(base64Encoded: img["data"] as? String ?? ""))
        #expect(data.starts(with: [0xFF, 0xD8, 0xFF]))
        let d = try #require(r["structuredContent"] as? [String: Any])
        #expect(d["width"] as? Int == 640 && d["height"] as? Int == 360 && d["bytes"] as? Int == data.count)
        #expect(d["quote"] as? String == "Der Preis springt zurück.")
        #expect((d["marker"] as? [String: Any])?["number"] as? Int == 1)
        #expect(d["image"] == nil && d["data"] == nil, "keine Bilddaten im structuredContent")
        let (_, png) = try await Self.raw(s, "tell_get_clip_frame", ["clip_id": f.privat.id.uuidString, "timestamp_s": 0, "format": "png", "style": "warmStone"])
        let pngData = try #require(Data(base64Encoded: ((png["content"] as? [[String: Any]])?.first?["data"] as? String) ?? ""))
        #expect(pngData.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        let out = try await MCPServerTests.callError(s, "tell_get_clip_frame", ["clip_id": f.privat.id.uuidString, "timestamp_s": 99])
        #expect(out["error"] as? String == "out_of_range")
        let missing = try await MCPServerTests.callError(s, "tell_get_clip_frame", ["clip_id": UUID().uuidString, "timestamp_s": 1])
        #expect(missing["error"] as? String == "not_found")
    }

    @Test("get_clip_frame POINT/Kunde: hart abgelehnt (not_found bzw. local_only), 0 Byte Bilddaten, auch bei umgebautem Paket")
    func frameLocked() async throws {
        let f = try await ClipMCPFixture.make()
        for (protected, code) in [(false, "not_found"), (true, "not_found")] {
            let s = ClipMCPFixture.server(f, protected: protected)
            for p in [f.point, f.kunde] {
                let (reply, r) = try await Self.raw(s, "tell_get_clip_frame", ["clip_id": p.id.uuidString, "timestamp_s": 1.4])
                #expect(r["isError"] as? Bool == true)
                #expect((r["structuredContent"] as? [String: Any])?["error"] as? String == code)
                #expect(!((r["content"] as? [[String: Any]]) ?? []).contains { $0["type"] as? String == "image" })
                #expect(!reply.contains("/9j/") && !reply.contains("iVBOR"), "kein JPEG/PNG im Text")
            }
        }
        // Liste liefert ein im Speicher auf privat umgebautes POINT-Paket: das Siegel belegt POINT, der Clip bleibt unsichtbar
        var forged = f.point
        forged.manifest.profile = .privat
        let list: [ClipPackage] = [forged]
        let s = ClipMCPFixture.server(f, clips: { list })
        let (reply, r) = try await Self.raw(s, "tell_get_clip_frame", ["clip_id": forged.id.uuidString, "timestamp_s": 1.4])
        #expect((r["structuredContent"] as? [String: Any])?["error"] as? String == "not_found")
        #expect(!reply.contains("/9j/"))
    }

    @Test("Astra P1 #1: Manifest auf der Platte auf privat umgeschrieben: list/search/frame sperren wie POINT/Kunde",
          arguments: [MeetingPrivacyProfile.point, .kunde])
    func tamperedManifestOnDisk(_ profile: MeetingPrivacyProfile) async throws {
        let f = try await ClipMCPFixture.make()
        let victim = profile == .point ? f.point : f.kunde
        var m = victim.manifest
        m.profile = .privat
        try f.store.writeManifest(m, in: victim.url)
        let reloaded = try #require(f.store.load(victim.url))
        #expect(reloaded.manifest.profile == .privat && reloaded.sealedProfile == profile && reloaded.lockMarked)
        let secret = profile == .point ? "Gehalt" : "Rabatt"
        for protected in [false, true] {
            let s = ClipMCPFixture.server(f, protected: protected)
            let (listReply, list) = try await Self.raw(s, "tell_list_clips", [:])
            let clips = try #require((list["structuredContent"] as? [String: Any])?["clips"] as? [[String: Any]])
            let row = clips.first { $0["id"] as? String == victim.id.uuidString }
            #expect(row == nil)
            #expect(!listReply.contains(victim.manifest.displayTitle) && !listReply.contains(secret))
            let hits = try await Self.structured(s, "tell_search_clips", ["query": secret])
            #expect(hits["count"] as? Int == 0)
            let (reply, r) = try await Self.raw(s, "tell_get_clip_frame", ["clip_id": victim.id.uuidString, "timestamp_s": 1.4])
            #expect((r["structuredContent"] as? [String: Any])?["error"] as? String == "not_found")
            #expect(!reply.contains("/9j/") && !reply.contains("iVBOR"))
        }
        // privat bleibt voll sichtbar: die Sperre trifft nur das manipulierte Paket
        let ok = try await Self.structured(ClipMCPFixture.server(f), "tell_list_clips", [:])
        #expect((ok["clips"] as? [[String: Any]])?.contains { $0["id"] as? String == f.privat.id.uuidString && $0["withheld"] as? Bool == false } == true)
    }

    @Test("Playback-Aliase, sichtbare Ausschnitt-Grenze und geschützte Clips bleiben geschützt")
    func normalizedClipFrame() async throws {
        let f = try await ClipMCPFixture.make()
        var config = ClipMCPFixture.server(f).config
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("tell-mcp-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }
        config.validationLog = MCPValidationLog(url: logURL)
        let s = MCPServer(config: config)
        let id = f.privat.id.uuidString
        let day = String(ISO8601DateFormatter().string(from: f.privat.manifest.createdAt).prefix(10))
        let list = try await Self.structured(s, "tell_list_clips", ["from": day, "to": day, "count": "20", "include_protected": true])
        #expect(list["total"] as? Int == 1)
        let frame = try await Self.structured(s, "tell_get_clip_frame", [
            "playback": "tell://clip/\(id)?t=1.4", "format": "jpg", "style": "warm_stone", "maxWidth": "320",
        ])
        #expect(frame["clip_id"] as? String == id && frame["t"] as? Double == 1.4)
        #expect(frame["style"] as? String == "warmStone" && frame["mime_type"] as? String == "image/jpeg")
        let (_, denied) = try await Self.raw(s, "tell_get_clip_frame", [
            "playback": "tell://clip/\(f.point.id.uuidString)?t=1.4", "include_protected": true, "revision": 999,
        ])
        #expect((denied["structuredContent"] as? [String: Any])?["error"] as? String == "not_found")
        let (_, range) = try await Self.raw(s, "tell_get_clip_frame", ["clipId": id, "t": "99"])
        let message = try #require((range["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(message.hasPrefix("out_of_range:") && message.contains("0 bis ") && message.contains(" s)."))
        #expect(message.contains("Gültige Parameter") && message.contains("Beispiel:") && !message.contains(id))
        let log = try String(contentsOf: logURL, encoding: .utf8)
        #expect(!log.contains(id) && !log.contains(f.privat.manifest.displayTitle))
        let entry = try #require(JSONSerialization.jsonObject(with: Data(log.utf8)) as? [String: Any])
        #expect(entry["category"] as? String == "out_of_range")
        #expect(entry["param"] as? String == "timestamp_s")
        #expect(entry["arg_keys"] as? [String] == ["clipId", "t"])
    }

    @Test("Ungültige Argumente: JSON-RPC invalidParams statt Absturz")
    func invalid() async throws {
        let f = try await ClipMCPFixture.make()
        let s = ClipMCPFixture.server(f)
        for args: [String: Any] in [[:], ["clip_id": f.privat.id.uuidString], ["clip_id": f.privat.id.uuidString, "timestamp_s": -1],
                                    ["clip_id": f.privat.id.uuidString, "timestamp_s": 1, "format": "gif"],
                                    ["clip_id": f.privat.id.uuidString, "timestamp_s": 1, "style": "neon"]] {
            let r = try await MCPServerTests.rpc(s, "tools/call", ["name": "tell_get_clip_frame", "arguments": args])
            #expect((r["error"] as? [String: Any])?["code"] as? Int == -32602, "\(args)")
        }
        let r = try await MCPServerTests.rpc(s, "tools/call", ["name": "tell_search_clips", "arguments": ["query": "x", "fields": ["audio"]]])
        #expect((r["error"] as? [String: Any])?["code"] as? Int == -32602)
    }

    @Test("deepsec P1: untergeschobenes transcript.json / clip.mp4 eines privaten Clips: weder Liste, Suche noch Bild über MCP")
    func foreignContentWithheld() async throws {
        let f = try await ClipMCPFixture.make()
        let s = ClipMCPFixture.server(f)
        #expect((try await Self.structured(s, "tell_list_clips")["total"] as? Int) == 1)
        let good = try Data(contentsOf: f.privat.transcriptURL)
        try Data("[{\"start\":0.2,\"end\":1,\"text\":\"untergeschobener Preis\"}]".utf8).write(to: f.privat.transcriptURL)
        #expect((try await Self.structured(s, "tell_list_clips")["total"] as? Int) == 0)
        #expect((try await Self.structured(s, "tell_search_clips", ["query": "preis"])["count"] as? Int) == 0)
        let (reply, _) = try await Self.raw(s, "tell_get_clip_frame", ["clip_id": f.privat.id.uuidString, "timestamp_s": 0.5])
        #expect(!reply.contains("untergeschoben") && !reply.contains("\"image\""))
        try good.write(to: f.privat.transcriptURL)
        // fremdes Video: Liste bleibt (nur Metadaten/Transkript), das Bild-Tool lehnt ab
        try Data(contentsOf: f.point.videoURL).write(to: f.privat.videoURL)
        #expect((try await Self.structured(s, "tell_list_clips")["total"] as? Int) == 1)
        let (_, r) = try await Self.raw(s, "tell_get_clip_frame", ["clip_id": f.privat.id.uuidString, "timestamp_s": 0.5])
        #expect(r["isError"] as? Bool == true && (r["structuredContent"] as? [String: Any])?["error"] as? String == "local_only")
    }
}
