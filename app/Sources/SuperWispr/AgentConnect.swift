import AppKit
import TellMCP

/// „Agent & API“ → `Verbinden`: bindet `tell-mcp` (im Bundle unter `Contents/Helpers`) an einen Agent-Client.
/// Mit stabiler CLI (Claude Code, Codex) führt Tell den Eintrag auf Klick selbst aus; sonst liegt der fertige
/// Konfig-Schnipsel in der Zwischenablage. Keine Token, keine Ports: der Client startet `tell-mcp` selbst über stdio.
enum AgentConnect {
    /// Was ein Klick tut
    enum Plan: Equatable {
        case runCLI(executable: String, arguments: [String], setup: MCPClientSetup)
        case clipboard(MCPClientSetup)
        case missingHelper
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

    /// Reine Entscheidung (im Selftest geprüft). `which` findet ein Programm im Login-PATH.
    static func plan(for name: String, helper: String?, which: (String) -> String?) -> Plan? {
        guard let client = MCPClient.allCases.first(where: { $0.title == name }) else { return nil }
        guard let helper else { return .missingHelper }
        let setup = MCPClient.setup(for: client, binary: helper)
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
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let path = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return p.terminationStatus == 0 && path.hasPrefix("/") ? path : nil
    }

    /// Klick ausführen; liefert die neue Unterzeile der Zeile „Agent & API“
    @MainActor
    static func connect(_ name: String) async -> String {
        let helper = helperPath()
        let plan = await Task.detached { plan(for: name, helper: helper, which: which) }.value
        switch plan {
        case nil: return "Unbekannter Agent"
        case .missingHelper: return "tell-mcp fehlt in diesem Build"
        case .clipboard(let s):
            copy(s.clipboard)
            return "\(s.client.title): Eintrag kopiert. \(s.hint)"
        case .runCLI(let exe, let args, let s):
            let status = await Task.detached { () -> Int32 in
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                p.standardOutput = Pipe(); p.standardError = Pipe()
                guard (try? p.run()) != nil else { return -1 }
                p.waitUntilExit()
                return p.terminationStatus
            }.value
            if status == 0 { return "Mit \(s.client.title) verbunden" }
            copy(s.clipboard)   // schon eingetragen oder CLI-Fehler: Befehl liegt zum Nachsehen bereit
            return "\(s.client.title): Befehl kopiert, bitte im Terminal ausführen"
        }
    }

    /// Fertiger, lesbar eingerückter `mcpServers`-Schnipsel für `tell-mcp` (Claude Code `.mcp.json`, Cursor, Antigravity
    /// und jeder Client mit diesem Format). Quelle bleibt `MCPClient.setup` in TellMCP, hier nur hübsch formatiert.
    static func configJSON(helper: String) -> String {
        let compact = MCPClient.setup(for: .cursor, binary: helper).clipboard
        guard let obj = try? JSONSerialization.jsonObject(with: Data(compact.utf8)),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return compact }
        return String(decoding: pretty, as: UTF8.self)
    }

    /// 1 Klick „MCP-Konfiguration kopieren“: true = liegt in der Zwischenablage, false = `tell-mcp` fehlt im Build
    @MainActor
    static func copyConfig() -> Bool {
        guard let helper = helperPath() else { return false }
        copy(configJSON(helper: helper))
        return true
    }

    @MainActor
    private static func copy(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }
}
