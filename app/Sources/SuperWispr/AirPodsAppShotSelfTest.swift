import AppKit
import CoreGraphics
import Foundation

/// Live-Funde vom 29.11. (AirPods beim Serienschauen, App-Shot-Taste, Bildschirmaufnahme-Onboarding, CoreML-Erststart).
/// Rein: eingespeiste Gerätelisten und Konfigurationen, kein echtes Mikrofon, kein Fenster.
@MainActor
enum AirPodsAppShotSelfTest {
    static func run(report: (String, Bool, String) -> Void) async {
        await composerDelivery(report: report)
        airPods(report: report)
        appShotFollows(report: report)
        screenCapture(report: report)
        firstPrepare(report: report)
    }

    // MARK: App-Shot in den Composer: Fokus sicherstellen, Bild und Text in zwei Schritten, nie lügen

    static func composerDelivery(report: (String, Bool, String) -> Void) async {
        final class Fake {
            var log: [String] = []
            var frontmost = true
            var focused: Int?
            var target: Int?
            var count = 0
            var clipboard = "appShot"
            init(focused: Int?, target: Int?) { self.focused = focused; self.target = target }
            var pastes: Int { log.filter { $0 == "⌘V" }.count }

            func copyExternally() {
                count += 1
                clipboard = "fremde Kopie"
            }
        }
        func run(_ id: String, focused: Bool, findable: Bool, image: Bool,
                 focusAfterAction: Int = 1, onSleep: @escaping (Double, Fake) -> Void = { _, _ in },
                 onWrite: @escaping (CodingAgentDelivery.Clip, Fake) -> Void = { _, _ in }) async -> (CodingAgentDelivery.Outcome, Fake) {
            let f = Fake(focused: focused ? 1 : nil, target: findable ? 1 : nil)
            let fx = CodingAgentDelivery.Effects(
                isFrontmost: { f.frontmost },
                activate: { f.log.append("aktivieren") },
                paste: { f.log.append("⌘V") },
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
                })
            return (await CodingAgentDelivery.deliver(to: id, hasImage: image, clipboardCount: 0, effects: fx), f)
        }
        let t3 = "com.t3tools.t3code"
        // (a) Fokus nicht im Composer → erst fokussieren → Bild, dann Text, dann volle Zwischenablage
        let (a, fa) = await run(t3, focused: false, findable: true, image: true)
        let twoStep = ["fokussieren", "warte 0.06", "schreibe image", "⌘V", "warte 0.18", "schreibe text", "⌘V", "warte 0.10", "schreibe appShot"]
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
        report("App-Shot-Composer: fokussiert erst, dann Bild und Text in 2 Schritten; ohne Composer 0× ⌘V und ehrlich Zwischenablage; nur Text 1× ⌘V; Terminal nie ⌘V",
               ok, "\(a) \(fa.log) | \(b) \(fb.log) | \(c) \(fc.log) | \(d) \(fd.log)")

        let (appSwitch, appSwitchFake) = await run(t3, focused: true, findable: false, image: true, onSleep: { seconds, fake in
            if seconds == CodingAgentDelivery.imageSettle { fake.frontmost = false }
        })
        let (firstPasteBlocked, firstPasteFake) = await run(t3, focused: true, findable: false, image: true, onWrite: { clip, fake in
            if clip == .image { fake.frontmost = false }
        })
        let (focusSwitch, focusSwitchFake) = await run(t3, focused: true, findable: false, image: true, onSleep: { seconds, fake in
            if seconds == CodingAgentDelivery.imageSettle { fake.focused = 2 }
        })
        let (textPasteBlocked, textPasteFake) = await run(t3, focused: true, findable: false, image: true, onWrite: { clip, fake in
            if clip == .text { fake.frontmost = false }
        })
        report("App-Shot-Regression: App-Wechsel vor Bild oder nach Bild und Fokuswechsel nach Bild stoppen den nächsten Paste",
               firstPasteBlocked == .clipboardOnly("T3 Code") && firstPasteFake.pastes == 0 && firstPasteFake.clipboard == "appShot"
               && appSwitch == .imageOnly("T3 Code") && appSwitchFake.pastes == 1 && !appSwitchFake.log.contains("schreibe text")
               && focusSwitch == .imageOnly("T3 Code") && focusSwitchFake.pastes == 1 && !focusSwitchFake.log.contains("schreibe text")
               && textPasteBlocked == .imageOnly("T3 Code") && textPasteFake.pastes == 1 && textPasteFake.clipboard == "appShot",
               "vor Bild \(firstPasteBlocked)/\(firstPasteFake.pastes), App \(appSwitch)/\(appSwitchFake.pastes), Fokus \(focusSwitch)/\(focusSwitchFake.pastes), vor Text \(textPasteBlocked)/\(textPasteFake.pastes)")

        let (wrongFocus, wrongFocusFake) = await run(t3, focused: false, findable: true, image: true, focusAfterAction: 2)
        let unsafeFieldsRejected = ["AXTextField", "AXTextArea", "AXComboBox"].allSatisfy { role in
            !ComposerAX.isComposer(role: role, subrole: nil, editable: false, valueSettable: false, selectedTextSettable: false)
            && !ComposerAX.isComposer(role: role, subrole: "AXSecureTextField", editable: true, valueSettable: true, selectedTextSettable: true)
        } && !ComposerAX.isComposer(role: "AXSecureTextField", subrole: nil, editable: true, valueSettable: true, selectedTextSettable: true)
        report("App-Shot-Regression: Passwortfelder und schreibgeschützte Felder ausgeschlossen, fremder AX-Fokus nach Fokusaktion stoppt Paste",
               unsafeFieldsRejected && wrongFocus == .clipboardOnly("T3 Code") && wrongFocusFake.pastes == 0,
               "AX-Felder abgelehnt \(unsafeFieldsRejected), \(wrongFocus)/\(wrongFocusFake.pastes)")

        let (copyBeforeText, copyBeforeTextFake) = await run(t3, focused: true, findable: false, image: true, onSleep: { seconds, fake in
            if seconds == CodingAgentDelivery.imageSettle { fake.copyExternally() }
        })
        let (copyBeforeRestore, copyBeforeRestoreFake) = await run(t3, focused: true, findable: false, image: true, onSleep: { seconds, fake in
            if seconds == CodingAgentDelivery.textSettle { fake.copyExternally() }
        })
        report("App-Shot-Regression: Fremde Kopie zwischen Bild und Text oder vor Wiederherstellung bleibt erhalten",
               copyBeforeText == .imageOnly("T3 Code") && copyBeforeTextFake.pastes == 1 && copyBeforeTextFake.count == 2
               && copyBeforeTextFake.clipboard == "fremde Kopie"
               && copyBeforeRestore == .pasted("T3 Code") && copyBeforeRestoreFake.pastes == 2 && copyBeforeRestoreFake.count == 3
               && copyBeforeRestoreFake.clipboard == "fremde Kopie",
               "vor Text \(copyBeforeText)/\(copyBeforeTextFake.pastes), vor Rückschreiben \(copyBeforeRestore)/\(copyBeforeRestoreFake.pastes)")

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

    // MARK: (a) AirPods-Ton schützen

    static func airPods(report: (String, Bool, String) -> Void) {
        let airpods = AudioDevices.Device(id: 81, uid: "AirPods-UID", name: "AirPods Pro", bluetooth: true, transport: .bluetooth)
        let mac = AudioDevices.Device(id: 90, uid: "BuiltIn-UID", name: "MacBook Pro-Mikrofon", bluetooth: false, transport: .builtIn)
        let usb = AudioDevices.Device(id: 70, uid: "USB-UID", name: "RØDE PodMic USB", bluetooth: false, transport: .usb)

        // BT Systemstandard + eingebautes Mikrofon da → eingebautes
        let guarded = AudioDevices.resolve(preferredUID: "", devices: [airpods, usb, mac], systemDefault: airpods, avoidBluetooth: true)
        // nur USB da → USB
        let usbOnly = AudioDevices.resolve(preferredUID: nil, devices: [airpods, usb], systemDefault: airpods, avoidBluetooth: true)
        // ausdrücklich AirPods gewählt → bleibt AirPods
        let explicit = AudioDevices.resolve(preferredUID: airpods.uid, devices: [airpods, mac], systemDefault: airpods, avoidBluetooth: true)
        // nur Bluetooth da → sauberer Rückfall auf AirPods (kein Fehler, kein „Ersatz“)
        let onlyBT = AudioDevices.resolve(preferredUID: "", devices: [airpods], systemDefault: airpods, avoidBluetooth: true)
        // Schalter aus → Systemstandard wie bisher
        let off = AudioDevices.resolve(preferredUID: "", devices: [airpods, mac], systemDefault: airpods, avoidBluetooth: false)
        // Systemstandard ist gar nicht Bluetooth → nichts ändern
        let wired = AudioDevices.resolve(preferredUID: "", devices: [airpods, usb, mac], systemDefault: usb, avoidBluetooth: true)

        let ok = guarded.device == mac && !guarded.fellBack && guarded.avoidedBluetooth == airpods && guarded.overrideID == 90
            && usbOnly.device == usb && usbOnly.avoidedBluetooth == airpods
            && explicit.device == airpods && explicit.avoidedBluetooth == nil && !explicit.fellBack
            && onlyBT.device == airpods && onlyBT.avoidedBluetooth == nil && !onlyBT.fellBack
            && off.device == airpods && off.avoidedBluetooth == nil
            && wired.device == usb && wired.avoidedBluetooth == nil
        report("AirPods-Schutz: BT-Standard + internes Mikro → intern, nur USB → USB, explizit AirPods bleibt, nur BT → BT, aus → Standard",
               ok, "geschützt → \(guarded.device?.name ?? "-"), USB → \(usbOnly.device?.name ?? "-"), explizit → \(explicit.device?.name ?? "-"), nur BT → \(onlyBT.device?.name ?? "-")")

        // Einstellung: Standard an, alter Stand ohne Schlüssel ebenfalls an; Status zeigt das echte Mikrofon
        let suite = "tell.selftest.airpods.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = Settings(defaults: d)
        let defaultOn = s.avoidBluetoothMic
        s.avoidBluetoothMic = false
        let persisted = d.object(forKey: AudioDevices.avoidBluetoothKey) as? Bool == false
        let state = AppState()
        state.inputInUse = mac.name
        state.inputAvoidedBluetooth = airpods.name
        state.sttReady = true
        state.hotkeyActive = true
        state.accessibility = true
        let line = state.menuStatusLine, mic = state.micText
        report("AirPods-Schutz: Schalter Standard an und gespeichert, Menüleiste nennt das benutzte Mikrofon",
               defaultOn && persisted && line == "Bereit · \(mac.name)" && mic == "\(mac.name) statt \(airpods.name)"
                   && !mic.contains("–") && !line.contains("–"),
               "\(line) | \(mic)")
    }

    // MARK: (b) App-Shot wandert mit der Diktiertaste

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

    // MARK: Bildschirmaufnahme: Hinweis mit 1 Klick, eine ruhige Einstellungszeile, Live-Status

    static func screenCapture(report: (String, Bool, String) -> Void) {
        let url = ScreenCaptureAccess.settingsURL
        let urlOK = url.absoluteString == "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        let clip = Settings.screenCaptureMissingHint(clipboard: true), comp = Settings.screenCaptureMissingHint(clipboard: false)
        let texts = [clip.label, clip.action, comp.label, comp.action, AppState.firstPrepareText]
        let calm = texts.allSatisfy { !$0.contains("–") && !$0.contains("—") && !$0.contains(" · ") }
        report("Bildschirmaufnahme fehlt: Pille sagt es ruhig mit 1-Klick-Aktion in Privacy_ScreenCapture, 0 Gedankenstriche",
               urlOK && calm && clip.action == "Bildschirm freigeben" && clip.label == "Kopiert ohne Bild", "\(clip) / \(comp)")

        // Freigabe-Wege: Bedienungshilfen über `AXIsProcessTrustedWithOptions` mit Prompt (trägt Tell.app ein) plus
        // Privacy_Accessibility, überall derselbe Weg; Einstellungen › App-Shots nur noch eine Zeile mit „Erlauben“
        let read = { (name: String) in
            SelfTestRepoRoot.sources.flatMap { try? String(contentsOf: $0.appendingPathComponent(name), encoding: .utf8) } ?? ""
        }
        let access = read("ScreenCaptureAccess.swift"), perms = read("Permissions.swift")
        let axURL = ScreenCaptureAccess.accessibilityURL.absoluteString
            == "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        let axPath = access.contains("kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true")
            && access.contains("NSWorkspace.shared.open(accessibilityURL)")
            && perms.contains("ScreenCaptureAccess.requestAccessibilityAndOpenSettings()")
            && !perms.contains("AXIsProcessTrustedWithOptions") && !perms.contains("\"AXTrustedCheckOptionPrompt\"")
        let row = access.contains("TellRow(title: \"Bildschirmaufnahme fehlt\", subtitle: \"Für Bildschirmfotos bei App-Shots.\"")
            && access.contains("Button(\"Erlauben\") { ScreenCaptureAccess.requestAndOpenSettings() }")
            && access.contains("Button(\"Neu öffnen\")")
        report("Freigabe-Wege: Bedienungshilfen mit Prompt + Privacy_Accessibility an einer Stelle, App-Shots-Einstellung eine Zeile „Bildschirmaufnahme fehlt“ + Erlauben",
               urlOK && axURL && axPath && row && !access.isEmpty, "ax-url \(axURL), ax-weg \(axPath), zeile \(row)")

        // Live-Status: fehlt → erlaubt heißt „einmal neu öffnen“; von Anfang an erlaubt nicht
        var granted = false
        let poller = PermissionPoller(check: { granted })
        let before = poller.granted
        poller.refresh()
        let stillMissing = !poller.granted && !poller.grantedAfterOpen
        granted = true
        poller.refresh()
        let reopen = poller.granted && poller.grantedAfterOpen
        let already = PermissionPoller(check: { true })
        already.refresh()
        report("Freigabe-Status: pollt, hakt ab und bittet nach dem Erlauben einmal um Neustart (nie, wenn es schon da war)",
               !before && stillMissing && reopen && !already.grantedAfterOpen
                   && PermissionPoller.needsReopen(before: false, after: true) && !PermissionPoller.needsReopen(before: true, after: true),
               "vorher \(before), danach \(poller.granted), Neustart \(poller.grantedAfterOpen)")
    }

    // MARK: CoreML-Erststart (M1 Pro ca. 38 s)

    static func firstPrepare(report: (String, Bool, String) -> Void) {
        let now = LocalSTT.currentPrepareStamp
        let decide = LocalSTT.needsFirstPrepare(stored: nil, current: now)
            && LocalSTT.needsFirstPrepare(stored: "parakeet|Version 15.0", current: now)
            && !LocalSTT.needsFirstPrepare(stored: now, current: now)
        let state = AppState()
        state.hotkeyActive = true
        state.accessibility = true
        state.sttLoading = true
        state.sttFirstPrepare = true
        let line = state.menuStatusLine
        state.sttFirstPrepare = false
        let normal = state.menuStatusLine
        report("Erststart: CoreML-Vorbereitung angekündigt (ca. 30 bis 40 s), ab dem 2. Start normaler Status",
               decide && line == AppState.firstPrepareText && line.contains("einmalig") && normal != line,
               "\(line) | danach \(normal)")
    }
}

private extension TriggerConfig {
    func withPrimary(_ t: Trigger) -> TriggerConfig {
        var c = self
        c.setPrimary(DictationBinding(trigger: t, mode: .auto))
        return c
    }
}
