import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings
@testable import TellMCP
@testable import TellClips

@Suite("MCP: korrigierbare Validierung, Normalisierung und lokale Diagnostik")
struct MCPValidationTests {
    static func invalid(_ server: MCPServer, _ tool: String, _ args: [String: Any]) async throws -> String {
        let response = try await MCPServerTests.rpc(server, "tools/call", ["name": tool, "arguments": args])
        let error = try #require(response["error"] as? [String: Any])
        #expect(error["code"] as? Int == -32602)
        let message = try #require(error["message"] as? String)
        #expect(message.contains("Gültige Parameter"))
        #expect(message.contains("Beispiel:"))
        return message
    }

    @Test func correctiveErrors() async throws {
        let server = MCPServerTests.server()
        let secret = "Müller POINT vertraulich"
        for (tool, args, terms): (String, [String: Any], [String]) in [
            ("tell_get_meeting", [:], ["id", "include_transcript"]),
            ("tell_quote", ["meeting_id": secret], ["meeting_id", "segment_id", "s02"]),
            ("tell_search_meetings", ["query": secret, "fields": secret], ["query", "title", "note", "transcript", "highlight"]),
            ("tell_list_meetings", ["profile": secret], ["profile", "point", "kunde", "privat", "genai"]),
            ("tell_list_clips", ["until": secret], ["until", "YYYY-MM-DD", "YYYY-MM-DDTHH:MM:SSZ"]),
            ("tell_get_clip_frame", ["clip_id": secret, "timestamp_s": 1, "format": secret], ["clip_id", "timestamp_s", "jpeg", "png", "warmStone"]),
            ("tell_get_clip_frame", ["clip_id": secret, "timestamp_s": 1, "style": secret], ["style", "original", "obsidian", "warmStone"]),
            (secret, [:], MCPValidation.toolNames),
        ] {
            let message = try await Self.invalid(server, tool, args)
            #expect(!message.contains(secret))
            for term in terms { #expect(message.contains(term)) }
        }
    }

    @Test func allAliases() throws {
        for (tool, map) in MCPValidation.aliases {
            let base: [String: Any] = switch tool {
            case "tell_get_meeting": ["id": "meeting", "include_transcript": false]
            case "tell_quote": ["meeting_id": "meeting", "segment_id": "s02"]
            case "tell_get_clip_frame": ["clip_id": "clip", "timestamp_s": 1.5, "max_width": 320]
            case "tell_get_clip": ["clip_id": "clip"]
            case "tell_search_dictations": ["query": "term", "since": "2026-01-01", "until": "2026-01-02", "limit": 2]
            default:
                tool.contains("search") ? ["query": "term", "fields": ["title"], "since": "2026-01-01", "until": "2026-01-02", "limit": 2]
                    : ["since": "2026-01-01", "until": "2026-01-02", "limit": 2]
            }
            let canonical = try MCPValidation.normalize(tool, base)
            for (key, aliases) in map {
                for alias in aliases {
                    var input = base
                    input[alias] = input.removeValue(forKey: key)
                    let normalized = try MCPValidation.normalize(tool, input)
                    #expect(NSDictionary(dictionary: normalized) == NSDictionary(dictionary: canonical))
                    input[key] = base[key]
                    input[alias] = NSNull()
                    #expect(NSDictionary(dictionary: try MCPValidation.normalize(tool, input)) == NSDictionary(dictionary: canonical))
                }
            }
        }
    }

    @Test func normalization() throws {
        let meeting = try MCPValidation.normalize("tell_get_meeting", ["meetingId": "privat-1", "includeTranscript": " FALSE "])
        #expect(meeting["include_transcript"] as? Bool == false)
        let search = try MCPValidation.normalize("tell_search_meetings", ["q": "Budget", "field": " TITEL, Transkript, NOTES, Notiz, Notizen, Highlights", "limit": " 20 ", "profile": " PRIVAT "])
        #expect(search["fields"] as? [String] == ["title", "transcript", "note", "note", "note", "highlight"])
        #expect(search["limit"] as? Int == 20 && search["profile"] as? String == "privat")
        let clip = try MCPValidation.normalize("tell_search_clips", ["term": "Preis", "field": ["Markers", "Markierung", "Markierungen"]])
        #expect(clip["fields"] as? [String] == ["marker", "marker", "marker"])
        for (time, expected): (String, Double) in [("1,5", 1.5), ("0:01.4", 1.4), ("1:23", 83), ("1:02:03", 3723)] {
            let frame = try MCPValidation.normalize("tell_get_clip_frame", ["clipId": "clip", "t": time, "maxWidth": 320.0, "format": " JPG ", "style": "warm_stone"])
            #expect(frame["timestamp_s"] as? Double == expected)
            #expect(frame["max_width"] as? Int == 320)
            #expect(frame["format"] as? String == "jpeg" && frame["style"] as? String == "warmStone")
        }
        for invalid: Any in [true, false, "NaN", "inf", "-1", "1:60", "1:99:00"] {
            #expect(throws: MCPValidation.Failure.self) {
                try MCPValidation.normalize("tell_get_clip_frame", ["clip_id": "clip", "timestamp_s": invalid])
            }
        }
        for invalid: Any in [true, false, "2.5", 2.5, "garbage", NSNull()] {
            #expect(throws: MCPValidation.Failure.self) {
                try MCPValidation.normalize("tell_list_meetings", ["limit": invalid])
            }
        }
        for invalid: Any in [1, 0, "1", "yes", NSNull()] {
            #expect(throws: MCPValidation.Failure.self) {
                try MCPValidation.normalize("tell_get_meeting", ["id": "meeting", "include_transcript": invalid])
            }
        }
        for value in [true, false] {
            #expect(try MCPValidation.normalize("tell_get_meeting", ["id": "meeting", "include_transcript": value])["include_transcript"] as? Bool == value)
        }
    }

    @Test func datesAndPlayback() async throws {
        let expected = Date(timeIntervalSince1970: 1_767_225_600)
        #expect(MCPValidation.date("2026-01-01", endOfDay: false) == expected)
        #expect(MCPValidation.dateBound("2026-01-01", endOfDay: true) == MCPValidation.DateBound(date: expected.addingTimeInterval(86_400), exclusive: true))
        let fractional = try #require(MCPValidation.date("2026-01-01T00:00:00.123Z", endOfDay: false))
        #expect(abs(fractional.timeIntervalSince(expected) - 0.123) < 0.000_001)
        #expect(MCPValidation.date("2026-01-01 00:00:00Z", endOfDay: false) == expected)
        #expect(MCPValidation.date("2026-02-30", endOfDay: false) == nil)
        var meeting = MCPServerTests.meetings().first { $0.id == "privat-1" }!
        // 23:59:59.9995 UTC must still be included by date-only `until: "2026-01-01"`
        meeting.startedAt = expected.addingTimeInterval(86_399.9995)
        var nextDay = SyntheticMeeting.make(profile: .privat); nextDay.id = "privat-next"; nextDay.startedAt = expected.addingTimeInterval(86_400)
        let shares = MCPServerTests.tempShares()
        defer { try? FileManager.default.removeItem(at: shares.url.deletingLastPathComponent()) }
        _ = shares.share(meeting)
        _ = shares.share(nextDay)
        let protected = MCPServerTests.meetings().first { $0.id == "point-1" }!
        try MCPServerTests.forceShare(shares, protected)
        let server = MCPServerTests.server(shares: shares, meetings: [meeting, nextDay, protected])
        let list = try await MCPServerTests.call(server, "tell_list_meetings", ["since": "2026-01-01", "until": "2026-01-01"])
        #expect(list["total"] as? Int == 1)
        let uri = "tell://meeting/privat-1/s02?rev=999"
        for key in ["id", "playback"] {
            let full = try await MCPServerTests.call(server, "tell_get_meeting", [key: uri, "includeTranscript": "false", "revision": 999])
            #expect(full["revision"] as? Int == 1 && full["transcript"] == nil)
        }
        for key in ["playback", "meeting_id", "segment_id"] {
            let quote = try await MCPServerTests.call(server, "tell_quote", [key: uri, "revision": 999])
            #expect(quote["segment"] as? String == "s02" && quote["revision"] as? Int == 1)
        }
        // P1 #4: malformed playback links with extra or empty path segments must fail with -32602
        for badURI in [
            "tell://meeting/privat-1/s02/extra",
            "tell://meeting//privat-1/s02",
            "tell://meeting/privat-1/",
            "tell://meeting/privat-1/s02#frag",
            "tell://meeting/privat-1",
            "https://meeting/privat-1/s02",
        ] {
            _ = try await Self.invalid(server, "tell_quote", ["playback": badURI])
        }
        let denied = try await MCPServerTests.callError(server, "tell_quote", ["playback": "tell://meeting/point-1/s02?rev=1", "include_protected": true, "protected": true])
        #expect(denied["error"] as? String == "not_found")
        let id = UUID()
        for key in ["playback", "clip_id"] {
            let frame = try MCPValidation.normalize("tell_get_clip_frame", [key: "tell://clip/\(id.uuidString)?t=1.4", "revision": 99, "trim": "secret"])
            #expect(frame["clip_id"] as? String == id.uuidString && frame["timestamp_s"] as? Double == 1.4)
            #expect(frame["revision"] == nil && frame["trim"] == nil)
        }
        let override = try MCPValidation.normalize("tell_get_clip_frame", ["clip_id": "tell://clip/\(id.uuidString)?t=1.4", "timestamp_s": "2"])
        #expect(override["timestamp_s"] as? Double == 2)
        // P2 #2: non-object arguments shows complete JSON-RPC tools/call example
        let badArgs = try await MCPServerTests.rpc(server, "tools/call", ["name": "tell_get_meeting", "arguments": "not-an-object"])
        let badMsg = try #require((badArgs["error"] as? [String: Any])?["message"] as? String)
        #expect(badMsg.contains(#""jsonrpc":"2.0""#) && badMsg.contains(#""method":"tools/call""#) && badMsg.contains(#""params":{"name":"tell_get_meeting","arguments":"#))
    }

    @Test func validationLog() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = MCPValidationLog(url: dir.appendingPathComponent("validation.jsonl"), maxBytes: 4096)
        var config = MCPServerTests.server().config
        #expect(config.validationLog == nil)
        config.validationLog = log
        let server = MCPServer(config: config)
        let secret = "MEETING TITLE PRIVAT 123 Müller"
        _ = try await Self.invalid(server, "tell_search_meetings", ["q": secret, "fields": secret, secret: secret])
        _ = try await Self.invalid(server, "tell_get_clip_frame", ["clip_id": secret, "timestamp_s": true])
        _ = try await Self.invalid(server, secret, ["id": secret])
        _ = await server.handle(line: "{")
        _ = await server.handle(line: "{}")
        _ = try await MCPServerTests.rpc(server, secret)
        let raw = try String(contentsOf: log.url, encoding: .utf8)
        #expect(!raw.contains(secret))
        let entries = try raw.split(separator: "\n").map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        #expect(entries.count == 6)
        #expect(entries.first?["tool"] as? String == "tell_search_meetings")
        #expect(entries.first?["category"] as? String == "invalid_enum")
        #expect(entries.first?["param"] as? String == "fields")
        #expect(entries.first?["arg_keys"] as? [String] == ["<unknown>", "fields", "q"])
        #expect(entries.map { $0["category"] as? String } == ["invalid_enum", "invalid_type", "unknown_tool", "parse_error", "invalid_request", "method_not_found"])
        for entry in entries {
            #expect(Set(entry.keys) == ["ts", "tool", "category", "param", "arg_keys"])
        }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask { log.record(tool: "tell_quote", category: "missing_param", param: "segment_id", keys: ["meeting_id"]) }
            }
        }
        let capped = try Data(contentsOf: log.url)
        #expect(capped.count <= 4096 && capped.last == 10)
        for line in String(decoding: capped, as: UTF8.self).split(separator: "\n") {
            #expect(try JSONSerialization.jsonObject(with: Data(line.utf8)) is [String: Any])
        }
        #expect(MCPLauncher.config([]).validationLog?.url.path == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SuperWispr/mcp-validation.jsonl").path)
        #expect(MCPLauncher.config(["--validation-log", log.url.path]).validationLog?.url == log.url)
        // P1 #1: enforce 0600 permissions, refuse symlinks, and rotate to a fresh file without copying foreign bytes
        let perms = try FileManager.default.attributesOfItem(atPath: log.url.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
        let foreignTarget = dir.appendingPathComponent("victim.txt")
        try "GEHEIMNIS_POINT_KUNDE".write(to: foreignTarget, atomically: true, encoding: .utf8)
        let symlinkLog = dir.appendingPathComponent("symlink.jsonl")
        try FileManager.default.createSymbolicLink(at: symlinkLog, withDestinationURL: foreignTarget)
        MCPValidationLog(url: symlinkLog, maxBytes: 1024).record(tool: "tell_quote", category: "missing_param", param: "segment_id", keys: [])
        #expect(try String(contentsOf: foreignTarget, encoding: .utf8) == "GEHEIMNIS_POINT_KUNDE")
        let foreignLog = dir.appendingPathComponent("foreign.jsonl")
        try (String(repeating: "VERTRAULICH_FREMD ", count: 80) + "\n").write(to: foreignLog, atomically: true, encoding: .utf8)
        MCPValidationLog(url: foreignLog, maxBytes: 1024).record(tool: "tell_quote", category: "missing_param", param: "segment_id", keys: [])
        let rotated = try String(contentsOf: foreignLog, encoding: .utf8)
        #expect(!rotated.contains("VERTRAULICH_FREMD"))
        #expect(rotated.split(separator: "\n").count == 1)
        // Hardlink refusal (st_nlink > 1)
        let hardTarget = dir.appendingPathComponent("important.txt")
        try (String(repeating: "IMPORTANT_DATA ", count: 80) + "\n").write(to: hardTarget, atomically: true, encoding: .utf8)
        let hardLog = dir.appendingPathComponent("hardlink.jsonl")
        try FileManager.default.linkItem(at: hardTarget, to: hardLog)
        MCPValidationLog(url: hardLog, maxBytes: 1024).record(tool: "tell_quote", category: "missing_param", param: "segment_id", keys: [])
        #expect(try String(contentsOf: hardTarget, encoding: .utf8).contains("IMPORTANT_DATA"))
        // Group/world-writable directory refusal
        let unsafeDir = dir.appendingPathComponent("world-writable", isDirectory: true)
        try FileManager.default.createDirectory(at: unsafeDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: unsafeDir.path)
        let unsafeLog = unsafeDir.appendingPathComponent("unsafe.jsonl")
        MCPValidationLog(url: unsafeLog, maxBytes: 1024).record(tool: "tell_quote", category: "missing_param", param: "segment_id", keys: [])
        #expect(!FileManager.default.fileExists(atPath: unsafeLog.path))
        // P1 #3: option value "--include-protected" must NEVER activate includeProtected
        let tricky = try MCPLauncher.parse(["--validation-log", "--include-protected"])
        #expect(tricky.validationLog == "--include-protected" && !tricky.includeProtected)
        #expect(MCPLauncher.config(["--validation-log", "--include-protected"]).includeProtected == false)
        #expect(throws: MCPLauncher.LaunchError.missingValue("--validation-log")) {
            try MCPLauncher.parse(["--validation-log"])
        }
        config.validationLog = MCPValidationLog(url: log.url.appendingPathComponent("not-a-directory"))
        _ = try await Self.invalid(MCPServer(config: config), "tell_quote", [:])
    }
}
