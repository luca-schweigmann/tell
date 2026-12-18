@testable import SuperWispr
import AppKit
import Foundation
import TellCore
import TellMeetings
import TellClips

/// Einfügen ins richtige Feld: App-Shot-Composer, letzter Coding-Agent, Auswahl in Lesetext, App-Shot-Taste.
@MainActor
enum TargetContracts {
    typealias Report = (String, Bool, String) -> Void

    static func run(report: @escaping Report) async {
        await composerDelivery(report: report)
        await codingAgent(report)
        selectionBug(report)
        await selectionBugPipeline(report)
        appShotFollows(report: report)
        config(report)
    }

    static func composerDelivery(report: (String, Bool, String) -> Void) async {
        final class Fake {
            var log: [String] = []
            var frontmost = true
            var focused: Int?
            var target: Int?
            var count = 0
            var clipboard = "appShot"
            var composer = ""
            init(focused: Int?, target: Int?) { self.focused = focused; self.target = target }
            var pastes: Int { log.filter { $0 == "⌘V" }.count }

            func copyExternally() {
                count += 1
                clipboard = "fremde Kopie"
            }
        }
        func run(_ id: String, focused: Bool, findable: Bool, image: Bool,
                 focusAfterAction: Int = 1, onSleep: @escaping (Double, Fake) -> Void = { _, _ in },
                 onWrite: @escaping (CodingAgentDelivery.Clip, Fake) -> Void = { _, _ in },
                 onFiles: @escaping (Fake) -> Void = { _ in }) async -> (CodingAgentDelivery.Outcome, Fake) {
            let f = Fake(focused: focused ? 1 : nil, target: findable ? 1 : nil)
            let fx = CodingAgentDelivery.Effects(
                isFrontmost: { f.frontmost },
                activate: { f.log.append("aktivieren") },
                paste: { f.log.append("⌘V"); if f.clipboard == "text" { f.composer += "text" } },
                sleep: { seconds in
                    f.log.append(String(format: "warte %.2f", seconds))
                    onSleep(seconds, f)
                },
                focusedComposer: { f.focused },
                focusComposer: {
                    f.log.append("fokussieren")
                    if f.target != nil { f.focused = focusAfterAction }
                    return f.target
                },
                changeCount: { f.count },
                write: { clip in
                    f.log.append("schreibe \(clip)")
                    f.clipboard = String(describing: clip)
                    f.count += 1
                    let ownCount = f.count
                    onWrite(clip, f)
                    return ownCount
                },
                composerText: { f.composer },
                filesReady: { onFiles(f); return true })
            return (await CodingAgentDelivery.deliver(to: id, hasImage: image, clipboardCount: 0, effects: fx), f)
        }
        let t3 = "com.t3tools.t3code"
        // (a) Fokus nicht im Composer → erst fokussieren → Text, dann Dateien, dann volle Zwischenablage
        let (a, fa) = await run(t3, focused: false, findable: true, image: true)
        let twoStep = ["fokussieren", "warte 0.06", "schreibe text", "⌘V", "schreibe files", "⌘V", "warte 0.25", "schreibe appShot"]
        // (b) kein Composer auffindbar → 0× ⌘V, ehrlich nur Zwischenablage
        let (b, fb) = await run(t3, focused: false, findable: false, image: true)
        // (c) nur Text, Fokus sitzt → genau 1× ⌘V, kein Umschreiben
        let (c, fc) = await run(t3, focused: true, findable: false, image: false)
        // Terminal: nie ⌘V (mehrzeiliger Text würde an der Shell ausgeführt), nicht nach vorn holen, nur Zwischenablage
        let (d, fd) = await run("com.mitchellh.ghostty", focused: false, findable: false, image: true)
        let terminals = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "net.kovidgoyal.kitty",
                         "io.alacritty", "com.github.wez.wezterm", "dev.herdr.app"].allSatisfy(CodingAgentDelivery.isTerminal)
        let ok = a == .pasted("T3 Code") && fa.log == twoStep && fa.pastes == 2
            && b == .clipboardOnly("T3 Code") && fb.pastes == 0 && fb.log == ["fokussieren"]
            && c == .pasted("T3 Code") && fc.log == ["⌘V"]
            && d == .clipboardOnly("Ghostty") && fd.log.isEmpty && fd.pastes == 0 && terminals
        report("App-Shot-Composer: fokussiert erst, dann Text und Dateien in 2 Schritten, ohne feste Pause dazwischen; ohne Composer 0× ⌘V und ehrlich Zwischenablage; nur Text 1× ⌘V; Terminal nie ⌘V",
               ok, "\(a) \(fa.log) | \(b) \(fb.log) | \(c) \(fc.log) | \(d) \(fd.log)")

        // Gleiche vier Störungen wie früher, nur steht jetzt der Text zuerst und die Dateien folgen
        let (appSwitch, appSwitchFake) = await run(t3, focused: true, findable: false, image: true, onFiles: { $0.frontmost = false })
        let (firstPasteBlocked, firstPasteFake) = await run(t3, focused: true, findable: false, image: true, onWrite: { clip, fake in
            if clip == .text { fake.frontmost = false }
        })
        let (focusSwitch, focusSwitchFake) = await run(t3, focused: true, findable: false, image: true, onFiles: { $0.focused = 2 })
        let (filePasteBlocked, filePasteFake) = await run(t3, focused: true, findable: false, image: true, onWrite: { clip, fake in
            if clip == .files { fake.frontmost = false }
        })
        report("App-Shot-Regression: App-Wechsel vor oder nach dem Text und Fokuswechsel nach dem Text stoppen den nächsten Paste",
               firstPasteBlocked == .clipboardOnly("T3 Code") && firstPasteFake.pastes == 0 && firstPasteFake.clipboard == "appShot"
               && appSwitch == .textOnly("T3 Code") && appSwitchFake.pastes == 1 && !appSwitchFake.log.contains("schreibe files")
               && focusSwitch == .textOnly("T3 Code") && focusSwitchFake.pastes == 1 && !focusSwitchFake.log.contains("schreibe files")
               && filePasteBlocked == .textOnly("T3 Code") && filePasteFake.pastes == 1 && filePasteFake.clipboard == "appShot",
               "vor Text \(firstPasteBlocked)/\(firstPasteFake.pastes), App \(appSwitch)/\(appSwitchFake.pastes), Fokus \(focusSwitch)/\(focusSwitchFake.pastes), vor Dateien \(filePasteBlocked)/\(filePasteFake.pastes)")

        let (wrongFocus, wrongFocusFake) = await run(t3, focused: false, findable: true, image: true, focusAfterAction: 2)
        let unsafeFieldsRejected = ["AXTextField", "AXTextArea", "AXComboBox"].allSatisfy { role in
            !ComposerAX.isComposer(role: role, subrole: nil, editable: false, valueSettable: false, selectedTextSettable: false)
            && !ComposerAX.isComposer(role: role, subrole: "AXSecureTextField", editable: true, valueSettable: true, selectedTextSettable: true)
        } && !ComposerAX.isComposer(role: "AXSecureTextField", subrole: nil, editable: true, valueSettable: true, selectedTextSettable: true)
        report("App-Shot-Regression: Passwortfelder und schreibgeschützte Felder ausgeschlossen, fremder AX-Fokus nach Fokusaktion stoppt Paste",
               unsafeFieldsRejected && wrongFocus == .clipboardOnly("T3 Code") && wrongFocusFake.pastes == 0,
               "AX-Felder abgelehnt \(unsafeFieldsRejected), \(wrongFocus)/\(wrongFocusFake.pastes)")

        let (copyBeforeFiles, copyBeforeFilesFake) = await run(t3, focused: true, findable: false, image: true, onFiles: { $0.copyExternally() })
        let (copyBeforeRestore, copyBeforeRestoreFake) = await run(t3, focused: true, findable: false, image: true, onSleep: { seconds, fake in
            if seconds == CodingAgentDelivery.fileSettle { fake.copyExternally() }
        })
        report("App-Shot-Regression: Fremde Kopie zwischen Text und Dateien oder vor Wiederherstellung bleibt erhalten",
               copyBeforeFiles == .clipboardChanged && copyBeforeFilesFake.pastes == 1 && copyBeforeFilesFake.count == 2
               && copyBeforeFilesFake.clipboard == "fremde Kopie"
               && copyBeforeRestore == .pasted("T3 Code") && copyBeforeRestoreFake.pastes == 2 && copyBeforeRestoreFake.count == 3
               && copyBeforeRestoreFake.clipboard == "fremde Kopie",
               "vor Dateien \(copyBeforeFiles)/\(copyBeforeFilesFake.pastes), vor Rückschreiben \(copyBeforeRestore)/\(copyBeforeRestoreFake.pastes)")

        // Composer-Wahl rein: unterstes Feld gewinnt, bei gleicher Unterkante das größere; Suchfeld und Web-Fläche nie
        let frames = [CGRect(x: 0, y: 40, width: 300, height: 24),    // Suche oben
                      CGRect(x: 0, y: 700, width: 600, height: 80),   // Composer unten
                      CGRect(x: 620, y: 740, width: 80, height: 40)]  // kleines Feld, gleiche Unterkante
        let roles = ComposerAX.isComposer(role: "AXTextArea", subrole: nil, editable: false, valueSettable: true, selectedTextSettable: false)
            && ComposerAX.isComposer(role: "AXTextField", subrole: nil, editable: false, valueSettable: false, selectedTextSettable: true)
            && ComposerAX.isComposer(role: "AXGroup", subrole: nil, editable: true, valueSettable: false, selectedTextSettable: false)
            && !ComposerAX.isComposer(role: "AXTextField", subrole: "AXSearchField", editable: true, valueSettable: true, selectedTextSettable: true)
            && !ComposerAX.isComposer(role: "AXWebArea", subrole: nil, editable: true, valueSettable: true, selectedTextSettable: true)
            && !ComposerAX.isComposer(role: "AXGroup", subrole: nil, editable: false, valueSettable: true, selectedTextSettable: false)
        report("App-Shot-Composer: unterstes, größtes editierbares Feld; Suchfeld und Web-Fläche zählen nie",
               ComposerAX.bestComposer(frames) == 1 && ComposerAX.bestComposer([]) == nil && roles,
               "Wahl \(ComposerAX.bestComposer(frames).map(String.init) ?? "-"), Rollen \(roles)")
    }

    static func appShotFollows(report: (String, Bool, String) -> Void) {
        let cmd = CGEventFlags.maskCommand.rawValue
        let caret = Trigger.key(keyCode: 10, modifiers: 0)   // „^“ auf deutschem Layout
        let mouse3 = Trigger.mouse(button: 3, modifiers: 0)
        let mouse4 = Trigger.mouse(button: 4, modifiers: 0)

        let derived = TriggerConfig.derivedAppShot(for: caret) == .key(keyCode: 10, modifiers: cmd)
            && TriggerConfig.derivedAppShot(for: mouse3) == .mouse(button: 3, modifiers: cmd)
            && TriggerConfig.derivedAppShot(for: .rightOption) == TriggerConfig.defaultT3Quick.trigger
            && TriggerConfig.derivedAppShot(for: .key(keyCode: 10, modifiers: cmd)) == TriggerConfig.defaultT3Quick.trigger

        // Standard (rechte ⌥, ⌘ Maustaste 3) → ^ → ⌘^
        var c = TriggerConfig()
        c.setPrimary(DictationBinding(trigger: caret, mode: .auto))
        let toCaret = c.t3Quick?.trigger == .key(keyCode: 10, modifiers: cmd) && c.t3Quick?.mode == .toggle
        // ^ → Maustaste 3 → ⌘ Maustaste 3 (zieht weiter mit)
        c.setPrimary(DictationBinding(trigger: mouse3, mode: .auto))
        let toMouse = c.t3Quick?.trigger == .mouse(button: 3, modifiers: cmd)
        // zurück auf rechte ⌥ → Standard ohne Kollision
        c.setPrimary(DictationBinding(trigger: .rightOption, mode: .hold))
        let back = c.t3Quick == TriggerConfig.defaultT3Quick && c.collision(c.t3Quick!.trigger, for: .t3Quick) == nil

        // eigene App-Shot-Taste (⌃⌥F5) bleibt unangetastet, ausgeschaltet bleibt aus
        var custom = TriggerConfig()
        let own = Trigger.key(keyCode: 96, modifiers: TriggerConfig.ctrlOpt)
        custom.t3Quick = DictationBinding(trigger: own, mode: .toggle)
        custom.setPrimary(DictationBinding(trigger: caret, mode: .auto))
        custom.setPrimary(DictationBinding(trigger: mouse4, mode: .auto))
        var off = TriggerConfig()
        off.t3Quick = nil
        off.setPrimary(DictationBinding(trigger: caret, mode: .auto))
        let kept = custom.t3Quick?.trigger == own && off.t3Quick == nil && custom.primary.trigger == mouse4

        // Ableitung kollidiert (Zweitauslöser ist schon ⌘^) → App-Shot bleibt, wo er war
        var clash = TriggerConfig()
        clash.secondary = DictationBinding(trigger: .key(keyCode: 10, modifiers: cmd), mode: .auto)
        clash.setPrimary(DictationBinding(trigger: caret, mode: .auto))
        let noClash = clash.t3Quick == TriggerConfig.defaultT3Quick

        // Weg über die Einstellungen (`TriggerAssign`) speichert die mitgewanderte Taste
        let suite = "tell.selftest.appshot.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = Settings(defaults: d)
        let assignOK = TriggerAssign.assign(caret, role: .primary, settings: s) == nil
        let reloaded = TriggerConfig.load(d).t3Quick?.trigger == .key(keyCode: 10, modifiers: cmd)

        // Engine: ⌘^ startet App-Shot, ^ allein Diktat (exakter Modifier-Abgleich)
        var e = TriggerEngine(config: c.withPrimary(caret))
        let shot = e.handle(.keyDown(keyCode: 10, flags: cmd, isRepeat: false, t: 0)).actions
        _ = e.handle(.keyUp(keyCode: 10, flags: cmd, t: 0.1))
        _ = e.handle(.keyDown(keyCode: 10, flags: cmd, isRepeat: false, t: 1))
        _ = e.handle(.keyUp(keyCode: 10, flags: cmd, t: 1.1))
        var e2 = TriggerEngine(config: c.withPrimary(caret))
        let plain = e2.handle(.keyDown(keyCode: 10, flags: 0, isRepeat: false, t: 0)).actions
        let engineOK = shot.contains(where: { if case .startT3 = $0 { return true }; return false })
            && plain.contains(where: { if case .start = $0 { return true }; return false })

        report("App-Shot wandert mit: ^ → ⌘^, Maustaste 3 → ⌘ Maustaste 3, rechte ⌥ → Standard, eigene Taste/aus bleibt, Kollision bleibt stehen",
               derived && toCaret && toMouse && back && kept && noClash && assignOK && reloaded && engineOK,
               "abgeleitet \(derived), ^ \(toCaret), Maus \(toMouse), zurück \(back), eigene \(kept), Kollision \(noClash), gespeichert \(reloaded), Engine \(shot) / \(plain)")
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
        let r = PipelineContracts.Rig()
        let said = PipelineContracts.text("das sieht gut aus")
        let rf = FakePolishModel(); rf.answer = { _ in "• Wir nehmen vierzig Stück." }
        var ctx = DictationContext(bundleID: "com.t3tools.t3code")
        ctx.selectedText = "Wir nehmen vierzig Stück."
        let rewrite = AppController.wantsVoiceEdit(ctx: ctx, t3: false, allowRewrite: true, rawMode: false, canRewrite: true)
        var p = r.pipeline(local: said); p.polisher = LocalPolisher(engine: .auto, model: rf)
        let out = await p.run(samples: [Int16](repeating: 0, count: 16_000), r.req("com.t3tools.t3code", ctx: ctx, rewrite: rewrite))
        let callsNew = rf.calls
        let pasted = r.pasted.joined()
        // Gegenprobe mit der alten Regel (jede Auswahl = Voice-Edit): genau das gemeldete Fehlbild
        let old = PipelineContracts.Rig()
        var po = old.pipeline(local: said); po.polisher = LocalPolisher(engine: .auto, model: rf)
        _ = await po.run(samples: [Int16](repeating: 0, count: 16_000), old.req("com.t3tools.t3code", ctx: ctx, rewrite: ctx.hasSelection))
        report("Live-Bug Auswahl: eingefügt wird das Diktat, nie das markierte Zitat (alte Regel schrieb das Zitat um)",
               !rewrite && out.kind == .pasted(.pasted) && callsNew == 0
               && !pasted.contains("vierzig") && pasted.lowercased().contains("sieht gut aus")
               && rf.lastPrompt?.contains("vierzig") == true && old.pasted.joined().contains("vierzig"),
               "neu „\(pasted)“, alt „\(old.pasted.joined())“")
    }

    private static func config(_ report: Report) {
        let legacy = #"{"primary": {"trigger": {"mouse": {"button": 3, "modifiers": 0}}, "mode": "toggle"}, "secondary": {"trigger": {"modifierOnly": {"keyCode": 61}}, "mode": "toggle"}, "shiftSends": true, "enterSends": true}"#
        let old = try? JSONDecoder().decode(TriggerConfig.self, from: Data(legacy.utf8))
        let cmd = CGEventFlags.maskCommand.rawValue
        report("T3-Auslöser: alte Einstellungen bekommen ⌘ + Maustaste 3 (Drücken = an/aus), Rest bleibt",
               old?.t3Quick == DictationBinding(trigger: .mouse(button: 3, modifiers: cmd), mode: .toggle)
               && old?.primary.trigger == .mouse(button: 3, modifiers: 0) && old?.secondary?.trigger == .rightOption,
               old?.t3Quick?.trigger.title ?? "nil")
        let cleared = legacy.dropLast() + #", "t3Quick": null}"#
        let c2 = try? JSONDecoder().decode(TriggerConfig.self, from: Data(cleared.utf8))
        var off = old ?? TriggerConfig(); off.t3Quick = nil
        let d = UserDefaults(suiteName: "superwispr.selftest.\(UUID().uuidString)")!
        off.save(d)
        report("T3-Auslöser: entfernt (null) bleibt entfernt, auch nach Speichern/Laden", c2 != nil && c2?.t3Quick == nil
               && TriggerConfig.load(d).t3Quick == nil && TriggerConfig.load(d) == off, "")
        let c = old ?? TriggerConfig()
        report("T3-Auslöser Kollisionen: ⌘M3 neben M3 erlaubt, M3/rechte Option doppelt abgelehnt, ⌘M3 als Diktieren abgelehnt",
               c.collision(.mouse(button: 3, modifiers: cmd), for: .t3Quick) == nil
               && c.collision(.mouse(button: 3, modifiers: 0), for: .t3Quick) != nil
               && c.collision(.rightOption, for: .t3Quick) != nil
               && c.collision(.mouse(button: 3, modifiers: cmd), for: .secondary) != nil
               && c.collision(.key(keyCode: 53, modifiers: 0), for: .t3Quick) != nil, "")
    }
}

private extension TriggerConfig {
    func withPrimary(_ t: Trigger) -> TriggerConfig {
        var c = self
        c.setPrimary(DictationBinding(trigger: t, mode: .auto))
        return c
    }
}
