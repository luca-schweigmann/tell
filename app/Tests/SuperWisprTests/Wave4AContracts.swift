@testable import SuperWispr
import Foundation
import TellClips
import TellCore
import TellMCP
import TellMeetings

/// Wave 4A (D-022): Streaming-Clip-Upload (POINT/Kunde ohne Request, Stücke direkt aus der Datei, Widerruf) und
/// `tell-mcp` (Index öffnet unveränderte Journale nicht neu, Diktatverlauf nur mit Opt-in, Bausteine ohne Zugangsdaten).
/// Alles headless im Temp-Ordner, ohne Netz und ohne Schlüsselbund.
@MainActor
enum ClipAccessContracts {
    static func run(report: (String, Bool, String) -> Void) async {
        await streaming(report: report)
        await mcp(report: report)
        settingsReload(report: report)
        enableNeedsReadableLists(report: report)
    }

    /// Hängt beim ersten Stück, bis der Upload abgebrochen wird; `DELETE` antwortet sofort
    final class HangingWorker: ClipHTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var started = false, revoked = false
        var chunkStarted: Bool { lock.withLock { started } }
        var deleted: Bool { lock.withLock { revoked } }
        func send(_ request: URLRequest, body: ClipHTTPBody) async throws -> (Data, HTTPURLResponse) {
            func reply(_ status: Int, _ json: String) -> (Data, HTTPURLResponse) {
                (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            if request.httpMethod == "DELETE" {
                lock.withLock { revoked = true }
                return reply(200, #"{"ok":true}"#)
            }
            if request.url!.path.hasSuffix("/init") {
                return reply(201, #"{"ok":true,"id":"selftestCancel01","uploadToken":"clip-token-cancel","limits":{"maxChunkBytes":8388608,"maxChunks":900,"maxClipBytes":1073741824}}"#)
            }
            lock.withLock { started = true }
            try await Task.sleep(for: .seconds(60))
            return reply(201, #"{"ok":true}"#)
        }
    }

    /// Live-Reload der Einstellungen zieht die MCP-Sperrliste nach; eine unlesbare Liste sperrt den Diktatzugang
    static func settingsReload(report: (String, Bool, String) -> Void) {
        let url = MCPAccessSettings.defaultURL
        let backup = try? Data(contentsOf: url)
        defer {
            if let backup { try? backup.write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
        }
        let suite = "tell-w4a-settings-\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else { return report("Wave 4A · Sperrliste beim Reload", false, "keine Defaults") }
        defer { d.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: d)
        AgentDictationAccess.set(true, settings: settings)
        d.set(["com.example.geheim"], forKey: "excludedApps")
        settings.reloadFromDefaults()
        let synced = MCPAccessSettings.load()
        d.set("kaputt", forKey: "excludedApps")
        settings.reloadFromDefaults()
        let broken = MCPAccessSettings.load()
        report("Wave 4A · Live-Reload zieht die MCP-Sperrliste nach, unlesbare Liste sperrt Diktate für Agents",
               synced.dictations && synced.protectedApps == ["com.example.geheim"] && !broken.dictations,
               "nachgezogen \(synced.protectedApps), gesperrt \(!broken.dictations)")
    }

    /// Einschalten mit unlesbarer Sperrliste (ausgeschlossene Apps oder Lokal-Labels): abgelehnt, nie `[]` als Ersatz gespeichert
    static func enableNeedsReadableLists(report: (String, Bool, String) -> Void) {
        let url = MCPAccessSettings.defaultURL
        let backup = try? Data(contentsOf: url)
        defer {
            if let backup { try? backup.write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
        }
        var refused = 0
        for key in ["excludedApps", "customLocalLabels"] {
            let suite = "tell-w4a-enable-\(UUID().uuidString)"
            guard let d = UserDefaults(suiteName: suite) else { continue }
            defer { d.removePersistentDomain(forName: suite) }
            d.set("kaputt", forKey: key)
            let settings = Settings(defaults: d)
            AgentDictationAccess.disable()
            let accepted = AgentDictationAccess.set(true, settings: settings)
            if !accepted, !MCPAccessSettings.load().dictations, !AgentDictationAccess.failure(settings).hasPrefix("Ließ") { refused += 1 }
        }
        report("Wave 4A · Diktate für Agents: Einschalten mit unlesbarer Sperrliste abgelehnt, kein leerer Ersatz gespeichert",
               refused == 2, "abgelehnt \(refused)/2")
    }

    /// Antwortet wie ein Worker mit Streaming-Vertrag v1 und schreibt jeden Request mit
    final class StreamWorker: ClipHTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [(URLRequest, Int)] = []
        var requests: [(URLRequest, Int)] { lock.withLock { log } }
        func send(_ request: URLRequest, body: ClipHTTPBody) async throws -> (Data, HTTPURLResponse) {
            let size: Int = switch body {
            case .none: 0
            case .data(let d): d.count
            case .file(let u): (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0
            }
            lock.withLock { log.append((request, size)) }
            let path = request.url!.path
            let json: String
            if path.hasSuffix("/init") {
                json = #"{"ok":true,"id":"selftestStream01","uploadToken":"clip-token-selftest","limits":{"maxChunkBytes":8388608,"maxChunks":900,"maxClipBytes":1073741824}}"#
            } else if path.hasSuffix("/finalize") {
                json = #"{"ok":true,"id":"selftestStream01","url":"https://clips.example.com/c/selftestStream01"}"#
            } else {
                json = #"{"ok":true}"#
            }
            let status = request.httpMethod == "DELETE" ? 200 : 201
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    static func streaming(report: (String, Bool, String) -> Void) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-w4a-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ClipStore(root: root, keys: InMemoryJournalKey())
        let config = ClipWorkerConfig(base: "https://clips.example.com", token: "selftest")!
        let tuning = ClipStreamTuning(chunkBytes: 16 << 10, maxAttempts: 2, retryBase: 0)

        func package(_ profile: MeetingPrivacyProfile) async throws -> ClipPackage {
            let m = ClipManifest(duration: 1, pixelWidth: 320, pixelHeight: 180, source: .display(displayID: 1), audio: ClipAudio(),
                                 profile: profile, state: .ready, title: "Selftest Stream")
            let dir = root.appendingPathComponent("\(m.id.uuidString).tellclip", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let w = try ClipWriter(url: dir.appendingPathComponent(ClipPackage.videoName), width: 320, height: 180, fps: 30, audio: false, realtime: false)
            for i in 0..<30 { if let pb = w.makePixelBuffer() { w.appendVideo(pb, at: Double(i) / 30) } }
            try await w.finish(endTime: 1)
            return try store.register(m, in: dir)
        }

        do {
            let blocked = StreamWorker()
            var locked = 0
            for profile in [MeetingPrivacyProfile.point, .kunde] {
                let p = try await package(profile)
                do { _ = try await ClipUploader(config: config, transport: blocked, tuning: tuning).uploadStreamed(p, export: try await ClipExporter.export(p), store: store) }
                catch let e as ClipShareError { if case .privacyLocalOnly = e { locked += 1 } }
            }
            report("Wave 4A · Streaming-Upload: Lokal-Profile gesperrt, 0 Requests", locked == 2 && blocked.requests.isEmpty,
                   "gesperrt \(locked)/2, Requests \(blocked.requests.count)")

            let p = try await package(.privat)
            let worker = StreamWorker()
            let up = ClipUploader(config: config, transport: worker, tuning: tuning)
            let export = try await ClipExporter.export(p)
            let size = (try? FileManager.default.attributesOfItem(atPath: export.url.path)[.size] as? Int) ?? 0
            final class Last: @unchecked Sendable { var value = -1.0 }
            let last = Last()
            let link = try await up.uploadStreamed(p, export: export, store: store, onProgress: { last.value = $0 })
            try await up.revoke(p, store: store)
            let shape = worker.requests.map { "\($0.0.httpMethod ?? "") \($0.0.url?.path ?? "")" }
            let chunks = worker.requests.filter { $0.0.url?.path.contains("/chunk/") == true }
            let expected = ["POST /api/clips/stream/init"] + (0..<chunks.count).map { "PUT /api/clips/stream/selftestStream01/chunk/\($0)" }
                + ["POST /api/clips/stream/selftestStream01/finalize"]
            let ok = Array(shape.prefix(expected.count)) == expected && shape.last == "DELETE /upload/selftestStream01"
                && chunks.count == (size + (16 << 10) - 1) / (16 << 10) && chunks.allSatisfy { $0.1 <= 16 << 10 }
                && chunks.allSatisfy { $0.0.value(forHTTPHeaderField: "Authorization") == "Bearer clip-token-selftest" }
                && link.isLive && last.value == 1 && p.shareLink() == nil && !FileManager.default.fileExists(atPath: export.url.path)
            report("Wave 4A · Streaming-Upload: init, Stücke aus der Datei mit Clip-Token, finalize, Widerruf per DELETE", ok,
                   "\(chunks.count) Stücke, \(size) Bytes, \(shape.count) Requests")

            // „Abbrechen“ in der Link-Zeile: ruhig zurück auf „Link erstellen“, Sitzung per DELETE zurückgebaut
            let hanging = HangingWorker()
            let savedCredentials = ClipWorkerAccess.credentials, savedTransport = ClipWorkerAccess.transport
            ClipWorkerAccess.credentials = InMemoryClipWorkerCredentials(config)
            ClipWorkerAccess.transport = hanging
            defer {
                ClipWorkerAccess.credentials = savedCredentials
                ClipWorkerAccess.transport = savedTransport
            }
            let c = try await package(.privat)
            let model = ClipLinkModel(clip: c)
            model.create(c, store: store)
            let start = ContinuousClock.now
            while !hanging.chunkStarted, ContinuousClock.now - start < .seconds(20) { try await Task.sleep(for: .milliseconds(20)) }
            let offered = model.uploadTask != nil && model.isWorking
            model.cancel()
            while model.uploadTask != nil, ContinuousClock.now - start < .seconds(40) { try await Task.sleep(for: .milliseconds(20)) }
            report("Wave 4A · Link-Zeile: Abbrechen während des Uploads endet ruhig (Link erstellen, DELETE, keine Fehlermeldung)",
                   offered && model.state == .idle && hanging.deleted && c.shareLink() == nil, "\(model.state)")
        } catch {
            report("Wave 4A · Streaming-Upload", false, "\(error)")
        }
    }

    static func mcp(report: (String, Bool, String) -> Void) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-w4a-mcp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = MeetingArchive(dir: root.appendingPathComponent("meetings", isDirectory: true), keys: InMemoryJournalKey())
        for (i, profile) in [MeetingPrivacyProfile.privat, .point, .genai].enumerated() {
            var m = SyntheticMeeting.make(profile: profile)
            m.id = "w4a-\(i)"
            _ = archive.save(m)
        }
        let index = MeetingIndex(archive: archive)
        let first = index.load().count, opened = index.stats.opened
        let second = index.load().count
        report("Wave 4A · tell-mcp-Index: zweiter Abruf entschlüsselt keine unveränderte Datei", first == 3 && second == 3
               && opened == 3 && index.stats.opened == 3, "geöffnet \(index.stats.opened)")

        let history = DictationHistory(url: root.appendingPathComponent("history.db"))
        history.record(app: "com.apple.Notes", mode: "notes", raw: "yoga", text: "Yoga-Plan für Montag.", sttMs: nil, polishMs: nil)
        history.record(app: "com.apple.mail", mode: "mail", raw: "kunde", text: "Schichtplan fürs Kunde-Team, Yoga am Abend.", sttMs: nil, polishMs: nil)
        let accessURL = root.appendingPathComponent(MCPAccessSettings.fileName)
        let server = MCPServer(config: .init(meetings: { index.load() }, glossary: { LocalGlossaryData() }, enricher: ExtractiveEnricher(),
                                             snippets: { [MCPSnippet(id: "a", trigger: "Adresse", text: "Hauptstraße 1, Musterstadt"),
                                                          MCPSnippet(id: "b", trigger: "WLAN", text: "Passwort: geheim123")] },
                                             access: { MCPAccessSettings.load(from: accessURL) },
                                             dictations: { q, r, n in history.search(q, range: r, limit: n) }))
        func call(_ tool: String, _ args: [String: Any] = [:]) async -> [String: Any] {
            let msg: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": args]]
            guard let data = try? JSONSerialization.data(withJSONObject: msg), let out = await server.handle(line: String(decoding: data, as: UTF8.self)),
                  let obj = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
                  let result = obj["result"] as? [String: Any] else { return [:] }
            return result["structuredContent"] as? [String: Any] ?? [:]
        }
        let off = await call("tell_search_dictations", ["query": "Yoga"])
        try? MCPAccessSettings(dictations: true).save(to: accessURL)
        let on = await call("tell_search_dictations", ["query": "Yoga"])
        let snippets = await call("tell_list_snippets")
        report("Wave 4A · Diktatverlauf für Agents: Standard aus (0 Einträge), mit Opt-in ohne Diktate mit Lokal-Etikett",
               off["enabled"] as? Bool == false && off["count"] as? Int == 0 && on["enabled"] as? Bool == true && on["count"] as? Int == 1,
               "aus \(off["count"] ?? "?"), an \(on["count"] ?? "?")")
        report("Wave 4A · Textbausteine für Agents ohne Zugangsdaten",
               snippets["count"] as? Int == 1 && snippets["withheld"] as? Int == 1, "\(snippets["count"] ?? "?")")
    }
}
