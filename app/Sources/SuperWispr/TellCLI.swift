import AppKit
import AVFoundation
import Foundation
import TellCore
import TellMCP

/// D-014: Agent-First `tell` CLI. Läuft headless im selben Binary wie Tell.app (`main.swift` fängt es vor `NSApplication`
/// ab), liest und schreibt dieselben UserDefaults und Dateien wie die App und meldet jede Änderung per
/// `DistributedNotificationCenter`, damit die laufende App sofort neu lädt (ohne Neustart, ohne `defaults write`).
///
/// Nur der gemeinsame Agent-Kern liest vorhandene freigegebene Inhalte. Der explizite lokale Dateiimport
/// verarbeitet die übergebene Tonspur und legt einen neuen Verlaufseintrag an.
/// Sie kennt Einstellungen, Auslöser, Mikrofonwahl, Wörterbuch und Snippets. Diktatverlauf über `tell history` und `tell search`,
/// ausschließlich lesend, nur mit dem Opt-in aus Tell und mit denselben Filtern wie `tell_search_dictations` (`AgentDictations`).
enum TellCLI {
    static let changedNotification = notification("app.usetell.Tell.cliConfigChanged")
    static let statusRequestNotification = notification("app.usetell.Tell.cliStatusRequest")
    /// Die Meldungen gehen an alle Prozesse. Läufe mit Test-Suite bleiben unter sich, sonst lädt das installierte Tell neu.
    private static func notification(_ name: String) -> Notification.Name {
        let suite = ProcessInfo.processInfo.environment["TELL_DEFAULTS_SUITE"] ?? ""
        return Notification.Name(suite.isEmpty ? name : "\(name).\(suite)")
    }
    static let commands = ["status", "doctor", "config", "trigger", "mic", "dictionary", "snippet", "search", "history", "transcribe", "help", "version"]
    /// lokaler Build (`build-app.sh`) und öffentlicher Build (`package-dmg.sh`)
    static let knownBundleIDs = ["de.lucaschweigmann.superwispr", "app.usetell.Tell"]
    /// Diktier-Apps, die denselben Auslöser oder das Mikrofon belegen könnten (nur Namen, nie Inhalte)
    static let competitorNames = ["superwhisper", "wispr flow", "macwhisper", "voiceink", "aqua voice", "spokenly", "whispertyping"]

    /// CLI statt App: über den Namen `tell` gestartet (Symlink) oder das erste Argument ist ein Wort (auch ein vertippter
    /// Befehl: der endet mit Fehler, startet nie die App) bzw. `--help`, `-h`, `--json`. Die App selbst bekommt von
    /// Launch Services nie ein Wort als erstes Argument, die Entwickler-Flags beginnen alle mit `--`.
    static func isInvocation(_ args: [String]) -> Bool {
        if URL(fileURLWithPath: args.first ?? "").lastPathComponent == "tell" { return true }
        guard args.count > 1 else { return false }
        let first = args[1]
        return !first.hasPrefix("-") || ["--help", "-h", "--json"].contains(first)
    }

    // MARK: Ergebnis & Fehler

    struct Failure: Error {
        var code: String
        var message: String
        var exit: Int32 = 2
        var hint: String? = nil
    }

    struct Output {
        var json: [String: Any]
        var text: String
        var exit: Int32 = 0
    }

    /// Alles, was die CLI von außen braucht. `live()` für echte Läufe, der Selftest baut sich eine isolierte Umgebung.
    struct Env {
        var defaults: UserDefaults
        var domain: String
        var home: URL
        var executable: String
        var version: String?
        var build: String?
        var devices: () -> [AudioDevices.Device]
        var systemDefault: () -> AudioDevices.Device?
        var instances: () -> [Instance]
        var competitors: () -> [String]
        /// Zustand der laufenden App (`fresh` = vorher anfragen und kurz warten)
        var appStatus: (_ fresh: Bool) -> (status: TellAppStatus, fresh: Bool)?
        var notify: (_ scope: [String]) -> Void
        var userBin: URL
        var stdout: (String) -> Void
        var stderr: (String) -> Void
    }

    struct Instance: Equatable {
        var pid: Int32
        var bundleID: String?
        var path: String?
        var version: String?
        var build: String?
    }

    // MARK: Einstieg

    @MainActor
    static func main(_ args: [String]) -> Int32 {
        run(Array(args.dropFirst()), env: .live())
    }

    @MainActor
    static func run(_ argv: [String], env: Env) -> Int32 {
        let wantsJSON = argv.contains("--json")
        do {
            let p = try parse(argv)
            let out = try dispatch(p, env: env)
            if p.json {
                var j = out.json
                j["ok"] = out.exit == 0
                env.stdout(jsonString(j))
            } else {
                env.stdout(out.text)
            }
            return out.exit
        } catch let f as Failure {
            if wantsJSON {
                var e: [String: Any] = ["code": f.code, "message": f.message]
                if let h = f.hint { e["hint"] = h }
                env.stdout(jsonString(["ok": false, "error": e]))
            } else {
                env.stderr("tell: \(f.message)" + (f.hint.map { "\n\($0)" } ?? ""))
            }
            return f.exit
        } catch {
            env.stderr("tell: \(error.localizedDescription)")
            return 1
        }
    }

    @MainActor
    static func transcribe(_ args: [String], env: Env, recognize: FileTranscription.Recognize = FileTranscription.local) async -> Int32 {
        do {
            let p = try parse(args)
            guard p.words.count == 2, p.words.first == "transcribe",
                  p.options.keys.allSatisfy({ $0 == "--profile" }) else {
                throw Failure(code: "usage", message: "tell transcribe <pfad> [--profile <name>] [--json]")
            }
            guard !env.defaults.bool(forKey: "incognitoMode") else { throw FileTranscription.Failure.privateMode }
            var profile: DictationProfile?
            if let name = p.options["--profile"] {
                let matches = try MacProfiles.shared.store.profiles().filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                guard matches.count == 1 else { throw Failure(code: "profile", message: "Profil fehlt oder ist nicht eindeutig.") }
                profile = matches[0]
            }
            let config = CohereConfig.current(env.defaults)
            await LocalSTT.shared.configure(engine: { config })
            let result = try await FileTranscription.run(URL(fileURLWithPath: p.words[1]), profile: profile,
                languages: config.languages, incognito: { env.defaults.bool(forKey: "incognitoMode") }, recognize: recognize)
            env.stdout(p.json ? jsonString(["ok": true, "id": result.id, "text": result.text, "source": result.source])
                              : result.text)
            env.notify(["history"])
            return 0
        } catch {
            var unsaved: String?
            if case FileTranscription.Failure.history(let text) = error { unsaved = text }
            let failure = error as? Failure ?? Failure(code: "transcription", message: error.localizedDescription, exit: 1)
            if args.contains("--json") {
                var reply: [String: Any] = ["ok": false, "error": ["code": failure.code, "message": failure.message]]
                reply["text"] = unsaved
                env.stdout(jsonString(reply))
            } else {
                if let unsaved { env.stdout(unsaved) }
                env.stderr("tell: \(failure.message)")
            }
            return failure.exit
        }
    }

    // MARK: Argumente

    struct Parsed {
        var words: [String] = []
        var json = false
        var help = false
        var options: [String: String] = [:]
    }

    static let valueOptions: Set<String> = ["--profile", "--mode", "--alias", "--type", "--app", "--query", "--since", "--until", "--limit"]

    static func parse(_ argv: [String]) throws -> Parsed {
        var p = Parsed()
        var i = 0
        var rest = false
        while i < argv.count {
            let a = argv[i]
            if rest {
                p.words.append(a)
            } else if a == "--" {
                rest = true
            } else if a == "--json" {
                p.json = true
            } else if a == "--help" || a == "-h" {
                p.help = true
            } else if valueOptions.contains(a) {
                guard i + 1 < argv.count else { throw Failure(code: "missing_value", message: "\(a) braucht einen Wert.") }
                p.options[a] = argv[i + 1]
                i += 1
            } else if a.hasPrefix("--"), let eq = a.firstIndex(of: "="), valueOptions.contains(String(a[..<eq])) {
                p.options[String(a[..<eq])] = String(a[a.index(after: eq)...])
            } else if a.hasPrefix("--") || (a.hasPrefix("-") && a.count > 1 && a != "-") {
                throw Failure(code: "unknown_option", message: "Unbekannte Option \(a).", hint: "tell --help zeigt alle Befehle.")
            } else {
                p.words.append(a)
            }
            i += 1
        }
        return p
    }

    @MainActor
    static func dispatch(_ p: Parsed, env: Env) throws -> Output {
        let cmd = p.words.first
        let rest = Array(p.words.dropFirst())
        if p.help || cmd == nil || cmd == "help" {
            let topic = cmd == "help" ? rest.first : cmd
            return try help(topic)
        }
        let settings = Settings(defaults: env.defaults)
        if cmd == "snippet" || cmd == "dictionary" {
            let gate = AgentGate.load(home: env.home)
            if gate.privacy.deviceOnly { throw Failure(code: "device_only", message: "Nur auf diesem Gerät ist aktiv.", exit: 1) }
            if !gate.isOpen(.words) {
                throw Failure(code: "access_off", message: "Wörter sind für Agents und Terminal aus.", exit: 1,
                              hint: "Einschalten in Tell unter Einstellungen > KI-Agents > Wörter.")
            }
        }
        switch cmd! {
        case "status": try noExtra(rest, "status"); return status(env: env, settings: settings)
        case "doctor": try noExtra(rest, "doctor"); return doctor(env: env, settings: settings)
        case "version": try noExtra(rest, "version"); return version(env: env)
        case "config": return try config(rest, env: env, settings: settings)
        case "trigger": return try trigger(rest, options: p.options, env: env, settings: settings)
        case "mic": return try mic(rest, env: env, settings: settings)
        case "dictionary": return try dictionary(rest, options: p.options, env: env)
        case "snippet": return try snippet(rest, env: env)
        case "search":
            try noExtra(rest, "search")
            let filters = Dictionary(uniqueKeysWithValues: p.options.map { (String($0.key.dropFirst(2)), $0.value) })
            do {
                let response = try MCPServer.searchItems(home: env.home, filters: filters)
                let hits = response["hits"] as? [[String: Any]] ?? []
                let text = hits.map { hit in
                    "\(hit["id"] as? String ?? "")  \(hit["at_unix"] as? Double ?? 0)\n\(hit["text"] as? String ?? "")"
                }.joined(separator: "\n\n")
                return Output(json: response, text: hits.isEmpty ? "Keine Treffer" : text)
            } catch {
                throw Failure(code: "invalid_filter", message: "Ungültiger Suchfilter.", hint: "tell search --help zeigt die Optionen.")
            }
        case "history": return try history(rest, options: p.options, env: env)
        default:
            throw Failure(code: "unknown_command", message: "Unbekannter Befehl \(cmd!).", hint: "Befehle: \(commands.joined(separator: ", "))")
        }
    }

    private static func noExtra(_ rest: [String], _ cmd: String) throws {
        guard rest.isEmpty else { throw Failure(code: "unexpected_argument", message: "\(cmd) nimmt keine Argumente (\(rest.joined(separator: " ")))." ) }
    }

    // MARK: status

    @MainActor
    static func status(env: Env, settings: Settings) -> Output {
        let instances = env.instances()
        let app = env.appStatus(!instances.isEmpty)
        let asr = asrReport(env: env, settings: settings, app: app)
        let model = modelReport(env: env, asr: asr)
        let mic = micReport(env: env, settings: settings)
        let g = glossary(env).load()
        let snippets = snippetStore(env).active
        let t = settings.triggers

        var appJSON: [String: Any] = ["running": !instances.isEmpty, "instances": instances.map(instanceJSON)]
        if let first = instances.first {
            appJSON["pid"] = Int(first.pid)
            appJSON["version"] = nul(first.version)
            appJSON["build"] = nul(first.build)
            appJSON["bundleId"] = nul(first.bundleID)
        }
        let perms = permissionsJSON(app)
        let gate = AgentGate.load(home: env.home), privacy = gate.privacy, words = gate.isOpen(.words)
        let json: [String: Any] = [
            "app": appJSON,
            "cli": ["version": nul(env.version), "build": nul(env.build), "path": env.executable,
                    "defaultsDomain": env.domain],
            "permissions": perms,
            "privacy": ["device_only": privacy.deviceOnly, "recognition": privacy.recognition,
                        "sync": privacy.sync, "agent_access": privacy.agentAccess],
            "model": model,
            "asr": asr,
            "microphone": mic,
            "triggers": triggersJSON(t),
            "dictionary": ["terms": nul(words ? g.terms.count : nil), "aliases": nul(words ? g.aliases.count : nil)],
            "snippets": ["count": nul(words ? snippets.count : nil)],
        ]

        var lines: [String] = []
        if let first = instances.first {
            lines.append("Tell \(first.version ?? "?") (\(first.build ?? "?")) läuft, PID \(first.pid)")
        } else {
            lines.append("Tell läuft nicht")
        }
        if let app {
            let s = app.status
            lines.append("Rechte\(app.fresh ? "" : " (Stand von vorhin)"): Mikrofon \(micWord(s.microphone)), Bedienungshilfen \(yes(s.accessibility)), "
                         + "Eingabeüberwachung \(yes(s.inputMonitoring)), Bildschirmaufnahme \(yes(s.screenRecording))")
        } else {
            lines.append("Rechte: unbekannt (nur die laufende Tell-App kann sie melden)")
        }
        let modelName = model["name"] as? String
        lines.append("Sprachmodell: \(modelName ?? String("fehlt"))\((model["loaded"] as? Bool) == true ? ", geladen" : "")")
        lines.append("Erkennung: \(asr["engine"] as? String ?? "nicht bereit")\((asr["source"] as? String) == "app" ? "" : " (erwartet)")"
                     + ((asr["engine"] as? String)?.hasPrefix("cohere-") == true ? ", \(settings.cohereMode.rawValue), Sprache \(settings.languages.stored)" : ""))
        let active = mic["active"] as? [String: Any]
        lines.append("Mikrofon: \(active?["name"] as? String ?? "keins") (\(active?["transport"] as? String ?? "?")), Auswahl \(mic["selection"] as? String ?? "auto")"
                     + ((mic["avoidedBluetooth"] as? Bool) == true ? ", Bluetooth gemieden" : ""))
        lines.append("Auslöser: Diktieren \(bindingText(t.primary)), Zweit \(t.secondary.map(bindingText) ?? "aus"), "
                     + "App-Shot \(t.t3Quick.map(bindingText) ?? "aus"), Senden \(t.send.map { spec($0) } ?? "aus")")
        lines.append(words ? "Wörterbuch: \(g.terms.count) Begriffe, \(g.aliases.count) Korrekturen. Snippets: \(snippets.count)"
                     : "Wörter: für Agents und Terminal aus")
        return Output(json: json, text: lines.joined(separator: "\n"))
    }

    static func permissionsJSON(_ app: (status: TellAppStatus, fresh: Bool)?) -> [String: Any] {
        guard let app else {
            return ["source": "unavailable", "microphone": NSNull(), "accessibility": NSNull(), "inputMonitoring": NSNull(),
                    "screenRecording": NSNull(), "hotkeyActive": NSNull()]
        }
        let s = app.status
        return ["source": app.fresh ? "app" : "stale", "updatedAt": iso(s.updatedAt), "microphone": s.microphone,
                "accessibility": s.accessibility, "inputMonitoring": s.inputMonitoring, "screenRecording": s.screenRecording,
                "hotkeyActive": s.hotkeyActive, "tapActive": s.tapActive]
    }

    static func instanceJSON(_ i: Instance) -> [String: Any] {
        ["pid": Int(i.pid), "bundleId": nul(i.bundleID), "path": nul(i.path), "version": nul(i.version),
         "build": nul(i.build)]
    }

    static func modelReport(env: Env, asr: [String: Any]) -> [String: Any] {
        let models = env.home.appendingPathComponent("models", isDirectory: true)
        let override = ProcessInfo.processInfo.environment["SUPERWISPR_ASR_MODEL"].flatMap { $0.isEmpty ? nil : [$0] } ?? []
        let dirs = (override + SuperWisprHome.asrModelPreference).map { models.appendingPathComponent($0, isDirectory: true) }
        let paths = CohereModelPaths(models: models)
        let engine = asr["engine"] as? String ?? asr["expected"] as? String
        let complete: URL?
        switch engine {
        case CohereBackend.coreML.statusName: complete = paths.coreMLComplete ? paths.coreMLDir : nil
        case CohereBackend.metal.statusName: complete = paths.metalComplete ? paths.metalDir : nil
        default:
            complete = dirs.first { LocalSTT.missingFiles(in: $0).isEmpty
                && !FileManager.default.fileExists(atPath: LocalSTT.downloadMarker(for: $0).path) }
        }
        let ctc = LocalSTT.ctcModelAvailable(at: models.appendingPathComponent(SuperWisprHome.ctcModelName, isDirectory: true))
        return ["available": complete != nil, "name": nul(complete?.lastPathComponent), "loaded": asr["ready"] ?? NSNull(),
                "vocabularyModel": ctc, "candidates": (dirs + [paths.metalDir, paths.coreMLDir]).map(\.lastPathComponent)]
    }

    /// Aktive Erkennung: meldet die laufende App; sonst die nach Wahl, Modellen und macOS erwartete
    @MainActor
    static func asrReport(env: Env, settings: Settings, app: (status: TellAppStatus, fresh: Bool)?) -> [String: Any] {
        let paths = CohereModelPaths(models: env.home.appendingPathComponent("models", isDirectory: true))
        let expected = settings.asrEngine == .cohereNano
            ? CohereSTT.backends(metal: paths.metalComplete, coreML: paths.coreMLComplete, metal4: CohereSTT.metal4Available).first?.statusName
                ?? LocalSTT.parakeetName
            : LocalSTT.parakeetName
        let live = app.flatMap { $0.fresh ? $0.status : nil }
        let reported = live?.asrEngine
        // Alte Apps meldeten teils auch vor dem Laden schon Parakeet.
        let engine: String? = live?.modelLoaded == false ? nil : (reported ?? expected)
        return ["engine": nul(engine), "expected": expected, "ready": nul(live?.modelLoaded),
                "source": reported != nil || live?.modelLoaded == false ? "app" : "expected",
                "selected": kebab(settings.asrEngine.rawValue), "mode": settings.cohereMode.rawValue,
                "language": settings.languages.stored,
                "cohereModels": ["metal": paths.metalComplete, "coreml": paths.coreMLComplete]]
    }

    // MARK: doctor

    struct Check {
        enum Level: String { case ok, warn, error }
        var id: String
        var level: Level
        var title: String
        var fix: String? = nil
        var command: String? = nil

        var json: [String: Any] {
            ["id": id, "status": level.rawValue, "title": title, "fix": nul(fix), "command": nul(command)]
        }
    }

    @MainActor
    static func doctor(env: Env, settings: Settings) -> Output {
        var checks: [Check] = []
        let instances = env.instances()
        let app = env.appStatus(!instances.isEmpty)
        let openApp = "open -b \(env.domain)"

        if instances.isEmpty {
            checks.append(Check(id: "app.running", level: .error, title: "Tell läuft nicht", fix: "Tell starten", command: openApp))
        } else if instances.count > 1 {
            checks.append(Check(id: "app.running", level: .error, title: "\(instances.count) Tell-Instanzen laufen gleichzeitig",
                                fix: "Nur eine Tell-App laufen lassen (PIDs \(instances.map { String($0.pid) }.joined(separator: ", ")))"))
        } else {
            checks.append(Check(id: "app.running", level: .ok, title: "Tell läuft (PID \(instances[0].pid))"))
        }

        let pane = "open \"x-apple.systempreferences:com.apple.preference.security?Privacy_"
        if let s = app?.status {
            let stale = app?.fresh == false ? " (Stand von vorhin)" : ""
            checks.append(s.microphone == "granted"
                ? Check(id: "permission.microphone", level: .ok, title: "Mikrofon erlaubt\(stale)")
                : Check(id: "permission.microphone", level: .error, title: "Mikrofon nicht erlaubt (\(s.microphone))\(stale)",
                        fix: "Systemeinstellungen > Datenschutz > Mikrofon: Tell erlauben", command: pane + "Microphone\""))
            checks.append(s.accessibility
                ? Check(id: "permission.accessibility", level: .ok, title: "Bedienungshilfen erlaubt\(stale)")
                : Check(id: "permission.accessibility", level: .error, title: "Bedienungshilfen fehlen\(stale)",
                        fix: "Systemeinstellungen > Datenschutz > Bedienungshilfen: Tell erlauben", command: pane + "Accessibility\""))
            checks.append(s.inputMonitoring
                ? Check(id: "permission.inputMonitoring", level: .ok, title: "Eingabeüberwachung erlaubt\(stale)")
                : Check(id: "permission.inputMonitoring", level: .warn, title: "Eingabeüberwachung fehlt\(stale)",
                        fix: "Systemeinstellungen > Datenschutz > Eingabeüberwachung: Tell erlauben", command: pane + "ListenEvent\""))
            checks.append(s.screenRecording
                ? Check(id: "permission.screenRecording", level: .ok, title: "Bildschirmaufnahme erlaubt\(stale)")
                : Check(id: "permission.screenRecording", level: .warn, title: "Bildschirmaufnahme fehlt, App-Shots ohne Bild\(stale)",
                        fix: "Tell > Einstellungen > Aufnehmen: bei „Bildschirmaufnahme“ auf „Erlauben“ klicken", command: pane + "ScreenCapture\""))
            checks.append(s.hotkeyActive && s.tapActive
                ? Check(id: "hotkey.tap", level: .ok, title: "Auslöser aktiv")
                : Check(id: "hotkey.tap", level: .error, title: s.hotkeyActive ? "Auslöser hört nur mit (Bedienungshilfen fehlen)" : "Auslöser aus",
                        fix: "Bedienungshilfen für Tell erlauben, danach greift die Taste sofort", command: pane + "Accessibility\""))
        } else if !instances.isEmpty {
            checks.append(Check(id: "permissions", level: .warn, title: "Tell meldet keine Rechte (ältere Version ohne CLI-Brücke?)",
                                fix: "Tell auf die aktuelle Version bringen und neu starten"))
        }

        let asr = asrReport(env: env, settings: settings, app: app)
        let model = modelReport(env: env, asr: asr)
        if model["available"] as? Bool == true {
            let loaded = model["loaded"] as? Bool
            checks.append(Check(id: "model", level: loaded == false ? .warn : .ok,
                                title: "Sprachmodell \(model["name"] as? String ?? "?")\(loaded == false ? " ist nicht bereit" : " vorhanden")"))
        } else if model["loaded"] as? Bool == true, asr["source"] as? String == "app" {
            checks.append(Check(id: "model", level: .warn, title: "Modell im Speicher, lokale Dateien unvollständig",
                                fix: "Vor dem nächsten Start die Modelldateien prüfen"))
        } else {
            checks.append(Check(id: "model", level: .error, title: "Kein vollständiges Sprachmodell",
                                fix: "Tell öffnen, das Modell lädt einmalig (danach offline)", command: openApp))
        }

        if settings.asrEngine == .cohereNano, asr["engine"] as? String == LocalSTT.parakeetName {
            let fallback = asr["source"] as? String == "app" ? "Parakeet ist bereit" : "Parakeet als Ersatz vorgesehen"
            checks.append(Check(id: "asr.cohere", level: .warn, title: "Cohere gewählt, \(fallback)",
                                fix: "In Tell unter Einstellungen > Erweitert > Spracherkennung das Cohere-Modell laden oder Parakeet wählen",
                                command: "tell config set asr-engine parakeet"))
        }

        let mic = micReport(env: env, settings: settings)
        let active = mic["active"] as? [String: Any]
        if active == nil {
            checks.append(Check(id: "mic.available", level: .error, title: "Kein Mikrofon angeschlossen", fix: "Mikrofon anschließen"))
        } else if (active?["bluetooth"] as? Bool) == true {
            checks.append(Check(id: "mic.bluetooth", level: .warn, title: "Bluetooth-Headset wäre das Mikrofon (\(active?["name"] as? String ?? "?"))",
                                fix: "Eingebautes oder USB-Mikrofon nehmen", command: "tell mic set builtin"))
        } else {
            checks.append(Check(id: "mic.available", level: .ok, title: "Mikrofon \(active?["name"] as? String ?? "?") (\(active?["transport"] as? String ?? "?"))"))
        }
        if (mic["fellBack"] as? Bool) == true {
            checks.append(Check(id: "mic.fallback", level: .warn, title: "Gewähltes Mikrofon ist nicht angeschlossen",
                                fix: "Wieder anschließen oder automatisch wählen", command: "tell mic set auto"))
        }
        if !settings.avoidBluetoothMic {
            checks.append(Check(id: "mic.avoidBluetooth", level: .warn, title: "Bluetooth-Mikrofone werden nicht gemieden",
                                fix: "Wieder einschalten", command: "tell config set avoid-bluetooth-mic true"))
        }

        for name in env.competitors() {
            checks.append(Check(id: "process.competitor", level: .warn, title: "\(name) läuft auch und kann Taste oder Mikrofon belegen",
                                fix: "\(name) beenden oder andere Taste wählen"))
        }

        let link = env.userBin.appendingPathComponent("tell")
        switch CLIInstaller.state(link: link, target: CLIInstaller.target(executable: env.executable)) {
        case .installed: checks.append(Check(id: "cli.installed", level: .ok, title: "tell-CLI installiert"))
        case .missing: checks.append(Check(id: "cli.installed", level: .warn, title: "tell-CLI nicht in ~/.local/bin",
                                           fix: "Tell > Einstellungen > Erweitert > Für Entwickler: „Befehl tell im Terminal“ einschalten"))
        case .blocked: checks.append(Check(id: "cli.installed", level: .warn, title: "~/.local/bin/tell ist bereits belegt",
                                           fix: "Vorhandenen Eintrag prüfen und umbenennen, dann „Befehl tell im Terminal“ einschalten"))
        }

        let errors = checks.filter { $0.level == .error }.count
        let warnings = checks.filter { $0.level == .warn }.count
        let json: [String: Any] = ["healthy": errors == 0, "errors": errors, "warnings": warnings, "checks": checks.map(\.json)]
        var lines = checks.map { c -> String in
            let tag = c.level == .ok ? "ok    " : c.level == .warn ? "WARN  " : "FEHLER"
            return "\(tag) \(c.title)" + (c.fix.map { "\n       Fix: \($0)" } ?? "") + (c.command.map { "\n       $ \($0)" } ?? "")
        }
        lines.append(errors == 0 ? "\nAlles bereit (\(warnings) Hinweise)." : "\n\(errors) Fehler, \(warnings) Hinweise.")
        return Output(json: json, text: lines.joined(separator: "\n"), exit: errors == 0 ? 0 : 1)
    }

    // MARK: version

    static func version(env: Env) -> Output {
        Output(json: ["version": nul(env.version), "build": nul(env.build), "path": env.executable],
               text: "tell \(env.version ?? "dev") (\(env.build ?? "dev"))")
    }

    // MARK: config

    struct ConfigKey {
        enum Kind { case bool, int(ClosedRange<Int>), choice([String]), list([String]) }
        var name: String
        var kind: Kind
        var summary: String
        var get: (Settings) -> Any
        /// Wert ist schon geprüft (Bool, Int, einer der `choice`-Werte oder mehrere aus `list` mit Komma)
        var set: (Settings, Any) -> Void
        /// auch speichern, wenn der Wert schon gilt (Standard hängt von der Umgebung ab, die Wahl soll bleiben)
        var persistAlways = false

        var typeName: String {
            switch kind { case .bool: return "bool"; case .int: return "int"; case .choice: return "enum"; case .list: return "list" }
        }
    }

    /// `fastOnly` → `fast-only`
    static func kebab(_ s: String) -> String {
        s.reduce(into: "") { out, c in
            if c.isUppercase { out += "-" + c.lowercased() } else { out.append(c) }
        }
    }

    @MainActor
    static func boolKey(_ name: String, _ summary: String, _ kp: ReferenceWritableKeyPath<Settings, Bool>) -> ConfigKey {
        ConfigKey(name: name, kind: .bool, summary: summary, get: { $0[keyPath: kp] }, set: { s, v in s[keyPath: kp] = v as! Bool })
    }

    @MainActor
    static func choiceKey<E: RawRepresentable & CaseIterable & Equatable>(_ name: String, _ summary: String,
                                                                         _ kp: ReferenceWritableKeyPath<Settings, E>) -> ConfigKey
        where E.RawValue == String {
        let values = E.allCases.map { kebab($0.rawValue) }
        return ConfigKey(name: name, kind: .choice(values), summary: summary, get: { kebab($0[keyPath: kp].rawValue) },
                         set: { s, v in
                             if let e = E.allCases.first(where: { kebab($0.rawValue) == v as! String }) { s[keyPath: kp] = e }
                         })
    }

    static func persisting(_ key: ConfigKey) -> ConfigKey {
        var k = key
        k.persistAlways = true
        return k
    }

    @MainActor
    static var configKeys: [ConfigKey] {
        [
            boolKey("avoid-bluetooth-mic", "Automatisch nimmt kein Bluetooth-Headset als Mikrofon", \.avoidBluetoothMic),
            choiceKey("pre-roll", "Erste Silbe nie verpassen (off, warm, always)", \.preRoll),
            boolKey("sound-effects", "Bestätigungstöne bei Start, Stopp und Einfügen", \.soundEffects),
            choiceKey("sound-theme", "Klang der Bestätigungstöne (studio, ceramic, timber)", \.soundTheme),
            boolKey("auto-learn", "Korrekturen still ins Wörterbuch lernen", \.autoLearn),
            boolKey("context-enabled", "Seitenkontext für Schreibweisen nutzen", \.contextEnabled),
            boolKey("keep-in-clipboard", "Diktat in Zwischenablage behalten", \.keepInClipboard),
            boolKey("paste-enabled", "Text automatisch einfügen", \.pasteEnabled),
            ConfigKey(name: "restore-delay-ms", kind: .int(0...5000), summary: "Wartezeit, bis das vorher Kopierte zurückkommt",
                      get: { $0.restoreDelayMs }, set: { s, v in s.restoreDelayMs = v as! Int }),
            boolKey("show-menubar-icon", "Symbol in der Menüleiste", \.showMenuBarIcon),
            choiceKey("hud-anchor", "Position der Aufnahme-Pille", \.hudAnchor),
            choiceKey("model-polish", "Wer den Text poliert", \.polishEngine),
            persisting(choiceKey("asr-engine", "Wer erkennt (Cohere fällt ohne Modell auf Parakeet zurück)", \.asrEngine)),
            choiceKey("cohere-mode", "Cohere: bereinigt oder wörtlich", \.cohereMode),
            ConfigKey(name: "cohere-language", kind: .list(CohereLanguage.allCases.map(\.rawValue)),
                      summary: "Diktiersprachen: auto, eine (de) oder mehrere (de,en)",
                      get: { $0.languages.stored }, set: { s, v in s.languages = LanguageSelection(v as? String) }),
            boolKey("expressive-voice", "Energie und Dehnung aus der Stimme übernehmen", \.expressiveVoice),
            boolKey("vocabulary-boost", "Fachbegriffe genauer erkennen", \.vocabularyBoost),
            boolKey("incognito", "Kein Verlauf, keine Audio-Dateien", \.incognitoMode),
            boolKey("leave-dictation-out-of-meetings", "Diktate nicht in der Meeting-Mikrofonspur mitschreiben", \.leaveDictationOutOfMeetings),
            boolKey("arrow-shot", "Experiment: Pfeil schießt an die Einfügestelle", \.arrowShot),
            boolKey("shift-sends", "Shift beim Stoppen fügt ein und drückt Enter", \.triggers.shiftSends),
            boolKey("enter-sends", "Return während der Aufnahme stoppt und sendet", \.triggers.enterSends),
            boolKey("t3-draw", "Live-Stift beim App-Shot", \.t3DrawEnabled),
            boolKey("t3-cursor-marker", "Fokus-Ring an der Mausposition im App-Shot", \.t3CursorMarker),
            boolKey("t3-rich-context", "Tiefenkontext beim App-Shot", \.t3RichContext),
            boolKey("t3-screenshot", "Bildschirmfoto beim Start anhängen", \.t3ScreenshotDefault),
            choiceKey("t3-shot-scope", "Bereich des App-Shot-Bildes", \.t3ShotScope),
            choiceKey("t3-delivery-mode", "Wohin ein App-Shot geht", \.t3DeliveryMode),
            boolKey("t3-send-directly", "Alt-Schalter: App-Shot direkt an T3 senden", \.t3SendDirectly),
            boolKey("t3-auto-zoom", "Markierte Stellen zusätzlich vergrößert", \.t3AutoZoom),
            boolKey("appshot-to-last-agent", "App-Shot auch in den zuletzt aktiven Coding-Agent", \.appShotToLastAgent),
        ]
    }

    static func parseBool(_ s: String) -> Bool? {
        switch s.lowercased() {
        case "true", "1", "on", "yes", "ja", "an": return true
        case "false", "0", "off", "no", "nein", "aus": return false
        default: return nil
        }
    }

    static func validate(_ key: ConfigKey, _ raw: String) throws -> Any {
        switch key.kind {
        case .bool:
            guard let b = parseBool(raw) else {
                throw Failure(code: "invalid_value", message: "\(key.name) erwartet true oder false, nicht \(raw).")
            }
            return b
        case .int(let range):
            guard let n = Int(raw), range.contains(n) else {
                throw Failure(code: "invalid_value", message: "\(key.name) erwartet eine Zahl \(range.lowerBound) bis \(range.upperBound), nicht \(raw).")
            }
            return n
        case .choice(let values):
            let k = kebab(raw).lowercased()
            guard let v = values.first(where: { $0 == raw.lowercased() || $0 == k }) else {
                throw Failure(code: "invalid_value", message: "\(key.name) erwartet \(values.joined(separator: " | ")), nicht \(raw).")
            }
            return v
        case .list(let values):
            // `auto` steht allein, wie in tell-core-rs
            let items = raw.lowercased().split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard items.allSatisfy(values.contains), items.count == 1 || !items.contains(LanguageSelection.auto) else {
                throw Failure(code: "invalid_value", message: "\(key.name) erwartet \(values.joined(separator: " | ")), mehrere mit Komma, nicht \(raw).")
            }
            return LanguageSelection(items).stored
        }
    }

    @MainActor
    static func config(_ args: [String], env: Env, settings: Settings) throws -> Output {
        let keys = configKeys
        let defaults = Settings(defaults: UserDefaults(suiteName: "app.usetell.Tell.cli-defaults-probe") ?? .standard)
        func find(_ name: String) throws -> ConfigKey {
            guard let k = keys.first(where: { $0.name == name }) else {
                throw Failure(code: "unknown_key", message: "Unbekannte Einstellung \(name).", hint: "tell config list zeigt alle Schlüssel.")
            }
            return k
        }
        func entry(_ k: ConfigKey) -> [String: Any] {
            var e: [String: Any] = ["key": k.name, "value": k.get(settings), "default": k.get(defaults), "type": k.typeName,
                                    "description": k.summary]
            switch k.kind {
            case .choice(let v), .list(let v): e["values"] = v
            case .bool, .int: break
            }
            if case .int(let r) = k.kind { e["min"] = r.lowerBound; e["max"] = r.upperBound }
            return e
        }
        switch args.first {
        case nil, "list":
            let all = keys.map(entry)
            let text = keys.map { "\($0.name) = \(describe($0.get(settings)))" }.joined(separator: "\n")
            return Output(json: ["settings": all], text: text)
        case "get":
            guard args.count == 2 else { throw Failure(code: "usage", message: "Nutzung: tell config get <key>") }
            let k = try find(args[1])
            return Output(json: entry(k), text: describe(k.get(settings)))
        case "set":
            guard args.count == 3 else { throw Failure(code: "usage", message: "Nutzung: tell config set <key> <value>") }
            let k = try find(args[1])
            let value = try validate(k, args[2])
            let before = k.get(settings)
            let changed = describe(before) != describe(value)
            if changed || k.persistAlways { k.set(settings, value) }
            if changed { env.notify(["config"]) }
            let after = k.get(settings)
            return Output(json: ["key": k.name, "value": after, "previous": before, "changed": changed],
                          text: changed ? "\(k.name) = \(describe(after)) (vorher \(describe(before)))" : "\(k.name) = \(describe(after)) (unverändert)")
        default:
            throw Failure(code: "usage", message: "Nutzung: tell config list | get <key> | set <key> <value>")
        }
    }

    static func describe(_ v: Any) -> String {
        if let b = v as? Bool { return b ? "true" : "false" }
        return "\(v)"
    }

    // MARK: trigger

    static let roles = ["primary", "secondary", "appshot", "send"]

    /// Seitenspezifische Modifier allein
    static let modifierSpecs: [(name: String, keyCode: Int, aliases: [String])] = [
        ("right-option", 61, ["right-opt", "right-alt", "ropt", "rechte-option"]),
        ("left-option", 58, ["left-opt", "left-alt", "lopt"]),
        ("right-command", 54, ["right-cmd", "rcmd"]),
        ("left-command", 55, ["left-cmd", "lcmd"]),
        ("right-shift", 60, ["rshift"]),
        ("left-shift", 56, ["lshift"]),
        ("right-control", 62, ["right-ctrl", "rctrl"]),
        ("left-control", 59, ["left-ctrl", "lctrl"]),
        ("fn", 63, ["globe", "globus"]),
    ]

    static let modifierTokens: [(names: [String], mask: UInt64, spec: String)] = [
        (["ctrl", "control", "⌃"], CGEventFlags.maskControl.rawValue, "ctrl"),
        (["opt", "option", "alt", "⌥"], CGEventFlags.maskAlternate.rawValue, "opt"),
        (["shift", "⇧"], CGEventFlags.maskShift.rawValue, "shift"),
        (["cmd", "command", "⌘"], CGEventFlags.maskCommand.rawValue, "cmd"),
    ]

    /// Benannte Tasten (layoutunabhängig). `^` ist Keycode 10 (deutsche Tastatur links neben der 1, US-ISO `§`).
    static let namedKeys: [(name: String, keyCode: Int, aliases: [String])] = [
        ("^", 10, ["§", "caret", "zirkumflex"]),
        ("space", 49, ["leertaste", "spacebar"]),
        ("return", 36, ["enter-key", "↩"]),
        ("enter", 76, ["keypad-enter", "⌤"]),
        ("tab", 48, ["⇥"]),
        ("escape", 53, ["esc"]),
        ("delete", 51, ["backspace", "⌫"]),
        ("left", 123, ["←"]), ("right", 124, ["→"]), ("down", 125, ["↓"]), ("up", 126, ["↑"]),
        ("f1", 122, []), ("f2", 120, []), ("f3", 99, []), ("f4", 118, []), ("f5", 96, []), ("f6", 97, []),
        ("f7", 98, []), ("f8", 100, []), ("f9", 101, []), ("f10", 109, []), ("f11", 103, []), ("f12", 111, []),
        ("f13", 105, []), ("f14", 107, []), ("f15", 113, []), ("f16", 106, []), ("f17", 64, []), ("f18", 79, []),
        ("f19", 80, []), ("f20", 90, []),
    ]

    /// US-ANSI-Lage als Rückfall, wenn das Tastaturlayout nicht lesbar ist
    static let ansiKeys: [String: Int] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
        "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
        "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    ]

    /// Zeichen-Tasten, die über das Layout gesucht werden (keine Modifier, keine benannten)
    static let characterKeyCodes: [Int] = Array(0...50).filter { ![10, 36, 48, 49].contains($0) }

    /// Spec → Auslöser. nil = `none` (Rolle leeren). Wirft bei unbekannter Schreibweise.
    static func parseTrigger(_ raw: String, layout: (Int) -> String? = Trigger.layoutCharacter) throws -> Trigger? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        let lower = s.lowercased()
        if ["none", "off", "aus", "-"].contains(lower) { return nil }
        if let m = modifierSpecs.first(where: { $0.name == lower || $0.aliases.contains(lower) }) {
            return .modifierOnly(keyCode: m.keyCode)
        }
        var parts = lower.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // `cmd++` o. ä. gibt es nicht; ein leerer letzter Teil ist ein Tippfehler
        guard let keyPart = parts.popLast(), !keyPart.isEmpty, !parts.contains("") else {
            throw Failure(code: "invalid_trigger", message: "Auslöser \(raw) nicht lesbar.", hint: triggerHint)
        }
        var mods: UInt64 = 0
        for p in parts {
            guard let t = modifierTokens.first(where: { $0.names.contains(p) }) else {
                throw Failure(code: "invalid_trigger", message: "Unbekannter Modifier \(p) in \(raw).", hint: triggerHint)
            }
            mods |= t.mask
        }
        for prefix in ["mouse", "maus", "button"] where keyPart.hasPrefix(prefix) {
            guard let n = Int(keyPart.dropFirst(prefix.count)) else { break }
            return .mouse(button: n, modifiers: mods)
        }
        if keyPart.hasPrefix("keycode:"), let k = Int(keyPart.dropFirst("keycode:".count)), (0...127).contains(k) {
            if mods == 0, Trigger.modifierKeys[k] != nil { return .modifierOnly(keyCode: k) }
            return .key(keyCode: k, modifiers: mods)
        }
        if let n = namedKeys.first(where: { $0.name == keyPart || $0.aliases.contains(keyPart) }) {
            return .key(keyCode: n.keyCode, modifiers: mods)
        }
        if keyPart.count == 1 {
            if let k = characterKeyCodes.first(where: { layout($0)?.lowercased() == keyPart }) { return .key(keyCode: k, modifiers: mods) }
            if let k = ansiKeys[keyPart] { return .key(keyCode: k, modifiers: mods) }
        }
        throw Failure(code: "invalid_trigger", message: "Auslöser \(raw) nicht lesbar.", hint: triggerHint)
    }

    static let triggerHint = "Beispiele: ^, cmd+^, ctrl+^, right-option, fn, mouse3, cmd+mouse3, ctrl+opt+space, f13, keycode:10, none"

    /// Auslöser → Spec, die `parseTrigger` wieder liest
    static func spec(_ t: Trigger, layout: (Int) -> String? = Trigger.layoutCharacter) -> String {
        func prefix(_ m: UInt64) -> String { modifierTokens.filter { m & $0.mask != 0 }.map { $0.spec + "+" }.joined() }
        switch t {
        case .modifierOnly(let k):
            return modifierSpecs.first { $0.keyCode == k }?.name ?? "keycode:\(k)"
        case .mouse(let b, let m):
            return prefix(m) + "mouse\(b)"
        case .key(let k, let m):
            if let n = namedKeys.first(where: { $0.keyCode == k }) { return prefix(m) + n.name }
            if characterKeyCodes.contains(k), let c = layout(k)?.lowercased(), c.count == 1, c.first!.isLetter || c.first!.isNumber {
                return prefix(m) + c
            }
            return prefix(m) + "keycode:\(k)"
        }
    }

    static func bindingText(_ b: DictationBinding) -> String { "\(spec(b.trigger)) (\(b.mode.rawValue))" }

    static func bindingJSON(_ b: DictationBinding?) -> Any {
        guard let b else { return NSNull() }
        return ["spec": spec(b.trigger), "title": b.trigger.title, "mode": b.mode.rawValue]
    }

    static func triggersJSON(_ t: TriggerConfig) -> [String: Any] {
        ["primary": bindingJSON(t.primary), "secondary": bindingJSON(t.secondary), "appshot": bindingJSON(t.t3Quick),
         "send": t.send.map { ["spec": spec($0), "title": $0.title] as [String: Any] } ?? NSNull(),
         "shiftSends": t.shiftSends, "enterSends": t.enterSends]
    }

    @MainActor
    static func trigger(_ args: [String], options: [String: String], env: Env, settings: Settings) throws -> Output {
        switch args.first {
        case nil, "list":
            let t = settings.triggers
            let text = ["primary   \(bindingText(t.primary))", "secondary \(t.secondary.map(bindingText) ?? "none")",
                        "appshot   \(t.t3Quick.map(bindingText) ?? "none")", "send      \(t.send.map { spec($0) } ?? "none")"]
                .joined(separator: "\n")
            return Output(json: ["triggers": triggersJSON(t)], text: text)
        case "set":
            let usage = "Nutzung: tell trigger set <primary|secondary|appshot|send> <spec> [--mode auto|hold|toggle]"
            guard args.count == 3 || (args.count == 2 && options["--mode"] != nil) else { throw Failure(code: "usage", message: usage, hint: triggerHint) }
            let role = args[1]
            guard roles.contains(role) else {
                throw Failure(code: "invalid_role", message: "Unbekannte Rolle \(role).", hint: "Rollen: \(roles.joined(separator: ", "))")
            }
            var mode: ActivationMode?
            if let m = options["--mode"] {
                guard let parsed = ActivationMode(rawValue: m.lowercased()) else {
                    throw Failure(code: "invalid_mode", message: "Unbekannter Modus \(m).", hint: "Modi: auto, hold, toggle")
                }
                guard role != "send" else { throw Failure(code: "invalid_mode", message: "send hat keinen Modus.") }
                mode = parsed
            }
            var cfg = settings.triggers
            let current: DictationBinding? = role == "primary" ? cfg.primary : role == "secondary" ? cfg.secondary : role == "appshot" ? cfg.t3Quick : nil
            let newTrigger: Trigger?
            if args.count == 3 {
                newTrigger = try parseTrigger(args[2])
            } else {
                guard let current else { throw Failure(code: "not_set", message: "\(role) ist aus, erst einen Auslöser setzen.") }
                newTrigger = current.trigger
            }
            let roleKey: TriggerConfig.Role = role == "primary" ? .primary : role == "secondary" ? .secondary : role == "appshot" ? .t3Quick : .send
            if let t = newTrigger, let reason = cfg.collision(t, for: roleKey) {
                throw Failure(code: "collision", message: "\(spec(t)) geht nicht für \(role): \(reason).")
            }
            let fallbackMode: ActivationMode = role == "appshot" ? TriggerConfig.defaultT3Quick.mode : (newTrigger?.defaultMode ?? .auto)
            let binding = newTrigger.map { DictationBinding(trigger: $0, mode: mode ?? current?.mode ?? fallbackMode) }
            switch role {
            case "primary":
                guard let binding else { throw Failure(code: "invalid_trigger", message: "primary braucht einen Auslöser (none geht nur für secondary, appshot, send).") }
                cfg.primary = binding
            case "secondary": cfg.secondary = binding
            case "appshot": cfg.t3Quick = binding
            default: cfg.send = newTrigger
            }
            let changed = cfg != settings.triggers
            if changed {
                settings.triggers = cfg
                env.notify(["triggers"])
            }
            let value: Any = role == "send" ? (newTrigger.map { ["spec": spec($0), "title": $0.title] as [String: Any] } ?? NSNull()) : bindingJSON(binding)
            return Output(json: ["role": role, "trigger": value, "changed": changed, "triggers": triggersJSON(cfg)],
                          text: "\(role) = \(binding.map(bindingText) ?? newTrigger.map { spec($0) } ?? "none")\(changed ? "" : " (unverändert)")")
        default:
            throw Failure(code: "usage", message: "Nutzung: tell trigger list | set <role> <spec> [--mode auto|hold|toggle]", hint: triggerHint)
        }
    }

    // MARK: mic

    static func deviceJSON(_ d: AudioDevices.Device) -> [String: Any] {
        ["name": d.name, "uid": d.uid, "transport": d.transport.rawValue, "bluetooth": d.bluetooth]
    }

    @MainActor
    static func micReport(env: Env, settings: Settings) -> [String: Any] {
        let devices = env.devices()
        let sd = env.systemDefault()
        let choice = AudioDevices.resolve(preferredUID: settings.inputDeviceUID, devices: devices, systemDefault: sd,
                                          avoidBluetooth: settings.avoidBluetoothMic)
        let avoided = choice.avoidedBluetooth != nil
        return ["selection": settings.inputDeviceUID.isEmpty ? "auto" : settings.inputDeviceUID,
                "selectionName": settings.inputDeviceName.isEmpty ? NSNull() : settings.inputDeviceName,
                "active": nul(choice.device.map(deviceJSON)), "fellBack": choice.fellBack,
                "avoidBluetooth": settings.avoidBluetoothMic, "avoidedBluetooth": avoided,
                "systemDefault": nul(sd.map(deviceJSON))]
    }

    @MainActor
    static func mic(_ args: [String], env: Env, settings: Settings) throws -> Output {
        switch args.first {
        case nil, "list":
            var report = micReport(env: env, settings: settings)
            let devices = env.devices()
            let sd = env.systemDefault()
            let activeUID = (report["active"] as? [String: Any])?["uid"] as? String
            report["devices"] = devices.map { d -> [String: Any] in
                var j = deviceJSON(d)
                j["systemDefault"] = d.uid == sd?.uid
                j["selected"] = d.uid == settings.inputDeviceUID
                j["active"] = d.uid == activeUID
                return j
            }
            let lines = devices.map { d in
                "\(d.uid == activeUID ? "*" : " ") \(d.name) (\(d.transport.rawValue))\(d.uid == sd?.uid ? ", Systemstandard" : "")  UID \(d.uid)"
            } + ["Auswahl: \(report["selection"] as? String ?? "auto"), Bluetooth meiden: \(settings.avoidBluetoothMic ? "an" : "aus")"]
            return Output(json: report, text: lines.joined(separator: "\n"))
        case "set":
            guard args.count >= 2 else { throw Failure(code: "usage", message: "Nutzung: tell mic set <uid|name|auto|builtin>") }
            let query = args.dropFirst().joined(separator: " ")
            let devices = env.devices()
            let target: AudioDevices.Device?
            switch query.lowercased() {
            case "auto", "system", "default", "systemstandard":
                target = nil
            case "builtin", "built-in", "eingebaut":
                guard let d = devices.first(where: { $0.transport == .builtIn }) else {
                    throw Failure(code: "not_found", message: "Kein eingebautes Mikrofon gefunden.", exit: 1, hint: "tell mic list zeigt alle Geräte.")
                }
                target = d
            default:
                if let d = devices.first(where: { $0.uid == query }) ?? devices.first(where: { $0.name.lowercased() == query.lowercased() }) {
                    target = d
                } else {
                    let hits = devices.filter { fold($0.name).contains(fold(query)) }
                    guard !hits.isEmpty else {
                        throw Failure(code: "not_found", message: "Kein Mikrofon passt zu \(query).", exit: 1, hint: "tell mic list zeigt alle Geräte.")
                    }
                    guard hits.count == 1 else {
                        throw Failure(code: "ambiguous", message: "\(query) passt zu \(hits.count) Geräten: \(hits.map(\.name).joined(separator: ", ")).",
                                      hint: "Genauer werden oder die UID nehmen.")
                    }
                    target = hits[0]
                }
            }
            let uid = target?.uid ?? ""
            let changed = settings.inputDeviceUID != uid
            if changed {
                settings.inputDeviceUID = uid
                settings.inputDeviceName = target?.name ?? ""
                env.notify(["mic"])
            }
            var report = micReport(env: env, settings: settings)
            report["changed"] = changed
            let active = report["active"] as? [String: Any]
            return Output(json: report, text: "Mikrofon: \(target?.name ?? "automatisch") → benutzt \(active?["name"] as? String ?? "keins")\(changed ? "" : " (unverändert)")")
        default:
            throw Failure(code: "usage", message: "Nutzung: tell mic list | set <uid|name|auto|builtin>")
        }
    }

    // MARK: dictionary

    /// Folgt `SUPERWISPR_HOME` zur Laufzeit wie die App (gleiche Datei, 0600, atomar per rename)
    static func glossary(_ env: Env) -> LocalGlossaryStore {
        LocalGlossaryStore(url: LocalGlossaryStore.url(in: env.home))
    }

    static func dictionary(_ args: [String], options: [String: String], env: Env) throws -> Output {
        let store = glossary(env)
        func listing() -> [String: Any] {
            let g = store.load()
            return ["terms": g.terms, "aliases": g.aliasList.map { ["heard": $0.heard, "fixed": $0.fixed] }]
        }
        switch args.first {
        case nil, "list":
            let g = store.load()
            let lines = g.terms.map { t in
                let heard = g.aliasList.filter { $0.fixed == t }.map(\.heard)
                return heard.isEmpty ? t : "\(t)  (gehört: \(heard.joined(separator: ", ")))"
            }
            return Output(json: listing(), text: lines.isEmpty ? "Wörterbuch ist leer" : lines.joined(separator: "\n"))
        case "add":
            guard args.count >= 2 else { throw Failure(code: "usage", message: "Nutzung: tell dictionary add <term> [--alias <gehört>]") }
            let term = args.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard LocalGlossaryStore.validTerm(term) else {
                throw Failure(code: "invalid_term", message: "\(term) ist kein gültiger Begriff (1 bis \(LocalGlossaryStore.maxTermLength) Zeichen).")
            }
            let existed = store.load().terms.contains(term)
            var changed = false
            if !existed {
                guard store.addTerm(term) else {
                    throw Failure(code: "write_failed", message: "Begriff nicht gespeichert (höchstens \(LocalGlossaryStore.maxTerms) Begriffe).", exit: 1)
                }
                changed = true
            }
            if let heard = options["--alias"] {
                let key = LocalGlossaryStore.heardKey(heard)
                if store.load().aliases[key] != term {
                    guard store.setAlias(heard: heard, fixed: term) else {
                        throw Failure(code: "invalid_alias", message: "Alias \(heard) → \(term) geht nicht (leer, zu lang oder gleich dem Begriff).")
                    }
                    changed = true
                }
            }
            if changed { env.notify(["dictionary"]) }
            var j = listing()
            j["term"] = term
            j["alias"] = nul(options["--alias"].map(LocalGlossaryStore.heardKey))
            j["changed"] = changed
            return Output(json: j, text: changed ? "Hinzugefügt: \(term)\(options["--alias"].map { " (gehört: \($0))" } ?? "")" : "\(term) ist schon im Wörterbuch")
        case "remove":
            if let heard = options["--alias"] {
                guard args.count == 1 else { throw Failure(code: "usage", message: "Nutzung: tell dictionary remove <term> | remove --alias <gehört>") }
                guard store.removeAlias(heard: heard) else {
                    throw Failure(code: "not_found", message: "Keine Korrektur für \(heard).", exit: 1)
                }
                env.notify(["dictionary"])
                var j = listing(); j["removedAlias"] = LocalGlossaryStore.heardKey(heard); j["changed"] = true
                return Output(json: j, text: "Korrektur entfernt: \(heard)")
            }
            guard args.count >= 2 else { throw Failure(code: "usage", message: "Nutzung: tell dictionary remove <term>") }
            let term = args.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard store.removeTerm(term) else {
                throw Failure(code: "not_found", message: "\(term) ist nicht im Wörterbuch.", exit: 1)
            }
            env.notify(["dictionary"])
            var j = listing(); j["removed"] = term; j["changed"] = true
            return Output(json: j, text: "Entfernt: \(term)")
        default:
            throw Failure(code: "usage", message: "Nutzung: tell dictionary list | add <term> [--alias <gehört>] | remove <term>")
        }
    }

    // MARK: snippet

    /// `writing`: Geräte-ID der App (für die Konfliktauflösung beim Abgleich) lesen bzw. wie die App einmal anlegen.
    /// Lesende Befehle schreiben nie, auch keine Geräte-ID.
    static func snippetStore(_ env: Env, writing: Bool = false) -> SnippetStore {
        let key = "tellSnippetDeviceID"
        var device = env.defaults.string(forKey: key) ?? ""
        if device.isEmpty && writing {
            device = UUID().uuidString.lowercased()
            env.defaults.set(device, forKey: key)
        }
        return SnippetStore(url: env.home.appendingPathComponent("data/snippets.json"), device: device)
    }

    static func snippetJSON(_ s: Snippet) -> [String: Any] { ["id": s.id, "trigger": s.trigger, "text": s.text] }

    static func snippet(_ args: [String], env: Env) throws -> Output {
        let store = snippetStore(env, writing: args.first == "add" || args.first == "remove")
        switch args.first {
        case nil, "list":
            let all = store.active
            return Output(json: ["snippets": all.map(snippetJSON)],
                          text: all.isEmpty ? "Keine Snippets" : all.map { "\($0.trigger) → \($0.text)" }.joined(separator: "\n"))
        case "add":
            guard args.count >= 3 else { throw Failure(code: "usage", message: "Nutzung: tell snippet add <auslöser> <text>") }
            let text = args.dropFirst(2).joined(separator: " ")
            switch store.upsert(trigger: args[1], text: text) {
            case .invalid(let why):
                throw Failure(code: "invalid_snippet", message: why)
            case .added(let s):
                env.notify(["snippets"])
                return Output(json: ["snippet": snippetJSON(s), "result": "added", "changed": true], text: "Snippet angelegt: \(s.trigger)")
            case .updated(let s):
                env.notify(["snippets"])
                return Output(json: ["snippet": snippetJSON(s), "result": "updated", "changed": true], text: "Snippet ersetzt: \(s.trigger)")
            }
        case "remove":
            guard args.count >= 2 else { throw Failure(code: "usage", message: "Nutzung: tell snippet remove <auslöser>") }
            let key = SnippetEngine.key(SnippetEngine.cleanTrigger(args.dropFirst().joined(separator: " ")))
            guard let s = store.active.first(where: { SnippetEngine.key($0.trigger) == key }), store.remove(id: s.id) else {
                throw Failure(code: "not_found", message: "Kein Snippet \(args.dropFirst().joined(separator: " ")).", exit: 1)
            }
            env.notify(["snippets"])
            return Output(json: ["removed": snippetJSON(s), "changed": true], text: "Snippet entfernt: \(s.trigger)")
        default:
            throw Failure(code: "usage", message: "Nutzung: tell snippet list | add <auslöser> <text> | remove <auslöser>")
        }
    }

    // MARK: history

    /// `tell history`: eigene Diktate lesen, neueste zuerst. Nur lesend, nie eine neue Datenbank. Freigabe und Filter kommen aus
    /// `AgentDictations`, also dieselben wie bei `tell_search_dictations`: ohne Opt-in `enabled: false` (Exit 0) mit Hinweis.
    static func history(_ args: [String], options: [String: String], env: Env) throws -> Output {
        try noExtra(args, "history")
        for key in options.keys.sorted() where !["--app", "--query", "--since", "--until", "--limit"].contains(key) {
            throw Failure(code: "unknown_option", message: "Unbekannte Option \(key).", hint: "tell history --help zeigt die Optionen.")
        }
        var limit = 10
        if let raw = options["--limit"] {
            guard let n = Int(raw.trimmingCharacters(in: .whitespaces)), (1...50).contains(n) else {
                throw Failure(code: "invalid_limit", message: "--limit muss eine ganze Zahl von 1 bis 50 sein.")
            }
            limit = n
        }
        var query = ""
        if let raw = options["--query"] {
            query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { throw Failure(code: "invalid_query", message: "--query braucht mindestens ein Wort.") }
        }
        let range: AgentDictations.TimeRange
        do {
            range = try AgentDictations.range(since: options["--since"], until: options["--until"])
        } catch let e as AgentDictations.InvalidBound {
            throw Failure(code: "invalid_date", message: "--\(e.param) ist kein gültiges Datum.",
                          hint: "ISO 8601 (2026-12-09 oder 2026-12-09T08:00:00Z) oder relativ wie 30m, 24h, 7d, 2w.")
        }
        if let app = options["--app"], app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw Failure(code: "invalid_app", message: "--app braucht eine Bundle-ID.")
        }
        let result = AgentDictations.search(home: env.home, query: query, range: range, limit: limit, app: options["--app"])
        guard result["enabled"] as? Bool == true else {
            return Output(json: result, text: AgentDictations.offHint)
        }
        let rows = result["dictations"] as? [[String: Any]] ?? []
        guard !rows.isEmpty else { return Output(json: result, text: "Keine Diktate gefunden") }
        let local = DateFormatter()
        local.dateFormat = "yyyy-MM-dd HH:mm"
        let parser = ISO8601DateFormatter()
        let text = rows.map { r -> String in
            let when = (r["at"] as? String).flatMap(parser.date(from:)).map(local.string(from:)) ?? "?"
            let app = (r["app"] as? String).map { " (\($0))" } ?? ""
            return "#\(r["id"] as? Int ?? 0) \(when)\(app)\n\(r["text"] as? String ?? "")"
        }.joined(separator: "\n\n")
        return Output(json: result, text: text)
    }

    // MARK: Hilfe

    static let helpTopics: [String: String] = [
        "status": "tell status [--json]\n  Laufende Tell-App (PID, Version), Rechte, Sprachmodell, Mikrofon, Auslöser, Wörterbuch und Snippets.",
        "doctor": "tell doctor [--json]\n  Prüft alle Voraussetzungen und nennt je Problem einen konkreten Fix. Exit 1, wenn ein Fehler offen ist.",
        "config": "tell config list [--json]\ntell config get <key> [--json]\ntell config set <key> <value> [--json]\n  Typ-sichere Einstellungen; Schlüssel und erlaubte Werte zeigt config list.",
        "trigger": "tell trigger list [--json]\ntell trigger set <primary|secondary|appshot|send> <spec> [--mode auto|hold|toggle] [--json]\n  Specs: ^, cmd+^, ctrl+^, right-option, fn, mouse3, cmd+mouse3, ctrl+opt+space, f13, keycode:10, none",
        "mic": "tell mic list [--json]\ntell mic set <uid|name|auto|builtin> [--json]\n  auto = Systemstandard (ohne Bluetooth, solange avoid-bluetooth-mic an ist).",
        "dictionary": "tell dictionary list [--json]\ntell dictionary add <term> [--alias <gehört>] [--json]\ntell dictionary remove <term> [--json]\ntell dictionary remove --alias <gehört> [--json]",
        "snippet": "tell snippet list [--json]\ntell snippet add <auslöser> <text> [--json]\ntell snippet remove <auslöser> [--json]",
        "search": "tell search [--type dictation|appshot|meeting|note|clip] [--app <bundle-id>] [--query <text>] [--since <iso|24h>] [--until <iso|7d>] [--limit <1..50>] [--json]\n  Nur freigegebene Texte. Treffer mit stabiler id und at_unix in Sekunden. Zeitfilter gelten für die Fundstelle.",
        "transcribe": "tell transcribe <pfad> [--profile <name>] [--json]\n  Audio oder Video lokal transkribieren und im Verlauf speichern.",
        "history": "tell history [--app <bundle-id>] [--query <text>] [--since <iso|24h|7d>] [--until <iso|24h|7d>] [--limit <1..50>] [--json]\n  Eigene Diktate lesen, neueste zuerst, nur lesend. Nur mit Opt-in in Tell unter Einstellungen › KI-Agents › Diktate, sonst enabled=false und Exit 0.\n  Geschützte Apps, Kunde und eigene Lokal-Labels fehlen immer. Zeit: ISO 8601 oder relativ (30m, 24h, 7d, 2w); ein Datum ohne Uhrzeit gilt in UTC.",
        "version": "tell version [--json]",
    ]

    static func help(_ topic: String?) throws -> Output {
        if let topic {
            guard let t = helpTopics[topic] else {
                throw Failure(code: "unknown_command", message: "Unbekannter Befehl \(topic).", hint: "Befehle: \(commands.joined(separator: ", "))")
            }
            return Output(json: ["command": topic, "usage": t.components(separatedBy: "\n")], text: t)
        }
        let order = ["status", "doctor", "config", "trigger", "mic", "dictionary", "snippet", "search", "history", "transcribe", "version"]
        let text = """
        tell: Tell vom Terminal aus prüfen und live einstellen (für Agents und Menschen)

        \(order.compactMap { helpTopics[$0] }.joined(separator: "\n\n"))

        Überall: --json (maschinenlesbar, Feld ok), --help. Exit 0 = Erfolg, 1 = nicht gefunden oder Fehler offen, 2 = ungültige Eingabe.
        Änderungen gelten sofort in der laufenden App, ohne Neustart. tell search zeigt freigegebene Texte. Der Diktatverlauf braucht ein Opt-in.
        """
        return Output(json: ["commands": order.map { ["command": $0, "usage": (helpTopics[$0] ?? "").components(separatedBy: "\n")] },
                             "flags": ["--json", "--help"], "exitCodes": ["0": "ok", "1": "nicht gefunden oder Fehler offen", "2": "ungültige Eingabe"]],
                      text: text)
    }

    // MARK: Hilfen

    static func jsonString(_ o: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: d, encoding: .utf8) else { return "{\"ok\":false}" }
        return s
    }

    static func iso(_ t: Double) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: t))
    }

    /// Für die Namenssuche: klein, ohne Akzente, `Ø` → `o` („rode“ findet „RØDE PodMic USB“)
    static func fold(_ s: String) -> String {
        (s.applyingTransform(StringTransform("Latin-ASCII"), reverse: false) ?? s).lowercased()
    }

    /// Optional → JSON-Wert oder `null`
    static func nul<T>(_ v: T?) -> Any { v.map { $0 as Any } ?? NSNull() }

    static func yes(_ b: Bool) -> String { b ? "ja" : "nein" }

    static func micWord(_ s: String) -> String {
        switch s {
        case "granted": return "ja"
        case "denied": return "nein"
        case "notDetermined": return "noch nicht gefragt"
        default: return s
        }
    }
}

// MARK: - Zustand der laufenden App (für `tell status` / `tell doctor`)

/// Rechte und Laufzeitzustand, die nur die laufende App kennt (TCC gilt je App, nicht für das Terminal). Die App schreibt
/// die Datei beim Start und auf jede Anfrage der CLI (`<home>/data/app-status.json`, 0600, atomar). Keine Inhalte.
struct TellAppStatus: Codable, Equatable, Sendable {
    var pid: Int32
    var version: String?
    var build: String?
    var bundleID: String?
    var updatedAt: Double
    var microphone: String
    var accessibility: Bool
    var inputMonitoring: Bool
    var screenRecording: Bool
    var hotkeyActive: Bool
    var tapActive: Bool
    var modelLoaded: Bool
    var micInUse: String?
    /// wer gerade erkennt (`parakeet`, `cohere-nano-metal`, `cohere-nano-coreml`); fehlt bei älteren Versionen
    var asrEngine: String? = nil

    static func url(home: URL) -> URL { home.appendingPathComponent("data/app-status.json") }

    static func micString(_ s: AVAuthorizationStatus) -> String {
        switch s {
        case .authorized: return "granted"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    static func read(home: URL) -> TellAppStatus? {
        guard let d = try? Data(contentsOf: url(home: home)) else { return nil }
        return try? JSONDecoder().decode(TellAppStatus.self, from: d)
    }

    @discardableResult
    func write(home: URL) -> Bool {
        let target = Self.url(home: home)
        let dir = target.deletingLastPathComponent()
        let fm = FileManager.default
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
              let data = try? JSONEncoder().encode(self) else { return false }
        let tmp = dir.appendingPathComponent(".app-status-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        guard rename(tmp.path, target.path) == 0 else { try? fm.removeItem(at: tmp); return false }
        return true
    }
}

// MARK: - Live-Umgebung

extension TellCLI.Env {
    /// Echte Umgebung: Domain der Ziel-App, `SUPERWISPR_HOME` bzw. Application Support, CoreAudio, laufende Apps.
    static func live(environment: [String: String] = ProcessInfo.processInfo.environment) -> TellCLI.Env {
        let exe = TellCLI.executablePath()
        let bundle = TellCLI.enclosingApp(exe)
        let info = bundle.flatMap { Bundle(url: $0)?.infoDictionary }
        let domain = TellCLI.resolveDomain(environment: environment, bundleID: info?["CFBundleIdentifier"] as? String)
        let defaults: UserDefaults = domain == Bundle.main.bundleIdentifier ? .standard : (UserDefaults(suiteName: domain) ?? .standard)
        let home = TellHome.url
        let instances = { TellCLI.runningInstances(domain: domain, home: home) }
        return TellCLI.Env(
            defaults: defaults, domain: domain, home: home, executable: exe,
            version: info?["CFBundleShortVersionString"] as? String, build: info?["CFBundleVersion"] as? String,
            devices: { AudioDevices.inputs() }, systemDefault: { AudioDevices.systemDefaultInput() },
            instances: instances,
            competitors: { TellCLI.runningCompetitors() },
            appStatus: { fresh in TellCLI.fetchAppStatus(home: home, fresh: fresh, alive: Set(instances().map(\.pid))) },
            notify: { scope in
                defaults.synchronize()   // CLI endet gleich: Schreiben vor der Meldung bei cfprefsd abliefern
                DistributedNotificationCenter.default().postNotificationName(
                    TellCLI.changedNotification, object: nil, userInfo: ["scope": scope.joined(separator: ","), "domain": domain],
                    deliverImmediately: true)
            },
            userBin: CLIInstaller.userBin,
            stdout: { print($0) },
            stderr: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) })
    }
}

extension TellCLI {
    static func executablePath() -> String { TellHome.executablePath() }
    static func enclosingApp(_ exe: String) -> URL? { TellHome.enclosingApp(exe) }

    /// UserDefaults-Domain der App: `TELL_DEFAULTS_SUITE` (Tests), sonst das umgebende Bundle, sonst eine laufende Tell-App,
    /// sonst die installierte /Applications/Tell.app, sonst der lokale Build.
    static func resolveDomain(environment: [String: String], bundleID: String?) -> String {
        if let s = environment["TELL_DEFAULTS_SUITE"], !s.isEmpty { return s }
        if let bundleID { return bundleID }
        for id in knownBundleIDs where !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty { return id }
        if let id = Bundle(path: "/Applications/Tell.app")?.bundleIdentifier { return id }
        return knownBundleIDs[0]
    }

    static func runningInstances(domain: String, home: URL) -> [Instance] {
        let ids = Set(knownBundleIDs + [domain])
        var out = NSWorkspace.shared.runningApplications
            .filter { $0.processIdentifier != getpid() && ids.contains($0.bundleIdentifier ?? "") }
            .map { app -> Instance in
                let info = app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary }
                return Instance(pid: app.processIdentifier, bundleID: app.bundleIdentifier, path: app.bundleURL?.path,
                                version: info?["CFBundleShortVersionString"] as? String, build: info?["CFBundleVersion"] as? String)
            }
        // Entwickler-Build ohne Bundle-ID: meldet sich über die Statusdatei
        if let s = TellAppStatus.read(home: home), s.pid != getpid(), kill(s.pid, 0) == 0, !out.contains(where: { $0.pid == s.pid }) {
            var buf = [CChar](repeating: 0, count: 4096)
            let path = proc_pidpath(s.pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
            let name = URL(fileURLWithPath: path).lastPathComponent
            if name == "Tell" || name == "SuperWispr" {
                out.append(Instance(pid: s.pid, bundleID: s.bundleID, path: path, version: s.version, build: s.build))
            }
        }
        return out
    }

    static func runningCompetitors() -> [String] {
        let names = NSWorkspace.shared.runningApplications.compactMap { $0.localizedName }
        return Array(Set(names.filter { n in competitorNames.contains { n.lowercased().contains($0) } })).sorted()
    }

    /// Frischen Zustand bei der App anfragen und bis 1,5 s auf die neue Datei warten; sonst der letzte bekannte Stand.
    static func fetchAppStatus(home: URL, fresh: Bool, alive: Set<Int32>) -> (status: TellAppStatus, fresh: Bool)? {
        guard !alive.isEmpty else { return nil }
        let t0 = Date().timeIntervalSince1970
        if fresh {
            DistributedNotificationCenter.default().postNotificationName(statusRequestNotification, object: nil, userInfo: nil,
                                                                         deliverImmediately: true)
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                if let s = TellAppStatus.read(home: home), s.updatedAt >= t0, alive.contains(s.pid) { return (s, true) }
                usleep(50_000)
            }
        }
        guard let s = TellAppStatus.read(home: home), alive.contains(s.pid) else { return nil }
        return (s, false)
    }
}

// MARK: - Live-Reload in der App

/// Die laufende App hört auf die CLI: Änderung → neu laden, Statusanfrage → Statusdatei schreiben.
enum TellCLIBridge {
    /// `queue` nil (Selftest): direkt im Run-Loop-Aufruf zustellen, ohne Umweg über die Main-Queue
    static func observe(queue: OperationQueue? = .main, onChange: @escaping @Sendable ([String]) -> Void,
                        onStatusRequest: @escaping @Sendable () -> Void) -> [NSObjectProtocol] {
        let dnc = DistributedNotificationCenter.default()
        return [
            dnc.addObserver(forName: TellCLI.changedNotification, object: nil, queue: queue) { n in
                let scope = (n.userInfo?["scope"] as? String)?.split(separator: ",").map(String.init) ?? []
                onChange(scope)
            },
            dnc.addObserver(forName: TellCLI.statusRequestNotification, object: nil, queue: queue) { _ in onStatusRequest() },
        ]
    }

    static func stop(_ observers: [NSObjectProtocol]) {
        observers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
    }
}

// MARK: - `tell` in ~/.local/bin

/// 1-Klick-Installation der CLI: Symlink `~/.local/bin/tell` → `<Bundle>/Contents/Helpers/tell` (→ `../MacOS/Tell`).
/// `Contents/MacOS/tell` geht nicht: auf APFS ohne Groß/Klein-Unterscheidung wäre das dieselbe Datei wie `Tell`.
enum CLIInstaller {
    enum State: Equatable { case installed, missing, blocked }

    static var userBin: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
    }

    /// Ziel des Symlinks: der `tell`-Link im Bundle, im Entwickler-Build das Binary selbst
    static func target(bundle: URL? = nil, executable: String) -> String {
        let app = bundle ?? TellCLI.enclosingApp(executable)
        if let app {
            let inBundle = app.appendingPathComponent("Contents/Helpers/tell").path
            if FileManager.default.fileExists(atPath: inBundle) { return inBundle }
        }
        return executable
    }

    static func state(link: URL, target: String) -> State {
        var info = stat()
        guard lstat(link.path, &info) == 0 else { return errno == ENOENT ? .missing : .blocked }
        return pointsExactly(to: target, link: link) ? .installed : .blocked
    }

    enum InstallError: Error, Equatable { case blocked, failed(String) }

    /// `symlink` erstellt den Eintrag nur, wenn der Name noch frei ist.
    static func install(link: URL, target: String) throws {
        let dir = link.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw InstallError.failed(error.localizedDescription)
        }
        guard symlink(target, link.path) != 0 else { return }
        let code = errno
        guard code == EEXIST else { throw InstallError.failed(String(cString: strerror(code))) }
        guard pointsExactly(to: target, link: link) else { throw InstallError.blocked }
    }

    /// Ausschalten: entfernt nur den eigenen Verweis (exaktes Linkziel), nie eine fremde Datei oder einen fremden Symlink.
    /// Fehlt der Eintrag, ist nichts zu tun.
    static func uninstall(link: URL, target: String) throws {
        switch state(link: link, target: target) {
        case .missing: return
        case .blocked: throw InstallError.blocked
        case .installed:
            guard unlink(link.path) == 0 || errno == ENOENT else { throw InstallError.failed(String(cString: strerror(errno))) }
        }
    }

    private static func pointsExactly(to target: String, link: URL) -> Bool {
        let expected = target.utf8CString.dropLast()
        // Ein zusätzliches Byte unterscheidet einen exakten Treffer von einem abgeschnittenen Linkziel.
        let capacity = expected.count + 1
        var buffer = [CChar](repeating: 0, count: capacity)
        let count = readlink(link.path, &buffer, capacity)
        return count == expected.count && buffer.prefix(count).elementsEqual(expected)
    }
}
