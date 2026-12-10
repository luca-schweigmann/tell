import Foundation

/// Akku/Standby: Vorpuffer-Regel (Akku, Stromsparmodus, Warm-Fenster), Stopp-Zeitpunkte der Pillen-Animationen und
/// die ruhende Pille nach `orderOut`. Rein, ohne Mikrofon, ohne Audio-Ausgang, ohne Fenster.
@MainActor
enum IdlePowerSelfTest {
    static func run(report: (String, Bool, String) -> Void) {
        // 1) PreRollPolicy: nur am Netzteil, ohne Bluetooth, ohne Stromsparmodus, innerhalb des Fensters warm
        do {
            let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
            let open = now.addingTimeInterval(30), closed = now.addingTimeInterval(-1)
            func stay(_ m: AudioCapture.PreRoll, bt: Bool = false, bat: Bool = false, lpm: Bool = false, dark: Bool = false,
                      until: Date) -> Bool {
                PreRollPolicy.shouldStayWarm(mode: m, isBluetooth: bt, onBattery: bat, lowPowerMode: lpm, displayInactive: dark,
                                             now: now, warmUntil: until)
            }
            let cases: [(String, Bool, Bool)] = [
                ("warm Netzteil im Fenster", stay(.warm, until: open), true),
                ("warm Netzteil abgelaufen", stay(.warm, until: closed), false),
                ("warm Akku im Fenster", stay(.warm, bat: true, until: open), false),
                ("warm Stromsparmodus", stay(.warm, lpm: true, until: open), false),
                ("warm Bluetooth", stay(.warm, bt: true, until: open), false),
                ("immer Netzteil", stay(.always, until: closed), true),
                ("immer Akku", stay(.always, bat: true, until: closed), true),
                ("immer Stromsparmodus", stay(.always, lpm: true, until: open), false),
                ("immer Bluetooth", stay(.always, bt: true, until: open), false),
                ("aus", stay(.off, until: open), false),
                ("warm Bildschirm aus im Fenster", stay(.warm, dark: true, until: open), false),
                ("immer Bildschirm aus", stay(.always, dark: true, until: closed), false),
                ("immer Bildschirm aus im Fenster", stay(.always, dark: true, until: open), false),
            ]
            let bad = cases.filter { $0.1 != $0.2 }.map(\.0)
            let eff = PreRollPolicy.effectiveMode(.warm, onBattery: true, lowPowerMode: false) == .off
                && PreRollPolicy.effectiveMode(.warm, onBattery: false, lowPowerMode: false) == .warm
                && PreRollPolicy.effectiveMode(.always, onBattery: true, lowPowerMode: false) == .always
                && PreRollPolicy.effectiveMode(.always, onBattery: false, lowPowerMode: true) == .off
                && PreRollPolicy.effectiveMode(.always, onBattery: false, lowPowerMode: false, displayInactive: true) == .off
                && PreRollPolicy.effectiveMode(.warm, onBattery: false, lowPowerMode: false, displayInactive: true) == .off
            let windows = PreRollPolicy.warmWindow(mode: .warm, onBattery: false, lowPowerMode: false) == 60
                && PreRollPolicy.warmWindow(mode: .warm, onBattery: true, lowPowerMode: false) == 0
                && PreRollPolicy.warmWindow(mode: .warm, onBattery: false, lowPowerMode: true) == 0
                && AudioCapture.PreRoll.warm.title == "1 min am Netzteil"
            // echte Abfragen laufen ohne Absturz (Wert hängt vom Gerät ab)
            let battery = PreRollPolicy.onBattery(), lpm = PreRollPolicy.lowPowerMode()
            // jeder Leerlauf-Grund zählt für sich: `didWake` bei noch schlafendem Bildschirm bleibt inaktiv
            var idle = PreRollPolicy.IdleState()
            let fresh = !idle.any
            idle.set(.screen, true); idle.set(.system, true)
            idle.set(.system, false)
            let stillDark = idle.any && idle.screenAsleep
            idle.set(.screen, false); idle.set(.session, true)
            let locked = idle.any && idle.sessionInactive
            idle.set(.session, false)
            let idleOK = fresh && stillDark && locked && !idle.any
            report("Vorpuffer-Regel: Akku/Stromsparmodus = aus, Netzteil 60 s, Bluetooth nie, Fenster abgelaufen = kein Neuaufbau, "
                   + "Bildschirm aus/gesperrt = aus (auch immer)",
                   bad.isEmpty && eff && windows && idleOK,
                   bad.isEmpty ? "\(cases.count) Fälle, jetzt Akku \(battery), Stromsparmodus \(lpm)" : "falsch: \(bad.joined(separator: ", "))")
        }

        // 2) Animationen halten an: Treffer nach 1,2 s, Glanzkante nach 0,7 s (danach kein 60-fps-Neuzeichnen)
        do {
            let d = TellHitCanvas.duration
            let settled = TellHitCanvas.residualMotion(at: d) < 0.005
            let stillMoving = TellHitCanvas.residualMotion(at: 0.6) > 0.05
            let ok = settled && stillMoving && d >= TellHitCanvas.impact + 0.42 && d <= 1.5
                && TellMarkCanvas.sheenDuration == 0.7 && TellHitCanvas.settleMargin > 0 && TellHitCanvas.settleMargin <= 0.1
            report("Pillen-Animationen: Treffer stoppt nach \(d) s, Glanzkante nach \(TellMarkCanvas.sheenDuration) s (Rest-Bewegung < 0,5 %)",
                   ok, String(format: "Rest bei %.2f s: %.4f, bei 0,6 s: %.3f", d,
                              TellHitCanvas.residualMotion(at: d), TellHitCanvas.residualMotion(at: 0.6)))
        }

        // 3) Abgeräumte Pille zeichnet die ruhende Vorschau, nie den letzten Treffer
        do {
            let p = HUDModel.displayedPhase
            let ok = p(.hidden, .done(ms: 5), true) == .preview
                && p(.hidden, .done(ms: 5), false) == .done(ms: 5)          // Ausblende-Übergang zeigt noch den Treffer
                && p(.clipboard, .done(ms: 5), true) == .clipboard
                && p(.hidden, .sentT3(target: "x", withScreenshot: false), true) == .preview
            let model = HUDModel()
            model.phase = .done(ms: 1); model.phase = .hidden; model.orderedOut = true
            let live = HUDModel.displayedPhase(phase: model.phase, lastVisible: model.lastVisible, orderedOut: model.orderedOut)
            report("Pille nach orderOut: ruhende Vorschau statt laufender Treffer-Animation", ok && live == .preview, "gezeigt \(live)")
        }
    }
}
