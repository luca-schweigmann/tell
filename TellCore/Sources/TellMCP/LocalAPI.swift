#if os(macOS)
import Foundation
import os
import TellCore
import TellMeetings

typealias APIObject = [String: Any]

enum APIError: Int, Error {
    case invalid = 400, forbidden = 403, missing = 404, conflict = 409, keychainLocked = 503
}

struct LocalAPI: Sendable {
    let tokens: LocalAPITokenStore
    let archive: MeetingArchive
    let home: URL
    let base: MCPServer.Config
    let cleanup: MeetingCleanup
    let hooks: WebhookDispatcher
    private let incognito: @Sendable () -> Bool

    init(home: URL = TellHome.url, archive: MeetingArchive? = nil, config: MCPServer.Config? = nil,
         hooks: WebhookDispatcher? = nil,
         incognito: @escaping @Sendable () -> Bool = {
            TellHome.isShipped && UserDefaults(suiteName: "app.usetell.Tell")?.bool(forKey: "incognitoMode") != false
         }) {
        self.incognito = incognito
        self.home = home
        tokens = LocalAPITokenStore(home: home)
        self.archive = archive ?? MeetingArchive(dir: home.appendingPathComponent("data/meetings"),
                                                keys: KeychainJournalKey(allowInteraction: false))
        self.hooks = hooks ?? WebhookDispatcher(outbox: WebhookOutbox(url: home.appendingPathComponent("data/webhooks-outbox.db")),
            config: { WebhookConfig.load(from: home.appendingPathComponent(WebhookConfig.fileName)) },
            access: { MCPAccessSettings.load(from: home.appendingPathComponent(MCPAccessSettings.fileName)) },
            privacy: {
                var privacy = AgentPrivacyStore(home: home).load()
                if incognito() { privacy.deviceOnly = true }
                return privacy
            }, archive: self.archive, agents: { AgentAccessStore(home: home).recorded() ?? AgentAccess() },
            history: DictationHistory(url: home.appendingPathComponent("data/history.db")))
        base = config ?? MCPLauncher.makeConfig(from: .init(), home: home, keys: self.archive.cipher.keys)
        cleanup = MeetingCleanup(archive: self.archive, database: MeetingDatabase(directory: home.appendingPathComponent("data")),
                                 shares: base.shares, audioRoot: home.appendingPathComponent("data/meetings/audio"),
                                 wholeArea: { AgentGate.load(home: home).agents.meetings == .on })
    }

    private func gate() -> AgentGate {
        gate(shares: try? base.shares.checkedRecords())
    }

    func gate(shares: [String: AgentShare]?) -> AgentGate {
        var lists = base.access()
        lists.protectedLabels.append(contentsOf: ["POINT", "Lokal"])
        // A dictation credential must never grant App-Shot access.
        lists.appShots = false
        let access = AgentAccessStore(home: home).recorded() ?? AgentAccess()
        let privacy = AgentPrivacyStore(home: home).load()
        let valid = !incognito() && shares != nil && lists.valid
        return AgentGate(agents: valid ? access : AgentAccess(), privacy: privacy, lists: lists)
    }

    private func permittedMeetings(_ gate: AgentGate) -> [Meeting] {
        guard gate.isOpen(.meetings), let held = try? cleanup.heldFromMirroring(),
              let shares = try? base.shares.checkedRecords() else { return [] }
        return base.meetings().filter {
            gate.meeting($0, shares[$0.id]) && !held.contains($0.id) && (try? cleanup.database.hasProtectedCopy($0.id)) == false
        }
    }

    private func server(_ gate: AgentGate, auth: String?, reads: OSAllocatedUnfairLock<Set<String>>) -> MCPServer {
        var config = base
        config.agents = { tokens.authenticate(auth) == nil ? AgentAccess() : gate.agents }
        config.privacy = { gate.privacy }
        config.access = { gate.lists }
        config.meetings = {
            let meetings = permittedMeetings(gate)
            reads.withLock { $0.formUnion(meetings.map(\.id)) }
            return meetings
        }
        return MCPServer(config: config)
    }

    func handle(_ request: HTTPRequest, authority: String) async -> HTTPResponse {
        let headers = request.headers
        guard headers["host"] == authority,
              headers["origin"].map({ $0 == LocalAPIServer.origin(authority) }) ?? true,
              headers["sec-fetch-site"].map({ ["same-origin", "none"].contains($0.lowercased()) }) ?? true
        else { return HTTPResponse(403) }
        let auth = headers["authorization"]
        guard let identity = tokens.authenticate(auth) else { return HTTPResponse(401) }
        let scopes = identity.scopes
        if request.target == "/v1/health", request.method == "GET" {
            return HTTPResponse(200, ["ok": true, "version": MCPServer.version, "scopes": scopes.map(\.rawValue).sorted()])
        }
        let path = request.target.split(separator: "?", maxSplits: 1).first
        if request.method == "PATCH" || (request.method == "POST" && path == "/v1/meetings/import") {
            guard scopes.contains(.writeMeetings) else { return HTTPResponse(403) }
        }
        if request.method == "POST" || request.method == "PATCH" {
            let type = headers["content-type"]?.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces)
            guard type?.lowercased() == "application/json" else { return HTTPResponse(415) }
        }
        let policy = gate()
        let reads = OSAllocatedUnfairLock(initialState: Set<String>())
        let mcp = server(policy, auth: auth, reads: reads)
        do {
            let response: HTTPResponse
            if request.target == "/mcp" {
                guard scopes.contains(.mcp) else { throw APIError.forbidden }
                guard request.method == "POST" else { return HTTPResponse(405) }
                if let version = headers["mcp-protocol-version"], !MCPServer.protocolVersions.contains(version) { throw APIError.invalid }
                response = try await rpc(request.body, identity: identity, mcp: mcp)
            } else {
                response = try await rest(request, identity: identity, mcp: mcp)
            }
            guard tokens.authenticate(auth) == identity else { return HTTPResponse(401) }
            // The user may protect or revoke a meeting while a native MCP tool is awaiting synthesis.
            let ids = reads.withLock { $0 }
            guard gate() == policy, ids.isEmpty || ids.isSubset(of: permittedMeetings(policy).map(\.id)) else {
                throw APIError.missing
            }
            return response
        } catch APIError.keychainLocked {
            guard tokens.authenticate(auth) == identity else { return HTTPResponse(401) }
            guard gate() == policy else { return HTTPResponse(404) }
            return HTTPResponse(503, ["error": "keychain_locked", "message": "Kein Zugriff auf den Schlüsselbund. Bitte Mac entsperren und Zugriff prüfen."])
        } catch let error as APIError { return HTTPResponse(error.rawValue) }
        catch { return HTTPResponse(400) }
    }

    private func rest(_ request: HTTPRequest, identity: APIIdentity, mcp: MCPServer) async throws -> HTTPResponse {
        let scopes = identity.scopes
        let parts = request.target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = parts[0].components(separatedBy: "/")
        var query = [String: String]()
        if parts.count == 2 {
            for pair in parts[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard kv.count == 2, query[String(kv[0])] == nil,
                      let value = kv[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding else { throw APIError.invalid }
                query[String(kv[0])] = value
            }
        }
        let name: String
        var args = APIObject()
        guard path.count >= 3, path[1] == "v1" else { throw APIError.missing }
        switch (request.method, path[2], path.count) {
        case ("GET", "status", 3): name = "get_recording_status"
        case ("GET", "meetings", 3):
            name = "list_meetings"
            args["folder"] = query.removeValue(forKey: "folder")
            args["tag"] = query.removeValue(forKey: "tag")
        case ("PATCH", "meetings", 4),
             ("POST", "meetings", 4) where path[3] == "import":
            guard scopes.contains(.writeMeetings) else { throw APIError.forbidden }
            guard let fields = try JSONSerialization.jsonObject(with: request.body) as? APIObject,
                  fields["id"] == nil else { throw APIError.invalid }
            args = fields
            name = request.method == "PATCH" ? "update_meeting" : "import_meeting"
            if request.method == "PATCH" { args["id"] = path[3] }
        case ("GET", "meetings", 4) where path[3] == "search":
            name = "search_meetings"
            args["q"] = query.removeValue(forKey: "q")
        case ("GET", "meetings", 4):
            name = "get_meeting"
            args["id"] = path[3]
        case ("GET", "meetings", 5) where path[4] == "transcript":
            name = "get_transcript"
            args["id"] = path[3]
        case ("POST", "meetings", 5) where path[4] == "markers":
            name = "add_meeting_marker"
            guard scopes.contains(.markers) else { throw APIError.forbidden }
            guard let fields = try JSONSerialization.jsonObject(with: request.body) as? APIObject, fields["id"] == nil else { throw APIError.invalid }
            args = fields
            args["id"] = path[3]
        case ("GET", "dictations", 3):
            name = "tell_search_dictations"
            if let q = query.removeValue(forKey: "q"), !q.isEmpty { args["query"] = q }
            if let limit = query.removeValue(forKey: "limit") {
                guard let n = Int(limit), (1...50).contains(n) else { throw APIError.invalid }
                args["limit"] = n
            }
        case ("GET", "snippets", 3): name = "tell_list_snippets"
        case ("GET", "vocabulary", 3): name = "tell_get_glossary"
        case ("GET", "clips", 3): name = "tell_list_clips"
        case ("GET", "clips", 4):
            name = "tell_get_clip"
            args["clip_id"] = path[3]
        default: throw APIError.missing
        }
        guard query.isEmpty else { throw APIError.invalid }
        return HTTPResponse(200, try await call(name, args, identity: identity, mcp: mcp, rest: true))
    }

    func addMarker(_ id: String, _ args: APIObject, mcp: MCPServer) throws -> APIObject {
        guard let number = args["ts_sec"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let text = (args["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.utf8.contains(0), (1...500).contains(text.unicodeScalars.count) else { throw APIError.invalid }
        let time = number.doubleValue
        do {
            let marker = TimelineMarker(kind: .highlight, t: time, detail: text)
            let saved = try archive.appendHighlight(marker, to: id) { current in
                let policy = mcp.gate()
                guard let shares = try? base.shares.checkedRecords(), policy == gate(shares: shares),
                      policy.meeting(current, shares[id]), (try? cleanup.database.hasProtectedCopy(id)) == false
                else { throw APIError.missing }
                guard let end = current.endedAt, !archive.isProcessing(id) else { throw APIError.conflict }
                guard time >= 0, time <= end.timeIntervalSince(current.startedAt) else { throw APIError.invalid }
            }
            guard saved else { throw APIError.missing }
            return ["ok": true]
        } catch let error as APIError { throw error }
        catch { throw APIError.conflict }
    }
}
#endif
