#if os(macOS)
import Foundation
import Testing
import TellMeetings
import TellCore
@testable import TellMCP

struct MeetingLoopbackTests {
    @Test func lockedJournalReturnsJSONImmediately() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let key = try #require(f.archive.cipher.keys as? InMemoryJournalKey)
        key.revoke()
        let token = try f.api.tokens.create([.meetings, .mcp])
        let server = try LocalAPIServer(api: f.api)
        let port = try await server.start()
        defer { server.cancel() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/meetings")!, timeoutInterval: 1)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let start = ContinuousClock.now
        let (data, response) = try await session.data(for: request)
        #expect(start.duration(to: .now) < .milliseconds(500))
        #expect((response as? HTTPURLResponse)?.statusCode == 503)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? APIObject)
        #expect(json["error"] as? String == "keychain_locked")
        for name in ["list_meetings", "tell_list_meetings"] {
            let reply = try await f.send("/mcp", token, body: f.rpc(name, [:]))
            #expect(reply.status == 503)
            #expect(String(decoding: reply.body, as: UTF8.self).contains("keychain_locked"))
        }
        try f.privacy.update { $0.deviceOnly = true }
        let hidden = try await f.send("/v1/meetings/sample", token)
        #expect(hidden.status == 404 && hidden.body.isEmpty)
    }

    @Test func externalWritebackLoopback() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        try f.save(.point, id: "locked")
        let token = try f.api.tokens.create([.meetings, .writeMeetings, .mcp])
        let reader = try f.api.tokens.create([.meetings, .mcp])
        let marker = try f.api.tokens.create([.markers, .mcp])
        let hooks = RetryProbe().dispatcher(f)
        let api = LocalAPI(home: f.home, archive: f.archive, config: f.config, hooks: hooks, incognito: { false })
        let server = try LocalAPIServer(api: api)
        let port = try await server.start()
        defer { server.cancel() }
        func curl(_ method: String, _ path: String, _ body: APIObject? = nil, status: Int = 200, credential: String? = nil) throws -> APIObject {
            let client = Process()
            client.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            var args = ["-q", "--noproxy", "*", "--max-time", "5", "-sS", "-X", method, "-H", "@-",
                        "-w", "%{http_code}", "http://127.0.0.1:\(port)" + path]
            if let body { args += ["--json", String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)] }
            client.arguments = args
            let input = Pipe(), output = Pipe()
            client.standardInput = input
            client.standardOutput = output
            try client.run()
            input.fileHandleForWriting.write(Data("Authorization: Bearer \(credential ?? token)\n".utf8))
            try input.fileHandleForWriting.close()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            client.waitUntilExit()
            try #require(client.terminationStatus == 0)
            let code = String(decoding: bytes.suffix(3), as: UTF8.self)
            try #require(code == String(status), "\(method) \(path)")
            if status != 200 {
                #expect(bytes.count == 3)
                return [:]
            }
            return try #require(JSONSerialization.jsonObject(with: bytes.dropLast(3)) as? APIObject)
        }
        let path = "/v1/meetings/sample"
        var editor = try #require(f.archive.meeting("sample"))
        let initial = try curl("GET", path)
        let segments = try #require(initial["segments"] as? [APIObject])
        let ref = try #require(segments.first?["segment_id"] as? String)
        let person = ["name": "Sam", "email": "sam@example.org", "role": "Design", "company": "Studio"]
        var note: APIObject = ["id": "summary", "agent_id": "ben", "template_id": "brief", "title": "Plan",
                               "markdown": "## Zusammenfassung", "segment_refs": [ref]]
        let payload: APIObject = ["folders": ["Team", " team "], "tags": ["Sprint"], "attendees": [person], "agent_notes": [note]]
        _ = try curl("PATCH", path, payload, status: 403, credential: reader)
        _ = try curl("PATCH", path, payload)
        let after = try curl("GET", path)
        #expect((after["attendees"] as? [[String: String]]) == [person])
        #expect((after["agent_notes"] as? [APIObject])?.first?["markdown"] as? String == "## Zusammenfassung")
        #expect((after["folders"] as? [String]) == ["Team"])
        #expect((try curl("GET", "/v1/meetings?folder=team&tag=sprint")["meetings"] as? [APIObject])?.count == 1)
        #expect((try curl("GET", "/v1/meetings?tag=other")["meetings"] as? [APIObject])?.count == 0)
        note["markdown"] = "## Beschlüsse"
        let call = f.rpc("update_meeting", ["id": "sample", "agent_notes": [note]])
        _ = try curl("POST", "/mcp", call, status: 403, credential: reader)
        let rpc = try curl("POST", "/mcp", call)
        #expect(rpc["result"] != nil)
        let saved = try #require(f.archive.meeting("sample"))
        #expect(saved.agentNotes.map(\.markdown) == ["## Beschlüsse"])
        #expect(saved.agentNotes.first?.segmentRefs == [ref])
        let reread = try curl("GET", path)
        for key in ["notes", "segments"] {
            #expect((reread[key] as? NSArray) == (initial[key] as? NSArray))
        }
        let list = try curl("POST", "/mcp", f.rpc("list_meetings", ["folder": "Team", "tag": "Sprint"]))
        let result = try #require(list["result"] as? APIObject)
        let content = try #require(result["structuredContent"] as? APIObject)
        #expect((content["meetings"] as? [APIObject])?.count == 1)
        let data: APIObject = ["external_source_id": "granola-demo", "title": "Workshop", "attendees": [person],
                               "calendar_event_id": "event", "recurring_series_id": "series",
                               "segments": [["ts_sec": 1, "end_sec": 2, "text": "Hallo"] as APIObject]]
        _ = try curl("POST", "/v1/meetings/import", data, status: 403, credential: reader)
        _ = try curl("PATCH", path, payload, status: 403, credential: marker)
        _ = try curl("POST", "/v1/meetings/import", data, status: 403, credential: marker)
        _ = try curl("POST", "/mcp", call, status: 403, credential: marker)
        _ = try curl("POST", "/mcp", f.rpc("import_meeting", data), status: 403, credential: marker)
        #expect(hooks.outbox.log().isEmpty)
        editor.title = "Human"
        editor.folders = ["Personal"]
        editor.tags = ["Final"]
        try #require(f.archive.save(editor))
        let human = try curl("GET", path)
        #expect(human["title"] as? String == editor.title)
        #expect(human["folders"] as? [String] == editor.folders && human["tags"] as? [String] == editor.tags)
        #expect((human["agent_notes"] as? [APIObject])?.first?["markdown"] as? String == "## Beschlüsse")
        let first = try curl("POST", "/v1/meetings/import", data)
        let second = try curl("POST", "/v1/meetings/import", data)
        let id = try #require(first["id"] as? String)
        #expect(second["id"] as? String == id)
        #expect(f.archive.load().filter { $0.externalSourceId == "granola-demo" }.count == 1)
        let imported = try curl("GET", "/v1/meetings/" + id)
        #expect(imported["source"] as? String == "import")
        #expect((imported["segments"] as? [APIObject])?.first?["segment_id"] as? String == "s001")
        #expect(imported["recurring_series_id"] as? String == "series")
        #expect(imported["calendar_event_id"] as? String == "event")
        try f.access.update { $0.meetings = .selected; $0.meetingEvents = true }
        _ = try curl("GET", path)
        _ = try curl("PATCH", path, payload)
        let unshared = try #require(f.archive.meeting(id))
        let shared = try #require(f.archive.meeting("sample"))
        #expect(hooks.emit(try #require(.meeting(unshared, event: .meetingUpdated))) == 0)
        #expect(hooks.emit(try #require(.meeting(shared, event: .meetingUpdated))) == 1)
        #expect(await hooks.deliverDue().cancelled == 1)
        for key in ["locked", "absent", id] {
            _ = try curl("GET", "/v1/meetings/" + key, status: 404)
            _ = try curl("PATCH", "/v1/meetings/" + key, payload, status: 404)
            let denied = try curl("POST", "/mcp", f.rpc("update_meeting", ["id": key, "agent_notes": [note]]))
            #expect((denied["error"] as? APIObject)?["code"] as? Int == -32002)
        }
    }
}
#endif
