import Foundation
import Testing
@testable import TellMCP

@Suite("MCPClientSetup: Ein-Klick-Anbindung, reine Logik")
struct MCPClientSetupTests {
    static let bin = "/Applications/Tell.app/Contents/MacOS/tell-mcp"

    @Test("Alle fünf Clients mit Titel; Claude Code und Codex mit direktem CLI-Aufruf")
    func commands() {
        #expect(MCPClient.allCases.map(\.title) == ["Claude Code", "Codex", "Hermes", "Cursor", "Antigravity"])
        let claude = MCPClient.setup(for: .claudeCode, binary: Self.bin)
        #expect(claude.command == ["claude", "mcp", "add", "--scope", "user", "tell", "--", Self.bin])
        #expect(claude.clipboard == "claude mcp add --scope user tell -- \(Self.bin)")
        let codex = MCPClient.setup(for: .codex, binary: Self.bin)
        #expect(codex.command == ["codex", "mcp", "add", "tell", "--", Self.bin])
        #expect(codex.clipboard == "codex mcp add tell -- \(Self.bin)")
    }

    @Test("Cursor, Antigravity, Hermes: nur Zwischenablage mit Konfig-Schnipsel und Ort im Hinweis")
    func snippets() throws {
        for c in [MCPClient.cursor, .antigravity] {
            let s = MCPClient.setup(for: c, binary: Self.bin)
            #expect(s.command == nil)
            #expect(s.clipboard == #"{"mcpServers":{"tell":{"args":[],"command":"\#(Self.bin)"}}}"#)
            let obj = try #require(JSONSerialization.jsonObject(with: Data(s.clipboard.utf8)) as? [String: Any])
            let tell = try #require((obj["mcpServers"] as? [String: Any])?["tell"] as? [String: Any])
            #expect(tell["command"] as? String == Self.bin && (tell["args"] as? [Any])?.isEmpty == true)
        }
        #expect(MCPClient.setup(for: .cursor, binary: Self.bin).hint.contains("~/.cursor/mcp.json"))
        #expect(MCPClient.setup(for: .antigravity, binary: Self.bin).hint.contains("~/.gemini/config/mcp_config.json"))
        let hermes = MCPClient.setup(for: .hermes, binary: Self.bin)
        #expect(hermes.command == nil && hermes.hint.contains("~/.hermes/config.yaml"))
        #expect(hermes.clipboard == "mcp_servers:\n  tell:\n    command: \"\(Self.bin)\"\n    args: []\n")
    }

    @Test("Pfade mit Leerzeichen und Anführungszeichen: Shell-Text gequotet, JSON/YAML escaped, Argumentliste unverändert")
    func odd() throws {
        let odd = "/Users/Max Muster/It's Tell/tell-mcp"
        let claude = MCPClient.setup(for: .claudeCode, binary: odd)
        #expect(claude.command?.last == odd)
        #expect(claude.clipboard == "claude mcp add --scope user tell -- '/Users/Max Muster/It'\\''s Tell/tell-mcp'")
        let json = MCPClient.setup(for: .cursor, binary: "/a \"b\"/tell-mcp").clipboard
        let obj = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(((obj["mcpServers"] as? [String: Any])?["tell"] as? [String: Any])?["command"] as? String == "/a \"b\"/tell-mcp")
    }

    @Test("Keine Ports, keine Token, kein Schlüsselmaterial in irgendeinem Text")
    func noSecrets() {
        for c in MCPClient.allCases {
            let s = MCPClient.setup(for: c, binary: Self.bin)
            let text = ([s.clipboard, s.hint] + (s.command ?? [])).joined(separator: " ").lowercased()
            for bad in ["token", "port", "bearer", "password", "localhost", "127.0.0.1", "--url", "authorization"] { #expect(!text.contains(bad), "\(c): \(bad)") }
        }
    }
}
