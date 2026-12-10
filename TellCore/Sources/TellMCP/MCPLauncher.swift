import Darwin
import Foundation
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

    public static func makeConfig(from options: Options) -> MCPServer.Config {
        let archive = options.dir.map { MeetingArchive(dir: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)) }
            ?? MeetingArchive()
        // langlebiger Prozess: unveränderte `.sealed`-Dateien werden nur einmal entschlüsselt (nur im Speicher)
        let index = MeetingIndex(archive: archive)
        let history = DictationHistory()
        let glossary = LocalGlossaryStore(url: options.glossary.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) })
        let shares = options.shares.map { AgentShareStore(url: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)) }
            ?? AgentShareStore()
        let clips = options.clips.map { ClipStore(root: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true), keys: KeychainJournalKey()) }
            ?? ClipStore.standard
        let logURL = options.validationLog.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SuperWispr/mcp-validation.jsonl")
        return MCPServer.Config(includeProtected: options.includeProtected,
                                meetings: sharedMeetings(index, shares: shares), glossary: { glossary.load() }, shares: shares, clips: { clips.list() },
                                snippets: { MCPSnippet.load() }, access: { MCPAccessSettings.load() },
                                dictations: { query, range, limit in
                                    // nur lesen: ohne vorhandenen Verlauf legt der Server keine Datenbank an
                                    FileManager.default.fileExists(atPath: history.url.path) ? history.search(query, range: range, limit: limit) : []
                                },
                                validationLog: MCPValidationLog(url: logURL))
    }

    /// Nur Meetings der Freigabeliste (geteilt oder widerrufen, für `access_revoked`) öffnen: ungeteilte Journale und
    /// POINT/Kunde (in Tell nie freigebbar) werden gar nicht erst entschlüsselt. Freigabeliste unlesbar: nichts.
    static func sharedMeetings(_ index: MeetingIndex, shares: AgentShareStore) -> @Sendable () -> [Meeting] {
        { index.load(only: Set(shares.all().map(\.meetingID))) }
    }

    public static func config(_ args: [String]) -> MCPServer.Config {
        let options = (try? parse(args)) ?? Options()
        return makeConfig(from: options)
    }

    public static func run(_ args: [String]) async {
        let options: Options
        do {
            options = try parse(args)
        } catch {
            FileHandle.standardError.write(Data("tell-mcp: \(error)\n".utf8))
            exit(2)
        }
        if options.showHelp {
            print("Nutzung: tell-mcp [--include-protected] [--dir <journal>] [--glossary <glossary.json>] [--shares <agent-shares.json>] [--clips <clips-ordner>] [--validation-log <datei>]  (MCP über stdio, nur freigegebene Meetings, Clips ohne Lokal-Profile)")
            return
        }
        let server = MCPServer(config: makeConfig(from: options))
        FileHandle.standardError.write(Data("tell-mcp \(MCPServer.version) bereit (stdio, nur lesend, nur freigegebene Meetings\(options.includeProtected ? ", Lokal-Profile zugelassen" : ""))\n".utf8))
        await server.serve()
    }
}
