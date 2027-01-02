import CoreGraphics
import Foundation

/// Reine Zustandsmaschine für alle Auslöser (keine Events, keine Zeitquelle, kein Tap) -> im Selftest prüfbar.
/// Bekommt rohe Ereignisse und sagt: verschlucken ja/nein + welche Aktionen. Für „hold“ nutzt sie die
/// bestehende HotkeyStateMachine (Halten, Doppeltipp-Lock, kurzer Tipp verwirft, Fremdtaste in den ersten 0,5 s).
struct TriggerEngine {
    enum Event: Equatable {
        case flags(keyCode: Int, flags: UInt64, t: TimeInterval)
        case keyDown(keyCode: Int, flags: UInt64, isRepeat: Bool, t: TimeInterval)
        case keyUp(keyCode: Int, flags: UInt64, t: TimeInterval)
        case mouseDown(button: Int, flags: UInt64, t: TimeInterval)
        case mouseDrag(button: Int)
        case mouseUp(button: Int, flags: UInt64, t: TimeInterval)
    }

    enum Action: Equatable {
        /// normales Diktat an den Cursor (Binding 0 = Diktieren, 1 = Zweitauslöser)
        case start(binding: Int)
        /// „Direkt an T3“: Sprachnachricht an einen T3-Chat
        case startT3
        /// nur während einer T3-/App-Shot-Aufnahme: Tab = nächster Chat, S = Bild an/aus, Z/Backspace = Undo, C = Leeren
        case t3CycleThread
        case t3ToggleScreenshot
        /// ⌫: letzte Markierung zurück, ohne Markierung das ganze Bild
        case t3Delete
        case t3UndoDraw
        /// ⇧⌘Z während der Aufnahme: zurückgenommene Markierung wieder her
        case t3RedoDraw
        case t3ClearDraw
        /// Leertaste = nächstes Bild, B = Verpixeln, D oder ⌘ solo tippen = frei bedienen, dann nächstes Bild
        case t3CaptureFrame
        case t3ToggleBlur
        case t3ToggleDrawPause
        case t3CommandTap
        /// Video-Taste: Aufnahme-Leiste öffnen oder die laufende Video-Aufnahme stoppen (nur aus der Ruhe)
        case toggleVideo
        case lock
        case stop(send: Bool)
        case discard
        case armCancel(until: TimeInterval)
        case cancel
    }

    struct Result: Equatable {
        var swallow = false
        var actions: [Action] = []
    }

    enum Phase: Equatable {
        case idle
        case hold(Int)                              // Hold-Maschine aktiv für Binding i
        case toggled(Int)
        case autoPressed(Int, since: TimeInterval)
        case autoLatched(Int)
        /// Aufnahme, die nicht über einen Auslöser begann (Kurztaste eines Profils)
        case external
    }

    static let autoHoldThreshold: TimeInterval = 0.35
    static let doubleTapCancelThreshold: TimeInterval = 30.0
    static let doubleTapCancelWindow: TimeInterval = 2.5
    static let escape = 53
    static let returnKeys: Set<Int> = [36, 76]
    static let tab = 48
    static let sKey = 1
    static let cKey = 8
    static let spaceKey = 49
    static let bKey = 11
    static let dKey = 2
    /// Einzeltasten der App-Shot-Aufnahme
    static let t3ProKeys: [Int: Action] = [spaceKey: .t3CaptureFrame, bKey: .t3ToggleBlur, dKey: .t3ToggleDrawPause]
    static let deleteKey = 51
    /// App-Shot im freien Modus: Buchstaben, Leertaste, Tab, ⌫ und ⌘Z gehören der App dahinter. Nur ⌘-Tipp, Enter, Esc bleiben.
    var t3FreeMode = false
    /// Z auf US-QWERTY (6) und Z auf deutschem QWERTZ (16) -> letzten Strich/Pin rückgängig
    static let undoKeys: Set<Int> = [6, 16]
    /// ⌘Z / ⇧⌘Z (US und QWERTZ). Die Zeichenfläche ist nicht aktiv, ohne Verschlucken ginge ⌘Z an die App dahinter.
    static let zKeys: Set<Int> = [6, 16]
    /// Tab/S zählen nur ohne diese Modifier (⌘Tab bleibt App-Wechsel, ⌘S bleibt Sichern)
    static let commandMods: UInt64 = CGEventFlags.maskCommand.rawValue | CGEventFlags.maskControl.rawValue
        | CGEventFlags.maskAlternate.rawValue

    /// Neue Belegung greift erst, wenn keine Aufnahme läuft (sonst wären Esc/Enter tot und Toggle bräuchte zwei Drücke).
    private(set) var config: TriggerConfig
    private(set) var pendingConfig: TriggerConfig?
    private(set) var phase: Phase = .idle
    private struct Recording {
        let startedAt: TimeInterval
        var armedCancelAt: TimeInterval?
    }
    private var recording: Recording?
    private var holdMachine = HotkeyStateMachine()
    static let commandKeyCodes: Set<Int> = [54, 55]
    static let commandTapMaxDuration: TimeInterval = 0.65
    /// Tasten/Maustasten, deren Down verschluckt wurde -> Drag/Up/Repeat ebenfalls verschlucken
    private(set) var swallowedKeys: Set<Int> = []
    private(set) var swallowedButtons: Set<Int> = []
    private var modifierDown: [Int: Bool] = [:]
    /// Kurzer Solo-Tipp auf ⌘ während eines App-Shots (erst ab einem neuen ⌘-Druck nach Start, abgebrochen bei jeder anderen Taste/Maus)
    private var t3CmdTapStart: TimeInterval? = nil

    init(config: TriggerConfig = TriggerConfig()) { self.config = config }

    /// Alle Auslöser: Diktieren (0), Zweitauslöser (1, optional), dahinter „Direkt an T3“ (optional)
    private var bindings: [DictationBinding] { config.dictation + (config.t3Quick.map { [$0] } ?? []) }
    private var t3Index: Int? { config.t3Quick == nil ? nil : config.dictation.count }

    /// Gehört der aktuelle Zustand (auch Halten-Nachlauf) dem T3-Auslöser?
    private var t3Active: Bool {
        guard let t = t3Index else { return false }
        switch phase {
        case .idle, .external: return false
        case .hold(let i), .toggled(let i), .autoLatched(let i), .autoPressed(let i, _): return i == t
        }
    }

    /// T3-Aufnahme läuft: nur dann gelten Tab, S, Enter-sendet-immer. Normales Diktat sieht davon nichts.
    var isT3Recording: Bool { isRecording && t3Active }

    var isRecording: Bool {
        switch phase {
        case .idle: return false
        case .hold:
            if case .holding = holdMachine.state { return true }
            return holdMachine.state == .locked
        case .toggled, .autoPressed, .autoLatched, .external: return true
        }
    }

    /// Eine Aufnahme übernehmen, die an der Engine vorbei begann. Ohne das ginge Esc an die App davor, und ein kurzer
    /// Tipp auf den Halten-Auslöser verwürfe die laufende Aufnahme.
    mutating func adoptRecording(t: TimeInterval) {
        holdMachine = HotkeyStateMachine()
        t3CmdTapStart = nil
        t3FreeMode = false
        phase = .external
        recording = Recording(startedAt: t)
    }

    /// Aufnahme wurde von außen beendet (Menüleisten-Klick, Eingang weg).
    mutating func forceIdle() {
        phase = .idle
        holdMachine = HotkeyStateMachine()
        t3CmdTapStart = nil
        t3FreeMode = false
        resetIfIdle()
    }

    /// Nach jedem Startversuch: Kam keine Aufnahme zustande, geht die Engine in den Leerlauf. Sonst hielte sie die
    /// Aufnahme für laufend und verschluckte S, C, B, D, Y, Z, Leertaste, Tab und ⌫ in jeder App.
    mutating func settle(started: Bool) {
        if !started { forceIdle() }
    }

    mutating func setConfig(_ c: TriggerConfig) {
        if isRecording { pendingConfig = c; return }
        pendingConfig = nil
        apply(c)
    }

    /// Verschluckte Tasten bleiben gemerkt, damit deren Loslassen nicht doch bei der App ankommt.
    private mutating func apply(_ c: TriggerConfig) {
        config = c
        recording = nil
        phase = .idle
        holdMachine = HotkeyStateMachine()
        modifierDown = [:]
        t3CmdTapStart = nil
    }

    private mutating func resetIfIdle() {
        guard !isRecording else { return }
        recording = nil
        guard let c = pendingConfig else { return }
        pendingConfig = nil
        apply(c)
    }

    // MARK: Ereignisse

    mutating func handle(_ e: Event) -> Result {
        let r = handleEvent(e)
        resetIfIdle()
        return r
    }

    private mutating func handleEvent(_ e: Event) -> Result {
        switch e {
        case let .flags(keyCode, flags, t):
            var r = Result()
            let wasT3 = isT3Recording
            for (i, b) in bindings.enumerated() {
                guard case .modifierOnly(let k) = b.trigger, k == keyCode, let mask = Trigger.modifierKeys[k]?.mask else { continue }
                let down = flags & mask != 0
                if down == (modifierDown[k] ?? false) { continue }
                modifierDown[k] = down
                if i == t3Index, !t3Active, phase != .idle { continue }   // T3 greift nie in ein laufendes Diktat
                r.actions += press(i, down: down, flags: flags, t: t)
            }
            if case .modifierOnly(let k)? = config.send, k == keyCode, let mask = Trigger.modifierKeys[k]?.mask {
                let down = flags & mask != 0
                if down != (modifierDown[k] ?? false) {
                    modifierDown[k] = down
                    // ⌃⌥Ziffer besteht aus Modifiern: allein beenden sie eine Profil-Aufnahme nicht
                    if down, isRecording, phase != .external { r.actions += stop(send: true) }
                }
            }
            if wasT3, isT3Recording {
                let cmdDown = (flags & CGEventFlags.maskCommand.rawValue) != 0
                let otherMods = (flags & (CGEventFlags.maskShift.rawValue | CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue)) != 0
                if Self.commandKeyCodes.contains(keyCode) {
                    if cmdDown {
                        t3CmdTapStart = otherMods ? nil : (t3CmdTapStart ?? t)
                    } else {
                        if let start = t3CmdTapStart, !otherMods, t - start <= Self.commandTapMaxDuration {
                            r.actions.append(.t3CommandTap)
                        }
                        t3CmdTapStart = nil
                    }
                } else {
                    t3CmdTapStart = nil
                }
            } else {
                t3CmdTapStart = nil
            }
            return r   // Modifier allein werden nie verschluckt

        case let .keyDown(keyCode, flags, isRepeat, t):
            t3CmdTapStart = nil
            if swallowedKeys.contains(keyCode) { return Result(swallow: true) }   // Autorepeat eines verschluckten Auslösers
            if isRecording {
                if keyCode == Self.escape {
                    swallowedKeys.insert(keyCode)
                    guard !isRepeat else { return Result(swallow: true) }
                    if let recording, t >= recording.startedAt + Self.doubleTapCancelThreshold {
                        if let first = recording.armedCancelAt, t >= first, t <= first + Self.doubleTapCancelWindow {
                            return Result(swallow: true, actions: cancel(t: t))
                        }
                        self.recording?.armedCancelAt = t
                        return Result(swallow: true, actions: [.armCancel(until: t + Self.doubleTapCancelWindow)])
                    }
                    return Result(swallow: true, actions: cancel(t: t))
                }
                if isT3Recording, !t3FreeMode, Self.zKeys.contains(keyCode),
                   flags & CGEventFlags.maskCommand.rawValue != 0,
                   flags & (CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue) == 0 {
                    swallowedKeys.insert(keyCode)
                    if isRepeat { return Result(swallow: true) }
                    let redo = flags & CGEventFlags.maskShift.rawValue != 0
                    return Result(swallow: true, actions: [redo ? .t3RedoDraw : .t3UndoDraw])
                }
                if isT3Recording, !t3FreeMode, flags & Self.commandMods == 0, !isRepeat {
                    if keyCode == Self.tab || keyCode == Self.sKey {
                        swallowedKeys.insert(keyCode)
                        return Result(swallow: true, actions: [keyCode == Self.tab ? .t3CycleThread : .t3ToggleScreenshot])
                    }
                    if Self.undoKeys.contains(keyCode) {
                        swallowedKeys.insert(keyCode)
                        return Result(swallow: true, actions: [.t3UndoDraw])
                    }
                    if keyCode == Self.deleteKey {
                        swallowedKeys.insert(keyCode)
                        return Result(swallow: true, actions: [.t3Delete])
                    }
                    if keyCode == Self.cKey {
                        swallowedKeys.insert(keyCode)
                        return Result(swallow: true, actions: [.t3ClearDraw])
                    }
                    if let action = Self.t3ProKeys[keyCode] {
                        swallowedKeys.insert(keyCode)
                        return Result(swallow: true, actions: [action])
                    }
                }
                if let send = config.send, matches(send, keyCode: keyCode, flags: flags, lenient: true) {
                    swallowedKeys.insert(keyCode)
                    return Result(swallow: true, actions: stop(send: true))
                }
                if config.enterSends || isT3Recording, Self.returnKeys.contains(keyCode), !isRepeat {
                    swallowedKeys.insert(keyCode)
                    return Result(swallow: true, actions: stop(send: true))
                }
            }
            for (i, b) in bindings.enumerated() where keyMatches(i, b.trigger, keyCode: keyCode, flags: flags) {
                swallowedKeys.insert(keyCode)
                return Result(swallow: true, actions: press(i, down: true, flags: flags, t: t))
            }
            if phase == .idle, let video = config.video, matches(video, keyCode: keyCode, flags: flags, lenient: false) {
                swallowedKeys.insert(keyCode)
                return Result(swallow: true, actions: isRepeat ? [] : [.toggleVideo])
            }
            if isRecording, case .hold = phase, !isRepeat {
                return Result(actions: holdOutput(holdMachine.process(.otherKey(t))))
            }
            return Result()

        case let .keyUp(keyCode, flags, t):
            guard swallowedKeys.remove(keyCode) != nil else {
                return Result(swallow: isRecording && keyCode == Self.escape)
            }
            var r = Result(swallow: true)
            for (i, b) in bindings.enumerated() {
                if case .key(let k, _) = b.trigger, k == keyCode { r.actions += press(i, down: false, flags: flags, t: t) }
            }
            return r

        case let .mouseDown(button, flags, t):
            t3CmdTapStart = nil
            if isRecording, let send = config.send, matchesMouse(send, button: button, flags: flags, lenient: true) {
                swallowedButtons.insert(button)
                return Result(swallow: true, actions: stop(send: true))
            }
            for (i, b) in bindings.enumerated() where mouseMatches(i, b.trigger, button: button, flags: flags) {
                swallowedButtons.insert(button)
                return Result(swallow: true, actions: press(i, down: true, flags: flags, t: t))
            }
            if phase == .idle, let video = config.video, matchesMouse(video, button: button, flags: flags, lenient: false) {
                swallowedButtons.insert(button)
                return Result(swallow: true, actions: [.toggleVideo])
            }
            return Result()

        case let .mouseDrag(button):
            return Result(swallow: swallowedButtons.contains(button))

        case let .mouseUp(button, flags, t):
            guard swallowedButtons.remove(button) != nil else { return Result() }
            var r = Result(swallow: true)
            for (i, b) in bindings.enumerated() {
                if case .mouse(let k, _) = b.trigger, k == button { r.actions += press(i, down: false, flags: flags, t: t) }
            }
            return r
        }
    }

    /// Nach `tapDisabledBy…`: echten Zustand abgleichen. Hält die Maschine eine Taste für gedrückt, die es nicht
    /// mehr ist, wird das Loslassen nachgeholt (ein Stopp geht nie verloren). Nie ein Start aus dem Abgleich.
    mutating func reconcile(isPressed: (Trigger) -> Bool, flags: UInt64, t: TimeInterval) -> [Action] {
        var actions: [Action] = []
        let escapeWasDown = swallowedKeys.contains(Self.escape)
        swallowedKeys = swallowedKeys.filter { isPressed(.key(keyCode: $0, modifiers: 0)) }
        // Ein nachgeholtes Loslassen ist kein bestätigtes Esc-Up.
        if escapeWasDown && !swallowedKeys.contains(Self.escape) { recording?.armedCancelAt = nil }
        swallowedButtons = swallowedButtons.filter { b in isPressed(.mouse(button: b, modifiers: 0)) }
        for (i, b) in bindings.enumerated() where isActive(i) && !isPressed(b.trigger) {
            if case .modifierOnly(let k) = b.trigger { modifierDown[k] = false }
            actions += press(i, down: false, flags: flags, t: t)
        }
        for (k, down) in modifierDown where down && !isPressed(.modifierOnly(keyCode: k)) { modifierDown[k] = false }
        resetIfIdle()
        return actions
    }


    // MARK: Logik je Modus

    private func isActive(_ i: Int) -> Bool {
        switch phase {
        case .idle, .external: return false
        case .hold(let j), .toggled(let j), .autoLatched(let j): return i == j
        case .autoPressed(let j, _): return i == j
        }
    }

    /// Freihändige Aufnahme (toggle, auto eingerastet, Profil-Kurztaste): jeder Diktier-Auslöser darf stoppen, nicht nur der startende.
    private var latched: Bool {
        switch phase {
        case .toggled, .autoLatched, .external: return true
        default: return false
        }
    }

    /// Stopp-Abgleich (Shift erlaubt): der aktive Auslöser, im freihändigen Zustand jeder.
    private func canStop(_ i: Int) -> Bool { isActive(i) || latched }

    private mutating func press(_ i: Int, down: Bool, flags: UInt64, t: TimeInterval) -> [Action] {
        let mode = bindings[i].mode
        // T3-Aufnahme: jeder Diktier-Auslöser stoppt und sendet (auch bei Halten/Klick-gedrückt)
        if t3Active, i != t3Index {
            guard down, isRecording else { return [] }
            return stop(send: true)
        }
        switch phase {
        case .idle:
            guard down || mode == .hold else { return [] }
            if down { recording = Recording(startedAt: t) }
            switch mode {
            case .hold:
                let out = holdMachine.process(down ? .down(t) : .up(t))
                if holdMachine.state != .idle { phase = .hold(i) }
                return holdOutput(out)
            case .toggle:
                phase = .toggled(i); return [startAction(i)]
            case .auto:
                phase = .autoPressed(i, since: t); return [startAction(i)]
            }
        case .hold(let j):
            guard i == j else { return [] }
            let wasLocked = holdMachine.state == .locked
            let out = holdMachine.process(down ? .down(t) : .up(t))
            if holdMachine.state == .idle { phase = .idle }
            if out == .stop {
                // Stopp-Tipp im Lock (Taste unten) oder Loslassen nach Halten: Shift entscheidet über Senden
                return stop(send: sends(flags, binding: i), keepPhase: wasLocked)
            }
            return holdOutput(out)
        case .toggled:
            guard down else { return [] }   // jeder Diktier-Auslöser stoppt (Start Maustaste 3, Stopp rechte Option)
            return stop(send: sends(flags, binding: i))
        case .autoPressed(let j, let since):
            guard i == j, !down else { return [] }
            if t - since >= Self.autoHoldThreshold { return stop(send: sends(flags, binding: i)) }
            phase = .autoLatched(i)   // kurzer Klick: Aufnahme läuft weiter bis zum nächsten Druck
            return []
        case .autoLatched:
            guard down else { return [] }
            return stop(send: sends(flags, binding: i))
        case .external:
            // Modifier allein gehören zu ⌃⌥Ziffer: sonst stoppte schon das Greifen der Kurztaste
            guard down, !bindings[i].trigger.isModifierOnly else { return [] }
            return stop(send: sends(flags, binding: i))
        }
    }

    private func startAction(_ i: Int) -> Action { i == t3Index ? .startT3 : .start(binding: i) }

    private func sends(_ flags: UInt64, binding i: Int) -> Bool {
        config.shiftSends && flags & Trigger.shift != 0 && !bindings[i].trigger.isShiftKey
    }

    /// T3: jeder Stopp sendet (Esc ist der einzige Weg ohne Senden).
    private mutating func stop(send: Bool, keepPhase: Bool = false) -> [Action] {
        let send = send || t3Active
        t3CmdTapStart = nil
        if !keepPhase {
            phase = .idle
            holdMachine = HotkeyStateMachine()
        }
        return [.stop(send: send)]
    }

    private mutating func cancel(t: TimeInterval) -> [Action] {
        t3CmdTapStart = nil
        if case .hold = phase {
            let out = holdMachine.process(.escape(t))
            if holdMachine.state == .idle { phase = .idle }
            return holdOutput(out)
        }
        phase = .idle
        return [.cancel]
    }

    private func holdOutput(_ o: HotkeyStateMachine.Output?) -> [Action] {
        guard let o else { return [] }
        switch o {
        case .start: if case .hold(let i) = phase { return [startAction(i)] }; return [.start(binding: 0)]
        case .stop: return [.stop(send: t3Active)]
        case .discard: return [.discard]
        case .lock: return [.lock]
        case .cancel: return [.cancel]
        }
    }

    // MARK: Abgleich Auslöser <-> Ereignis

    /// Diktier-Auslöser wie bisher (Start exakt, Stopp mit Shift); in der T3-Aufnahme stoppt jeder mit Shift-Toleranz.
    /// T3-Auslöser: Start nur exakt aus der Ruhe (⌘ + Maustaste 3 ≠ Maustaste 3), in der eigenen Aufnahme ohne Modifier-Prüfung
    /// (⌘ darf beim Stoppen schon losgelassen sein), während eines normalen Diktats nie (Ereignis geht unverändert durch).
    private func keyMatches(_ i: Int, _ t: Trigger, keyCode: Int, flags: UInt64) -> Bool {
        if i == t3Index {
            guard case .key(let k, let m) = t, k == keyCode else { return false }
            if t3Active { return true }
            return phase == .idle && modsMatch(m, flags, lenient: false)
        }
        return matches(t, keyCode: keyCode, flags: flags, lenient: canStop(i) || isT3Recording)
    }

    private func mouseMatches(_ i: Int, _ t: Trigger, button: Int, flags: UInt64) -> Bool {
        if i == t3Index {
            guard case .mouse(let b, let m) = t, b == button else { return false }
            if t3Active { return true }
            return phase == .idle && modsMatch(m, flags, lenient: false)
        }
        return matchesMouse(t, button: button, flags: flags, lenient: canStop(i) || isT3Recording)
    }

    /// Start: Modifier exakt. Stopp (`lenient`): zusätzlich Shift erlaubt (Shift beim Stoppen = senden).
    private func matches(_ t: Trigger, keyCode: Int, flags: UInt64, lenient: Bool) -> Bool {
        guard case .key(let k, let m) = t, k == keyCode else { return false }
        return modsMatch(m, flags, lenient: lenient)
    }

    private func matchesMouse(_ t: Trigger, button: Int, flags: UInt64, lenient: Bool) -> Bool {
        guard case .mouse(let b, let m) = t, b == button else { return false }
        return modsMatch(m, flags, lenient: lenient)
    }

    private func modsMatch(_ want: UInt64, _ flags: UInt64, lenient: Bool) -> Bool {
        let have = flags & Trigger.relevantMods
        if have == want { return true }
        return lenient && have & ~Trigger.shift == want & ~Trigger.shift
    }
}
