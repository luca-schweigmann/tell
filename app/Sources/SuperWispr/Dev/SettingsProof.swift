#if DEBUG || TELL_DEV
import AppKit
import SwiftUI
import TellCore
import TellMCP
import TellMeetings

/// Belegt jeden Schalter der Einstellungen: `--settings-proof <on|off|read> <out.json>` im eigenen Prozess.
/// `on`/`off` drückt in den echten Seiten (nie sichtbar) jeden Schalter über seine Bedienungshilfen-Aktion, `read` drückt
/// nichts und ist damit der Neustart. Gemeldet wird je Schalter, was die Seite anzeigt und was beim Verbraucher ankommt.
/// Nur mit isoliertem SUPERWISPR_HOME und unter einem Einmal-Programmnamen: macOS benennt die Einstellungen eines Programms
/// ohne Bundle nach ihm und legt sie immer in den echten Benutzerordner, auch mit CFFIXED_USER_HOME.
@MainActor
enum SettingsProof {
    struct Result: Codable, Equatable {
        /// Schalterzustand, nil = Zeile gerade nicht sichtbar (hängt an einem anderen Schalter)
        var shown: Bool?
        /// Wirkung beim Verbraucher, frisch gelesen
        var works: Bool
    }

    nonisolated static let programPrefix = "tell-proof-"

    enum Place { case tab(SettingsTab), topic(AdvancedTopic) }

    struct Switch {
        var title: String
        var place: Place
        /// Würde als „an“ die anderen Schalter außer Kraft setzen: läuft gegenläufig
        var inverted = false
        var works: @MainActor (AppState) -> Bool
    }

    /// Reihenfolge: erst der Schalter, an dem andere hängen. Ausgeschaltet wird rückwärts.
    static let switches: [Switch] = [
        Switch(title: "Alles nur auf diesem Mac", place: .topic(.privacy), inverted: true) { _ in AgentPrivacyStore().load().deviceOnly },
        Switch(title: "Töne abspielen", place: .tab(.general)) { $0.settings.soundEffects },
        Switch(title: "Verlauf speichern", place: .tab(.general)) { !$0.settings.incognitoMode },
        Switch(title: "Füllwörter weglassen", place: .tab(.dictation)) { _ in CohereConfig.current().mode == .clean },
        Switch(title: "Aus meinen Korrekturen lernen", place: .tab(.dictation)) { $0.settings.autoLearn },
        Switch(title: "Diktat in Zwischenablage behalten", place: .tab(.dictation)) { DictationDelivery($0.settings, deviceOnly: false).keepInClipboard },
        Switch(title: "Neue Videos nur auf diesem Mac", place: .tab(.capture)) { _ in ClipOptions().profile.isLocalOnly },
        Switch(title: "Neue Meetings nur auf diesem Mac", place: .tab(.capture)) { $0.meetings.profile.isLocalOnly },
        Switch(title: "Diktate nicht im Meeting mitschreiben", place: .tab(.capture)) { $0.settings.leaveDictationOutOfMeetings },
        Switch(title: AgentsPage.title, place: .tab(.agents)) { _ in AgentAccessStore().load().enabled },
        Switch(title: "Diktate", place: .tab(.agents)) { _ in history(appShot: false) },
        Switch(title: "Meetings", place: .tab(.agents)) { _ in level(.meetings) },
        Switch(title: "App-Shots und Videos", place: .tab(.agents)) { _ in history(appShot: true) },
        Switch(title: "Wörter", place: .tab(.agents)) { _ in level(.words) },
        Switch(title: "Mit Umschalttaste stoppen sendet ab", place: .topic(.keys)) { sends($0.settings.triggers, shift: true) },
        Switch(title: "Eingabetaste beim Diktieren sendet ab", place: .topic(.keys)) { sends($0.settings.triggers, shift: false) },
        Switch(title: "Eigene Wörter genauer erkennen", place: .topic(.recognition)) { $0.settings.vocabularyBoost },
        Switch(title: "Text neben dem Cursor beachten", place: .topic(.recognition)) { $0.settings.contextEnabled },
        Switch(title: "AirPods-Ton schützen", place: .topic(.recognition)) { _ in AudioDevices.avoidBluetooth },
        Switch(title: "Bild mitschicken", place: .topic(.capture)) { $0.settings.t3ScreenshotDefault },
        Switch(title: "Beim Sprechen zeichnen", place: .topic(.capture)) { $0.settings.t3DrawEnabled },
        Switch(title: "Markierte Stelle vergrößert anhängen", place: .topic(.capture)) {
            shot($0.settings).contains { $0.name.hasPrefix("Bild-1-Ausschnitte.") && !$0.data.isEmpty }
        },
        Switch(title: "Mauszeiger markieren", place: .topic(.capture)) {
            guard let bare, let image = shot($0.settings, plain: true).first?.data else { return false }
            return !image.isEmpty && image != bare
        },
        Switch(title: "Adresse und Datei mitschicken", place: .topic(.capture)) { $0.settings.t3RichContext },
        Switch(title: "Auf Klicks zoomen", place: .topic(.capture)) { _ in ClipOptions().autoZoom },
        Switch(title: "In der Menüleiste zeigen", place: .topic(.look)) { $0.settings.showMenuBarIcon },
        Switch(title: "Pfeil ins Textfeld", place: .topic(.look)) { $0.settings.arrowShot },
    ]

    static func run(_ phase: String, to url: URL) -> Int32 {
        let env = ProcessInfo.processInfo.environment
        guard env["SUPERWISPR_HOME"]?.isEmpty == false, let user = env["CFFIXED_USER_HOME"], NSHomeDirectory() == user,
              Bundle.main.bundleIdentifier == nil, ProcessInfo.processInfo.processName.hasPrefix(programPrefix),
              ["on", "off", "read"].contains(phase) else {
            print("Nutzung: SUPERWISPR_HOME=<leer> CFFIXED_USER_HOME=<leer> tell-proof-<uuid> --settings-proof <on|off|read> <out.json>"); return 2
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        seed()
        AgentSettings.settle()
        let state = AppState()
        // „Füllwörter weglassen“ gehört zu Cohere, „Eigene Wörter genauer erkennen“ zu Parakeet: je Seite passend zeigen
        state.cohereInstalled = true
        let engine = state.settings.asrEngine
        if phase != "read" {
            for s in phase == "on" ? switches : switches.reversed() { press(s, on: (phase == "on") != s.inverted, state) }
        }
        var out: [String: Result] = [:]
        for s in switches { out[s.title] = Result(shown: shown(s, state), works: s.works(state)) }
        state.settings.asrEngine = engine
        guard let data = try? JSONEncoder().encode(out), (try? data.write(to: url)) != nil else { return 1 }
        return 0
    }

    // MARK: Drücken und Lesen

    private static func press(_ s: Switch, on: Bool, _ state: AppState) {
        open(s, state) { node, pump in
            guard let node, isOn(node) != on else { return }
            _ = (node as AnyObject).accessibilityPerformPress?()
            pump()
        }
    }

    private static func shown(_ s: Switch, _ state: AppState) -> Bool? {
        var out: Bool?
        open(s, state) { node, _ in out = node.map(isOn) }
        return out
    }

    private static func isOn(_ node: NSObject) -> Bool { (node.value(forKey: "accessibilityValue") as? NSNumber)?.boolValue == true }

    private static func open(_ s: Switch, _ state: AppState, _ body: (NSObject?, () -> Void) -> Void) {
        let view: AnyView
        switch s.place {
        case .tab(let tab):
            state.settingsTab = tab
            if tab == .dictation { state.settings.asrEngine = .cohereNano }
            view = AnyView(SettingsRootView(state: state, settings: state.settings))
        case .topic(let topic):
            if topic == .recognition { state.settings.asrEngine = .parakeet }
            view = AnyView(AdvancedSheet(topic: topic, state: state, settings: state.settings) {})
        }
        let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key))
        let win = SnapshotWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: SettingsWindowController.size.width, height: 1_000),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = host
        defer { win.close() }
        func pump() {
            for _ in 0..<3 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.08))
                host.layoutSubtreeIfNeeded()
                _ = host.accessibilityChildren()
            }
        }
        pump()
        body(find(s.title, in: host), pump)
    }

    private static func find(_ title: String, in root: NSObject) -> NSObject? {
        var seen = Set<ObjectIdentifier>()
        func walk(_ o: NSObject, _ depth: Int) -> NSObject? {
            guard depth < 40, seen.insert(ObjectIdentifier(o)).inserted else { return nil }
            func get(_ key: String) -> Any? { o.responds(to: NSSelectorFromString(key)) ? o.value(forKey: key) : nil }
            if get("accessibilityRole") as? String == "AXCheckBox",
               ["accessibilityLabel", "accessibilityTitle"].contains(where: { get($0) as? String == title }) { return o }
            for case let kid as NSObject in get("accessibilityChildren") as? [Any] ?? [] {
                if let hit = walk(kid, depth + 1) { return hit }
            }
            return nil
        }
        return walk(root, 0)
    }

    // MARK: Verbraucher

    /// Je ein Diktat, ein App-Shot und ein Wort, damit es etwas zu lesen gibt
    private static func seed() {
        let history = DictationHistory.shared
        guard history.row(id: 1) == nil else { return }
        let now = Date().timeIntervalSince1970
        _ = history.record(app: "org.test.app", mode: "chat", raw: "Diktat Birke", text: "Diktat Birke", sttMs: nil, polishMs: nil, ts: now)
        if let id = history.record(app: "org.test.app", mode: "appshot", raw: "Fenster Birke", text: "Fenster Birke", sttMs: nil, polishMs: nil, ts: now),
           let row = history.row(id: id) { try? AgentPrivacyStore().update { $0.appShots[row.id] = row.ts } }
        _ = LocalGlossaryStore.shared.addTerm("Birkenhof")
        // Ausgangszustand für den Schaltertest: Schutz aus, wird in der „an“-Phase wieder eingeschaltet
        Settings.shared.avoidBluetoothMic = false
    }

    private static func history(appShot: Bool) -> Bool {
        guard let row = DictationHistory.shared.row(id: appShot ? 2 : 1) else { return false }
        return AgentGate.load().history(AgentPrivacy.historyID(row.id, row.ts), appShot: appShot)
    }

    private static func level(_ area: AgentAccess.Area) -> Bool {
        let access = AgentAccessStore().load()
        return access.enabled && access[area] == .on
    }

    private static func sends(_ config: TriggerConfig, shift: Bool) -> Bool {
        var config = config
        config.primary = DictationBinding(trigger: .mouse(button: 3, modifiers: 0), mode: .toggle)
        var engine = TriggerEngine(config: config)
        var events: [TriggerEngine.Event] = [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1)]
        events += shift ? [.mouseDown(button: 3, flags: Trigger.shift, t: 2), .mouseUp(button: 3, flags: Trigger.shift, t: 2.1)]
            : [.keyDown(keyCode: 36, flags: 0, isRepeat: false, t: 2)]
        var actions: [TriggerEngine.Action] = []
        for e in events { actions += engine.handle(e).actions }
        return actions.contains(.stop(send: true))
    }

    private static let bare = shot(zoom: false, cursor: false, plain: true).first?.data
    private static func shot(_ s: Settings, plain: Bool = false) -> [AppShotRender.File] {
        shot(zoom: plain ? false : s.t3AutoZoom, cursor: s.t3CursorMarker, plain: plain)
    }

    private static func shot(zoom: Bool, cursor: Bool, plain: Bool) -> [AppShotRender.File] {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        guard let ctx = CGContext(data: nil, width: 1_600, height: 1_200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return .init() }
        ctx.setFillColor(CGColor(gray: 0.9, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 1_600, height: 1_200))
        guard let image = ctx.makeImage() else { return [] }
        var drawing = AppShotDrawing()
        if !plain { drawing.marks = [.rect(CGRect(x: 100, y: 100, width: 60, height: 40))] }
        return AppShotRender.files(number: 1, base: image, bounds: bounds, drawing: drawing,
                                   mouse: cursor ? CGPoint(x: 200, y: 150) : nil, zoom: zoom)
    }
}
#endif
