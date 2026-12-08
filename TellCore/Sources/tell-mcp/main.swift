import Foundation
import TellCore
import TellMCP
import TellMeetings

/// `tell-mcp [--include-protected] [--dir <journal-ordner>] [--glossary <glossary.json>] [--shares <agent-shares.json>]`
/// Lokaler MCP-Server über stdio, nur für freigegebene Meetings (`tell-meetings share <id>`). Eintragen z. B. in Claude Code: `claude mcp add tell -- tell-mcp`.
/// `--include-protected` nur setzen, wenn der Agent-Empfänger lokal bleibt (kein Cloud-Modell sieht POINT/Kunde).
@main
struct TellMCPMain {
    static func main() async {
        await MCPLauncher.run(Array(CommandLine.arguments.dropFirst()))
    }
}
