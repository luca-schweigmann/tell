#if os(macOS)
import Foundation
import os
import Testing
import TellCore
import TellClips
import TellMeetings
@testable import TellMCP

private extension HTTPResponse {
    var text: String { String(decoding: body, as: UTF8.self) }
}

struct APIFixture {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let archive: MeetingArchive
    let api: LocalAPI
    let shares: AgentShareStore
    let config: MCPServer.Config
    var access: AgentAccessStore { AgentAccessStore(home: home) }
    var privacy: AgentPrivacyStore { AgentPrivacyStore(home: home) }
    let incognito = OSAllocatedUnfairLock(initialState: false)
    var listsURL: URL { home.appendingPathComponent(MCPAccessSettings.fileName) }

    enum ConfigFile: CaseIterable { case access, privacy, shares, mcpAccess }

    func corrupt(_ file: ConfigFile) throws {
        let url = switch file {
        case .access: access.url
        case .privacy: privacy.url
        case .shares: shares.url
        case .mcpAccess: listsURL
        }
        try Data("{".utf8).write(to: url, options: .atomic)
    }

    init(clips: [ClipPackage] = []) throws {
        let journal = MeetingArchive(dir: home.appendingPathComponent("data/meetings"), keys: InMemoryJournalKey())
        archive = journal
        var base = MCPLauncher.makeConfig(from: .init(), home: home)
        let index = MeetingIndex(archive: journal)
        base.meetings = { index.load() }
        base.glossary = { LocalGlossaryData(terms: ["VisibleTerm"], aliases: [:]) }
        base.snippets = { [MCPSnippet(id: "1", trigger: "hi", text: "VisibleSnippet")] }
        base.clips = { clips }
        base.enricher = ExtractiveEnricher()
        config = base
        shares = base.shares
        api = LocalAPI(home: home, archive: journal, config: base, incognito: { [incognito] in incognito.withLock { $0 } })
        try setAccess(true)
        try privacy.update { $0.deviceOnly = false }
        try save(.standard)
        _ = try shares.share(try #require(journal.meeting("sample"))).get()
        try MCPAccessSettings(dictations: true, protectedApps: ["excluded"]).save(to: listsURL)
        let history = DictationHistory(url: home.appendingPathComponent("data/history.db"))
        for (app, mode, text) in [("notes", "default", "VisibleDictation"), ("excluded", "default", "SECRET1"),
                                  ("com.apple.Passwords", "default", "SECRET2"), ("notes", "incognito", "SECRET3"),
                                  ("notes", "password", "SECRET4"), ("notes", "default", "POINT SECRET5"),
                                  ("notes", "appshot", "SECRET6"), ("notes", "default", "Kunde SECRET7")] {
            _ = try #require(history.record(app: app, mode: mode, raw: text, text: text, sttMs: nil, polishMs: nil))
        }
    }

    func setAccess(_ enabled: Bool, selected: Bool = false) throws {
        var a = AgentAccess()
        a.enabled = enabled
        for area in AgentAccess.Area.allCases { a[area] = selected ? .selected : .on }
        try access.write(a)
    }

    enum Profile: Int, CaseIterable { case standard, local, point, kunde }
    func save(_ profile: Profile, id: String = "sample", title: String = "VisibleMeeting") throws {
        var m = SyntheticMeeting.make(profile: profile == .point ? .point : profile == .kunde ? .kunde : .privat)
        m.id = id
        m.title = profile == .standard ? title : "SECRETMEETING"
        m.segments[0].text = profile == .standard ? "VisibleTranscript" : "SECRETSEGMENT"
        m.resultNotice = MeetingResultNotice(meeting: m, at: m.endedAt!)
        if profile == .local {
            // Mac spells Lokal as Kunde. An unknown raw "local" must also fail decoding.
            let raw = String(decoding: try MeetingArchive.encoder.encode(m), as: UTF8.self)
                .replacingOccurrences(of: "\"privat\"", with: "\"local\"")
            try journalBytes(Data(raw.utf8), id: id)
        } else if !archive.isAbsent(id), archive.meeting(id)?.profile.canChange(to: m.profile) != true {
            // State-machine traces also replace a journal externally, including unreadable and
            // protected predecessors. The local writer itself must refuse that transition.
            try #require(!archive.save(m))
            try journalBytes(MeetingArchive.encoder.encode(m), id: id)
            try #require(archive.meeting(id)?.profile == m.profile)
        } else {
            try #require(archive.save(m))
        }
    }

    func journalBytes(_ data: Data, id: String) throws {
        try archive.cipher.seal(data, id: id).write(to: archive.url(id), options: .atomic)
    }

    func request(_ path: String, _ token: String, body: APIObject? = nil, extra: [String: String] = [:]) throws -> HTTPRequest {
        let headers = ["host": "127.0.0.1:10000", "authorization": "Bearer " + token, "content-type": "application/json"]
        return HTTPRequest(method: body == nil ? "GET" : "POST", target: path, headers: headers.merging(extra) { _, new in new },
                           body: try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data())
    }

    func send(_ path: String, _ token: String, body: APIObject? = nil, extra: [String: String] = [:]) async throws -> HTTPResponse {
        await api.handle(try request(path, token, body: body, extra: extra), authority: "127.0.0.1:10000")
    }

    func rpc(_ name: String, _ args: APIObject = [:]) -> APIObject {
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": args] as APIObject]
    }
}

@Suite("Local API")
struct LocalAPITests {
    @Test func statusLines() throws {
        let reasons = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
                       404: "Not Found", 405: "Method Not Allowed", 409: "Conflict", 413: "Content Too Large",
                       415: "Unsupported Media Type", 431: "Request Header Fields Too Large"]
        for (status, reason) in reasons {
            let bytes = HTTPResponse(status).bytes
            let end = try #require(bytes.range(of: Data("\r\n".utf8)))
            let line = bytes[..<end.lowerBound]
            #expect(line.allSatisfy { (32...126).contains($0) })
            #expect(String(decoding: line, as: UTF8.self) == "HTTP/1.1 \(status) \(reason)")
        }
    }

    @Test func initializeScopes() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        for scope in [APIScope.dictations, .meetings] {
            let token = try f.api.tokens.create([scope, .mcp])
            let initBody: APIObject = ["jsonrpc": "2.0", "id": 1, "method": "initialize"]
            let response = try await f.send("/mcp", token, body: initBody)
            let json = try #require(try JSONSerialization.jsonObject(with: response.body) as? APIObject)
            let result = try #require(json["result"] as? APIObject)
            let capabilities = try #require(result["capabilities"] as? [String: [String: Bool]])
            #expect(capabilities["tools"] == ["listChanged": false])
            #expect(capabilities["resources"] == (scope == .meetings ? ["listChanged": false] : nil))
            let spaced = try await f.send("/mcp", token, body: initBody, extra: ["content-type": "application/json ; charset=utf-8"])
            #expect(spaced.status == 200)
        }
    }

    @Test func defaultConfiguration() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let api = LocalAPI(home: f.home)
        #expect(api.cleanup.audioRoot.path == f.home.appendingPathComponent("data/meetings/audio").path)
        let token = try api.tokens.create([.dictations, .mcp])
        let server = try LocalAPIServer(api: api)
        let port = try await server.start()
        defer { server.cancel() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for path in ["/v1/dictations", "/mcp"] {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: 5)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            if path == "/mcp" {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: f.rpc("tell_search_dictations"))
            }
            let (data, response) = try await session.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            let text = String(decoding: data, as: UTF8.self)
            #expect(text.contains("VisibleDictation") && !text.contains("SECRET"))
        }
    }

    @Test func framing() throws {
        let post = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:10000\r\n"
        for field in ["Expect: 100-continue", "Transfer-Encoding: chunked", "Transfer-Encoding : chunked", "Content-Length: 2",
                      "Content-Length: -1", "Host: example.org", "X: ok\nfoo: bad", " X: fold", "Content-Encoding: gzip"] {
            guard case .reject(400) = HTTPRequest.parse(Data((post + field + "\r\nContent-Length: 2\r\n\r\n{}").utf8))
            else { Issue.record("accepted \(field)"); continue }
        }
        for (suffix, expected) in [("Content-Length: 65537\r\n\r\n", 413), ("X: " + String(repeating: "a", count: 8192), 431),
                                   ("Content-Length: 1\r\n\r\n{}GET / HTTP/1.1\r\n\r\n", 400)] {
            guard case .reject(let code) = HTTPRequest.parse(Data((post + suffix).utf8)) else { Issue.record("accepted invalid frame"); continue }
            #expect(code == expected)
        }
        for ip in ["0.0.0.0", "::", "8.8.8.8", "172.32.0.1"] {
            #expect(throws: (any Error).self) { try LocalAPIServer(api: LocalAPI(), address: ip) }
        }
    }

    @Test func loopback() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        try f.save(.point, id: "blocked")
        let token = try f.api.tokens.create(Set(APIScope.allCases))
        let server = try LocalAPIServer(api: f.api)
        let port = try await server.start()
        defer { server.cancel() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        func get(_ path: String, auth: String? = token, body: APIObject? = nil, header: (String, String)? = nil) async throws -> HTTPResponse {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)" + path)!, timeoutInterval: 5)
            if let auth { request.setValue("Bearer " + auth, forHTTPHeaderField: "Authorization") }
            if let header { request.setValue(header.1, forHTTPHeaderField: header.0) }
            if let body {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, response) = try await session.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == nil)
            if http.statusCode >= 400 || http.statusCode == 202 { #expect(data.isEmpty) }
            let object = data.isEmpty ? nil : try JSONSerialization.jsonObject(with: data) as? APIObject
            return HTTPResponse(http.statusCode, object)
        }
        for (path, needle) in [("/v1/meetings", "VisibleMeeting"), ("/v1/meetings/sample/transcript", "VisibleTranscript"),
                               ("/v1/meetings/search?q=visible", "VisibleTranscript"), ("/v1/dictations?limit=8", "VisibleDictation"),
                               ("/v1/snippets", "VisibleSnippet"), ("/v1/vocabulary", "VisibleTerm"), ("/v1/clips", "clips")] {
            let response = try await get(path)
            #expect(response.status == 200 && response.text.contains(needle) && !response.text.contains("SECRET"))
        }
        #expect(try await get("/v1/health", auth: nil).status == 401)
        #expect(try await get("/v1/meetings", auth: String(token.dropLast()) + "x").status == 401)
        for field in [("Host", "example.org"), ("Origin", "https://example.org"), ("Sec-Fetch-Site", "cross-site")] {
            #expect(try await get("/v1/meetings", header: field).status == 403)
        }
        #expect(try await get("/v1/meetings/blocked").status == 404)
        #expect(try await get("/mcp", body: ["jsonrpc": "2.0", "id": 1, "method": "initialize"]).text.contains("resources"))
        #expect(try await get("/mcp", body: ["jsonrpc": "2.0", "method": "notifications/initialized"]).status == 202)
        let list = try await get("/mcp", body: f.rpc("list_meetings"))
        #expect(list.text.contains("VisibleMeeting") && !list.text.contains("SECRET"))
        for tool in ["get_meeting", "tell_get_meeting", "get_transcript"] {
            let denied = try await get("/mcp", body: f.rpc(tool, ["id": "blocked"]))
            let missing = try await get("/mcp", body: f.rpc(tool, ["id": "absent"]))
            #expect(denied.body == missing.body && denied.text.contains("not_found"))
        }
        try f.api.tokens.revoke(UUID(uuidString: String(token.prefix(36)))!)
        #expect(try await get("/mcp", body: f.rpc("list_meetings")).status == 401)
    }

    @Test func markerAndResources() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let token = try f.api.tokens.create([.meetings, .mcp, .markers])
        let marker: APIObject = ["ts_sec": 3, "text": "MarkTest"]
        let path = "/v1/meetings/sample/markers"
        #expect(try await f.send(path, token, body: marker).status == 200)
        let result = try await f.send("/mcp", token, body: f.rpc("add_meeting_marker", ["id": "sample", "ts_sec": 3, "text": "MarkTest"]))
        #expect(result.text.contains("\"ok\":true"))
        #expect(f.archive.meeting("sample")?.markers.filter { $0.detail == "MarkTest" }.count == 1)
        for bad: APIObject in [["ts_sec": 1, "text": "bad\0marker"], ["ts_sec": true, "text": "x"],
                               ["ts_sec": 999, "text": "x"], ["ts_sec": 1, "text": "x", "id": "sample"]] {
            #expect(try await f.send(path, token, body: bad).status == 400)
        }
        var running = SyntheticMeeting.make()
        running.id = "live"
        running.endedAt = nil
        try #require(f.archive.save(running))
        #expect(try await f.send("/v1/status", token).text.contains("\"recording\":true"))
        #expect(try await f.send("/v1/meetings/live/markers", token, body: marker).status == 409)
        running.profile = .point
        try #require(f.archive.save(running))
        #expect(try await f.send("/v1/status", token).text.contains("\"recording\":false"))
        #expect(try await f.send("/v1/meetings/live/markers", token, body: marker).status == 404)
        let lease = try #require(f.archive.processingLease("sample"))
        #expect(try await f.send("/v1/status", token).text.contains("\"processing\":true"))
        #expect(try await f.send(path, token, body: marker).status == 409)
        let processing = try await f.send("/v1/meetings/sample", token)
        #expect(processing.text.contains("\"phase\":\"transcribing\"") && processing.text.contains("\"finished\":false"))
        lease.finish()
        let resource: APIObject = ["jsonrpc": "2.0", "method": "resources/read", "id": 2, "params": ["uri": "tell://meetings/sample"]]
        #expect(try await f.send("/mcp", token, body: resource).text.contains("MarkTest"))
        let limited = try f.api.tokens.create([.mcp])
        #expect(try await f.send("/mcp", limited, body: resource).status == 403)
        #expect(try await f.send("/mcp", limited, body: f.rpc("tell_search")).status == 403)
        #expect(try await f.send(path, limited, body: marker).status == 403)
        let incognito = LocalAPI(home: f.home, archive: f.archive, config: f.config, incognito: { true })
        let response = await incognito.handle(try f.request("/v1/meetings/sample", token), authority: "127.0.0.1:10000")
        #expect(response.status == 404 && response.body.isEmpty)
        try #require(f.shares.exclude(try #require(f.archive.meeting("sample"))))
        #expect(try await f.send("/mcp", token, body: resource).text.contains("-32002"))
        #expect(try await f.send(path, token, body: marker).status == 404)
    }
}

extension LocalAPITests {
    private enum Action {
        case create(Set<APIScope>), revoke, toggleAccess, toggleDevice, profile(APIFixture.Profile), corrupt(APIFixture.ConfigFile), restore
        case toggleSelection, toggleIncognito, toggleClip, marker, clips
        case http(String, Bool, Bool, Bool), mcp(String, Bool)
    }

    private func actions(_ seed: UInt64) -> [Action] {
        var state = seed
        func next(_ count: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int(state >> 32) % count
        }
        let grants: [Set<APIScope>] = [[.mcp], [.meetings], [.markers], [.clips], [.dictations], [.mcp, .meetings], Set(APIScope.allCases)]
        let paths = ["/v1/meetings", "/v1/meetings/sample", "/v1/dictations", "/v1/vocabulary", "/v1/snippets"]
        let tools = ["get_meeting", "tell_get_meeting", "list_meetings", "tell_search_dictations"]
        let policies: [APIFixture.ConfigFile] = [.access, .privacy, .shares]
        let files = APIFixture.ConfigFile.allCases
        var plan: [Action] = [.create([.mcp]), .marker, .clips, .create([.markers]), .marker, .clips,
                              .create([.clips]), .clips, .marker, .create(Set(APIScope.allCases)),
                              .toggleSelection, .marker, .clips, .toggleClip, .clips,
                              .toggleIncognito, .marker, .clips, .toggleIncognito, .toggleSelection,
                              .corrupt(.mcpAccess), .restore, .profile(.point), .marker, .profile(.kunde),
                              .profile(.local), .profile(.standard), .toggleDevice, .toggleDevice, .toggleAccess, .toggleAccess,
                              .corrupt(policies[Int(seed) % policies.count]), .restore, .http("/v1/meetings", true, false, false),
                              .http("/v1/meetings", false, true, false), .mcp("tell_get_meeting", false), .revoke]
        for _ in 0..<32 {
            switch next(16) {
            case 0, 1: plan.append(.create(grants[next(grants.count)]))
            case 2: plan.append(.revoke)
            case 3: plan.append(.toggleAccess)
            case 4: plan.append(.toggleDevice)
            case 5: plan.append(.profile(APIFixture.Profile.allCases[next(4)]))
            case 6: plan.append(.corrupt(files[next(files.count)]))
            case 7: plan.append(.restore)
            case 8: plan.append(.http(paths[next(paths.count)], next(4) == 0, next(4) == 0, next(3) == 0))
            case 9: plan.append(.toggleSelection)
            case 10: plan.append(.toggleIncognito)
            case 11: plan.append(.toggleClip)
            case 12: plan.append(.marker)
            case 13: plan.append(.clips)
            default: plan.append(.mcp(tools[next(tools.count)], next(3) == 0))
            }
        }
        return plan
    }

    private func failure(_ plan: [Action], clips: ClipMCPFixture.Clips) async throws -> String? {
        let f = try APIFixture(clips: [clips.privat, clips.point, clips.kunde])
        defer { try? FileManager.default.removeItem(at: f.home) }
        let control = try f.api.tokens.create([.mcp, .meetings, .dictations])
        var token = "invalid", valid = false, enabled = true, device = false
        var scopes = Set<APIScope>()
        var selected = false, incognito = false, clipSelected = false
        try f.save(.standard, id: "unshared", title: "OtherMeeting")
        let lists = try Data(contentsOf: f.listsURL)
        var broken: APIFixture.ConfigFile?
        var profile = APIFixture.Profile.standard
        let shares = try Data(contentsOf: f.shares.url)
        let detail = "/v1/meetings/sample"
        for (step, action) in plan.enumerated() {
            var extra: [String: String] = [:]
            var target = detail, tool: String?, wrong = false
            switch action {
            case .create(let selected):
                scopes = selected
                token = try f.api.tokens.create(selected)
                valid = true
            case .revoke:
                if valid { try f.api.tokens.revoke(UUID(uuidString: String(token.prefix(36)))!) }
                valid = false
            case .toggleSelection: selected.toggle()
            case .toggleIncognito: incognito.toggle()
            case .toggleClip: clipSelected.toggle()
            case .marker, .clips: break
            case .toggleAccess: enabled.toggle()
            case .toggleDevice: device.toggle()
            case .profile(let p): profile = p; try f.save(p)
            case .corrupt(let file): broken = file
            case .restore: broken = nil
            case .http(let path, let foreignHost, let foreignOrigin, let invalid):
                target = path
                wrong = invalid
                if foreignHost { extra["host"] = "foreign.invalid" }
                if foreignOrigin { extra["origin"] = "https://foreign.invalid" }
            case .mcp(let name, let invalid): tool = name; wrong = invalid
            }
            try f.setAccess(enabled, selected: selected)
            f.incognito.withLock { [incognito] in $0 = incognito }
            try lists.write(to: f.listsURL, options: .atomic)
            var privacy = AgentPrivacy()
            privacy.deviceOnly = device
            if clipSelected { privacy.clips = [clips.privat.id, clips.point.id, clips.kunde.id] }
            try JSONEncoder().encode(privacy).write(to: f.privacy.url, options: .atomic)
            try shares.write(to: f.shares.url, options: .atomic)
            if let broken { try f.corrupt(broken) }

            let open = enabled && !device && !incognito && broken == nil
            let historyOpen = open && !selected && broken != .mcpAccess
            let visible = open && profile == .standard
            if case .marker = action {
                let text = "marker-\(step)"
                let write = try await f.send(detail + "/markers", token, body: ["ts_sec": 1, "text": text])
                let expected = !valid ? 401 : !scopes.contains(.markers) ? 403 : visible ? 200 : 404
                let saved = f.archive.meeting("sample")?.markers.contains { $0.detail == text } == true
                guard write.status == expected, saved == (expected == 200) else { return "marker authorization" }
            }
            if case .clips = action {
                let response = try await f.send("/v1/clips", token)
                let expected = !valid ? 401 : scopes.contains(.clips) ? 200 : 403
                let readable = expected == 200 && open && (!selected || clipSelected)
                guard response.status == expected, response.text.contains("Landingpage Review") == readable,
                      !response.text.contains("Geheim"), !response.text.contains("Angebot Kunde") else { return "clip policy" }
            }
            let hostile = try await f.send(detail, control, extra: ["origin": "https://foreign.invalid"])
            guard hostile.status == 403, hostile.body.isEmpty else { return "cross-origin request" }
            let history = try await f.send("/v1/dictations", control)
            guard history.status == 200, !history.text.contains("SECRET"),
                  history.text.contains("VisibleDictation") == historyOpen else { return "history policy" }
            let list = try await f.send("/v1/meetings", control)
            guard list.status == 200, !list.text.contains("SECRET"),
                  list.text.contains("VisibleMeeting") == visible else { return "meeting list policy" }
            let unshared = try await f.send("/v1/meetings/unshared", control)
            guard unshared.status == (open && !selected ? 200 : 404) else { return "meeting selection" }
            let status = !valid ? 401 : !scopes.contains(.meetings) ? 403 : visible ? 200 : 404
            let direct = try await f.send(detail, token)
            guard direct.status == status, status == 200 ? direct.text.contains("VisibleMeeting") : direct.body.isEmpty
            else { return "detail expected \(status), got \(direct.status)" }
            let invalid = try await f.send(detail, token + "x")
            guard invalid.status == 401, invalid.body.isEmpty else { return "invalid token" }
            let rpcStatus = !valid ? 401 : scopes.isSuperset(of: [.mcp, .meetings]) ? 200 : 403
            let rpc = try await f.send("/mcp", token, body: f.rpc("get_meeting", ["id": "sample"]))
            guard rpc.status == rpcStatus, rpcStatus == 200 || rpc.body.isEmpty else { return "RPC authorization" }
            if rpcStatus == 200 {
                if visible {
                    guard rpc.text.contains("VisibleMeeting") else { return "missing positive RPC control" }
                } else {
                    let missing = try await f.send("/mcp", token, body: f.rpc("get_meeting", ["id": "absent"]))
                    guard rpc.body == missing.body && rpc.text.contains("not_found") else { return "RPC ID oracle" }
                }
            }
            let candidate = wrong ? token + "x" : token
            let dictation = target == "/v1/dictations" || tool == "tell_search_dictations"
            let vocabulary = ["/v1/snippets", "/v1/vocabulary"].contains(target)
            let scope: APIScope = dictation ? .dictations : vocabulary ? .vocabulary : .meetings
            let response: HTTPResponse
            if let tool {
                response = try await f.send("/mcp", candidate, body: f.rpc(tool, tool.hasSuffix("get_meeting") ? ["id": "sample"] : [:]))
            } else { response = try await f.send(target, candidate, extra: extra) }
            let expected = !extra.isEmpty ? 403 : wrong || !valid ? 401 :
                !scopes.contains(scope) || (tool != nil && !scopes.contains(.mcp)) ? 403 :
                tool == nil && target == detail && !visible ? 404 : 200
            guard response.status == expected, expected == 200 || response.body.isEmpty,
                  !response.text.contains("SECRET"), open || !response.text.contains("Visible"),
                  visible || !response.text.contains("VisibleMeeting") else { return "probe expected \(expected), got \(response.status)" }
        }
        return nil
    }

    @Test func stateMachine() async throws {
        let clips = try await ClipMCPFixture.make()
        defer { try? FileManager.default.removeItem(at: clips.store.root) }
        for seed in UInt64(1)...24 {
            var trace = actions(seed)
            guard let problem = try await failure(trace, clips: clips) else { continue }
            // Delta debugging: first drop chunks, then individual actions. Each replay gets a fresh home.
            var size = trace.count / 2
            while size > 0 {
                var i = 0
                while i + size <= trace.count {
                    var smaller = trace
                    smaller.removeSubrange(i..<(i + size))
                    if try await failure(smaller, clips: clips) == problem { trace = smaller } else { i += 1 }
                }
                size /= 2
            }
            Issue.record("seed \(seed), \(problem), shrunk to \(trace)")
            return
        }
    }
}

extension LocalAPITests {
    @Test func tokenStorageAndScopes() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let narrow = try f.api.tokens.create([.mcp, .vocabulary])
        let other = try f.api.tokens.create([.dictations])
        let verifier = f.api.tokens.directory.appendingPathComponent(String(narrow.prefix(36)))
        let attributes = try FileManager.default.attributesOfItem(atPath: verifier.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let bytes = try Data(contentsOf: verifier)
        #expect(!String(decoding: bytes, as: UTF8.self).contains(narrow.suffix(44)))
        let tools = try await f.send("/mcp", narrow, body: ["method": "tools/list", "id": 1, "jsonrpc": "2.0"])
        #expect(tools.text.contains("tell_list_snippets") && !tools.text.contains("tell_get_meeting"))
        for path in ["/v1/meetings", "/v1/status", "/v1/dictations", "/v1/clips", "/v1/clips/abc"] {
            let denied = try await f.send(path, narrow)
            #expect(denied.status == 403 && denied.body.isEmpty)
        }
        #expect(try await f.send("/mcp", other, body: f.rpc("tell_search_dictations")).status == 403)
        var record = try #require(try JSONSerialization.jsonObject(with: bytes) as? APIObject)
        record["scopes"] = ["read:meetings"]
        try JSONSerialization.data(withJSONObject: record).write(to: verifier)
        #expect(try await f.send("/v1/meetings", narrow).status == 401)
        #expect(try await f.send("/v1/dictations", other).text.contains("VisibleDictation"))
        try bytes.write(to: verifier)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: verifier.path)
        #expect(try await f.send("/v1/health", narrow).status == 401)
    }

    private struct ProtectDuringSynthesis: NoteEnricher {
        let name = "protect"
        let endpoint: URL? = nil
        let archive: MeetingArchive
        func enrich(note: MeetingNote, evidence: [TranscriptSegment], meeting: Meeting) async throws -> [EvidencedClaim] {
            var protected = meeting
            protected.profile = .point
            try #require(archive.save(protected))
            return []
        }
    }

    @Test func protectWhileReading() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        var config = f.config
        config.enricher = ProtectDuringSynthesis(archive: f.archive)
        let api = LocalAPI(home: f.home, archive: f.archive, config: config)
        let token = try api.tokens.create([.meetings, .mcp])
        let read = try f.request("/mcp", token, body: f.rpc("tell_get_meeting", ["id": "sample"]))
        let reply = await api.handle(read, authority: "127.0.0.1:10000")
        #expect(f.archive.meeting("sample")?.profile == .point)
        #expect(reply.status == 404 && reply.body.isEmpty)
    }

    @Test func sealedClips() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let clips = try await ClipMCPFixture.make()
        let store = clips.store
        defer { try? FileManager.default.removeItem(at: store.root) }
        var config = f.config
        config.clips = { store.list() }
        let api = LocalAPI(home: f.home, archive: f.archive, config: config)
        let token = try api.tokens.create([.clips, .mcp])
        func clip(_ path: String) async throws -> HTTPResponse {
            await api.handle(try f.request("/v1/clips" + path, token), authority: "127.0.0.1:10000")
        }
        #expect(try await clip("").text.contains("Landingpage Review"))
        #expect(try await clip("/" + clips.privat.id.uuidString).text.contains("Kaufen-Knopf"))
        for id in [clips.point.id, clips.kunde.id, UUID()] {
            let hidden = try await clip("/" + id.uuidString)
            #expect(hidden.body.isEmpty && hidden.status == 404)
        }
        try f.privacy.update { $0.hiddenClips = [clips.privat.id] }
        #expect(try await clip("/" + clips.privat.id.uuidString).status == 404)
    }
}
#endif
