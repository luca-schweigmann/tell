import AppKit
import TellMCP

/// Bindet `tell-mcp` (im Bundle unter `Contents/Helpers`) an Claude Code, Codex und Cursor. Claude Code und Codex über ihre
/// eigene CLI, Cursor durch Ergänzen von `~/.cursor/mcp.json`. Keine Token, keine Ports: der Client startet `tell-mcp` selbst.
enum AgentConnect {
    /// Was ein Klick je Client tut
    enum Plan: Equatable {
        case runCLI(executable: String, arguments: [String], setup: MCPClientSetup)
        case mergeJSON(URL, binary: String)
        case clipboard(MCPClientSetup)
        case missingHelper
    }

    /// Per Klick einrichtbar, in dieser Reihenfolge
    static let automatic: [MCPClient] = [.claudeCode, .codex, .cursor]

    static var userHome: URL { URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true) }

    /// Wo ein Client seine MCP-Server einträgt, nur zum lokalen Nachsehen
    private static let configs: [(name: String, path: String)] = [
        (MCPClient.claudeCode.title, ".claude.json"), (MCPClient.codex.title, ".codex/config.toml"), (MCPClient.cursor.title, ".cursor/mcp.json"),
        (MCPClient.antigravity.title, ".gemini/config/mcp_config.json"), (MCPClient.hermes.title, ".hermes/config.yaml"),
        ("Claude", "Library/Application Support/Claude/claude_desktop_config.json"),
    ]

    /// Programme, in deren Konfiguration `tell-mcp` schon steht
    static func connected(home: URL = userHome) -> [String] {
        configs.filter { (try? String(contentsOf: home.appendingPathComponent($0.path), encoding: .utf8))?.contains("tell-mcp") == true }.map(\.name)
    }

    /// Auf diesem Mac vorhandene Clients, die Tell per Klick einrichten kann
    static func installed(home: URL = userHome, which: (String) -> String? = which) -> [MCPClient] {
        automatic.filter { c in
            switch c {
            case .claudeCode: which("claude") != nil
            case .codex: which("codex") != nil
            default: FileManager.default.fileExists(atPath: home.appendingPathComponent(".cursor").path)
            }
        }
    }

    /// `tell-mcp` im ausgelieferten Bundle; im Entwickler-Build daneben im Build-Ordner (nil = fehlt)
    static func helperPath(bundle: URL = Bundle.main.bundleURL, executable: URL? = Bundle.main.executableURL) -> String? {
        let fm = FileManager.default
        let inBundle = bundle.appendingPathComponent("Contents/Helpers/tell-mcp").path
        if fm.isExecutableFile(atPath: inBundle) { return inBundle }
        if let dir = executable?.deletingLastPathComponent() {
            let side = dir.appendingPathComponent("tell-mcp").path
            if fm.isExecutableFile(atPath: side) { return side }
        }
        return nil
    }

    static func plan(for client: MCPClient, helper: String?, home: URL = userHome, which: (String) -> String?) -> Plan {
        guard let helper else { return .missingHelper }
        let setup = MCPClient.setup(for: client, binary: helper)
        if client == .cursor { return .mergeJSON(home.appendingPathComponent(".cursor/mcp.json"), binary: helper) }
        if let cmd = setup.command, let program = cmd.first, let exe = which(program) {
            return .runCLI(executable: exe, arguments: Array(cmd.dropFirst()), setup: setup)
        }
        return .clipboard(setup)
    }

    /// Programm im Login-PATH der Shell (Apps aus dem Finder kennen `~/.local/bin` & Co. sonst nicht)
    static func which(_ program: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v -- \(program)"]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return p.terminationStatus == 0 && path.hasPrefix("/") ? path : nil
    }

    /// Tell in eine vorhandene MCP-Datei eintragen, alles andere darin bleibt. Unlesbar: nichts anfassen.
    /// Vorher liegt eine Sicherung daneben.
    static func merge(into url: URL, binary: String) throws {
        let file = url.resolvingSymlinksInPath()
        var root: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: file.path) {
            let old = try Data(contentsOf: file)
            guard let known = try JSONSerialization.jsonObject(with: old) as? [String: Any],
                  known["mcpServers"] == nil || known["mcpServers"] is [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
            root = known
            try old.write(to: file.appendingPathExtension("vor-tell"), options: .atomic)
        }
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        servers[MCPClient.serverName] = ["command": binary, "args": [String]()]
        root["mcpServers"] = servers
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: file, options: .atomic)
    }

    /// Klick auf „Verbinden“: richtet alle übergebenen Clients ein und sagt in einem Satz, was herauskam
    @MainActor
    static func connect(_ clients: [MCPClient]) async -> String {
        let helper = helperPath()
        guard helper != nil else { return "Der Helfer für KI-Agents fehlt in diesem Build." }
        var done: [String] = [], failed: [MCPClientSetup] = []
        for client in clients {
            let setup = MCPClient.setup(for: client, binary: helper!)
            let ok = await Task.detached { () -> Bool in
                switch plan(for: client, helper: helper, which: which) {
                case .missingHelper, .clipboard: return false
                case .mergeJSON(let url, let binary): return (try? merge(into: url, binary: binary)) != nil
                case .runCLI(let exe, let args, _):
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: exe)
                    p.arguments = args
                    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
                    guard (try? p.run()) != nil else { return false }
                    p.waitUntilExit()
                    return p.terminationStatus == 0
                }
            }.value
            if ok { done.append(client.title) } else { failed.append(setup) }
        }
        if let first = failed.first {
            copy(first.clipboard)
            return "\(first.client.title) ging nicht. Der Befehl ist kopiert, füge ihn im Terminal ein."
        }
        return "\(done.formatted(.list(type: .and).locale(Locale(identifier: "de")))) \(done.count == 1 ? "ist" : "sind") verbunden. Einmal neu starten."
    }

    /// Fertiger, lesbar eingerückter `mcpServers`-Schnipsel für `tell-mcp` (jeder Client mit diesem Format)
    static func configJSON(helper: String) -> String {
        let compact = MCPClient.setup(for: .cursor, binary: helper).clipboard
        guard let obj = try? JSONSerialization.jsonObject(with: Data(compact.utf8)),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return compact }
        return String(decoding: pretty, as: UTF8.self)
    }

    /// „Befehl kopieren“: der Programmaufruf, den jeder MCP-Client kennt. false = `tell-mcp` fehlt im Build
    @MainActor
    static func copyCommand() -> Bool {
        guard let helper = helperPath() else { return false }
        copy(helper.contains(" ") ? "\"\(helper)\"" : helper)
        return true
    }

    /// Für Entwickler: JSON (nil) oder der Eintrag für einen bestimmten Client
    @MainActor
    static func copyConfig(for client: MCPClient? = nil) -> Bool {
        guard let helper = helperPath() else { return false }
        copy(client.map { MCPClient.setup(for: $0, binary: helper).clipboard } ?? configJSON(helper: helper))
        return true
    }

    /// Lokale HTTP-API und MCP über HTTP zum Einfügen ins Terminal: Schlüssel nur mit Leserechten, Server nur auf 127.0.0.1.
    /// Jeder Schritt mit einem deutschen Kommentar, damit niemand die Doku suchen muss.
    static func httpCommands(helper: String, port: UInt16 = 48671) -> String {
        let tool = helper.contains { $0 == " " || $0 == "'" || $0 == "\"" || $0 == "$" }
            ? "'" + helper.replacingOccurrences(of: "'", with: "'\\''") + "'" : helper
        return """
        # Tell: lokale HTTP-API und MCP über HTTP, nur auf diesem Mac (127.0.0.1)
        # 1. Schlüssel nur mit Leserechten für Meetings und Diktate anlegen. Er erscheint nur jetzt.
        export TELL_TOKEN="$(\(tool) token create --scopes read:meetings,read:dictations,mcp)"
        # 2. Server starten. Ctrl-C beendet ihn.
        \(tool) serve --http --port \(port)
        # 3. Im Agent eintragen: \(MCPClientSetup.httpEndpoint(port: port)) mit dem Header „Authorization: Bearer $TELL_TOKEN“.
        #    Codex: \(MCPClientSetup.httpSetup(port: port))
        # Zugang widerrufen: \(tool) token revoke "${TELL_TOKEN%%.*}"
        """
    }

    /// „Befehle kopieren“ unter „Für Entwickler“. false = `tell-mcp` fehlt im Build
    @MainActor
    static func copyHTTPCommands() -> Bool {
        guard let helper = helperPath() else { return false }
        copy(httpCommands(helper: helper))
        return true
    }

    @MainActor
    private static func copy(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }
}
