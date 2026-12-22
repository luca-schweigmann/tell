import Foundation

/// Agent-Clients, an die sich `tell-mcp` mit einem Klick anbinden lässt (Einstellungen › Agents).
public enum MCPClient: String, CaseIterable, Sendable {
    case claudeCode, codex, hermes, cursor, antigravity

    public var title: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .hermes: "Hermes"
        case .cursor: "Cursor"
        case .antigravity: "Antigravity"
        }
    }
}

/// Reine Logik, kein Seiteneffekt: Diese Datei schreibt nie in fremde Konfigurationen und startet nichts. Die App
/// führt `command` auf Klick selbst aus (oder legt `clipboard` in die Zwischenablage). Keine Ports, keine Token:
/// `tell-mcp` ist ein stdio-Prozess, den der Client selbst startet.
public struct MCPClientSetup: Sendable, Equatable {
    public var client: MCPClient
    /// CLI-Aufruf (Programm + Argumente), den die App auf Klick direkt ausführen darf. nil = keine stabile CLI, nur Zwischenablage.
    public var command: [String]?
    /// Fertiger Text für die Zwischenablage: der Befehl für die Shell oder ein Konfig-Schnipsel
    public var clipboard: String
    /// Eine kurze Zeile für den Nutzer
    public var hint: String

    public init(client: MCPClient, command: [String]?, clipboard: String, hint: String) {
        self.client = client; self.command = command; self.clipboard = clipboard; self.hint = hint
    }
}

extension MCPClient {
    /// Name des Servers in den Konfigurationen der Clients
    public static let serverName = "tell"

    /// `binary` = absoluter Pfad zu `tell-mcp`
    public static func setup(for client: MCPClient, binary: String) -> MCPClientSetup {
        switch client {
        case .claudeCode:
            let cmd = ["claude", "mcp", "add", "--scope", "user", serverName, "--", binary]
            return MCPClientSetup(client: client, command: cmd, clipboard: shell(cmd),
                                  hint: "Trägt Tell für alle deine Projekte in Claude Code ein")
        case .codex:
            let cmd = ["codex", "mcp", "add", serverName, "--", binary]
            return MCPClientSetup(client: client, command: cmd, clipboard: shell(cmd),
                                  hint: "Trägt Tell in ~/.codex/config.toml ein")
        case .hermes:
            // Die Hermes-Doku kennt für stdio-Server nur den Eintrag in config.yaml (`hermes mcp add` dort nur mit Preset/URL)
            let yaml = "mcp_servers:\n  \(serverName):\n    command: \(json(binary))\n    args: []\n"
            return MCPClientSetup(client: client, command: nil, clipboard: yaml,
                                  hint: "In ~/.hermes/config.yaml einfügen, dann /reload-mcp")
        case .cursor:
            return MCPClientSetup(client: client, command: nil, clipboard: jsonSnippet(binary),
                                  hint: "In ~/.cursor/mcp.json einfügen")
        case .antigravity:
            return MCPClientSetup(client: client, command: nil, clipboard: jsonSnippet(binary),
                                  hint: "In ~/.gemini/config/mcp_config.json einfügen")
        }
    }

    /// `{"mcpServers":{"tell":{"command":"<binary>","args":[]}}}`
    static func jsonSnippet(_ binary: String) -> String {
        let obj: [String: Any] = ["mcpServers": [serverName: ["command": binary, "args": [String]()]]]
        let d = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: d, as: UTF8.self)
    }

    /// JSON-String (gültig auch als YAML-Skalar)
    static func json(_ s: String) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: [s], options: [.withoutEscapingSlashes])) ?? Data()
        let a = String(decoding: d, as: UTF8.self)
        return String(a.dropFirst().dropLast())
    }

    /// Shell-sicher: einfache Anführungszeichen nur, wo nötig
    static func shell(_ words: [String]) -> String {
        words.map { w in
            w.range(of: #"^[A-Za-z0-9_@%+=:,./~-]+$"#, options: .regularExpression) != nil ? w : "'" + w.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}

#if os(macOS)
extension MCPClientSetup {
    public static func httpEndpoint(address: String = "127.0.0.1", port: UInt16) -> String {
        LocalAPIServer.origin("\(address):\(port)") + "/mcp"
    }

    public static func httpSetup(port: UInt16) -> String {
        "codex mcp add tell --url \(httpEndpoint(port: port)) --bearer-token-env-var TELL_TOKEN"
    }
}
#endif
