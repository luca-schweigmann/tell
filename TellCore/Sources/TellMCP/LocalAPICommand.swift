#if os(macOS)
import Foundation

enum LocalAPICommand {
    static let help = """
    tell-mcp token create --scopes \(APIScope.allCases.map(\.rawValue).joined(separator: ",")) [--agent-id <ID>]
    tell-mcp token revoke <UUID>
    tell-mcp serve --http [--sync] [--port <0-65535>] [--private-ip <RFC1918-Adresse>]
    Standard ist 127.0.0.1. Nur in einem verschlüsselten privaten Netz eine andere Adresse angeben. HTTP hat kein TLS.
    """

    static func run(_ args: [String]) async throws {
        let store = LocalAPITokenStore()
        if args.count == 4 || (args.count == 6 && args[4] == "--agent-id"), args.prefix(3) == ["token", "create", "--scopes"] {
            let scopes = try args[3].components(separatedBy: ",").map {
                guard let scope = APIScope(rawValue: $0) else { throw APIError.invalid }
                return scope
            }
            print(try store.create(Set(scopes), agentId: args.count == 6 ? args[5] : nil))
            return
        }
        if args.count == 3, args.prefix(2) == ["token", "revoke"], let id = UUID(uuidString: args[2]) {
            try store.revoke(id)
            return
        }
        var args = args
        let sync = args.dropFirst(2).first == "--sync"
        if sync { args.remove(at: 2) }
        guard args.prefix(2) == ["serve", "--http"], args.count.isMultiple(of: 2) else { throw APIError.invalid }
        var port: UInt16?
        var ip: String?
        for i in stride(from: 2, to: args.count, by: 2) {
            switch args[i] {
            case "--port" where port == nil:
                guard let number = UInt16(args[i+1]) else { throw APIError.invalid }
                port = number
            case "--private-ip" where ip == nil: ip = args[i+1]
            default: throw APIError.invalid
            }
        }
        let api = LocalAPI()
        let server = try LocalAPIServer(api: api, port: port ?? 0, address: ip ?? "127.0.0.1")
        let bound = try await server.start()
        defer { server.cancel() }
        let bridge = sync ? Task { await AgentSyncBridge(api: api).run() } : nil
        defer { bridge?.cancel() }
        let deliveries = Task {
            while !Task.isCancelled {
                await api.hooks.deliverDue()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        defer { deliveries.cancel() }
        let endpoint = MCPClientSetup.httpEndpoint(address: server.address, port: bound)
        let discovery = try JSONSerialization.data(withJSONObject: ["mcp": endpoint, "port": bound, "pid": getpid()] as APIObject)
        try store.publish(discovery, name: "discovery.json")
        let url = store.directory.appendingPathComponent("discovery.json")
        defer { if (try? Data(contentsOf: url)) == discovery { try? FileManager.default.removeItem(at: url) } }
        let hint = ip == nil ? MCPClientSetup.httpSetup(port: bound) : "Privates Interface aktiv. HTTP ohne TLS."
        FileHandle.standardError.write(Data("tell-mcp \(endpoint)\n\(hint)\n".utf8))
        let (signals, continuation) = AsyncStream<Void>.makeStream()
        let sources = [SIGTERM, SIGINT].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number)
            source.setEventHandler { continuation.finish() }
            source.resume()
            return source
        }
        defer { sources.forEach { $0.cancel() } }
        for await _ in signals {}
    }
}
#endif
