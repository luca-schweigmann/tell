import XCTest
@testable import SuperWispr

/// Harter Link auf das Entwicklungs-Programm mit Einmal-Namen. macOS legt Einstellungen eines Programms ohne Bundle unter
/// seinem Namen ab, auch mit fremdem `CFFIXED_USER_HOME`: So liest und schreibt ein Lauf nie die echten.
@MainActor
struct OneTimeProgram {
    let url = URL(fileURLWithPath: CLIContracts.testExecutable).deletingLastPathComponent()
        .appendingPathComponent(SettingsProof.programPrefix + UUID().uuidString)
    var name: String { url.lastPathComponent }

    func create() throws {
        // leere Reste früherer Läufe, die macOS erst nach deren Ende geschrieben hat
        let prefs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
        for old in (try? FileManager.default.contentsOfDirectory(at: prefs, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where old.lastPathComponent.hasPrefix(SettingsProof.programPrefix) {
            let written = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            if written.timeIntervalSinceNow < -3600 { try? FileManager.default.removeItem(at: old) }
        }
        try FileManager.default.linkItem(at: URL(fileURLWithPath: CLIContracts.testExecutable), to: url)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
        // leert den Bereich; die leere Datei räumt macOS nicht weg und schreibt sie mitunter erst einen Moment später
        UserDefaults.standard.removePersistentDomain(forName: name)
        CFPreferencesAppSynchronize(name as CFString)
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/\(name).plist")
        for _ in 0..<20 {
            try? FileManager.default.removeItem(at: file)
            Thread.sleep(forTimeInterval: 0.1)
        }
    }
}

/// Jeder Schalter der Einstellungen: in der echten Seite gedrückt, an und aus, Wirkung beim Verbraucher, dasselbe nach
/// einem Neustart. Jede Phase ist ein eigener Prozess mit leerem Datenordner; dazwischen fragen echte Prozesse über MCP
/// und CLI nach. Meetings und Videos mit echtem Inhalt prüft `AgentAccessTests` (TellCore).
@MainActor
final class SettingsProofTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent("tell-proof-\(UUID().uuidString)", isDirectory: true)
    private let program = OneTimeProgram()
    private static let deviceOnly = "Alles nur auf diesem Mac"
    /// Immer sichtbar, damit sich der Schutz auch wieder abschalten lässt
    private static let airPods = "AirPods-Ton schützen"

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try program.create()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: home)
        program.remove()
    }

    func testEverySwitchWorksOnAndOffAndAfterRestart() throws {
        let on = try phase("on")
        let own = UserDefaults.standard.persistentDomain(forName: program.name)
        XCTAssertNotNil(own?["arrowShot"], "Einstellungen landen nicht im eigenen Bereich")
        XCTAssertEqual(on.count, SettingsProof.switches.count)
        for (title, r) in on.sorted(by: { $0.key < $1.key }) where title != Self.deviceOnly {
            XCTAssertTrue(r.works, "\(title) an: keine Wirkung")
            XCTAssertEqual(r.shown, true, "\(title) an: Anzeige")
        }
        XCTAssertEqual(on[Self.deviceOnly], .init(shown: false, works: false))
        XCTAssertEqual(try phase("read"), on, "an: nach Neustart anders")
        XCTAssertEqual(try agentsSee(), ["dictation", "appshot", "wort", "cli-dictation", "cli-appshot"])

        let off = try phase("off")
        for (title, r) in off.sorted(by: { $0.key < $1.key }) where title != Self.deviceOnly && title != Self.airPods {
            XCTAssertFalse(r.works, "\(title) aus: wirkt weiter")
            XCTAssertNotEqual(r.shown, true, "\(title) aus: Anzeige")
        }
        XCTAssertEqual(off[Self.airPods], .init(shown: false, works: false))
        XCTAssertEqual(off[Self.deviceOnly], .init(shown: true, works: true))
        XCTAssertEqual(try phase("read"), off, "aus: nach Neustart anders")
        XCTAssertEqual(try agentsSee(), [])
    }

    private func phase(_ name: String) throws -> [String: SettingsProof.Result] {
        let out = home.appendingPathComponent("\(name).json")
        let r = try run(["--settings-proof", name, out.path], timeout: 120)
        XCTAssertEqual(r.code, 0, r.out)
        return try JSONDecoder().decode([String: SettingsProof.Result].self, from: Data(contentsOf: out))
    }

    /// Was ein Agent wirklich bekommt: `tell-mcp` über stdio und `tell search`
    private func agentsSee() throws -> Set<String> {
        func call(_ id: Int, _ tool: String) -> String {
            #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"\#(tool)","arguments":{}}}"#
        }
        let hello = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
        let input = [hello, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, call(2, "tell_search_dictations"), call(3, "tell_get_glossary")]
        let mcp = try run(["--mcp"], input: input.joined(separator: "\n") + "\n", timeout: 30).out
        XCTAssertEqual(mcp.split(separator: "\n").count, 3, "MCP antwortet nicht vollständig")
        // Je Art einzeln: Meetings würden hier den Schlüsselbund des Macs fragen
        var cli = ""
        for type in ["dictation", "appshot"] {
            let r = try run(["search", "--type", type, "--json"], timeout: 30).out
            XCTAssertTrue(r.contains("hits"), "CLI antwortet nicht: \(r)")
            cli += r
        }
        var seen: Set<String> = []
        if mcp.contains("Diktat Birke") { seen.insert("dictation") }
        if mcp.contains("Fenster Birke") { seen.insert("appshot") }
        if mcp.contains("Birkenhof") { seen.insert("wort") }
        if cli.contains("Diktat Birke") { seen.insert("cli-dictation") }
        if cli.contains("Fenster Birke") { seen.insert("cli-appshot") }
        return seen
    }

    private func run(_ args: [String], input: String? = nil, timeout: Double) throws -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = program.url
        p.arguments = args
        var env = ProcessInfo.processInfo.environment.merging(["SUPERWISPR_HOME": home.path, "CFFIXED_USER_HOME": home.path]) { $1 }
        env["TELL_DEFAULTS_SUITE"] = nil
        p.environment = env
        let out = Pipe(), stdin = Pipe()
        p.standardOutput = out; p.standardInput = stdin; p.standardError = FileHandle.nullDevice
        try p.run()
        if let input { stdin.fileHandleForWriting.write(Data(input.utf8)) }
        try stdin.fileHandleForWriting.close()
        let killer = Task.detached { try await Task.sleep(for: .seconds(timeout)); p.terminate() }
        defer { killer.cancel() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// „Verbinden“ bei Cursor: Tell kommt in die vorhandene Datei, alles andere darin bleibt
final class AgentConnectTests: XCTestCase {
    func testMergeKeepsEverythingElse() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-merge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(".cursor/mcp.json")
        func json() throws -> NSDictionary { try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary) }

        try AgentConnect.merge(into: file, binary: "/x/tell-mcp")
        XCTAssertEqual(try json(), ["mcpServers": ["tell": ["command": "/x/tell-mcp", "args": []]]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + ".vor-tell"))

        let old = Data(#"{"andere":[1],"mcpServers":{"fremd":{"url":"https://example.org","headers":{"a":"b"}},"tell":{"command":"/alt"}}}"#.utf8)
        try old.write(to: file)
        try AgentConnect.merge(into: file, binary: "/x/tell-mcp")
        XCTAssertEqual(try json(), ["andere": [1], "mcpServers": ["fremd": ["url": "https://example.org", "headers": ["a": "b"]],
                                                                 "tell": ["command": "/x/tell-mcp", "args": []]]])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file.path + ".vor-tell")), old)

        for broken in ["{kaputt", #"{"mcpServers":[]}"#, "[]"] {
            try Data(broken.utf8).write(to: file)
            XCTAssertThrowsError(try AgentConnect.merge(into: file, binary: "/x/tell-mcp"))
            XCTAssertEqual(try Data(contentsOf: file), Data(broken.utf8), "unlesbare Datei angefasst")
        }
    }
}
