import Combine
import CoreGraphics
import Foundation
import TellCore
import TellMCP

/// D-014: `tell` CLI headless prüfen. Läuft auf eigenem `SUPERWISPR_HOME` (Temp-Ordner) und eigener UserDefaults-Suite,
/// rührt nie die echten Einstellungen, das echte Wörterbuch oder echte Snippets an. Mikrofone, laufende App und Rechte
/// sind feste Beispiele. Der Live-Reload und die parallelen Dateizugriffe starten echte CLI-Prozesse.
@MainActor
enum TellCLISelfTest {
    typealias Report = (String, Bool, String) -> Void

    final class Capture {
        var out: [String] = []
        var err: [String] = []
        var notified: [[String]] = []
    }

    static let rode = AudioDevices.Device(id: 70, uid: "RODE-UID", name: "RØDE PodMic USB", bluetooth: false, transport: .usb)
    static let mac = AudioDevices.Device(id: 71, uid: "BuiltIn-UID", name: "MacBook-Mikrofon", bluetooth: false, transport: .builtIn)
    static let airpods = AudioDevices.Device(id: 72, uid: "AirPods-UID", name: "AirPods Pro", bluetooth: true, transport: .bluetooth)
    static let loom = AudioDevices.Device(id: 73, uid: "Loom-UID", name: "LoomAudioDevice", bluetooth: false, transport: .virtual)

    static func run(report: @escaping Report) async {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-cli-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let suiteName = "app.usetell.Tell.cli-selftest-\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else { report("tell CLI: eigene UserDefaults-Suite", false, suiteName); return }
        let old = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", home.path, 1)
        defer {
            if let old { setenv("SUPERWISPR_HOME", old, 1) } else { unsetenv("SUPERWISPR_HOME") }
            suite.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        let cap = Capture()
        var env = makeEnv(suite: suite, suiteName: suiteName, home: home, root: root, cap: cap)
        report("tell CLI: isoliert (eigene Suite, Temp-Home, nie echte Einstellungen)",
               TellHome.url.standardizedFileURL.path == home.standardizedFileURL.path && env.domain != TellCLI.knownBundleIDs[0]
               && env.domain != TellCLI.knownBundleIDs[1], suiteName)

        routing(report)
        help(env, cap, report)
        status(&env, cap, home: home, report)
        doctor(&env, cap, report)
        config(env, cap, suite: suite, report)
        triggers(env, cap, suite: suite, report)
        mic(env, cap, report)
        dictionary(env, cap, home: home, report)
        snippets(env, cap, home: home, report)
        history(env, cap, home: home, report)
        invalid(env, cap, report)
        installer(root: root, report)
        await parallelWrites(home: root.appendingPathComponent("parallel"), suiteName: suiteName, report)
        reloadPreservesNewerValue(suite: suite, report)
        privacy(report)
        liveReload(suite: suite, suiteName: suiteName, home: home, report)
        sounds(env, cap, suite: suite, report)
    }

    /// E34: `sound-effects` / `sound-theme` über die CLI, Live-Reload, Zuordnung der Töne, nie Audio-Hardware im Selftest
    @MainActor
    static func sounds(_ env: TellCLI.Env, _ cap: Capture, suite: UserDefaults, _ report: Report) {
        let defaults = Settings(defaults: suite)
        let get = call(env, cap, ["config", "get", "sound-theme", "--json"])
        let fx = call(env, cap, ["config", "get", "sound-effects", "--json"])
        let set = call(env, cap, ["config", "set", "sound-theme", "timber", "--json"])
        let off = call(env, cap, ["config", "set", "sound-effects", "false"])
        let bad = call(env, cap, ["config", "set", "sound-theme", "glass"])
        let live = Settings(defaults: suite)
        suite.set("ceramic", forKey: "soundTheme")
        let changed = live.reloadFromDefaults()
        let map = TellSounds.afterPaste(rewrite: true, polishTier: .appleIntelligence) == .rewriteDone
            && TellSounds.afterPaste(rewrite: false, polishTier: .appleIntelligence) == .polishDone
            && TellSounds.afterPaste(rewrite: false, polishTier: .fast) == .pasteTick
            && TellSounds.afterPaste(rewrite: false, polishTier: nil) == .pasteTick
        let std = defaults.soundEffects && defaults.soundTheme == .studio
            && get.json?["value"] as? String == "studio" && fx.json?["value"] as? Bool == true
        let cli = set.code == 0 && set.json?["value"] as? String == "timber" && off.code == 0
            && suite.object(forKey: "soundEffects") as? Bool == false && bad.code != 0
        let reload = changed == ["soundTheme"] && live.soundTheme == .ceramic && !live.soundEffects
        let ok = std && cli && reload && SoundTheme.allCases.map(\.title) == ["Studio", "Keramik", "Holz"] && map && !TellSounds.shared.live
        report("Bestätigungstöne (E34): Standard an + Studio, tell config sound-effects/sound-theme mit Live-Reload, Ton je Ereignis, Selftest öffnet nie die Audio-Hardware",
               ok, "standard=\(std) cli=\(cli) reload=\(reload) map=\(map) set=\(set.json ?? [:]) geändert \(changed)")
    }

    static func makeEnv(suite: UserDefaults, suiteName: String, home: URL, root: URL, cap: Capture) -> TellCLI.Env {
        let status = TellAppStatus(pid: 4242, version: "5.2.0", build: "27", bundleID: "app.usetell.Tell", updatedAt: Date().timeIntervalSince1970,
                                   microphone: "granted", accessibility: true, inputMonitoring: true, screenRecording: false,
                                   hotkeyActive: true, tapActive: true, modelLoaded: true, micInUse: "MacBook-Mikrofon")
        return TellCLI.Env(
            defaults: suite, domain: suiteName, home: home, executable: "/Applications/Tell.app/Contents/MacOS/Tell",
            version: "5.2.0", build: "27",
            devices: { [rode, mac, airpods, loom] }, systemDefault: { airpods },
            instances: { [TellCLI.Instance(pid: 4242, bundleID: "app.usetell.Tell", path: "/Applications/Tell.app", version: "5.2.0", build: "27")] },
            competitors: { ["superwhisper"] },
            appStatus: { _ in (status, true) },
            notify: { cap.notified.append($0) },
            userBin: root.appendingPathComponent("bin", isDirectory: true),
            stdout: { cap.out.append($0) }, stderr: { cap.err.append($0) })
    }

    /// Ein Lauf: Exit-Code, JSON (bei `--json`) und Text
    @discardableResult
    static func call(_ env: TellCLI.Env, _ cap: Capture, _ args: [String]) -> (code: Int32, json: [String: Any]?, text: String) {
        cap.out.removeAll(); cap.err.removeAll()
        let code = TellCLI.run(args, env: env)
        let text = (cap.out + cap.err).joined(separator: "\n")
        let json = cap.out.last.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        return (code, json, text)
    }

    // MARK: Einzelprüfungen

    static func routing(_ report: Report) {
        let yes = [["/usr/local/bin/tell"], ["/x/Tell.app/Contents/Helpers/tell", "status"], ["/x/Tell", "status"], ["/x/Tell", "bogus"],
                   ["/x/Tell", "--help"], ["/x/Tell", "-h"], ["/x/Tell", "--json", "status"]]
        let no = [["/x/Tell"], ["/x/Tell", "--selftest"], ["/x/Tell", "--render-hud", "a.png"], ["/x/SuperWispr", "--quiet-launch"]]
        report("tell CLI: Weiche in main.swift (Wort oder tell = CLI, Entwickler-Flags und App-Start bleiben App)",
               yes.allSatisfy(TellCLI.isInvocation) && !no.contains(where: TellCLI.isInvocation), "")
    }

    static func help(_ env: TellCLI.Env, _ cap: Capture, _ report: Report) {
        let h = call(env, cap, ["--help"])
        let sub = call(env, cap, ["trigger", "--help"])
        let j = call(env, cap, ["help", "--json"])
        let cmds = (j.json?["commands"] as? [[String: Any]])?.compactMap { $0["command"] as? String } ?? []
        let ok = h.code == 0 && ["status", "doctor", "config", "trigger", "mic", "dictionary", "snippet", "history"].allSatisfy { h.text.contains("tell \($0)") }
            && sub.code == 0 && sub.text.contains("cmd+mouse3") && j.code == 0 && j.json?["ok"] as? Bool == true && cmds.count == 9
            && !h.text.contains("—") && !h.text.contains("–")
        report("tell CLI: --help, <befehl> --help, help --json (9 Befehle, keine Gedankenstriche)", ok, cmds.joined(separator: ","))
    }

    static func status(_ env: inout TellCLI.Env, _ cap: Capture, home: URL, _ report: Report) {
        let empty = call(env, cap, ["status", "--json"])
        let model0 = empty.json?["model"] as? [String: Any]
        // Modell als vollständiger Ordner (leere Dateien reichen für die Prüfung „vorhanden“)
        let dir = home.appendingPathComponent("models/parakeet-ultra", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in LocalSTT.requiredFiles { FileManager.default.createFile(atPath: dir.appendingPathComponent(f).path, contents: Data()) }
        let r = call(env, cap, ["status", "--json"])
        let j = r.json ?? [:]
        let app = j["app"] as? [String: Any]
        let perms = j["permissions"] as? [String: Any]
        let model = j["model"] as? [String: Any]
        let micJ = j["microphone"] as? [String: Any]
        let active = micJ?["active"] as? [String: Any]
        let trig = j["triggers"] as? [String: Any]
        let primary = trig?["primary"] as? [String: Any]
        let appshot = trig?["appshot"] as? [String: Any]
        let ok = r.code == 0 && j["ok"] as? Bool == true && app?["pid"] as? Int == 4242 && app?["version"] as? String == "5.2.0"
            && perms?["source"] as? String == "app" && perms?["microphone"] as? String == "granted" && perms?["accessibility"] as? Bool == true
            && perms?["inputMonitoring"] as? Bool == true && perms?["screenRecording"] as? Bool == false
            && model0?["available"] as? Bool == false && model?["available"] as? Bool == true && model?["name"] as? String == "parakeet-ultra"
            && model?["loaded"] as? Bool == true
            && active?["uid"] as? String == mac.uid && active?["transport"] as? String == "built-in" && micJ?["avoidedBluetooth"] as? Bool == true
            && micJ?["selection"] as? String == "auto"
            && primary?["spec"] as? String == "right-option" && primary?["mode"] as? String == "hold"
            && appshot?["spec"] as? String == "cmd+mouse3" && trig?["secondary"] is NSNull
            && (j["dictionary"] as? [String: Any])?["terms"] as? Int == 0 && (j["snippets"] as? [String: Any])?["count"] as? Int == 0
            && env.defaults.string(forKey: "tellSnippetDeviceID") == nil   // lesende Befehle schreiben nichts
        let text = call(env, cap, ["status"])
        report("tell status --json: PID/Version, 4 Rechte, Modell vorhanden + geladen, Mikrofon (Bluetooth gemieden), Auslöser, Zähler, schreibt nichts",
               ok && text.code == 0 && text.text.contains("PID 4242"), String(r.text.prefix(160)))
    }

    static func doctor(_ env: inout TellCLI.Env, _ cap: Capture, _ report: Report) {
        let healthy = call(env, cap, ["doctor", "--json"])
        let checks = (healthy.json?["checks"] as? [[String: Any]]) ?? []
        func check(_ id: String, in list: [[String: Any]]) -> [String: Any]? { list.first { $0["id"] as? String == id } }
        let compet = check("process.competitor", in: checks)
        let shot = check("permission.screenRecording", in: checks)
        let cli = check("cli.installed", in: checks)
        let ok1 = healthy.code == 0 && healthy.json?["healthy"] as? Bool == true && healthy.json?["errors"] as? Int == 0
            && compet?["status"] as? String == "warn" && shot?["status"] as? String == "warn"
            && (shot?["command"] as? String)?.contains("Privacy_ScreenCapture") == true && cli?["status"] as? String == "warn"
            && check("mic.available", in: checks)?["status"] as? String == "ok"

        // Bluetooth ausdrücklich gewählt → Warnung mit konkretem Fix
        call(env, cap, ["mic", "set", "AirPods-UID"])
        let bt = call(env, cap, ["doctor", "--json"])
        let btCheck = check("mic.bluetooth", in: (bt.json?["checks"] as? [[String: Any]]) ?? [])
        call(env, cap, ["mic", "set", "auto"])

        // App läuft nicht: Fehler, Exit 1, Fix = Tell starten
        var down = env
        down.instances = { [] }
        down.appStatus = { _ in nil }
        let off = call(down, cap, ["doctor", "--json"])
        let offChecks = (off.json?["checks"] as? [[String: Any]]) ?? []
        let ok2 = btCheck?["status"] as? String == "warn" && btCheck?["command"] as? String == "tell mic set builtin"
            && off.code == 1 && off.json?["healthy"] as? Bool == false && off.json?["ok"] as? Bool == false
            && check("app.running", in: offChecks)?["status"] as? String == "error"
            && (check("app.running", in: offChecks)?["command"] as? String)?.hasPrefix("open -b ") == true
        report("tell doctor --json: gesund = Exit 0 mit Hinweisen (Konkurrenz, Bildschirmaufnahme, CLI), Bluetooth-Mikro warnt mit Fix, App aus = Exit 1",
               ok1 && ok2, "checks \(checks.count), bt \(btCheck?["status"] ?? "-"), aus \(off.code)")
    }

    static func config(_ env: TellCLI.Env, _ cap: Capture, suite: UserDefaults, _ report: Report) {
        let required = ["avoid-bluetooth-mic", "pre-roll", "auto-learn", "context-enabled", "keep-in-clipboard", "paste-enabled",
                        "show-menubar-icon", "hud-anchor", "model-polish", "t3-draw", "t3-cursor-marker", "t3-rich-context",
                        "t3-screenshot", "t3-shot-scope", "t3-delivery-mode", "t3-send-directly", "sound-effects", "sound-theme"]
        let list = call(env, cap, ["config", "list", "--json"])
        let keys = ((list.json?["settings"] as? [[String: Any]]) ?? []).compactMap { $0["key"] as? String }
        let missing = required.filter { !keys.contains($0) }
        let bt = call(env, cap, ["config", "get", "avoid-bluetooth-mic", "--json"])
        cap.notified.removeAll()
        let pre = call(env, cap, ["config", "set", "pre-roll", "always", "--json"])
        let notifiedOnce = cap.notified == [["config"]]
        let again = call(env, cap, ["config", "set", "pre-roll", "always", "--json"])
        let noRenotify = cap.notified.count == 1
        let hud = call(env, cap, ["config", "set", "hud-anchor", "bottom-right"])
        let polish = call(env, cap, ["config", "set", "model-polish", "apple-intelligence"])
        let delivery = call(env, cap, ["config", "set", "t3-delivery-mode", "direct-send"])
        let off = call(env, cap, ["config", "set", "auto-learn", "aus"])
        let delay = call(env, cap, ["config", "set", "restore-delay-ms", "300"])
        let fresh = Settings(defaults: suite)
        let ok = list.code == 0 && missing.isEmpty && bt.json?["value"] as? Bool == true && bt.json?["default"] as? Bool == true
            && pre.code == 0 && pre.json?["changed"] as? Bool == true && pre.json?["previous"] as? String == "warm" && notifiedOnce
            && again.json?["changed"] as? Bool == false && noRenotify
            && [hud, polish, delivery, off, delay].allSatisfy { $0.code == 0 }
            && suite.string(forKey: "preRoll") == "always" && fresh.preRoll == .always && fresh.hudAnchor == .bottomRight
            && fresh.polishEngine == .appleIntelligence && fresh.t3DeliveryMode == .directSend && fresh.autoLearn == false
            && fresh.restoreDelayMs == 300
        report("tell config list/get/set: \(keys.count) Schlüssel (alle 18 Pflicht), avoid-bluetooth-mic Standard true, typ-sicher in die Suite, 1 Meldung je echter Änderung",
               ok, missing.isEmpty ? "" : "fehlt: \(missing)")
    }

    static func triggers(_ env: TellCLI.Env, _ cap: Capture, suite: UserDefaults, _ report: Report) {
        let cmd = CGEventFlags.maskCommand.rawValue, ctrl = CGEventFlags.maskControl.rawValue
        let noLayout: (Int) -> String? = { _ in nil }
        let cases: [(String, Trigger)] = [
            ("^", .key(keyCode: 10, modifiers: 0)), ("cmd+^", .key(keyCode: 10, modifiers: cmd)), ("ctrl+^", .key(keyCode: 10, modifiers: ctrl)),
            ("right-option", .modifierOnly(keyCode: 61)), ("fn", .modifierOnly(keyCode: 63)), ("mouse3", .mouse(button: 3, modifiers: 0)),
            ("cmd+mouse3", .mouse(button: 3, modifiers: cmd)), ("keycode:10", .key(keyCode: 10, modifiers: 0)), ("f13", .key(keyCode: 105, modifiers: 0)),
            ("ctrl+opt+space", .key(keyCode: 49, modifiers: ctrl | CGEventFlags.maskAlternate.rawValue)),
            ("⌘+^", .key(keyCode: 10, modifiers: cmd)), ("keycode:61", .modifierOnly(keyCode: 61)),
        ]
        let wrongParse = cases.filter { (try? TellCLI.parseTrigger($0.0, layout: noLayout)) != $0.1 }.map(\.0)
        let roundTrip = ["^", "cmd+^", "ctrl+^", "right-option", "fn", "mouse3", "cmd+mouse3", "f13", "ctrl+opt+space"]
            .filter { s in (try? TellCLI.parseTrigger(s, layout: noLayout)).flatMap { $0.map { TellCLI.spec($0, layout: noLayout) } } != s }
        let none = (try? TellCLI.parseTrigger("none")) == .some(nil)
        let bad = ["cmd+hyper", "", "cmd+", "keycode:999", "mouse"].filter { (try? TellCLI.parseTrigger($0, layout: noLayout)) != nil }

        let p = call(env, cap, ["trigger", "set", "primary", "^", "--json"])
        let s = call(env, cap, ["trigger", "set", "secondary", "cmd+^", "--mode", "toggle", "--json"])
        let a = call(env, cap, ["trigger", "set", "appshot", "mouse3", "--mode", "hold"])
        let clash = call(env, cap, ["trigger", "set", "secondary", "mouse3", "--json"])
        let talk = call(env, cap, ["trigger", "set", "send", "ctrl+opt+space"])
        let rcmd = call(env, cap, ["trigger", "set", "primary", "right-command"])
        let primaryNone = call(env, cap, ["trigger", "set", "primary", "none"])
        let modeOnly = call(env, cap, ["trigger", "set", "primary", "--mode", "toggle"])
        let badMode = call(env, cap, ["trigger", "set", "primary", "^", "--mode", "sometimes"])
        let list = call(env, cap, ["trigger", "list", "--json"])
        let cfg = TriggerConfig.load(suite)
        let t = list.json?["triggers"] as? [String: Any]
        let ok = p.code == 0 && s.code == 0 && a.code == 0
            && cfg.primary == DictationBinding(trigger: .key(keyCode: 10, modifiers: 0), mode: .toggle)
            && cfg.secondary == DictationBinding(trigger: .key(keyCode: 10, modifiers: cmd), mode: .toggle)
            && cfg.t3Quick == DictationBinding(trigger: .mouse(button: 3, modifiers: 0), mode: .hold)
            && clash.code == 2 && (clash.json?["error"] as? [String: Any])?["code"] as? String == "collision"
            && talk.code == 2 && rcmd.code == 2 && primaryNone.code == 2 && modeOnly.code == 0 && badMode.code == 2
            && (t?["primary"] as? [String: Any])?["spec"] as? String == "^"
        let cleared = call(env, cap, ["trigger", "set", "secondary", "none"])
        let afterClear = TriggerConfig.load(suite).secondary == nil && cleared.code == 0
        call(env, cap, ["trigger", "set", "appshot", "cmd+mouse3", "--mode", "toggle"])
        report("tell trigger list/set: ^, cmd+^, ctrl+^, right-option, mouse3, cmd+mouse3, keycode:10, none; Kollisionen Exit 2",
               ok && afterClear && wrongParse.isEmpty && roundTrip.isEmpty && none && bad.isEmpty,
               "parse \(wrongParse) rund \(roundTrip) schlecht \(bad) clash \(clash.code) talk \(talk.code)")
    }

    static func mic(_ env: TellCLI.Env, _ cap: Capture, _ report: Report) {
        let list = call(env, cap, ["mic", "list", "--json"])
        let devices = (list.json?["devices"] as? [[String: Any]]) ?? []
        let transports = devices.compactMap { $0["transport"] as? String }
        let builtin = call(env, cap, ["mic", "set", "builtin", "--json"])
        let afterBuiltin = Settings(defaults: env.defaults).inputDeviceUID
        let byName = call(env, cap, ["mic", "set", "rode", "--json"])
        let afterName = Settings(defaults: env.defaults)
        let ambiguous = call(env, cap, ["mic", "set", "p"])
        let missing = call(env, cap, ["mic", "set", "Telefon"])
        let auto = call(env, cap, ["mic", "set", "auto", "--json"])
        let autoActive = (auto.json?["active"] as? [String: Any])?["uid"] as? String
        let ok = list.code == 0 && devices.count == 4 && transports == ["usb", "built-in", "bluetooth", "virtual"]
            && devices.first { $0["uid"] as? String == airpods.uid }?["systemDefault"] as? Bool == true
            && builtin.code == 0 && afterBuiltin == mac.uid
            && byName.code == 0 && afterName.inputDeviceUID == rode.uid && afterName.inputDeviceName == rode.name
            && ambiguous.code == 2 && missing.code == 1
            && auto.code == 0 && Settings(defaults: env.defaults).inputDeviceUID.isEmpty && autoActive == mac.uid
        // rein: Bluetooth-Standard wird bei „Automatisch“ gemieden, ausdrücklich gewählt bleibt es; nur virtuell = Bluetooth bleibt
        let pure = AudioDevices.resolve(preferredUID: "", devices: [airpods, mac], systemDefault: airpods, avoidBluetooth: true).device == mac
            && AudioDevices.resolve(preferredUID: "", devices: [airpods, rode], systemDefault: airpods, avoidBluetooth: true).device == rode
            && AudioDevices.resolve(preferredUID: airpods.uid, devices: [airpods, mac], systemDefault: airpods, avoidBluetooth: true).device == airpods
            && AudioDevices.resolve(preferredUID: "", devices: [airpods, loom], systemDefault: airpods, avoidBluetooth: true).device == airpods
            && AudioDevices.resolve(preferredUID: "", devices: [airpods, mac], systemDefault: airpods, avoidBluetooth: false).device == airpods
        report("tell mic list/set: Transporttyp je Gerät, setzt per builtin, Teilname (rode → RØDE), auto; Bluetooth bei auto gemieden",
               ok && pure, "transports \(transports), mehrdeutig \(ambiguous.code), fehlt \(missing.code)")
    }

    static func dictionary(_ env: TellCLI.Env, _ cap: Capture, home: URL, _ report: Report) {
        let file = home.appendingPathComponent("data/glossary.json")
        cap.notified.removeAll()
        let add = call(env, cap, ["dictionary", "add", "Vercel", "--alias", "fussel", "--json"])
        let mode = (try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? 0
        let again = call(env, cap, ["dictionary", "add", "Vercel", "--json"])
        let two = call(env, cap, ["dictionary", "add", "Edge", "Functions"])
        let list = call(env, cap, ["dictionary", "list", "--json"])
        let terms = (list.json?["terms"] as? [String]) ?? []
        let aliases = (list.json?["aliases"] as? [[String: String]]) ?? []
        let removeAlias = call(env, cap, ["dictionary", "remove", "--alias", "fussel"])
        let remove = call(env, cap, ["dictionary", "remove", "Vercel", "--json"])
        let gone = call(env, cap, ["dictionary", "remove", "Vercel"])
        let stored = LocalGlossaryStore(url: file).load()
        let ok = add.code == 0 && add.json?["changed"] as? Bool == true && mode == 0o600
            && again.code == 0 && again.json?["changed"] as? Bool == false
            && two.code == 0 && terms == ["Vercel", "Edge Functions"] && aliases == [["heard": "fussel", "fixed": "Vercel"]]
            && removeAlias.code == 0 && remove.code == 0 && gone.code == 1 && stored.terms == ["Edge Functions"] && stored.aliases.isEmpty
            && cap.notified.allSatisfy { $0 == ["dictionary"] } && cap.notified.count == 4
        report("tell dictionary add/list/remove: glossary 0600 atomar im Temp-Home, Alias, doppelt = unverändert, fehlt = Exit 1",
               ok, "terms \(terms), Modus \(String(mode, radix: 8)), Meldungen \(cap.notified.count)")
    }

    static func snippets(_ env: TellCLI.Env, _ cap: Capture, home: URL, _ report: Report) {
        let file = home.appendingPathComponent("data/snippets.json")
        let add = call(env, cap, ["snippet", "add", "kalender link", "https://example.com/termin", "--json"])
        let mode = (try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? 0
        let update = call(env, cap, ["snippet", "add", "Kalender-Link", "Mein Kalender: https://example.com/termin", "--json"])
        let list = call(env, cap, ["snippet", "list", "--json"])
        let items = (list.json?["snippets"] as? [[String: Any]]) ?? []
        let invalid = call(env, cap, ["snippet", "add", "a", ""])
        let remove = call(env, cap, ["snippet", "remove", "Kalender Link", "--json"])
        let gone = call(env, cap, ["snippet", "remove", "Kalender Link"])
        let ok = add.code == 0 && add.json?["result"] as? String == "added" && mode == 0o600
            && update.json?["result"] as? String == "updated" && items.count == 1
            && items.first?["text"] as? String == "Mein Kalender: https://example.com/termin"
            && invalid.code == 2 && remove.code == 0 && gone.code == 1 && SnippetStore(url: file).active.isEmpty
            && env.defaults.string(forKey: "tellSnippetDeviceID")?.isEmpty == false
        report("tell snippet add/list/remove: snippets 0600 atomar, gleicher Auslöser ersetzt, fehlt = Exit 1, Geräte-ID in der Suite",
               ok, "items \(items.count), Modus \(String(mode, radix: 8))")
    }

    /// `tell history`: Opt-in aus = enabled false (Exit 0, nie eine Datenbank), an = Filter wie `tell_search_dictations`, ungültige Eingaben Exit 2
    static func history(_ env: TellCLI.Env, _ cap: Capture, home: URL, _ report: Report) {
        let fm = FileManager.default
        let db = home.appendingPathComponent("data/history.db")
        let accessFile = home.appendingPathComponent(MCPAccessSettings.fileName)
        func texts(_ r: (code: Int32, json: [String: Any]?, text: String)) -> [String] {
            (r.json?["dictations"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        }
        func iso(_ s: String) -> Double { ISO8601DateFormatter().date(from: s)!.timeIntervalSince1970 }

        // 1. Opt-in aus, kein Verlauf: ehrlicher Hinweis, Exit 0, keine Datenbank
        let offJSON = call(env, cap, ["history", "--json"])
        let offText = call(env, cap, ["history"])
        let off = offJSON.code == 0 && offJSON.json?["ok"] as? Bool == true && offJSON.json?["enabled"] as? Bool == false
            && offJSON.json?["count"] as? Int == 0 && (offJSON.json?["dictations"] as? [Any])?.isEmpty == true
            && (offJSON.json?["hint"] as? String)?.contains("Datenschutz & Geräte") == true
            && offText.code == 0 && offText.text.contains("Datenschutz & Geräte, Geräte & Verbindungen") && !fm.fileExists(atPath: db.path)

        // 2. Verlauf vorhanden, Opt-in weiter aus: nichts kommt heraus
        let h = DictationHistory(url: db)
        let now = Date().timeIntervalSince1970
        let rows: [(Double, String, String)] = [
            (iso("2020-12-08T10:00:00Z"), "com.apple.Notes", "Alt Yoga Termin."),
            (iso("2020-12-09T08:00:00Z"), "com.apple.mail", "Morgens Yoga Termin bestätigen."),
            (iso("2020-12-09T08:30:00Z"), "com.bank.app", "Bank Yoga Überweisung."),
            (iso("2020-12-09T09:00:00Z"), "com.apple.Notes", "Angebot für den Kunde Yoga."),
            (iso("2020-12-09T09:30:00Z"), "com.apple.Notes", "Projekt Phoenix Yoga Zahlen."),
            (now - 3600, "com.apple.Notes", "Frisch Yoga notiert."),
        ]
        for (t, app, text) in rows { h.record(app: app, mode: "notes", raw: text, text: text, sttMs: nil, polishMs: nil, ts: t) }
        let stillOff = call(env, cap, ["history", "--json", "--query", "Yoga"])
        let closed = stillOff.code == 0 && stillOff.json?["enabled"] as? Bool == false && stillOff.json?["count"] as? Int == 0 && texts(stillOff).isEmpty

        // 3. Opt-in an: Filter und Zeitraum
        try? MCPAccessSettings(dictations: true, protectedApps: ["com.bank.app"], protectedLabels: ["Phoenix"]).save(to: accessFile)
        let all = call(env, cap, ["history", "--json", "--limit", "50"])
        let q = call(env, cap, ["history", "--json", "--query", "termin"])
        let since = call(env, cap, ["history", "--json", "--since", "2020-12-09", "--until", "2020-12-09"])
        let recent = call(env, cap, ["history", "--json", "--since", "24h"])
        let oldOnly = call(env, cap, ["history", "--json", "--until=2020-12-08"])
        let one = call(env, cap, ["history", "--json", "--limit", "1"])
        let human = call(env, cap, ["history", "--since", "2020-12-09", "--until", "2020-12-09"])
        let on = all.json?["enabled"] as? Bool == true
            && texts(all) == ["Frisch Yoga notiert.", "Morgens Yoga Termin bestätigen.", "Alt Yoga Termin."]
            && texts(q) == ["Morgens Yoga Termin bestätigen.", "Alt Yoga Termin."] && q.json?["query"] as? String == "termin"
            && texts(since) == ["Morgens Yoga Termin bestätigen."] && since.json?["since"] as? String == "2020-12-09T00:00:00Z"
            && texts(recent) == ["Frisch Yoga notiert."] && texts(oldOnly) == ["Alt Yoga Termin."]
            && texts(one) == ["Frisch Yoga notiert."] && one.json?["count"] as? Int == 1
            && human.code == 0 && human.text.contains("Morgens Yoga Termin bestätigen.") && human.text.contains("(com.apple.mail)")
            && !human.text.contains("Alt Yoga")
        let hidden = !all.text.contains("Überweisung") && !all.text.contains("Kunde") && !all.text.contains("Phoenix")

        // 4. ungültige Eingaben: Exit 2, nie still ignoriert
        let bad: [(Int32, [String: Any]?)] = [["--since", "gestern"], ["--until", "2020-02-30"], ["--since", "0h"], ["--limit", "0"],
                                              ["--limit", "51"], ["--limit", "viele"], ["--query", "  "], ["now"], ["--mode", "hold"]]
            .map { extra in let r = call(env, cap, ["history", "--json"] + extra); return (r.code, r.json) }
        let invalid = bad.allSatisfy { $0.0 == 2 && $0.1?["ok"] as? Bool == false }
            && ((bad[0].1?["error"] as? [String: Any])?["code"] as? String) == "invalid_date"
        let plainBad = call(env, cap, ["history", "--since", "gestern"])

        // 5. Opt-in an, aber kein Verlauf: leer, und Lesen legt nie eine Datenbank an
        let fresh = home.deletingLastPathComponent().appendingPathComponent("history-fresh", isDirectory: true)
        try? fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        try? MCPAccessSettings(dictations: true).save(to: fresh.appendingPathComponent(MCPAccessSettings.fileName))
        var freshEnv = env
        freshEnv.home = fresh
        let empty = call(freshEnv, cap, ["history", "--json"])
        let none = empty.code == 0 && empty.json?["enabled"] as? Bool == true && empty.json?["count"] as? Int == 0
            && !fm.fileExists(atPath: fresh.appendingPathComponent("data/history.db").path)

        // 6. kaputte Freigabe: fail-closed
        try? Data("kaputt".utf8).write(to: accessFile)
        let broken = call(env, cap, ["history", "--json"])
        let failClosed = broken.json?["enabled"] as? Bool == false && texts(broken).isEmpty
        try? fm.removeItem(at: accessFile)
        try? fm.removeItem(at: db)

        report("tell history: Opt-in aus = enabled false (Exit 0, keine Datenbank), kaputte Freigabe fail-closed", off && closed && failClosed,
               "off \(off), closed \(closed), failClosed \(failClosed)")
        report("tell history: --query, --since/--until (ISO und 24h), --limit, --json und Text; geschützte App, Kunde, Label fehlen",
               on && hidden && none, "on \(on), hidden \(hidden), leer \(none)")
        report("tell history: ungültige Eingaben (Datum, Limit, Query, Wort, Option) enden mit Exit 2 und Fehlercode",
               invalid && plainBad.code == 2 && plainBad.text.hasPrefix("tell: --since"), bad.map { String($0.0) }.joined(separator: ","))
    }

    static func invalid(_ env: TellCLI.Env, _ cap: Capture, _ report: Report) {
        let unknown = call(env, cap, ["bogus", "--json"])
        let option = call(env, cap, ["status", "--wat"])
        let extra = call(env, cap, ["status", "now"])
        let noValue = call(env, cap, ["trigger", "set", "primary", "^", "--mode"])
        let badKey = call(env, cap, ["config", "get", "nope", "--json"])
        let badBool = call(env, cap, ["config", "set", "auto-learn", "vielleicht"])
        let badInt = call(env, cap, ["config", "set", "restore-delay-ms", "99999"])
        let badRole = call(env, cap, ["trigger", "set", "boss", "^"])
        let usage = call(env, cap, ["mic", "set"])
        let all = [unknown, option, extra, noValue, badKey, badBool, badInt, badRole, usage]
        let ok = all.allSatisfy { $0.code == 2 } && unknown.json?["ok"] as? Bool == false
            && (unknown.json?["error"] as? [String: Any])?["code"] as? String == "unknown_command"
            && (badKey.json?["error"] as? [String: Any])?["code"] as? String == "unknown_key"
            && option.text.hasPrefix("tell: ")
        report("tell CLI: ungültige Eingaben enden mit Exit 2 und klarer Meldung (JSON: ok false + error.code)", ok,
               all.map { String($0.code) }.joined(separator: ","))
    }

    static func installer(root: URL, _ report: Report) {
        let fm = FileManager.default
        let bin = root.appendingPathComponent("bin2", isDirectory: true)
        let link = bin.appendingPathComponent("tell")
        let app = root.appendingPathComponent("Tell.app", isDirectory: true)
        let helpers = app.appendingPathComponent("Contents/Helpers", isDirectory: true)
        let macos = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try? fm.createDirectory(at: helpers, withIntermediateDirectories: true)
        try? fm.createDirectory(at: macos, withIntermediateDirectories: true)
        fm.createFile(atPath: macos.appendingPathComponent("Tell").path, contents: Data("bin".utf8))
        symlink("../MacOS/Tell", helpers.appendingPathComponent("tell").path)
        let target = CLIInstaller.target(bundle: app, executable: macos.appendingPathComponent("Tell").path)
        let s0 = CLIInstaller.state(link: link, target: target)
        let first = (try? CLIInstaller.install(link: link, target: target)) != nil
        let s1 = CLIInstaller.state(link: link, target: target)
        let inode = (try? fm.attributesOfItem(atPath: link.path))?[.systemFileNumber] as? NSNumber
        let again = (try? CLIInstaller.install(link: link, target: target)) != nil
        let sameLink = inode != nil && inode == (try? fm.attributesOfItem(atPath: link.path))?[.systemFileNumber] as? NSNumber
        let resolved = link.resolvingSymlinksInPath().path == macos.appendingPathComponent("Tell").resolvingSymlinksInPath().path
        func rejects(_ entry: URL, target: String) -> Bool {
            do {
                try CLIInstaller.install(link: entry, target: target)
                return false
            } catch CLIInstaller.InstallError.blocked {
                return CLIInstaller.state(link: entry, target: target) == .blocked
            } catch {
                return false
            }
        }

        let other = root.appendingPathComponent("Alt/Tell.app/Contents/Helpers/tell").path
        let existingLinkKept = rejects(link, target: other)
            && (try? fm.destinationOfSymbolicLink(atPath: link.path)) == target
        report("tell-CLI installieren: atomare Anlage, exaktes Ziel ist idempotent, alte Tell-Kopie bleibt erhalten",
               s0 == .missing && first && s1 == .installed && again && sameLink && resolved && target.hasSuffix("Contents/Helpers/tell")
               && existingLinkKept, "")

        let foreign = root.appendingPathComponent("bin3/tell")
        try? fm.createDirectory(at: foreign.deletingLastPathComponent(), withIntermediateDirectories: true)
        let contents = Data("fremdes Binary".utf8)
        let regularKept = fm.createFile(atPath: foreign.path, contents: contents)
            && rejects(foreign, target: target) && (try? Data(contentsOf: foreign)) == contents
        report("tell-CLI installieren: vorhandene reguläre Datei bleibt erhalten", regularKept, "")

        let links = [
            (root.appendingPathComponent("foreign/tell"), macos.appendingPathComponent("Tell").path),
            (root.appendingPathComponent("broken/tell"), root.appendingPathComponent("fehlt").path),
            (root.appendingPathComponent("relative/tell"), "../Tell.app/Contents/Helpers/tell"),
        ]
        let linksKept = links.allSatisfy { entry, destination in
            try? fm.createDirectory(at: entry.deletingLastPathComponent(), withIntermediateDirectories: true)
            return symlink(destination, entry.path) == 0 && rejects(entry, target: target)
                && (try? fm.destinationOfSymbolicLink(atPath: entry.path)) == destination
        }
        report("tell-CLI installieren: fremde, gebrochene und relativ geschriebene Symlinks bleiben erhalten", linksKept, "")
        // Ausschalten: fremde Einträge bleiben, nur der eigene Verweis geht, zweimal aus ist ruhig
        let foreignOff = links.allSatisfy { entry, destination in
            (try? CLIInstaller.uninstall(link: entry, target: target)) == nil
                && (try? fm.destinationOfSymbolicLink(atPath: entry.path)) == destination
        } && (try? CLIInstaller.uninstall(link: foreign, target: target)) == nil && (try? Data(contentsOf: foreign)) == contents
        let ownOff = (try? CLIInstaller.uninstall(link: link, target: target)) != nil
            && CLIInstaller.state(link: link, target: target) == .missing
            && (try? CLIInstaller.uninstall(link: link, target: target)) != nil
        let backOn = (try? CLIInstaller.install(link: link, target: target)) != nil && CLIInstaller.state(link: link, target: target) == .installed
        report("tell-CLI ausschalten: unlink nur beim exakten eigenen Verweis, fremde Datei und fremde Symlinks bleiben, wiederholbar",
               foreignOff && ownOff && backOn, "fremd=\(foreignOff) eigen=\(ownOff) wieder=\(backOn)")
        report("tell-CLI-Zeile: Zustandstexte ohne Gedankenstriche", [CLIInstaller.State.installed, .missing, .blocked]
            .map(TellCLIRow.subtitle).allSatisfy { !$0.contains("—") && !$0.contains("–") && !$0.isEmpty }, "")
    }

    static func reloadPreservesNewerValue(suite: UserDefaults, _ report: Report) {
        let key = "restoreDelayMs"
        suite.set(100, forKey: key)
        let settings = Settings(defaults: suite)
        suite.set(200, forKey: key)
        var published: [Int] = []
        let observation = settings.$restoreDelayMs.dropFirst().sink { value in
            published.append(value)
            // @Published feuert vor didSet. Hier trifft ein neuerer Schreibzugriff ein.
            if value == 200 { suite.set(300, forKey: key) }
        }

        let first = settings.reloadFromDefaults()
        let kept = settings.restoreDelayMs == 200 && suite.integer(forKey: key) == 300
        let second = settings.reloadFromDefaults()
        let caughtUp = settings.restoreDelayMs == 300
        settings.restoreDelayMs = 400
        withExtendedLifetime(observation) {
            report("tell CLI Live-Reload: Beobachter feuern, neuerer Defaults-Wert bleibt, lokale Änderungen werden gespeichert",
                   first == [key] && kept && second == [key] && caughtUp
                   && published == [200, 300, 400] && suite.integer(forKey: key) == 400, "")
        }
    }

    /// Der Selftest hält dieselben Lock-Dateien wie die App. CLI-Kindprozesse müssen warten und danach alle schreiben.
    static func parallelWrites(home: URL, suiteName: String, _ report: Report) async {
        let data = home.appendingPathComponent("data")
        let glossary = LocalGlossaryStore(url: data.appendingPathComponent("glossary.json"))
        let snippets = SnippetStore(url: data.appendingPathComponent("snippets.json"), device: "app")
        var environment = ProcessInfo.processInfo.environment
        environment["SUPERWISPR_HOME"] = home.path
        environment["TELL_DEFAULTS_SUITE"] = suiteName
        let exe = URL(fileURLWithPath: TellCLI.executablePath())
        let values = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot"].map { "Eintrag \($0)" }
        let seed = "App Eintrag"
        let writes: [(name: String, args: (String) -> [String], entries: () -> Set<String>)] = [
            ("glossary", { ["dictionary", "add", $0] }, { Set(glossary.load().terms) }),
            ("snippets", { ["snippet", "add", $0, "Text \($0)"] }, { Set(snippets.active.map(\.trigger)) }),
        ]
        guard glossary.addTerm(seed), case .added = snippets.upsert(trigger: seed, text: "App-Text") else {
            report("tell Stores: App-Einträge vorbereiten", false, "")
            return
        }

        for store in writes {
            let label = "tell \(store.name): Lock hält CLI-Prozesse an, alle Einträge bleiben erhalten"
            let lockPath = data.appendingPathComponent("\(store.name).lock").path
            let before = try? FileManager.default.attributesOfItem(atPath: lockPath)
            let fd = open(lockPath, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else { report(label, false, "Lock fehlt"); continue }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                report(label, false, "Lock nicht verfügbar")
                continue
            }
            var children: [Process] = []
            for value in values {
                let child = Process()
                child.executableURL = exe
                child.arguments = store.args(value)
                child.environment = environment
                child.standardOutput = FileHandle.nullDevice
                child.standardError = FileHandle.nullDevice
                do { try child.run(); children.append(child) } catch { break }
            }
            try? await Task.sleep(for: .milliseconds(500))
            let waited = children.allSatisfy(\.isRunning) && store.entries() == [seed]
            close(fd)

            // Warten mit Frist statt `waitUntilExit` (hing nach `terminate()`); 30 s, weil macOS ein frisch gelinktes
            // Binary beim ersten Start prüft und sechs parallele Kindprozesse dann länger brauchen
            let deadline = Date().addingTimeInterval(30)
            while children.contains(where: \.isRunning), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            for child in children where child.isRunning { child.terminate() }
            let killed = Date().addingTimeInterval(3)
            while children.contains(where: \.isRunning), Date() < killed { try? await Task.sleep(for: .milliseconds(20)) }
            let after = try? FileManager.default.attributesOfItem(atPath: lockPath)
            let mode = after?[.posixPermissions] as? Int
            let stable = before?[.systemFileNumber] as? NSNumber == after?[.systemFileNumber] as? NSNumber
            let codes = children.map { $0.isRunning ? -1 : $0.terminationStatus }
            let entries = store.entries()
            report(label, waited && codes.count == values.count && codes.allSatisfy { $0 == 0 }
                   && entries == Set(values + [seed]) && mode == 0o600 && stable,
                   "\(entries.count)/\(values.count + 1) Einträge, Exit \(codes)")
        }
    }

    /// Quelltext-Prüfung: die CLI fasst nie Meetings, Verlauf, Aufnahmen oder Netzwerk an
    static func privacy(_ report: Report) {
        guard let src = SelfTestRepoRoot.sources?.appendingPathComponent("TellCLI.swift"),
              let code = try? String(contentsOf: src, encoding: .utf8) else {
            report("tell CLI: Privacy-Invariante (Quelltext)", true, "übersprungen: kein Quell-Checkout")
            return
        }
        let banned = ["URLSession", "URLRequest", "NWConnection", "MeetingArchive", "MeetingsController", "LiveSession",
                      "DictationHistory", "DictationStore", "RecordingStore", "RecordingSpool", "MeetingSearch", "TellSync"]
        let hits = banned.filter { code.contains($0) }
        // Verlauf nur über den gemeinsamen, nur lesenden Kern (gleiche Freigabe und Filter wie der MCP-Server)
        let viaCore = code.contains("AgentDictations.search(home:")
        report("tell CLI: Privacy-Invariante (kein Netz, keine Meetings, keine Aufnahmen, Verlauf nur über AgentDictations im Quelltext)",
               hits.isEmpty && viaCore, hits.joined(separator: ", "))
    }

    /// Echter Beweis über zwei Prozesse: ein Listener (`--cli-listen`, gleicher Codepfad wie die App: `TellCLIBridge` +
    /// `Settings.reloadFromDefaults`) und das eigene Binary als CLI. Die CLI schreibt in die Suite und meldet sich per
    /// Distributed Notification, der Listener lädt live neu. Beide nur mit Test-Suite und Temp-Home.
    static func liveReload(suite: UserDefaults, suiteName: String, home: URL, _ report: Report) {
        let exe = TellCLI.executablePath()
        guard FileManager.default.isExecutableFile(atPath: exe) else { report("tell CLI: Live-Reload", false, "kein Binary \(exe)"); return }
        var environment = ProcessInfo.processInfo.environment
        environment["SUPERWISPR_HOME"] = home.path
        environment["TELL_DEFAULTS_SUITE"] = suiteName

        func process(_ args: [String]) -> (Process, Pipe) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            p.environment = environment
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            return (p, pipe)
        }
        /// Läuft höchstens `timeout` s (nie ein hängender Prozess), gibt Exit-Code und stdout zurück
        func finish(_ p: Process, _ pipe: Pipe, timeout: Double = 15) -> (code: Int32, out: String) {
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        }
        func cli(_ args: [String]) -> (code: Int32, out: String) {
            let (p, pipe) = process(args)
            do { try p.run() } catch { return (-1, "\(error)") }
            return finish(p, pipe)
        }

        let before = Settings(defaults: suite).t3ShotScope
        let (listener, lpipe) = process(["--cli-listen", "12", "2"])
        do { try listener.run() } catch { report("tell CLI Live-Reload", false, "Listener startet nicht: \(error)"); return }
        let ready = String(data: lpipe.fileHandleForReading.availableData, encoding: .utf8) ?? ""

        let help = cli(["--help"])
        let status = cli(["status", "--json"])
        let statusJSON = status.out.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let set = cli(["config", "set", "t3-shot-scope", before == .display ? "window" : "display", "--json"])
        let trig = cli(["trigger", "set", "primary", "cmd+^", "--json"])
        let bad = cli(["config", "set", "pre-roll", "banana"])
        let heard = finish(listener, lpipe)
        let events = heard.out.split(separator: "\n").compactMap { line in
            line.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        }
        let scopes = events.compactMap { $0["scope"] as? [String] }
        let reloaded = events.flatMap { ($0["reloaded"] as? [String]) ?? [] }
        let now = Settings(defaults: suite)
        let ok = ready.contains("ready") && help.code == 0 && help.out.contains("tell status")
            && status.code == 0 && statusJSON?["ok"] as? Bool == true
            && (statusJSON?["cli"] as? [String: Any])?["defaultsDomain"] as? String == suiteName
            && set.code == 0 && trig.code == 0 && bad.code == 2 && heard.code == 0
            && scopes == [["config"], ["triggers"]] && reloaded == ["t3ShotScope", "triggers"]
            && now.t3ShotScope != before && now.triggers.primary.trigger == .key(keyCode: 10, modifiers: CGEventFlags.maskCommand.rawValue)
        report("tell CLI Live-Reload: echter CLI-Prozess (--help, status --json, config set, trigger set) → Distributed Notification → zweiter Prozess lädt Settings + Auslöser neu, ohne Neustart",
               ok, "help \(help.code) status \(status.code) set \(set.code) trig \(trig.code) bad \(bad.code) listener \(heard.code) scopes \(scopes) reloaded \(reloaded)")
    }
}
