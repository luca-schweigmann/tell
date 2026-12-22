import Darwin
import Foundation
import Security
import TellClips
import TellCore
import TellMeetings

/// Gemeinsamer Start für `tell-mcp` und `tell-meetings mcp`: Journal (verschlüsselt, Schlüsselbund) und Wörterbuch lesen,
/// bei jedem Aufruf frisch, damit neue Meetings ohne Neustart sichtbar sind.
public enum MCPLauncher {
    public struct Options: Equatable, Sendable {
        public var dir: String?
        public var glossary: String?
        public var shares: String?
        public var clips: String?
        public var validationLog: String?
        public var includeProtected: Bool = false
        public var showHelp: Bool = false
    }

    public enum LaunchError: Error, Equatable, CustomStringConvertible, Sendable {
        case missingValue(String)
        case unknownArgument(String)

        public var description: String {
            switch self {
            case .missingValue(let flag): "Fehlender Wert für \(flag)"
            case .unknownArgument(let arg): "Unbekanntes Argument: \(arg)"
            }
        }
    }

    /// Einmaliges, typisiertes Parsen der Startargumente: Pfadwerte werden konsumiert und können nie
    /// gleichzeitig als `--include-protected` wirken.
    public static func parse(_ args: [String]) throws -> Options {
        var options = Options()
        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--help", "-h":
                options.showHelp = true
                i += 1
            case "--include-protected":
                options.includeProtected = true
                i += 1
            case "--dir", "--glossary", "--shares", "--clips", "--validation-log":
                guard i + 1 < args.count else { throw LaunchError.missingValue(arg) }
                let value = args[i + 1]
                switch arg {
                case "--dir": options.dir = value
                case "--glossary": options.glossary = value
                case "--shares": options.shares = value
                case "--clips": options.clips = value
                case "--validation-log": options.validationLog = value
                default: break
                }
                i += 2
            default:
                throw LaunchError.unknownArgument(arg)
            }
        }
        return options
    }

    public static func makeConfig(from options: Options, home: URL = TellHome.url,
                                  keys: any JournalKeyStore = KeychainJournalKey(allowInteraction: false)) -> MCPServer.Config {
        let archive = options.dir.map { MeetingArchive(dir: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true), keys: keys) }
            ?? MeetingArchive(dir: home.appendingPathComponent("data/meetings"), keys: keys)
        // langlebiger Prozess: unveränderte `.sealed`-Dateien werden nur einmal entschlüsselt (nur im Speicher)
        let index = MeetingIndex(archive: archive)
        let privacy = AgentPrivacyStore(home: home)
        let glossary = LocalGlossaryStore(url: options.glossary.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? LocalGlossaryStore.url(in: home))
        let agents = AgentAccessStore(home: home)
        let shares = options.shares.map { AgentShareStore(url: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)) }
            ?? AgentShareStore(url: home.appendingPathComponent("data/meetings/agent-shares.json"))
        let clips = options.clips.map { ClipStore(root: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true), keys: keys) }
            ?? ClipStore(root: home.appendingPathComponent("Clips"), keys: keys)
        let logURL = options.validationLog.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? home.appendingPathComponent("mcp-validation.jsonl")
        var config = MCPServer.Config(includeProtected: options.includeProtected,
                                meetings: sharedMeetings(index, shares: shares, privacy: privacy, agents: agents), glossary: { glossary.load() }, shares: shares, clips: { clips.list() },
                                snippets: { MCPSnippet.load(from: home.appendingPathComponent("data/snippets.json")) }, access: { MCPAccessSettings.load(from: home.appendingPathComponent(MCPAccessSettings.fileName)) }, privacy: { privacy.load() }, agents: { agents.load() },
                                validationLog: MCPValidationLog(url: logURL))
        config.historyURL = home.appendingPathComponent("data/history.db")
        return config
    }

    /// Nur freigegebene IDs und Widerrufe laden, alle erst mit dem ganzen Bereich. Im Geräteschutz bleiben die Journale gesperrt.
    /// Der Index selbst erteilt keine Berechtigung, das macht `AgentGate`.
    static func sharedMeetings(_ index: MeetingIndex, shares: AgentShareStore, privacy: AgentPrivacyStore? = nil,
                               agents: AgentAccessStore? = nil) -> @Sendable () -> [Meeting] {
        {
            let gate = AgentGate(agents: agents?.load(), privacy: privacy?.load() ?? AgentPrivacy(), lists: MCPAccessSettings())
            guard gate.agents.enabled, !gate.privacy.deviceOnly else { return [] }
            if gate.isOpen(.meetings), gate.agents.meetings == .on { return index.load() }
            // Widerrufene bleiben bekannt, damit ein Agent `access_revoked` statt `not_found` bekommt
            let ids = Set(shares.records().keys)
            return ids.isEmpty ? [] : index.load(only: ids)
        }
    }

    public static func config(_ args: [String]) -> MCPServer.Config {
        let options = (try? parse(args)) ?? Options()
        return makeConfig(from: options)
    }

    public static func run(_ args: [String]) async {
        #if os(macOS)
        // Der klassische macOS-Login-Schlüsselbund steuert Dialoge auch pro Prozess.
        // Nur im eigenständigen Server abschalten, nie beim Erstellen einer Config in der App.
        SecKeychainSetUserInteractionAllowed(false)
        if args.first == "token" || args.first == "serve" {
            do { try await LocalAPICommand.run(args) }
            catch {
                FileHandle.standardError.write(Data(("tell-mcp: HTTP-Aufruf fehlgeschlagen. Port, Token-ID und Zugriffsrechte prüfen.\n" + LocalAPICommand.help + "\n").utf8))
                exit(2)
            }
            return
        }
        #endif
        let options: Options
        do {
            options = try parse(args)
        } catch {
            FileHandle.standardError.write(Data("tell-mcp: \(error)\n".utf8))
            exit(2)
        }
        if options.showHelp {
            #if os(macOS)
            print(LocalAPICommand.help)
            #endif
            print("Nutzung: tell-mcp [--dir <journal>] [--glossary <glossary.json>] [--shares <agent-shares.json>] [--clips <clips-ordner>] [--validation-log <datei>]  (MCP über stdio, nur freigegebene Einträge)")
            return
        }
        let server = MCPServer(config: makeConfig(from: options))
        FileHandle.standardError.write(Data("tell-mcp \(MCPServer.version) bereit (stdio, nur lesend, nur freigegebene Meetings)\n".utf8))
        await server.serve()
    }
}
