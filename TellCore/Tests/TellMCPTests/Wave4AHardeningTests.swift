import Foundation
import Testing
@testable import TellClips
@testable import TellCore
@testable import TellMCP
@testable import TellMeetings

/// Wave 4A Härtung: Astra-P1 (Index, Diktat-Labels, Bausteine, stdin) und Neon-D-022-Punkte (RAM, Copy, Hinweise)
@Suite("Wave 4A Härtung · tell-mcp", .serialized)
struct Wave4AHardeningTests {
    static func tempDir(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tell-w4h-\(name)-\(UUID().uuidString)", isDirectory: true)
    }

    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        /// true genau beim ersten Aufruf
        func first() -> Bool { lock.withLock { defer { fired = true }; return !fired } }
    }

    // MARK: MeetingIndex (Astra P1 #4, Neon #13)

    @Test("Index: Meeting wird während des Lesens auf POINT geschützt: alter Stand verworfen, neu gelesen")
    func indexDropsStaleRead() throws {
        let archive = MeetingArchive(dir: Self.tempDir("stale"), keys: InMemoryJournalKey())
        var m = SyntheticMeeting.make(profile: .privat)
        m.id = "m-1"
        m.title = "Alter Stand"
        #expect(archive.save(m))
        let index = MeetingIndex(archive: archive)
        let once = Once()
        let original = m
        index.afterReadForTesting = { _ in
            guard once.first() else { return }
            var p = original
            p.profile = .point
            p.title = "Geschützt"
            _ = archive.save(p)
        }
        let out = index.load()
        #expect(out.map(\.profile) == [.point], "nie der alte privat-Stand")
        #expect(out.first?.title == "Geschützt")
        #expect(index.stats.opened == 2, "einmal verworfen, einmal stabil gelesen")
        index.afterReadForTesting = nil
        #expect(index.load().first?.profile == .point)
        #expect(index.stats.opened == 2, "der stabile Stand liegt im Index")
    }

    @Test("Index: Meeting wird während des Lesens gelöscht: fehlt in dieser Antwort")
    func indexOmitsDeletedDuringRead() throws {
        let archive = MeetingArchive(dir: Self.tempDir("gone"), keys: InMemoryJournalKey())
        var m = SyntheticMeeting.make(profile: .privat)
        m.id = "m-1"
        #expect(archive.save(m))
        let index = MeetingIndex(archive: archive)
        index.afterReadForTesting = { url in try? FileManager.default.removeItem(at: url) }
        #expect(index.load().isEmpty)
        index.afterReadForTesting = nil
        #expect(index.load().isEmpty)
    }

    @Test("Index: nur freigegebene IDs werden geöffnet, höchstens cacheLimit volle Meetings bleiben im Speicher")
    func indexPrefilterAndLRU() throws {
        let dir = Self.tempDir("lru")
        let archive = MeetingArchive(dir: dir.appendingPathComponent("meetings", isDirectory: true), keys: InMemoryJournalKey())
        var all: [Meeting] = []
        for i in 0..<5 {
            var m = SyntheticMeeting.make(profile: i == 4 ? .point : .privat)
            m.id = "m-\(i)"
            m.startedAt = m.startedAt.addingTimeInterval(Double(i) * 60)
            #expect(archive.save(m))
            all.append(m)
        }
        // Launcher-Weg: Freigabeliste mit einem geteilten und einem widerrufenen Meeting; POINT und ungeteilte bleiben zu
        let shares = AgentShareStore(url: dir.appendingPathComponent("agent-shares.json"))
        _ = shares.share(all[1])
        _ = shares.share(all[3])
        _ = shares.revoke("m-3")
        let index = MeetingIndex(archive: archive, cacheLimit: 2)
        let meetings = MCPLauncher.sharedMeetings(index, shares: shares)
        #expect(Set(meetings().map(\.id)) == ["m-1", "m-3"], "geteilt und widerrufen (für access_revoked)")
        #expect(index.stats.opened == 2, "ungeteilte und POINT-Journale werden nicht entschlüsselt")

        // Freigabeliste unlesbar: nichts wird geöffnet
        try Data("kaputt".utf8).write(to: shares.url)
        #expect(meetings().isEmpty)
        #expect(index.stats.opened == 2)

        // LRU: alle fünf geladen, nur zwei bleiben voll im Speicher, verdrängte werden bei Bedarf neu gelesen
        #expect(index.load().count == 5)
        #expect(index.cachedMeetings == 2)
        let before = index.stats.opened
        #expect(index.load().count == 5)
        #expect(index.stats.opened == before + 3)
        #expect(index.cachedMeetings == 2)
        #expect(MeetingIndex.defaultCacheLimit == 48)
    }

    // MARK: Diktate (Astra P1 #8, Neon #12)

    @Test("Diktate: eigenes Label Projekt-Nord wird in jeder Schreibweise zurückgehalten, ganze Wortfolgen")
    func dictationLabelTokens() async throws {
        let root = Self.tempDir("dict")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let history = DictationHistory(url: root.appendingPathComponent("history.db"))
        let t0 = 1_800_000_000.0
        let texts = ["Zahlen für Projekt-Nord prüfen.", "Projekt Nord Termin verschieben.", "projekt_nord Liste aktualisieren.",
                     "Nordprojekt ist ein anderes Wort.", "Projekt Süd planen."]
        for (i, t) in texts.enumerated() {
            history.record(app: "com.apple.Notes", mode: "notes", raw: t, text: t, sttMs: nil, polishMs: nil, ts: t0 + Double(i))
        }
        let s = MCPServer(config: .init(meetings: { [] }, glossary: { LocalGlossaryData() }, enricher: ExtractiveEnricher(),
                                        access: { MCPAccessSettings(dictations: true, protectedLabels: ["Projekt-Nord"]) },
                                        dictations: { q, r, n in history.search(q, range: r, limit: n) }))
        let r = try await MCPServerTests.call(s, "tell_search_dictations", ["limit": 50])
        let shown = (r["dictations"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        #expect(shown == ["Projekt Süd planen.", "Nordprojekt ist ein anderes Wort."], "\(shown)")
    }

    @Test("Diktat-Copy: ehrlich ohne Profil, echter Tab-Name, keine Gedankenstriche")
    func dictationCopy() throws {
        let hint = MCPServer.dictationsOffHint
        #expect(hint.contains("Datenschutz & Geräte, Geräte & Verbindungen"))
        let tool = try #require(MCPServer.agentTools.first { $0["name"] as? String == "tell_search_dictations" })
        let description = try #require(tool["description"] as? String)
        for text in [hint, description] {
            #expect(text.contains("kein eigenes Datenschutzprofil"), "\(text)")
            #expect(!text.contains("—") && !text.contains("–"))
        }
    }

    // MARK: Textbausteine (Astra P1 #9)

    @Test("Bausteine: zusammengesetzte Auslöser wie WLAN-Passwort, api_key, access-token, bankpin bleiben zurück")
    func compoundSecrets() async throws {
        let snippets = [MCPSnippet(id: "1", trigger: "WLAN-Passwort", text: "hunter2"),
                        MCPSnippet(id: "2", trigger: "api_key", text: "abc"),
                        MCPSnippet(id: "3", trigger: "Zugang", text: "access-token: xyz"),
                        MCPSnippet(id: "4", trigger: "bankpin", text: "1234"),
                        MCPSnippet(id: "5", trigger: "wlanpasswort", text: "x"),
                        MCPSnippet(id: "6", trigger: "Kalender-Link", text: "https://cal.com/luca/30min"),
                        MCPSnippet(id: "7", trigger: "Adresse", text: "Hauptstraße 1, Musterstadt"),
                        MCPSnippet(id: "8", trigger: "Gruß", text: "Viele Grüße, Luca")]
        let s = MCPServer(config: .init(meetings: { [] }, glossary: { LocalGlossaryData() }, enricher: ExtractiveEnricher(),
                                        snippets: { snippets }))
        let r = try await MCPServerTests.call(s, "tell_list_snippets")
        let open = (r["snippets"] as? [[String: Any]] ?? []).compactMap { $0["trigger"] as? String }
        #expect(open == ["Adresse", "Gruß", "Kalender-Link"], "\(open)")
        #expect(r["withheld"] as? Int == 5)
    }

    // MARK: stdin (Astra P1 #10)

    @Test("stdin: Nachricht über 4 MiB wird verworfen (JSON-RPC-Fehler), die nächste normal beantwortet")
    func oversizedFrame() async throws {
        let s = MCPServerTests.server()
        let input = Pipe(), output = Pipe()
        let serving = Task { await s.serve(input: input.fileHandleForReading, output: output.fileHandleForWriting) }
        var replies = MCPServer.lines(from: output.fileHandleForReading).makeAsyncIterator()
        let writer = input.fileHandleForWriting
        let thread = Thread {
            let block = Data(repeating: 0x78, count: 1 << 20)
            for _ in 0..<5 { try? writer.write(contentsOf: block) }
            try? writer.write(contentsOf: Data("\n{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}\n".utf8))
            try? writer.close()
        }
        thread.start()
        let first = try #require(await replies.next())
        let second = try #require(await replies.next())
        let error = try #require(try JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any])
        #expect((error["error"] as? [String: Any])?["code"] as? Int == -32600)
        #expect(((error["error"] as? [String: Any])?["message"] as? String)?.contains("4 MiB") == true)
        let ping = try #require(try JSONSerialization.jsonObject(with: Data(second.utf8)) as? [String: Any])
        #expect(ping["id"] as? Int == 9 && ping["result"] != nil)
        await serving.value
        try output.fileHandleForWriting.close()
        #expect(await replies.next() == nil)
    }

    @Test("stdin: höchstens maxQueued Nachrichten warten zwischen Lese-Thread und Verarbeitung")
    func backpressure() async throws {
        let pipe = Pipe()
        let lines = (0..<20).map { "{\"n\":\($0)}\n" }.joined()
        try pipe.fileHandleForWriting.write(contentsOf: Data(lines.utf8))
        try pipe.fileHandleForWriting.close()
        let reader = MCPFrameReader(pipe.fileHandleForReading, maxQueued: 3)
        try await Task.sleep(for: .milliseconds(300))
        #expect(reader.yielded == 3, "Lese-Thread wartet, bis verarbeitet wird")
        var got: [MCPFrame] = []
        for await frame in reader { got.append(frame) }
        #expect(got.count == 20 && got.first == .line("{\"n\":0}") && got.last == .line("{\"n\":19}"))
        #expect(MCPFrameReader.maxFrameBytes == 4 << 20 && MCPFrameReader.maxQueuedFrames == 32)
    }
}

// MARK: tell_get_clip (Astra P1 #5, #6; Neon #14), in der serialisierten Clip-Suite

extension MCPClipToolsTests {
    @Test("tell_get_clip: share_url nur passend zum Ausschnitt, Transkript nur mit gesiegelten Bytes, eigener Hinweis")
    func getClipHardening() async throws {
        let f = try await ClipMCPFixture.make()
        let s = ClipMCPFixture.server(f)
        let id = f.privat.id.uuidString
        let p = f.privat

        // alter Link ohne Ausschnitt-Nachweis: kein share_url
        try f.store.saveLink(ClipShareLink(remoteID: "altLink01", url: URL(string: "https://clips.example.com/c/altLink01"),
                                           workerHost: "clips.example.com", state: .live), for: p)
        #expect(try await Self.structured(s, "tell_get_clip", ["clip_id": id])["share_url"] == nil)

        // Link zum heutigen Ausschnitt: share_url da (Nachweis übersteht `link.json` samt HMAC)
        try f.store.saveLink(ClipShareLink(remoteID: "neuLink01", url: URL(string: "https://clips.example.com/c/neuLink01"),
                                           workerHost: "clips.example.com", state: .live, sharedTrim: p.manifest.trim), for: p)
        #expect(try await Self.structured(s, "tell_get_clip", ["clip_id": id])["share_url"] as? String == "https://clips.example.com/c/neuLink01")

        // danach enger getrimmt: der alte Link zeigte herausgeschnittene Sekunden, also kein share_url
        _ = try f.store.modify(p) { m in m.trim.setStart(0.5) }
        let narrowed = try await Self.structured(s, "tell_get_clip", ["clip_id": id])
        #expect(narrowed["share_url"] == nil)
        #expect((narrowed["transcript_segments"] as? [[String: Any]])?.isEmpty == false)

        // Fehler zeigen den Hinweis von tell_get_clip, nicht den des Bild-Tools
        let (_, missing) = try await Self.raw(s, "tell_get_clip", ["clip_id": UUID().uuidString])
        let text = ((missing["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(text.contains(#"{"clip_id":"<uuid>"}"#) && !text.contains("timestamp_s"), "\(text)")

        // untergeschobenes Transkript: gesperrt, kein Wort davon in der Antwort
        try Data(#"[{"start":0.6,"end":1.5,"text":"untergeschoben"}]"#.utf8).write(to: p.transcriptURL)
        let (raw, tampered) = try await Self.raw(s, "tell_get_clip", ["clip_id": id])
        #expect(tampered["isError"] as? Bool == true && !raw.contains("untergeschoben"))
    }
}
