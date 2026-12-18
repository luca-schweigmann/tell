@testable import SuperWispr
import CoreGraphics
import Foundation

/// Reine Prüfungen der TriggerEngine (kein Tap, keine echten Ereignisse).
@MainActor
enum TriggerContracts {
    typealias E = TriggerEngine.Event
    static let ropt: UInt64 = 0x40 | CGEventFlags.maskAlternate.rawValue
    static let shift = CGEventFlags.maskShift.rawValue

    static func run(report: (String, Bool, String) -> Void) {
        func feed(_ c: TriggerConfig, _ events: [E]) -> (actions: [TriggerEngine.Action], swallow: [Bool], engine: TriggerEngine) {
            var e = TriggerEngine(config: c)
            var a: [TriggerEngine.Action] = [], s: [Bool] = []
            for ev in events { let r = e.handle(ev); a += r.actions; s.append(r.swallow) }
            return (a, s, e)
        }
        var mouse = TriggerConfig()
        mouse.primary = DictationBinding(trigger: .mouse(button: 3, modifiers: 0), mode: .auto)

        // auto: kurzer Klick startet und läuft weiter, nächster Klick stoppt
        let click = feed(mouse, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.12),
                                 .mouseDown(button: 3, flags: 0, t: 4), .mouseUp(button: 3, flags: 0, t: 4.1)])
        report("Auslöser auto: Klick = an, nächster Klick = aus", click.actions == [.start(binding: 0), .stop(send: false)]
               && !click.engine.isRecording, "\(click.actions)")
        // auto: halten ≥ 0,35 s = Push-to-talk
        let hold = feed(mouse, [.mouseDown(button: 3, flags: 0, t: 0), .mouseDrag(button: 3), .mouseUp(button: 3, flags: 0, t: 2.0)])
        report("Auslöser auto: Halten = Push-to-talk", hold.actions == [.start(binding: 0), .stop(send: false)], "\(hold.actions)")
        // Maus: Down, Drag, Up verschluckt – auch wenn sich die Modifier dazwischen ändern; andere Taste nicht
        let sw = feed(mouse, [.mouseDown(button: 3, flags: 0, t: 0), .mouseDrag(button: 3),
                              .mouseUp(button: 3, flags: shift, t: 0.5), .mouseDown(button: 4, flags: 0, t: 1), .mouseUp(button: 4, flags: 0, t: 1.1)])
        report("Auslöser Maus: Down/Drag/Up verschluckt, Maustaste 4 nicht", sw.swallow == [true, true, true, false, false]
               && sw.engine.swallowedButtons.isEmpty, "\(sw.swallow)")
        // Mod-only wird nie verschluckt; hold wie bisher
        let mod = feed(TriggerConfig(), [.flags(keyCode: 61, flags: ropt, t: 0), .flags(keyCode: 61, flags: 0, t: 1.0)])
        report("Auslöser rechte Option (hold): nicht verschluckt, Halten = Diktat", mod.actions == [.start(binding: 0), .stop(send: false)]
               && mod.swallow == [false, false], "\(mod.actions)")
        // Doppeltipp-Lock über die Engine
        let dbl = feed(TriggerConfig(), [.flags(keyCode: 61, flags: ropt, t: 0), .flags(keyCode: 61, flags: 0, t: 0.1),
                                         .flags(keyCode: 61, flags: ropt, t: 0.25), .flags(keyCode: 61, flags: 0, t: 0.35),
                                         .flags(keyCode: 61, flags: ropt, t: 3), .flags(keyCode: 61, flags: 0, t: 3.1)])
        report("Auslöser hold: Doppeltipp sperrt, Tipp stoppt", dbl.actions == [.start(binding: 0), .discard, .start(binding: 0), .lock, .stop(send: false)],
               "\(dbl.actions)")
        // Shift beim Loslassen sendet
        let sh = feed(TriggerConfig(), [.flags(keyCode: 61, flags: ropt, t: 0), .flags(keyCode: 56, flags: ropt | shift | 0x02, t: 0.8),
                                        .flags(keyCode: 61, flags: shift | 0x02, t: 1.0)])
        report("Auslöser: Shift beim Stoppen sendet", sh.actions == [.start(binding: 0), .stop(send: true)], "\(sh.actions)")

        // Senden-Auslöser während der Aufnahme stoppt + sendet; außerhalb geht er unverändert durch
        var withSend = mouse; withSend.send = .mouse(button: 4, modifiers: 0)
        let send = feed(withSend, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1),
                                   .mouseDown(button: 4, flags: 0, t: 3), .mouseUp(button: 4, flags: 0, t: 3.1),
                                   .mouseDown(button: 4, flags: 0, t: 5), .mouseUp(button: 4, flags: 0, t: 5.1)])
        report("Senden-Taste: in Aufnahme stopp + senden, sonst durchlassen", send.actions == [.start(binding: 0), .stop(send: true)]
               && send.swallow == [true, true, true, true, false, false], "\(send.actions) \(send.swallow)")
        // Enter während der Aufnahme: verschluckt, stoppt mit Senden; danach normale Enter-Taste
        let enter = feed(mouse, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1),
                                 .keyDown(keyCode: 36, flags: 0, isRepeat: false, t: 2), .keyUp(keyCode: 36, flags: 0, t: 2.1),
                                 .keyDown(keyCode: 36, flags: 0, isRepeat: false, t: 4)])
        report("Enter in Aufnahme: verschluckt, stoppt + sendet; danach normal", enter.actions == [.start(binding: 0), .stop(send: true)]
               && enter.swallow == [true, true, true, true, false], "\(enter.actions) \(enter.swallow)")
        var noEnter = mouse; noEnter.enterSends = false
        let ne = feed(noEnter, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1),
                                .keyDown(keyCode: 36, flags: 0, isRepeat: false, t: 2)])
        report("Enter-Senden aus: Enter geht durch", ne.actions == [.start(binding: 0)] && ne.swallow.last == false, "\(ne.actions)")
        // Taste (Keycode 10 aus LinearMouse) als Auslöser, mit Autorepeat
        var key = TriggerConfig(); key.primary = DictationBinding(trigger: .key(keyCode: 10, modifiers: 0), mode: .auto)
        let k = feed(key, [.keyDown(keyCode: 10, flags: 0, isRepeat: false, t: 0), .keyDown(keyCode: 10, flags: 0, isRepeat: true, t: 0.3),
                           .keyUp(keyCode: 10, flags: 0, t: 0.1), .keyDown(keyCode: 10, flags: 0, isRepeat: false, t: 2),
                           .keyUp(keyCode: 10, flags: 0, t: 2.1)])
        report("Taste 10 als Auslöser: verschluckt inkl. Repeat, Klick an/aus", k.actions == [.start(binding: 0), .stop(send: false)]
               && k.swallow.allSatisfy { $0 }, "\(k.actions) \(k.swallow)")
        // Esc bricht auto ab, Esc wird verschluckt
        let esc = feed(mouse, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1),
                               .keyDown(keyCode: 53, flags: 0, isRepeat: false, t: 1), .keyUp(keyCode: 53, flags: 0, t: 1.1)])
        report("Esc bricht ab", esc.actions == [.start(binding: 0), .cancel] && esc.swallow == [true, true, true, true], "\(esc.actions)")
        // toggle
        var tg = TriggerConfig(); tg.primary = DictationBinding(trigger: .key(keyCode: 105, modifiers: 0), mode: .toggle)
        let tgl = feed(tg, [.keyDown(keyCode: 105, flags: 0, isRepeat: false, t: 0), .keyUp(keyCode: 105, flags: 0, t: 3),
                            .keyDown(keyCode: 105, flags: 0, isRepeat: false, t: 5), .keyUp(keyCode: 105, flags: 0, t: 5.1)])
        report("Auslöser toggle: Druck an, Druck aus", tgl.actions == [.start(binding: 0), .stop(send: false)], "\(tgl.actions)")
        // Abgleich nach Tap-Aussetzer: verpasstes Loslassen wird nachgeholt (Push-to-talk stoppt)
        var rec = TriggerEngine(config: mouse)
        _ = rec.handle(.mouseDown(button: 3, flags: 0, t: 0))
        let missed = rec.reconcile(isPressed: { _ in false }, flags: 0, t: 1.0)
        report("Tap-Aussetzer: verpasstes Loslassen wird nachgeholt", missed == [.stop(send: false)] && !rec.isRecording
               && rec.swallowedButtons.isEmpty, "\(missed)")
        // Zweiter Auslöser: freihändig (auto eingerastet) gestartet, stoppt auch der andere; danach startet nichts nach
        var two = TriggerConfig(); two.secondary = DictationBinding(trigger: .mouse(button: 3, modifiers: 0), mode: .auto)
        let tw = feed(two, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1),
                            .flags(keyCode: 61, flags: ropt, t: 1), .flags(keyCode: 61, flags: 0, t: 1.5)])
        report("Zwei Auslöser: Maustaste 3 (auto) starten, rechte Option stoppt", tw.actions == [.start(binding: 1), .stop(send: false)]
               && !tw.engine.isRecording, "\(tw.actions)")
        // Halten-Aufnahme bleibt beim eigenen Auslöser: der andere stört sie nicht
        let th = feed(two, [.flags(keyCode: 61, flags: ropt, t: 0), .mouseDown(button: 3, flags: 0, t: 0.8),
                            .mouseUp(button: 3, flags: 0, t: 0.9), .flags(keyCode: 61, flags: 0, t: 2)])
        report("Zwei Auslöser: Halten wird vom anderen nicht gestört", th.actions == [.start(binding: 0), .stop(send: false)], "\(th.actions)")
        // toggle: mit Maustaste 3 starten, mit Taste F13 stoppen (und umgekehrt); Loslassen startet nichts neu
        var cross = TriggerConfig()
        cross.primary = DictationBinding(trigger: .mouse(button: 3, modifiers: 0), mode: .toggle)
        cross.secondary = DictationBinding(trigger: .key(keyCode: 105, modifiers: 0), mode: .toggle)
        let x1 = feed(cross, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1),
                              .keyDown(keyCode: 105, flags: 0, isRepeat: false, t: 3), .keyUp(keyCode: 105, flags: 0, t: 3.1),
                              .keyDown(keyCode: 105, flags: 0, isRepeat: false, t: 5), .keyUp(keyCode: 105, flags: 0, t: 5.1),
                              .mouseDown(button: 3, flags: shift, t: 8), .mouseUp(button: 3, flags: shift, t: 8.1)])
        report("Toggle: Start Maustaste 3, Stopp F13 – und umgekehrt (Shift sendet)",
               x1.actions == [.start(binding: 0), .stop(send: false), .start(binding: 1), .stop(send: true)]
               && x1.swallow.allSatisfy { $0 } && !x1.engine.isRecording && x1.engine.swallowedButtons.isEmpty && x1.engine.swallowedKeys.isEmpty,
               "\(x1.actions) \(x1.swallow)")
        // toggle mit rechter Option als zweitem Auslöser (Modifier, nie verschluckt)
        var crossMod = cross; crossMod.secondary = DictationBinding(trigger: .rightOption, mode: .toggle)
        let x2 = feed(crossMod, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1),
                                 .flags(keyCode: 61, flags: ropt, t: 2), .flags(keyCode: 61, flags: 0, t: 2.1)])
        report("Toggle: Start Maustaste 3, Stopp rechte Option", x2.actions == [.start(binding: 0), .stop(send: false)]
               && x2.swallow == [true, true, false, false] && !x2.engine.isRecording, "\(x2.actions) \(x2.swallow)")

        t3(report: report, feed: feed)

        // Kollisionen
        let c = TriggerConfig()
        let checks: [(Trigger, TriggerConfig.Role, Bool)] = [
            (.modifierOnly(keyCode: 54), .primary, false),                                   // Talk-to-Mac
            (.key(keyCode: 49, modifiers: TriggerConfig.ctrlOpt), .primary, false),          // Talk-to-Mac
            (.key(keyCode: 9, modifiers: TriggerConfig.ctrlOpt), .secondary, false),         // ⌃⌥V
            (.mouse(button: 0, modifiers: 0), .primary, false), (.mouse(button: 1, modifiers: 0), .send, false),
            (.key(keyCode: 36, modifiers: 0), .send, false),                                 // Enter sendet schon
            (.modifierOnly(keyCode: 61), .secondary, false),                                 // schon Diktieren
            (.mouse(button: 3, modifiers: 0), .secondary, true), (.key(keyCode: 10, modifiers: 0), .primary, true),
            (.mouse(button: 4, modifiers: 0), .send, true), (.modifierOnly(keyCode: 62), .primary, true),
        ]
        let bad = checks.filter { (c.collision($0.0, for: $0.1) == nil) != $0.2 }
        report("Kollisionen: Talk-to-Mac, ⌃⌥V, Links/Rechtsklick, Doppelbelegung abgelehnt", bad.isEmpty,
               bad.map { "\($0.0.title)" }.joined(separator: ", "))
        // Speichern/Laden + Migration
        let d = UserDefaults(suiteName: "superwispr.selftest.\(UUID().uuidString)")!
        d.set("rightCommand", forKey: "hotkey")
        let migrated = TriggerConfig.load(d)
        withSend.save(d)
        report("Auslöser: Speichern/Laden, alte rechte Command → rechte Option", migrated.primary.trigger == .rightOption
               && TriggerConfig.load(d) == withSend, migrated.primary.trigger.title)
    }

    /// „Direkt an T3“ mit Lucas echter Belegung: Maustaste 3 (an/aus) + rechte Option (an/aus) + ⌘ + Maustaste 3 (T3).
    static func t3(report: (String, Bool, String) -> Void,
                   feed: (TriggerConfig, [E]) -> (actions: [TriggerEngine.Action], swallow: [Bool], engine: TriggerEngine)) {
        let cmd: UInt64 = CGEventFlags.maskCommand.rawValue | 0x08   // linke ⌘ (Gerätebit wie echte Ereignisse)
        var luca = TriggerConfig()
        luca.primary = DictationBinding(trigger: .mouse(button: 3, modifiers: 0), mode: .toggle)
        luca.secondary = DictationBinding(trigger: .rightOption, mode: .toggle)
        let start: [E] = [.mouseDown(button: 3, flags: cmd, t: 0), .mouseUp(button: 3, flags: cmd, t: 0.1)]
        func key(_ k: Int, _ f: UInt64 = 0, _ t: Double) -> [E] {
            [.keyDown(keyCode: k, flags: f, isRepeat: false, t: t), .keyUp(keyCode: k, flags: f, t: t + 0.05)]
        }
        let m3: [E] = [.mouseDown(button: 3, flags: 0, t: 5), .mouseUp(button: 3, flags: 0, t: 5.1)]

        let a = feed(luca, start)
        report("T3: ⌘ + Maustaste 3 startet T3 (verschluckt)", a.actions == [.startT3] && a.swallow == [true, true]
               && a.engine.isT3Recording, "\(a.actions)")
        let b = feed(luca, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1)])
        report("T3: Maustaste 3 ohne ⌘ startet normales Diktat (kein T3)", b.actions == [.start(binding: 0)]
               && b.engine.isRecording && !b.engine.isT3Recording, "\(b.actions)")
        let c = feed(luca, start + key(48, 0, 1) + key(1, 0, 2) + key(1, CGEventFlags.maskShift.rawValue, 3) + m3 + key(48, 0, 7) + key(1, 0, 8))
        report("T3: Tab = nächster Chat, S = Bild (verschluckt); Maustaste 3 stoppt + sendet; danach Tab/S normal",
               c.actions == [.startT3, .t3CycleThread, .t3ToggleScreenshot, .t3ToggleScreenshot, .stop(send: true)]
               && c.swallow == [true, true, true, true, true, true, true, true, true, true, false, false, false, false]
               && !c.engine.isRecording, "\(c.actions) \(c.swallow)")
        let d = feed(luca, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1)] + key(48, 0, 1) + key(1, 0, 2) + m3)
        report("Normales Diktat: Tab und S werden nie abgefangen", d.actions == [.start(binding: 0), .stop(send: false)]
               && d.swallow == [true, true, false, false, false, false, true, true], "\(d.actions) \(d.swallow)")
        let e = feed(luca, start + key(53, 0, 1))
        report("T3: Esc bricht ab (verschluckt, sendet nie)", e.actions == [.startT3, .cancel] && e.swallow == [true, true, true, true]
               && !e.engine.isRecording, "\(e.actions)")
        var noEnter = luca; noEnter.enterSends = false
        let f = feed(noEnter, start + key(36, 0, 2))
        report("T3: Enter (Maustaste 4) stoppt + sendet, auch wenn Enter-Senden sonst aus ist", f.actions == [.startT3, .stop(send: true)]
               && f.swallow == [true, true, true, true], "\(f.actions)")
        let g = feed(luca, start + [.mouseDown(button: 3, flags: cmd, t: 3), .mouseUp(button: 3, flags: cmd, t: 3.1)])
        let h = feed(luca, start + [.flags(keyCode: 61, flags: ropt, t: 2), .flags(keyCode: 61, flags: 0, t: 2.1)])
        report("T3: ⌘ + Maustaste 3 erneut oder rechte Option stoppt + sendet", g.actions == [.startT3, .stop(send: true)]
               && h.actions == [.startT3, .stop(send: true)] && !g.engine.isRecording && !h.engine.isRecording, "\(g.actions) \(h.actions)")
        let i = feed(luca, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1),
                            .mouseDown(button: 3, flags: cmd, t: 2), .mouseUp(button: 3, flags: cmd, t: 2.1)] + m3)
        report("Normales Diktat: ⌘ + Maustaste 3 geht unverändert durch", i.actions == [.start(binding: 0), .stop(send: false)]
               && i.swallow == [true, true, false, false, true, true], "\(i.actions) \(i.swallow)")
        let j = feed(luca, start + key(1, cmd, 1) + key(48, cmd, 2) + m3)
        report("T3: ⌘S und ⌘Tab bleiben bei der App", j.actions == [.startT3, .stop(send: true)]
               && j.swallow == [true, true, false, false, false, false, true, true], "\(j.swallow)")
        // App-Shot Pro: Leertaste / B / D nur in der T3-Aufnahme und nie mit ⌘, ⌃ oder ⌥
        let pro = feed(luca, start + key(49, 0, 1) + key(11, 0, 2) + key(2, 0, 3))
        report("T3: Leertaste = nächstes Bild, B = Blur-Modus, D = durchklicken (verschluckt)",
               pro.actions == [.startT3, .t3CaptureFrame, .t3ToggleBlur, .t3ToggleDrawPause]
               && pro.swallow.allSatisfy { $0 } && pro.engine.isT3Recording && pro.engine.swallowedKeys.isEmpty, "\(pro.actions)")
        let proKeys = key(49, 0, 1) + key(11, 0, 2) + key(2, 0, 3)
        let normal = feed(luca, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1)] + proKeys)
        let idle = feed(luca, proKeys)
        report("Normales Diktat und Ruhe: Leertaste, B und D gehen unverändert durch",
               normal.actions == [.start(binding: 0)] && normal.swallow.dropFirst(2).allSatisfy { !$0 }
               && idle.actions.isEmpty && idle.swallow.allSatisfy { !$0 }, "\(normal.actions) \(idle.actions)")
        // Videos sind ein eigenes Feature: im App-Shot bleibt V bei der App, die Video-Taste wirkt nur aus der Ruhe
        let vShot = feed(luca, start + key(9, 0, 1))
        report("App-Shot: V geht unverändert durch", vShot.actions == [.startT3] && vShot.swallow.dropFirst(2).allSatisfy { !$0 }, "\(vShot.actions)")
        var withVideo = luca
        withVideo.video = .key(keyCode: 9, modifiers: TriggerConfig.ctrlOpt | CGEventFlags.maskCommand.rawValue)
        let vMods = TriggerConfig.ctrlOpt | CGEventFlags.maskCommand.rawValue
        let vIdle = feed(withVideo, key(9, vMods, 0) + key(9, vMods, 1))
        let vDict = feed(withVideo, [.mouseDown(button: 3, flags: 0, t: 0), .mouseUp(button: 3, flags: 0, t: 0.1)] + key(9, vMods, 1))
        let vOther = feed(withVideo, key(9, 0, 0))
        report("Video-Taste: jeder Druck schaltet um (verschluckt), Diktat läuft ungestört, andere Modifier gehen durch",
               vIdle.actions == [.toggleVideo, .toggleVideo] && vIdle.swallow.allSatisfy { $0 } && !vIdle.engine.isRecording
               && vDict.actions == [.start(binding: 0)] && vDict.swallow.dropFirst(2).allSatisfy { !$0 }
               && vOther.actions.isEmpty && vOther.swallow.allSatisfy { !$0 }, "\(vIdle.actions) \(vDict.actions) \(vOther.actions)")
        let vSaved = (try? JSONEncoder().encode(withVideo)).flatMap { try? JSONDecoder().decode(TriggerConfig.self, from: $0) }
        report("Video-Taste: gespeichert, kollisionsgeprüft, nie ein Modifier allein", vSaved == withVideo
               && withVideo.collision(withVideo.video!, for: .secondary) != nil && luca.collision(luca.primary.trigger, for: .video) != nil
               && luca.collision(.rightOption, for: .video) != nil && TriggerConfig().video == nil, "\(String(describing: vSaved?.video))")
        var modLeaks: [String] = []
        for (name, mod) in [("⌘", cmd), ("⌃", CGEventFlags.maskControl.rawValue), ("⌥", CGEventFlags.maskAlternate.rawValue | 0x20)] {
            let r = feed(luca, start + key(49, mod, 1) + key(11, mod, 2) + key(2, mod, 3))
            if r.actions != [.startT3] || r.swallow.dropFirst(2).contains(true) { modLeaks.append("\(name) \(r.actions)") }
        }
        let repeated = feed(luca, start + [.keyDown(keyCode: 49, flags: 0, isRepeat: false, t: 1),
                                           .keyDown(keyCode: 49, flags: 0, isRepeat: true, t: 1.5), .keyUp(keyCode: 49, flags: 0, t: 1.6),
                                           .keyDown(keyCode: 11, flags: 0, isRepeat: true, t: 2)])
        report("T3: Leertaste/B/D mit ⌘, ⌃ oder ⌥ bleiben bei der App; gehaltene Taste knipst nur einmal",
               modLeaks.isEmpty && repeated.actions == [.startT3, .t3CaptureFrame]
               && repeated.swallow == [true, true, true, true, true, false], "\(modLeaks) \(repeated.actions) \(repeated.swallow)")
        let lopt: UInt64 = 0x20 | CGEventFlags.maskAlternate.rawValue
        let leftHeld: [E] = [.flags(keyCode: 58, flags: lopt, t: 1), .flags(keyCode: 58, flags: 0, t: 2.5)]
        let blurHold = feed(luca, start + leftHeld)
        let thenStop = feed(luca, start + leftHeld + [.flags(keyCode: 61, flags: ropt, t: 3)])
        report("T3: linke Option (Blur) stoppt nicht, auch wenn die rechte Option diktiert; die rechte stoppt",
               blurHold.actions == [.startT3] && blurHold.engine.isT3Recording && blurHold.swallow == [true, true, false, false]
               && thenStop.actions == [.startT3, .stop(send: true)], "\(blurHold.actions) \(thenStop.actions)")
        let del = feed(luca, start + key(51, 0, 1) + key(51, cmd, 2))
        var free = TriggerEngine(config: luca)
        for e in start { _ = free.handle(e) }
        free.t3FreeMode = true
        let typed = (key(49, 0, 1) + key(11, 0, 2) + key(1, 0, 3) + key(48, 0, 4) + key(51, 0, 5) + key(6, cmd, 6)).map { free.handle($0) }
        let done = free.handle(.keyDown(keyCode: 36, flags: 0, isRepeat: false, t: 7))
        report("App-Shot: ⌫ nimmt zurück; im freien Modus gehören Leertaste, Buchstaben, Tab, ⌫ und ⌘Z der App, Enter beendet weiter",
               del.actions == [.startT3, .t3Delete] && typed.allSatisfy { !$0.swallow && $0.actions.isEmpty }
               && done.swallow && done.actions == [.stop(send: true)], "\(del.actions) \(done.actions)")
        // 1× kurz ⌘ tippen = Foto & Scrollen (auch entspannt bis 0,65 s); Start-⌘-Release, ⌘+Maustaste 3, ⌘+Taste und langes ⌘ (> 0,65 s) lösen nie aus
        let cmdTap = feed(luca, start + [.flags(keyCode: 55, flags: 0, t: 0.2),   // initiales ⌘ vom Start loslassen
                                         .flags(keyCode: 55, flags: cmd, t: 1.0), .flags(keyCode: 55, flags: 0, t: 1.15),   // Tap 1: Bild 1 sichern -> App bedienen
                                         .flags(keyCode: 55, flags: cmd, t: 2.0), .flags(keyCode: 55, flags: 0, t: 2.55),   // Tap 2 (0,55 s): Bild 2 -> wieder zeichnen
                                         .flags(keyCode: 55, flags: cmd, t: 4.0), .flags(keyCode: 55, flags: 0, t: 4.9)])   // 0,90 s gehalten -> kein Tap
        let cmdWithMouse = feed(luca, start + [.flags(keyCode: 55, flags: cmd, t: 1.0),
                                               .mouseDown(button: 3, flags: cmd, t: 1.1), .mouseUp(button: 3, flags: cmd, t: 1.15),
                                               .flags(keyCode: 55, flags: 0, t: 1.2)])
        let cmdWithKey = feed(luca, start + [.flags(keyCode: 55, flags: cmd, t: 1.0),
                                             .keyDown(keyCode: 8, flags: cmd, isRepeat: false, t: 1.08),
                                             .keyUp(keyCode: 8, flags: cmd, t: 1.12),
                                             .flags(keyCode: 55, flags: 0, t: 1.2)])
        report("T3: kurzer ⌘-Solo-Tipp (≤ 0,65 s) = Foto & Scrollen; Start-Release, ⌘C, langes ⌘ und ⌘+Maustaste 3 lösen nicht aus",
               cmdTap.actions == [.startT3, .t3CommandTap, .t3CommandTap]
               && cmdWithMouse.actions == [.startT3, .stop(send: true)]
               && cmdWithKey.actions == [.startT3]
               && AppShotDrawOverlay.hitCatcherColor.alphaComponent > 0,
               "\(cmdTap.actions) | \(cmdWithMouse.actions) | \(cmdWithKey.actions)")
        var off = luca; off.t3Quick = nil
        let k = feed(off, start)
        report("T3 aus: ⌘ + Maustaste 3 tut nichts und geht durch", k.actions.isEmpty && k.swallow == [false, false], "\(k.actions)")
        var ptt = luca; ptt.t3Quick?.mode = .auto
        let l = feed(ptt, [.mouseDown(button: 3, flags: cmd, t: 0), .mouseUp(button: 3, flags: 0, t: 1.2)])
        report("T3 automatisch: ⌘ + Maustaste 3 halten = Push-to-talk, Loslassen sendet", l.actions == [.startT3, .stop(send: true)]
               && !l.engine.isRecording, "\(l.actions)")
    }
}
