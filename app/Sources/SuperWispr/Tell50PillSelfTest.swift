import AppKit
import SwiftUI
import TellCore

/// Tell 5.0: Apfel-Zustandssystem (T1), App-Shot-Pille ohne Emojis (T13) und der Live-Bug vom 29.11.
/// (markiertes Zitat in T3 Code wurde statt des Diktats eingefügt).
@MainActor
enum Tell50PillSelfTest {
    typealias Report = (String, Bool, String) -> Void

    static func run(report: @escaping Report) async {
        selectionBug(report)
        await selectionBugPipeline(report)
        processingGate(report)
        appleStates(report)
        appShotChip(report)
        designLintRules(report)
        appShotUndo(report)
        await codingAgent(report)
        agentConnect(report)
    }

    /// Root-Cause: Chromium meldet `AXSelectedText` auch für Markierungen in Lesetext. Voice-Edit darf nur auf eine
    /// Auswahl in einem editierbaren Feld anspringen, sonst schreibt Tell das Zitat um und fügt es ins Eingabefeld ein.
    static func selectionBug(_ report: Report) {
        let E = ContextCapture.selectionEditable
        report("Live-Bug Auswahl: Markierung in Lesetext (Web-Bereich, statischer Text, Gruppe) ist nie editierbar",
               !E("AXWebArea", false) && !E("AXStaticText", false) && !E("AXGroup", true) && !E(nil, true)
               && !E("AXTextArea", false) && E("AXTextArea", true) && E("AXTextField", true) && E("AXComboBox", true), "")
        var quote = DictationContext(bundleID: "com.t3tools.t3code")
        quote.selectedText = "Wir nehmen vierzig Stück."
        quote.selectionEditable = false
        var field = quote
        field.selectionEditable = true
        let W = AppController.wantsVoiceEdit
        report("Live-Bug Auswahl: Zitat markiert in T3 Code → normales Diktat, kein Voice-Edit",
               !quote.canVoiceEdit && !W(quote, false, true, false, true)
               && field.canVoiceEdit && W(field, false, true, false, true)
               && !W(field, true, true, false, true) && !W(field, false, true, true, true), "")
    }

    /// Ende-zu-Ende über die Pipeline: Auswahl liegt als Kontext vor, Session sagt „kein Voice-Edit“ → eingefügt wird
    /// genau das Diktat, nie die Markierung (auch nicht umgeschrieben).
    static func selectionBugPipeline(_ report: Report) async {
        let r = PipelineSelfTest.Rig()
        let said = PipelineSelfTest.text("das sieht gut aus")
        let rf = FakePolishModel(); rf.answer = { _ in "• Wir nehmen vierzig Stück." }
        var ctx = DictationContext(bundleID: "com.t3tools.t3code")
        ctx.selectedText = "Wir nehmen vierzig Stück."
        let rewrite = AppController.wantsVoiceEdit(ctx: ctx, t3: false, allowRewrite: true, rawMode: false, canRewrite: true)
        var p = r.pipeline(local: said); p.polisher = LocalPolisher(engine: .auto, model: rf)
        let out = await p.run(samples: [Int16](repeating: 0, count: 16_000), r.req("com.t3tools.t3code", ctx: ctx, rewrite: rewrite))
        let callsNew = rf.calls
        let pasted = r.pasted.joined()
        // Gegenprobe mit der alten Regel (jede Auswahl = Voice-Edit): genau das gemeldete Fehlbild
        let old = PipelineSelfTest.Rig()
        var po = old.pipeline(local: said); po.polisher = LocalPolisher(engine: .auto, model: rf)
        _ = await po.run(samples: [Int16](repeating: 0, count: 16_000), old.req("com.t3tools.t3code", ctx: ctx, rewrite: ctx.hasSelection))
        report("Live-Bug Auswahl: eingefügt wird das Diktat, nie das markierte Zitat (alte Regel schrieb das Zitat um)",
               !rewrite && out.kind == .pasted(.pasted) && callsNew == 0
               && !pasted.contains("vierzig") && pasted.lowercased().contains("sieht gut aus")
               && rf.lastPrompt?.contains("vierzig") == true && old.pasted.joined().contains("vierzig"),
               "neu „\(pasted)“, alt „\(old.pasted.joined())“")
    }

    /// T1: In 20 Diktaten unter 250 ms erscheint 0-mal „Verarbeiten“; ab 250 ms genau einmal.
    static func processingGate(_ report: Report) {
        var shownProcessing = 0
        for i in 0..<20 {
            var g = PillPhaseGate()
            let t0 = Double(i) * 10
            let d = 0.04 + Double(i) * 0.01   // 40 … 230 ms
            _ = g.request(.processing(mode: .chat), at: t0)
            // vor Ablauf kommt der Treffer
            if g.fire(at: t0 + d) != nil { shownProcessing += 1 }
            let next = g.request(.done(ms: Int(d * 1000)), at: t0 + d)
            if g.fire(at: t0 + 0.25) != nil { shownProcessing += 1 }
            if next != .done(ms: Int(d * 1000)) { shownProcessing += 100 }
        }
        var slow = PillPhaseGate()
        _ = slow.request(.processing(mode: .chat), at: 0)
        let early = slow.fire(at: 0.2), due = slow.fire(at: 0.26), again = slow.fire(at: 0.5)
        var t3 = PillPhaseGate()
        let sendNow = t3.request(.sendingT3(target: "ORCHESTRATOR"), at: 0)
        report("Pille: Verarbeiten erst ab 250 ms (20 schnelle Diktate → 0×, langsames → genau 1×, T3-Senden gleich)",
               shownProcessing == 0 && early == nil && due == .processing(mode: .chat) && again == nil && sendNow == nil,
               "\(shownProcessing)")
    }

    /// T1: Zustände des Apfels, Atem nur aus dem Pegel (1,00 bis 1,06), Audio-Wahrheit wählt den Zustand.
    static func appleStates(_ report: Report) {
        let b = TellStateMark.breath
        report("Apfel: Atem folgt dem Pegel (0 → 1,00, voll → 1,06, nie darüber), Kante wandert ≤ 0,5 pt bei 16 pt",
               b(0) == 1 && abs(b(1) - 1.06) < 0.0001 && b(5) == b(1) && b(-1) == 1 && (b(1) - 1) * 16 / 2 <= 0.5, "")
        let M = PillContent.markState
        report("Apfel: ohne Audio gespannt, mit Audio Vermilion, Störung zurück auf Umriss",
               M(.waiting) == .ready && M(.live) == .listening && M(.silent) == .cold && M(.noSignal) == .cold, "")
        let idle = MenuBarIcon.image(recording: false), rec = MenuBarIcon.image(recording: true)
        report("Menüleiste: Ruhe als Umriss-Template, Aufnahme farbig", idle.isTemplate && !rec.isTemplate, "")
    }

    /// T13: kein Emoji im Ziel-Chip, Modus als Präfix + Glyphe, Bilder als Wort, Legende ohne Punktkette.
    static func appShotChip(_ report: Report) {
        let draw = AppShotChipMode.label(.draw, "Bild 1"), free = AppShotChipMode.label(.free, "Frei bedienen, 1 Bild")
        let pd = AppShotChipMode.parse(draw), pf = AppShotChipMode.parse(free), pp = AppShotChipMode.parse("ORCHESTRATOR")
        report("App-Shot-Pille: Modus als Glyphe (Stift, Zeiger), Text ohne Emoji, Bilder als Wort",
               pd.mode == .draw && pd.text == "Bild 1" && pf.mode == .free && pp.mode == .plain && pp.text == "ORCHESTRATOR"
               && AppShotChipMode.shots(1) == "1 Bild" && AppShotChipMode.shots(3) == "3 Bilder"
               && !Tell50Lint.containsEmoji(pd.text + pf.text) && !AppShotLegend.text.contains("·"), AppShotLegend.text)
    }

    /// Gate A im Selftest: dieselbe `design-lint.rules.json` wie der Hook. Negativprobe (eine Verletzung je Regel
    /// trifft genau diese Regel), Kommentare zählen nie, Repo gegen Ratchet-Baseline grün, Parität mit dem Skript.
    static func designLintRules(_ report: Report) {
        guard let root = DesignLint.appRoot, let lint = DesignLint(root: root) else {
            report("Design-Lint (Regeldatei): übersprungen, keine Quellen neben dem Build", true, "kein Repo")
            return
        }
        let q = "\""
        let probes: [String: String] = [
            "no-raw-color": "let c = Color(red: 1, green: 0, blue: 0)",
            "no-raw-font-size": "Text(x).font(.system(size: 13))",
            "no-raw-spacing": "v.padding(12)",
            "no-raw-radius": "v.cornerRadius(8)",
            "no-raw-motion": "withAnimation(.spring(response: 0.3)) {}",
            "no-sparkle": "Image(systemName: \(q)sparkles\(q))",
            "no-status-dot": "Text(\(q)● an\(q))",
            "tap-needs-button": "v.onTapGesture { go() }",
            "tell-no-record-dot": "Circle().foregroundStyle(Color.red)",
            "tell-no-green-check": "Image(systemName: \(q)checkmark.circle\(q)).foregroundStyle(DS.success)",
            "tell-no-emoji": "Text(\(q)Fertig \u{1F389}\(q))",
            "tell-cut-list": "Toggle(\(q)Neural Engine\(q), isOn: $x)",
            "tell-no-spinner": "Spinner()",
            "tell-no-quote-pill": "Image(systemName: \(q)quote.opening\(q))",
            "tell-no-chat-input": "TextField(\(q)Frag Tell\(q), text: $q)",
            "tell-no-dot-chain": "Text(\(q)a · b\(q))",
        ]
        var wrong: [String] = []
        for id in lint.ruleIDs {
            guard let src = probes[id] else { wrong.append("\(id): keine Probe"); continue }
            let h = lint.hits(in: src)
            if h.keys.sorted() != [id] || h[id]?.count != 1 { wrong.append("\(id) → \(h.keys.sorted())") }
        }
        let commented = lint.hits(in: "// Circle().fill(DS.vermilion) Spinner() .padding(12)\n/* Color(red: 1) */\nlet ok = DS.space2")
        report("Design-Lint: \(lint.ruleIDs.count) Regeln aus design-lint.rules.json, Negativprobe trifft je Regel genau 1×, Kommentare zählen nicht",
               wrong.isEmpty && commented.isEmpty && lint.ruleIDs.count >= 16,
               wrong.isEmpty && commented.isEmpty ? "\(lint.ruleIDs.count)/\(lint.ruleIDs.count) Proben" : (wrong + commented.keys.map { "Kommentar: \($0)" }).joined(separator: " | "))

        let baseline = lint.loadBaseline()
        let r = lint.violations(baseline: baseline)
        let total = baseline.values.reduce(0) { $0 + $1.values.reduce(0, +) }
        report("Design-Lint Gate A: Repo gegen Ratchet-Baseline grün (jeder Verstoß nennt den Fix)",
               r.violations.isEmpty && r.files > 10,
               r.violations.isEmpty ? "0 Fehler, \(r.files) Dateien, Baseline \(total), schrumpfbar \(r.shrinkable)"
                                    : r.violations.prefix(4).map(\.description).joined(separator: " | "))

        // Harte Regeln (D-009) dürfen nie in der Baseline stehen: 0 rote Punkte, 0 grüne Häkchen, 0 Emojis, 0 Cut-Wörter,
        // 0 Zitat-Pillen, 0 Chatfelder, 0 Status-Punkte
        let hard = ["tell-no-record-dot", "tell-no-green-check", "tell-no-emoji", "tell-cut-list", "tell-no-quote-pill",
                    "tell-no-chat-input", "no-status-dot", "no-sparkle"]
        let parked = hard.filter { !(baseline[$0] ?? [:]).isEmpty }
        report("Design-Lint: harte Regeln ohne Baseline-Ausnahme (\(hard.count) Regeln, je 0 Treffer)",
               parked.isEmpty && Set(hard).isSubset(of: Set(lint.ruleIDs)),
               parked.isEmpty ? "0 Ausnahmen" : parked.map { "\($0): \(baseline[$0]!)" }.joined(separator: " | "))

        // Parität mit dem globalen Hook-Skript (nur wenn es auf diesem Rechner liegt)
        let script = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agents/scripts/swift-design-lint.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            report("Design-Lint: Parität mit swift-design-lint.py übersprungen (Skript fehlt)", true, "")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [script.path, "."]
        p.currentDirectoryURL = root
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        var out = ""
        if (try? p.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            out = String(decoding: data, as: UTF8.self)
        }
        let summary = out.split(separator: "\n").last { $0.hasPrefix("swift-design-lint:") }.map(String.init) ?? out
        let pyErrors = summary.split(separator: " ").dropFirst().first.flatMap { Int($0) }
        report("Design-Lint: Swift-Engine und swift-design-lint.py zählen gleich",
               pyErrors == r.violations.count && summary.contains("\(r.files) Dateien"),
               "Skript: \(summary) · Swift: \(r.violations.count) Fehler, \(r.files) Dateien")
    }

    /// Live-Bug 29.11.: ⌘Z im App-Shot ging an die App dahinter. Jetzt: ⌘Z nimmt die letzte Markierung zurück,
    /// ⇧⌘Z stellt sie wieder her, beides wird verschluckt (auch Autorepeat und Loslassen).
    static func appShotUndo(_ report: Report) {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        var d = AppShotDrawing()
        d.addStroke([p(10, 10), p(60, 40), p(120, 80)])          // Strich
        d.addStroke([p(200, 200)])                               // Pin 1
        d.addGesture(.arrow, points: [p(0, 0)], end: p(90, 90))  // Pfeil
        d.addGesture(.rect, points: [p(20, 20)], end: p(140, 90)) // Rahmen
        d.addGesture(.blur, points: [p(300, 300)], end: p(360, 340)) // Blur
        let five = d.marks
        var order: [String] = []
        while case let last? = d.marks.last, d.undo() {
            switch last {
            case .stroke: order.append("Strich")
            case .pin: order.append("Pin")
            case .arrow: order.append("Pfeil")
            case .rect: order.append("Rahmen")
            case .blur: order.append("Blur")
            @unknown default: order.append("?")
            }
        }
        let emptyUndo = !d.undo()
        var redone = 0
        while d.redo() { redone += 1 }
        let restored = d.marks == five && !d.canRedo
        d.undo(); d.undo()
        d.addStroke([p(5, 5), p(50, 50)])                        // neue Markierung leert den Redo-Stapel
        let redoCleared = !d.redo() && d.count == 4

        var eng = TriggerEngine(config: TriggerConfig())
        let cmd = CGEventFlags.maskCommand.rawValue, shift = CGEventFlags.maskShift.rawValue
        let idle = eng.handle(.keyDown(keyCode: 6, flags: cmd, isRepeat: false, t: 0.5))   // ohne Aufnahme: ⌘Z gehört der App
        _ = eng.handle(.keyUp(keyCode: 6, flags: cmd, t: 0.6))
        _ = eng.handle(.mouseDown(button: 3, flags: cmd, t: 1))                            // App-Shot-Aufnahme starten
        let undoUS = eng.handle(.keyDown(keyCode: 6, flags: cmd, isRepeat: false, t: 2))
        let rep = eng.handle(.keyDown(keyCode: 6, flags: cmd, isRepeat: true, t: 2.05))
        let upUS = eng.handle(.keyUp(keyCode: 6, flags: cmd, t: 2.1))
        let undoDE = eng.handle(.keyDown(keyCode: 16, flags: cmd, isRepeat: false, t: 2.2))
        _ = eng.handle(.keyUp(keyCode: 16, flags: cmd, t: 2.3))
        let redo = eng.handle(.keyDown(keyCode: 6, flags: cmd | shift, isRepeat: false, t: 2.4))
        _ = eng.handle(.keyUp(keyCode: 6, flags: cmd | shift, t: 2.5))
        let cmdOptZ = eng.handle(.keyDown(keyCode: 6, flags: cmd | CGEventFlags.maskAlternate.rawValue, isRepeat: false, t: 2.6))
        let engineOK = !idle.swallow && idle.actions.isEmpty
            && undoUS == .init(swallow: true, actions: [.t3UndoDraw]) && rep == .init(swallow: true, actions: [])
            && upUS.swallow && undoDE == .init(swallow: true, actions: [.t3UndoDraw])
            && redo == .init(swallow: true, actions: [.t3RedoDraw]) && !cmdOptZ.actions.contains(.t3UndoDraw)

        report("App-Shot ⌘Z: nimmt Blur, Rahmen, Pfeil, Pin, Strich der Reihe nach zurück, ⇧⌘Z stellt her, neue Markierung leert Redo, Taste geht nicht an die App dahinter",
               order == ["Blur", "Rahmen", "Pfeil", "Pin", "Strich"] && emptyUndo && redone == 5 && restored && redoCleared && engineOK,
               "Reihenfolge \(order), Redo \(redone)/5, Engine ⌘Z \(undoUS.actions) ⇧⌘Z \(redo.actions), ohne Aufnahme verschluckt: \(idle.swallow)")
    }

    /// D-011: App-Shot zusätzlich in den Composer des zuletzt aktiven Coding-Agents. Ablauf mit Fake-Effekten
    /// (headless, keine echten Tasten oder Fenster); live geprüft wird nur, was ohne Eingriff geht.
    static func codingAgent(_ report: Report) async {
        var t = CodingAgentTracker()
        for id in ["com.t3tools.t3code", "com.google.Chrome", "de.lucaschweigmann.superwispr", "com.apple.finder", nil] { t.activated(id) }
        let keepsT3 = t.last == "com.t3tools.t3code"
        t.activated("com.todesktop.230313mzl4w4u92")
        let switched = t.last == "com.todesktop.230313mzl4w4u92"
        let closed = t.target(isAvailable: { _ in false }) == nil
        let open = t.target(isAvailable: { _ in true }) == "com.todesktop.230313mzl4w4u92"
        let names = ["com.t3tools.t3code", "com.anthropic.claudefordesktop", "com.openai.codex", "com.google.antigravity",
                     "com.mitchellh.ghostty", "com.apple.Terminal"].compactMap(CodingAgentTracker.name)
        report("D-011 Tracker: merkt den letzten Coding-Agent, Browser/Tell/Finder ändern nichts, geschlossene App = Rückfall",
               keepsT3 && switched && closed && open && names.count == 6 && !CodingAgentTracker.isAgent("com.google.Chrome")
               && !CodingAgentTracker.isAgent("de.lucaschweigmann.superwispr"),
               names.joined(separator: ", "))

        final class Fake {
            var front: String?
            var activations = 0, pastes = 0, polls = 0
            var raisesAfter: Int?
        }
        func run(_ target: String?, front: String?, raisesAfter: Int?) async -> (CodingAgentDelivery.Outcome, Fake) {
            let f = Fake(); f.front = front; f.raisesAfter = raisesAfter
            let fx = CodingAgentDelivery.Effects<Int>(
                isFrontmost: {
                    f.polls += 1
                    if f.activations > 0, let n = f.raisesAfter, f.polls > n { f.front = target }
                    return f.front == target
                },
                activate: { f.activations += 1 },
                paste: { f.pastes += 1 },
                sleep: { _ in },
                focusedComposer: { 1 },
                focusComposer: { nil },
                changeCount: { 0 },
                write: { _ in 0 })
            return (await CodingAgentDelivery.deliver(to: target, clipboardCount: 0, effects: fx), f)
        }
        let (a, fa) = await run("com.t3tools.t3code", front: "com.google.Chrome", raisesAfter: 3)
        let (b, fb) = await run("com.t3tools.t3code", front: "com.t3tools.t3code", raisesAfter: nil)
        let (c, fc) = await run("com.t3tools.t3code", front: "com.google.Chrome", raisesAfter: nil)
        let (d, fd) = await run(nil, front: "com.google.Chrome", raisesAfter: nil)
        report("D-011 Zustellung: holt den Agent nach vorn, wartet bis er vorne ist, genau 1× ⌘V; schon vorne = ohne Aktivieren; kommt nicht nach vorn oder kein Agent = kein ⌘V",
               a == .pasted("T3 Code") && fa.activations == 1 && fa.pastes == 1
               && b == .pasted("T3 Code") && fb.activations == 0 && fb.pastes == 1
               && c == .notFrontmost("T3 Code") && fc.pastes == 0
               && d == .noAgent && fd.pastes == 0 && fd.activations == 0,
               "\(a), \(b), \(c), \(d)")

        // live, ohne Eingriff: Standard an, nicht laufende App nie verfügbar, installierte T3-Code-App wird erkannt
        let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.t3tools.t3code") != nil
        let defaultOn = UserDefaults.standard.object(forKey: "appShotToLastAgent") == nil ? Settings.shared.appShotToLastAgent : true
        report("D-011 live: Schalter ab Werk an, nicht laufende App ist nie Ziel, T3 Code erkannt",
               defaultOn && !CodingAgentDelivery.isAvailable("com.example.nicht-da")
               && (!installed || CodingAgentTracker.isAgent("com.t3tools.t3code")),
               installed ? "T3 Code installiert" : "T3 Code nicht installiert")
    }

    /// „Agent & API“ → Verbinden: mit CLI direkt eintragen, sonst Schnipsel in die Zwischenablage; nie Token oder Ports
    static func agentConnect(_ report: Report) {
        let h = "/Applications/Tell.app/Contents/Helpers/tell-mcp"
        let claude = AgentConnect.plan(for: "Claude Code", helper: h, which: { $0 == "claude" ? "/opt/bin/claude" : nil })
        let codexNoCLI = AgentConnect.plan(for: "Codex", helper: h, which: { _ in nil })
        let hermes = AgentConnect.plan(for: "Hermes", helper: h, which: { _ in "/bin/x" })
        let missing = AgentConnect.plan(for: "Cursor", helper: nil, which: { _ in nil })
        var ok = AgentConnect.plan(for: "Unbekannt", helper: h, which: { _ in nil }) == nil && missing == .missingHelper
        if case .runCLI(let exe, let args, _)? = claude { ok = ok && exe == "/opt/bin/claude" && args == ["mcp", "add", "--scope", "user", "tell", "--", h] } else { ok = false }
        if case .clipboard(let s)? = codexNoCLI { ok = ok && s.clipboard.contains("codex mcp add tell") } else { ok = false }
        if case .clipboard(let s)? = hermes { ok = ok && s.clipboard.contains("mcp_servers:") && !s.clipboard.lowercased().contains("token") } else { ok = false }
        let names = AgentAPIRow.agents
        report("Agent & API: 5 Clients im Menü, Claude Code/Codex per CLI eintragen, sonst Schnipsel kopieren, ohne tell-mcp klare Meldung",
               ok && names == ["Claude Code", "Codex", "Hermes", "Cursor", "Antigravity"],
               names.joined(separator: ", "))
    }
}

/// Emoji-Erkennung für HUD-Texte (Selftest und Design-Lint)
enum Tell50Lint {
    nonisolated static func containsEmoji(_ s: String) -> Bool {
        s.unicodeScalars.contains { u in
            (u.properties.isEmojiPresentation) || u.value == 0xFE0F
                || (0x1F300...0x1FAFF).contains(u.value) || (0x2600...0x27BF).contains(u.value)
        }
    }
}
