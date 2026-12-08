import AppKit
import CoreGraphics
import Foundation
import TellCore

/// Onboarding (rein, ohne Fenster): Auto-Weiter, Icon-Begrenzung, Modell-Vorbereitung, AirPods-Schutz, Tastenwahl,
/// Tell CLI (in den Einstellungen), Texte ohne Gedankenstriche, Textwände und Insider-Begriffe.
@MainActor
enum OnboardingSelfTest {
    static func run(report: (String, Bool, String) -> Void) async {
        autoAdvance(report)
        permissionRecovery(report)
        iconBounds(report)
        warmup(report)
        airPods(report)
        keys(report)
        cli(report)
        await mauritz(report)
        doneDiscovery(report)
        copy(report)
    }

    private static func autoAdvance(_ report: (String, Bool, String) -> Void) {
        // Freigabe kommt, während Schritt 2 sichtbar ist: Haken, nach 0,6 s weiter zu Schritt 3
        var f = OnboardingFlow(step: .permissions)
        let seen = f.observe(accessibility: false, now: 0)
        let began = f.observe(accessibility: true, now: 1.0)
        let early = f.tick(now: 1.3)
        let late = f.tick(now: 1.0 + OnboardingFlow.confirmDelay)
        let flowOK = !seen && began && !early && late && f.step == .key && !f.isConfirming

        // Schon erlaubt beim Ankommen: kein Sprung
        var g = OnboardingFlow(step: .permissions)
        let already = g.observe(accessibility: true, now: 0)
        let stay = !already && !g.tick(now: 5) && g.step == .permissions

        // Freigabe wieder entzogen während der Bestätigung: kein Weiter
        var h = OnboardingFlow(step: .permissions)
        h.observe(accessibility: false, now: 0); h.observe(accessibility: true, now: 1); h.observe(accessibility: false, now: 1.2)
        let revoked = !h.tick(now: 2) && h.step == .permissions && !h.isConfirming

        // Anderer Schritt: Freigabe-Takte bewirken nichts; Start beim ersten fehlenden Pflicht-Recht
        var w = OnboardingFlow(step: .welcome)
        w.observe(accessibility: false, now: 0)
        let other = !w.observe(accessibility: true, now: 1) && !w.tick(now: 3) && w.step == .welcome
        let start = OnboardingStep.start(mic: false, accessibility: false) == .welcome
            && OnboardingStep.start(mic: true, accessibility: false) == .permissions
            && OnboardingStep.start(mic: true, accessibility: true) == .welcome
        report("Onboarding Auto-Weiter: Haken bei neuer Freigabe, nach 0,6 s Schritt 3, kein Sprung wenn schon erlaubt, Abbruch bei Entzug, Takt 0,4 s",
               flowOK && stay && revoked && other && start && OnboardingFlow.pollInterval == 0.4 && OnboardingFlow.confirmDelay == 0.6,
               "weiter=\(flowOK) bleibt=\(stay) entzogen=\(revoked) andererSchritt=\(other) start=\(start)")
    }

    private static func permissionRecovery(_ report: (String, Bool, String) -> Void) {
        let dmg = ScreenCaptureAccess.isTranslocatedOrReadOnly(bundlePath: "/tmp/Tell.app", volumeIsReadOnly: true)
        let trans = ScreenCaptureAccess.isTranslocatedOrReadOnly(bundlePath: "/private/var/folders/xx/AppTranslocation/123/d/Tell.app")
        let app = !ScreenCaptureAccess.isTranslocatedOrReadOnly(bundlePath: "/Applications/Tell.app", volumeIsReadOnly: false)
        let read = { (name: String) in
            SelfTestRepoRoot.sources.flatMap { try? String(contentsOf: $0.appendingPathComponent(name), encoding: .utf8) } ?? ""
        }
        let perms = read("Permissions.swift"), view = read("OnboardingView.swift"), access = read("ScreenCaptureAccess.swift")
        let liveDetect = perms.isEmpty || (perms.contains("com.apple.accessibility.api")
            && perms.contains("didBecomeActiveNotification")
            && perms.contains("forMode: .common")
            && perms.contains("beginActivity(")
            && perms.contains("onAccessibilityGranted"))
        let dragAndRescue = view.isEmpty || (view.contains(".onDrag { NSItemProvider(object: ScreenCaptureAccess.appBundleURL as NSURL) }")
            && view.contains("model.returnedWithoutAccessibility")
            && view.contains("OnboardingCopy.staleToggleHint")
            && view.contains("OnboardingCopy.recheck"))
        let delayOK = access.isEmpty || (access.contains("settingsOpenDelay") && ScreenCaptureAccess.settingsOpenDelay >= 0.25)
        report("Onboarding Freigabe-Erkennung & Ziehen: com.apple.accessibility.api + App-Nap-frei + .common-Takt, tccd-Verzögerung, reines SwiftUI-Ziehen, Rückkehr-Hilfe und DMG-Schutz",
               dmg && trans && app && liveDetect && dragAndRescue && delayOK,
               "dmg=\(dmg) trans=\(trans) app=\(app) live=\(liveDetect) ziehen=\(dragAndRescue) verzoegerung=\(delayOK)")
    }

    /// Wörter, die im Quelltext nie wieder auftauchen dürfen (zusammengesetzt, damit dieser Test sich nicht selbst findet)
    static let bannedDragWidgets = ["Draggable" + "AppIcon", "DragTo" + "SettingsRow", "DragSource" + "Icon", "DragIcon" + "View",
                                    ": NSImage" + "View", "NSImage" + "View()", "NSImage" + "View,"]
    static let imageCall = "Image(" + "nsImage:"

    /// Jedes SwiftUI-Bild aus einem NSImage muss innerhalb seiner Kette (≤ 10 Zeilen) skalieren, auf feste Maße
    /// rahmen und abschneiden. Sonst setzt sich im echten `.app` die Eigengröße des Bildes durch (128 pt und mehr).
    static func unboundedImages(source: String, file: String) -> [String] {
        let lines = source.components(separatedBy: "\n")
        var hits: [String] = []
        for (i, line) in lines.enumerated() where line.contains(imageCall) {
            let chain = lines[i..<min(lines.count, i + 10)].joined(separator: "\n")
            let ok = chain.contains(".resizable()")
                && (chain.contains(".aspectRatio(contentMode: .fit)") || chain.contains(".aspectRatio(contentMode: .fill)"))
                && chain.contains(".frame(width:") && (chain.contains(".clipped()") || chain.contains(".clipShape("))
            if !ok { hits.append("\(file):\(i + 1)") }
        }
        for w in bannedDragWidgets where source.contains(w) { hits.append("\(file): \(w)") }
        return hits
    }

    private static func iconBounds(_ report: (String, Bool, String) -> Void) {
        // Negativprobe: der Guard erkennt ein unbegrenztes Bild und ein NSImageView-Widget wirklich
        let bad = unboundedImages(source: "let a = \(imageCall) icon).resizable()\n    .frame(width: 32, height: 32)\n"
                                  + "final class X\(bannedDragWidgets[4]) {}", file: "probe")
        let good = unboundedImages(source: "\(imageCall) icon).resizable().interpolation(.high).aspectRatio(contentMode: .fit)\n"
                                   + "    .frame(width: 24, height: 24)\n    .clipped()", file: "probe")
        let probeOK = bad.count == 2 && good.isEmpty
        guard let dir = SelfTestRepoRoot.sources,
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path).filter({ $0.hasSuffix(".swift") }).sorted() else {
            report("App-Icons begrenzt: Quelltext-Prüfung übersprungen (keine Quellen) · Negativprobe greift", probeOK, "Probe \(bad.count)/2")
            return
        }
        var hits: [String] = [], images = 0
        for name in names {
            guard let text = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) else { hits.append("\(name): nicht lesbar"); continue }
            images += text.components(separatedBy: imageCall).count - 1
            hits += unboundedImages(source: text, file: name)
        }
        let onboarding = (try? String(contentsOf: dir.appendingPathComponent("OnboardingView.swift"), encoding: .utf8)) ?? ""
        let icons = onboarding.components(separatedBy: "TellAppIcon(size:").count - 1
        report("App-Icons begrenzt: kein NSImageView-Drag-Widget, jedes NSImage-Bild skaliert, gerahmt und abgeschnitten (kein Riesen-Icon im .app), Onboarding mit echtem TellAppIcon",
               hits.isEmpty && probeOK && images >= 5 && icons >= 2 && names.count > 50,
               hits.isEmpty ? "\(names.count) Dateien, \(images) Bilder sauber, TellAppIcon \(icons)×, Probe \(bad.count)/2" : hits.prefix(6).joined(separator: " | "))
    }

    private static func warmup(_ report: (String, Bool, String) -> Void) {
        let e0 = OnboardingWarmup.estimate(elapsed: 0), e38 = OnboardingWarmup.estimate(elapsed: 38)
        let e120 = OnboardingWarmup.estimate(elapsed: 600)
        let mono = stride(from: 0.0, through: 60, by: 1).map(OnboardingWarmup.estimate).adjacentPairs().allSatisfy { $0 < $1 }
        let phases = OnboardingWarmup.phase(ready: true, loading: true, download: 0.3, elapsed: 5) == .ready
            && OnboardingWarmup.phase(ready: false, loading: true, download: 0.42, elapsed: 5) == .downloading(0.42)
            && OnboardingWarmup.phase(ready: false, loading: true, download: nil, elapsed: 0) == .preparing(0)
            && OnboardingWarmup.phase(ready: false, loading: false, download: nil, elapsed: 0) == .waiting
        let labels = OnboardingWarmup.downloading(0.42).label == "Sprachmodell lädt, 42 %"
            && OnboardingWarmup.ready.label == "Sprachmodell bereit" && OnboardingWarmup.ready.progress == nil
        report("Onboarding Modell-Vorbereitung: Schätzung steigt ruhig (38 s ≈ 0,9, nie voll vor bereit), Download vor Vorbereitung, bereit gewinnt",
               e0 == 0 && e38 > 0.85 && e38 < 0.95 && e120 < 0.951 && mono && phases && labels,
               String(format: "0 s %.2f, 38 s %.2f, 10 min %.3f", e0, e38, e120))
    }

    private static func airPods(_ report: (String, Bool, String) -> Void) {
        let airpods = AudioDevices.Device(id: 81, uid: "AirPods-UID", name: "AirPods Pro von Alex", bluetooth: true, transport: .bluetooth)
        let sony = AudioDevices.Device(id: 82, uid: "Sony-UID", name: "WH-1000XM5", bluetooth: true, transport: .bluetooth)
        let mac = AudioDevices.Device(id: 90, uid: "BuiltIn-UID", name: "MacBook Pro-Mikrofon", bluetooth: false, transport: .builtIn)
        let rode = AudioDevices.Device(id: 70, uid: "RODE-UID", name: "RØDE PodMic USB", bluetooth: false, transport: .usb)
        let avoided = AirPodsGuard.avoided(preferredUID: "", systemDefault: airpods, devices: [airpods, rode, mac], enabled: true)
        let used = AudioDevices.resolve(preferredUID: "", devices: [airpods, rode, mac], systemDefault: airpods, avoidBluetooth: true).device
        let chosen = AirPodsGuard.avoided(preferredUID: rode.uid, systemDefault: airpods, devices: [airpods, rode, mac], enabled: true)
        let wired = AirPodsGuard.avoided(preferredUID: nil, systemDefault: rode, devices: [airpods, rode, mac], enabled: true)
        let off = AirPodsGuard.avoided(preferredUID: "", systemDefault: airpods, devices: [airpods, rode, mac], enabled: false)
        let onlyBT = AirPodsGuard.avoided(preferredUID: "", systemDefault: airpods, devices: [airpods], enabled: true)
        let names = AirPodsGuard.headsetName(airpods) == "AirPods" && AirPodsGuard.headsetName(sony) == "Kopfhörer"
        // eine Logik: Onboarding liest denselben Schalter wie Audio-Einstellungen und `tell config`, wählt nie fest
        let src = SelfTestRepoRoot.sources.flatMap { try? String(contentsOf: $0.appendingPathComponent("OnboardingView.swift"), encoding: .utf8) } ?? ""
        let shared = src.contains("state.settings.avoidBluetoothMic") && !src.contains("inputDeviceUID = pick")
        report("Onboarding AirPods-Schutz: derselbe Schalter und dieselbe Auswahl wie Einstellungen und tell mic; eigene Wahl, Kabel-Mikro und Schalter aus bleiben",
               avoided == airpods && used == mac && chosen == nil && wired == nil && off == nil && onlyBT == nil && names && shared
               && AirPodsGuard.notice(headset: "AirPods") == "AirPods erkannt: Tell nimmt das eingebaute Mikrofon, damit Musik und Videos nicht stocken.",
               "gemieden \(avoided?.name ?? "nichts"), genutzt \(used?.name ?? "nichts")")
    }

    private static func keys(_ report: (String, Bool, String) -> Void) {
        let cmd = CGEventFlags.maskCommand.rawValue
        let base = TriggerConfig()
        let opt = OnboardingKey.apply(.rightOption, to: base)
        let caret = OnboardingKey.apply(OnboardingKey.caret.trigger(), to: base)
        let mouse = OnboardingKey.apply(.mouse(button: 4, modifiers: 0), to: base)
        let blocked = OnboardingKey.apply(.modifierOnly(keyCode: 54), to: base)   // rechte ⌘ gehört Talk-to-Mac
        let ok = opt?.primary == DictationBinding(trigger: .rightOption, mode: .hold) && opt?.t3Quick?.trigger == TriggerConfig.defaultT3Quick.trigger
            && caret?.primary.trigger == .key(keyCode: 10, modifiers: 0) && caret?.t3Quick?.trigger == .key(keyCode: 10, modifiers: cmd)
            && mouse?.primary == DictationBinding(trigger: .mouse(button: 4, modifiers: 0), mode: .auto)
            && mouse?.t3Quick?.trigger == .mouse(button: 4, modifiers: cmd) && blocked == nil
            && OnboardingKey.of(.rightOption) == .rightOption && OnboardingKey.of(.mouse(button: 5, modifiers: 0)) == .mouse
            && OnboardingKey.of(.key(keyCode: 10, modifiers: 0)) == .caret
            && OnboardingKey.appShotTitle(.mouse(button: 4, modifiers: cmd)) == "⌘ + Maustaste 4"
            && OnboardingCopy.keyUsage(.rightOption) == "Rechte ⌥ halten"
            && OnboardingCopy.keyUsage(.mouse(button: 4, modifiers: 0)) == "Maustaste 4 klicken oder halten"
        // Zeile unter den Tasten: rechte ⌥ erklärt die Bedienung (nie ⌘ + Maustaste 3), sonst die Bildschirmfoto-Taste
        let optHint = OnboardingCopy.keyHint(primary: .rightOption, shot: opt?.t3Quick?.trigger ?? TriggerConfig.defaultT3Quick.trigger)
        let caretHint = OnboardingCopy.keyHint(primary: OnboardingKey.caret.trigger(), shot: caret?.t3Quick?.trigger ?? .rightOption)
        let mouseHint = OnboardingCopy.keyHint(primary: .mouse(button: 4, modifiers: 0), shot: mouse?.t3Quick?.trigger ?? .rightOption)
        let caretChar = Trigger.layoutCharacter(OnboardingKey.caretKeyCode)?.uppercased() ?? Trigger.keyName(OnboardingKey.caretKeyCode)
        let hints = optHint == "Halten zum Sprechen, zweimal tippen für längere Texte."
            && !optHint.contains("Maustaste") && !optHint.contains("App-Shot")
            && caretHint == "Mit ⌘ + \(caretChar) hängst du beim Sprechen ein Bildschirmfoto an."
            && mouseHint == "Mit ⌘ + Maustaste 4 hängst du beim Sprechen ein Bildschirmfoto an."
        report("Onboarding Taste: rechte ⌥, Taste links neben 1 oder Maustaste; Bildschirmfoto automatisch auf ⌘ + Taste, Zeile bei ⌥ ohne Maustaste 3, belegte Tasten abgelehnt",
               ok && hints, "⌥ „\(optHint)“ · ^ „\(caretHint)“ · Maus „\(mouseHint)“")
    }

    private static func cli(_ report: (String, Bool, String) -> Void) {
        // Genau eine Zeile „Tell CLI (Terminal & KI-Agents)“ in den Einstellungen (Datenschutz, unter Agent & API), die
        // auf die echte CLI im Bundle zeigt (`Contents/Helpers/tell`), nie im Onboarding, kein zweiter Typ `TellCLI`
        let read = { (name: String) in
            SelfTestRepoRoot.sources.flatMap { try? String(contentsOf: $0.appendingPathComponent(name), encoding: .utf8) } ?? ""
        }
        let src = read("OnboardingView.swift"), settings = read("MainViews.swift"), connect = read("AgentConnect.swift")
        let rows = settings.components(separatedBy: "TellCLIRow(").count - 1
        let placed = !src.isEmpty && !src.contains("TellCLI") && rows == 1 && !settings.contains("CLIInstallRow")
            && !connect.contains("enum TellCLI") && TellCLIRow.title == "Tell CLI (Terminal & KI-Agents)"
            && read("AgentAPIRow.swift").contains("CLIInstaller.target(executable: TellCLI.executablePath())")
        report("Tell CLI: eine Zeile in den Einstellungen, Ziel Contents/Helpers/tell, nicht im Onboarding, kein doppelter Typ",
               placed, "zeilen=\(rows)")
    }

    /// „Mauritz-Moment“: Begriff und „gehört als“ landen im echten Glossar-Format, über AppState im selben Store wie
    /// Wörter. Läuft komplett in einem Temp-Ordner (`SUPERWISPR_HOME`), das echte Application Support bleibt unberührt.
    private static func mauritz(_ report: (String, Bool, String) -> Void) async {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-onboarding-word-\(UUID().uuidString)", isDirectory: true)
        let old = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", home.path, 1)
        defer {
            if let old { setenv("SUPERWISPR_HOME", old, 1) } else { unsetenv("SUPERWISPR_HOME") }
            try? FileManager.default.removeItem(at: home)
        }
        let realHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SuperWispr").path
        let isolated = LocalGlossaryStore.shared.url.path.hasPrefix(home.path) && !LocalGlossaryStore.shared.url.path.hasPrefix(realHome)
        guard isolated else {
            report("Onboarding Mauritz-Moment: Glossar isoliert im Temp-Ordner", false, "Store zeigt nicht in den Temp-Ordner, Test abgebrochen")
            return
        }

        // rein, mit eigenem Store: nur Begriff, Begriff + „gehört als“, schon da, leer, Groß/Klein gleich
        let store = LocalGlossaryStore(url: home.appendingPathComponent("probe/glossary.json"))
        let nameOnly = OnboardingWord.save(term: "  Mauritz ", heard: "", in: store)
        let again = OnboardingWord.save(term: "Mauritz", heard: "", in: store)
        let withHeard = OnboardingWord.save(term: "Ehmann", heard: "Emann", in: store)
        let aliasAgain = OnboardingWord.save(term: "Ehmann", heard: "emann", in: store)
        let sameCase = OnboardingWord.save(term: "Acme", heard: "acme", in: store)
        let empty = OnboardingWord.save(term: "   ", heard: "Moritz", in: store)
        let tooLong = OnboardingWord.save(term: String(repeating: "x", count: LocalGlossaryStore.maxTermLength + 1), heard: "", in: store)
        let g = store.load()
        let pure = nameOnly == .saved("Mauritz") && again == .known("Mauritz") && withHeard == .saved("Ehmann")
            && aliasAgain == .known("Ehmann") && sameCase == .saved("Acme") && empty == .invalid && tooLong == .invalid
            && g.terms == ["Mauritz", "Ehmann", "Acme"] && g.aliases == ["emann": "Ehmann"]

        // echter Weg der Ansicht: AppState → LocalGlossaryStore.shared → dieselbe Datei, die Wörter anzeigt
        let state = AppState()
        var changed = 0
        state.onGlossaryChanged = { changed += 1 }
        let viaState = await state.rememberOnboardingWord("Mauritz", heard: "Moritz")
        let viaStateAgain = await state.rememberOnboardingWord("Mauritz", heard: "Moritz")
        let shared = LocalGlossaryStore.shared.load()
        let wired = viaState == .saved("Mauritz") && viaStateAgain == .known("Mauritz") && changed == 1
            && shared.terms == ["Mauritz"] && shared.aliases == ["moritz": "Mauritz"]
            && state.localGlossary == shared && WordList.entries(state.localGlossary).contains { $0.term == "Mauritz" }
        let mode = (try? FileManager.default.attributesOfItem(atPath: LocalGlossaryStore.shared.url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0

        // Probefeld: gemerkter Name im Beispielsatz, Fachwort neutral, ohne Wort der alte Platzhalter
        let placeholders = OnboardingCopy.tryPlaceholder(word: "Mauritz") == "Sag etwa: Hallo, ich bin Mauritz"
            && OnboardingCopy.tryPlaceholder(word: "GraphQL") == "Sag einen Satz mit GraphQL"
            && OnboardingCopy.tryPlaceholder(word: nil) == OnboardingCopy.tryPlaceholder
            && OnboardingCopy.tryPlaceholder(word: " ") == OnboardingCopy.tryPlaceholder
            && OnboardingWord.looksLikeName("Müller-Lüdenscheidt") && !OnboardingWord.looksLikeName("SAP")
            && !OnboardingWord.looksLikeName("iPhone") && !OnboardingWord.looksLikeName("Hans Peter")

        // Ansicht: optional (Weiter hängt nicht am Wort), echter Store über AppState, Platzhalter folgt dem Wort
        let src = SelfTestRepoRoot.sources.flatMap { try? String(contentsOf: $0.appendingPathComponent("OnboardingView.swift"), encoding: .utf8) } ?? ""
        let view = src.isEmpty || (src.contains("state.rememberOnboardingWord(") && src.contains("tryPlaceholder(word: savedWord)")
            && src.contains("Button(OnboardingCopy.next) { go(.done) }") && !src.contains("LocalGlossaryStore("))
        report("Onboarding Mauritz-Moment: Begriff und „gehört als“ im echten Glossar (wie Wörter, 0600), doppelt = schon gemerkt, leer/zu lang abgelehnt, Probefeld zeigt den Namen, optional, nur im Temp-Ordner",
               pure && wired && mode == 0o600 && placeholders && view,
               "rein=\(pure) appState=\(wired) änderungen=\(changed) mode=\(String(mode, radix: 8)) platzhalter=\(placeholders) ansicht=\(view) \(shared.terms)")
    }

    /// Abschluss: vier Fähigkeiten, Sync direkt aus dem Onboarding, eine Entwickler-Zeile; Einstellungen mit 1-Klick-MCP
    private static func doneDiscovery(_ report: (String, Bool, String) -> Void) {
        let read = { (name: String) in
            SelfTestRepoRoot.sources.flatMap { try? String(contentsOf: $0.appendingPathComponent(name), encoding: .utf8) } ?? ""
        }
        let features = OnboardingCopy.features.map(\.title) == ["Überall diktieren", "Wörter & Snippets", "Meetings & Clips", "Geräte-Sync"]
        let view = read("OnboardingView.swift"), privacy = read("MainViews.swift"), settings = read("SettingsWindow.swift")
        let syncWired = view.isEmpty || (view.contains("state.openDeviceSync()") && view.contains("OnboardingCopy.developerHint")
            && privacy.contains("$state.deviceSyncPresented") && !privacy.contains("showSyncSheet")
            && privacy.components(separatedBy: "MCPConfigRow()").count - 1 == 1 && settings.contains("case .privacy: PrivacyPane"))
        // Sync-Knopf: Reiter Datenschutz & Geräte, Sheet offen
        let state = AppState()
        state.persistsSettingsTab = false
        var opened = 0
        state.onOpenSettings = { opened += 1 }
        state.openDeviceSync()
        let deepLink = state.deviceSyncPresented && state.settingsTab == .privacy && opened == 1
        // Entwickler-Zeile: bewusst mit Fachwörtern, aber ohne Strich, kurz und nicht in den Sätzen für alle
        let dev = OnboardingCopy.developerHint
        let devOK = !OnboardingCopy.hasDash(dev) && !OnboardingCopy.isWall(dev) && dev.contains("tell-mcp")
            && !OnboardingCopy.all.contains(dev)
        // MCP-Konfiguration: gültiges JSON mit genau dem tell-mcp-Pfad, ruhige Rückmeldung
        let helper = "/Applications/Tell.app/Contents/Helpers/tell-mcp"
        let json = AgentConnect.configJSON(helper: helper)
        let parsed = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        let server = (parsed?["mcpServers"] as? [String: Any])?["tell"] as? [String: Any]
        let mcp = server?["command"] as? String == helper && (server?["args"] as? [String])?.isEmpty == true
            && json.contains("\n") && MCPConfigRow.copyLabel == "MCP-Konfiguration kopieren" && MCPConfigRow.copiedLabel == "Kopiert"
            && MCPConfigRow.subtitle.contains("Lokal") && MCPConfigRow.subtitle.contains("ausgeschlossene Apps")
            && !OnboardingCopy.hasDash(MCPConfigRow.subtitle)
        report("Onboarding Abschluss: 4 Fähigkeiten, „Sync einrichten“ öffnet Datenschutz & Geräte mit Sync-Sheet, Entwickler-Zeile; Einstellungen kopieren tell-mcp-JSON mit 1 Klick",
               features && syncWired && deepLink && devOK && mcp,
               "fähigkeiten=\(features) verdrahtet=\(syncWired) sync=\(deepLink) entwickler=\(devOK) mcp=\(mcp)")
    }

    private static func copy(_ report: (String, Bool, String) -> Void) {
        let all = OnboardingCopy.all
        let dashes = all.filter(OnboardingCopy.hasDash)
        let walls = all.filter(OnboardingCopy.isWall)
        // Gegenprobe: die Prüfung erkennt Gedankenstriche und Textwände wirklich
        let probe = OnboardingCopy.hasDash("Tell hört zu – lokal") && OnboardingCopy.hasDash("Tell — lokal")
            && OnboardingCopy.isWall("Ein Satz. Noch einer. Und noch einer.")
            && OnboardingCopy.isWall(Array(repeating: "Wort", count: 17).joined(separator: " "))
            && !OnboardingCopy.isWall(OnboardingCopy.notListedDetail)
        // Quelltext der Ansicht: keine Satz-Literale an der Copy vorbei
        var inline: [String] = []
        if let src = SelfTestRepoRoot.sources?.appendingPathComponent("OnboardingView.swift"),
           let text = try? String(contentsOf: src, encoding: .utf8) {
            let re = try? NSRegularExpression(pattern: #"Text\("([^"\\]*[a-zäöü][^"\\]*)"\)"#)
            let ns = text as NSString
            inline = re?.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) } ?? []
            if text.contains("—") || text.contains(" – ") { inline.append("Gedankenstrich im Quelltext") }
            // App-Icon immer echt (AppIcon.icns bzw. Bundle-Icon), nie die nachgezeichnete Kachel
            if text.contains("TellAppTile(") { inline.append("nachgezeichnetes App-Icon") }
        }
        let steps = OnboardingStep.allCases.count == 4
        // Für normale Mac-Nutzer: keine Insider- oder Entwickler-Begriffe in den sichtbaren Sätzen
        // als ganzes Wort (sonst träfe „CLI“ schon „Clips“), Mehrzahl eigens gelistet
        let insider = ["tell-Befehl", "Claude Code", "Codex", "App-Shot", "App-Shots", "Agent", "Agents", "Terminal", "CLI", "tell-mcp", "MCP", "Maustaste 3"]
        let jargon = all.filter { s in insider.contains { OnboardingCopy.containsWord(s, $0) } }
        let wordProbe = OnboardingCopy.containsWord("Tell CLI", "CLI") && !OnboardingCopy.containsWord("Meetings & Clips", "CLI")
            && OnboardingCopy.containsWord("deine agents", "Agents") && OnboardingCopy.containsWord("KI-Agent", "Agent") && OnboardingCopy.containsWord(OnboardingCopy.developerHint, "tell-mcp")
        report("Onboarding Texte: 0 Gedankenstriche, 0 Textwände (≤ 16 Wörter, ≤ 2 Sätze), 0 Insider-Begriffe (tell-Befehl, Claude Code, Codex, App-Shot), alle Sätze zentral in OnboardingCopy, echtes App-Icon, 4 Schritte",
               dashes.isEmpty && walls.isEmpty && jargon.isEmpty && probe && wordProbe && inline.isEmpty && steps && all.count >= 40,
               "\(all.count) Sätze\(dashes.isEmpty ? "" : ", Striche: \(dashes)")\(walls.isEmpty ? "" : ", Wände: \(walls)")\(jargon.isEmpty ? "" : ", Insider: \(jargon)")\(inline.isEmpty ? "" : ", inline: \(inline)")")
    }
}

private extension Array {
    func adjacentPairs() -> [(Element, Element)] { count < 2 ? [] : (1..<count).map { (self[$0 - 1], self[$0]) } }
}
