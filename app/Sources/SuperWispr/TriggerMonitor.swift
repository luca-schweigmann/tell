import AppKit
import CoreGraphics

/// Globaler CGEventTap auf einem eigenen Thread (der Main-Thread darf hängen, ohne dass macOS den Tap abschaltet).
/// Mit Bedienungshilfen aktiv (`.defaultTap`): Tasten-/Maus-Auslöser werden verschluckt. Ohne nur Mitlesen
/// (`.listenOnly`, braucht Eingabeüberwachung); dann kommen Auslöser zusätzlich bei der App vorne an.
/// Die Logik steckt in der reinen TriggerEngine; hier nur Ereignisse rein, Aktionen auf den Main-Thread raus.
final class TriggerMonitor: @unchecked Sendable {
    enum TapMode: Equatable { case off, listenOnly, active }

    static func desiredTapMode(accessibility: Bool, listenEventAccess: Bool) -> TapMode {
        accessibility ? .active : (listenEventAccess ? .listenOnly : .off)
    }

    static func reconcileTap(current: TapMode, accessibility: Bool, listenEventAccess: Bool,
                             start: (Bool) -> Bool, stop: () -> Void) {
        let desired = desiredTapMode(accessibility: accessibility, listenEventAccess: listenEventAccess)
        guard current != desired else { return }
        switch desired {
        case .off: stop()
        case .listenOnly: _ = start(false)
        case .active:
            if !start(true), listenEventAccess { _ = start(false) }
        }
    }

    private let lock = NSLock()
    private var engine = TriggerEngine()
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private var _mode: TapMode = .off
    private var recorder: (@Sendable (Trigger) -> Void)?
    private var recorderModifier: Int?

    /// Aktionen der Engine (auf dem Main-Thread)
    var onAction: (@MainActor (TriggerEngine.Action) -> Void)?
    /// Modifier-Stand während einer App-Shot-Aufnahme (gehaltene ⌘ = durchklicken), auf dem Main-Thread
    var onFlagsChanged: (@MainActor (UInt64) -> Void)?
    /// Tap wurde vom System abgeschaltet (Zeitüberschreitung, Bedienungshilfen entzogen): Berechtigungen neu prüfen
    var onTapDisabled: (@MainActor () -> Void)?
    /// Zeitpunkt (`systemUptime`) des Ereignisses im Tap-Thread, das die gerade ausgelieferten Aktionen auslöste.
    /// Nur auf dem Main-Thread gesetzt und gelesen, direkt vor `onAction`: so misst „nach Loslassen“ ab dem echten
    /// Loslassen, nicht erst ab dem freien Main-Thread.
    private(set) var lastActionUptime: TimeInterval?

    var mode: TapMode { lock.withLock { _mode } }
    var isRunning: Bool { mode != .off }

    var config: TriggerConfig {
        get { lock.withLock { engine.config } }
        set { lock.withLock { engine.setConfig(newValue) } }
    }

    /// App-Shot: Tasten gehören der App dahinter (`TriggerEngine.t3FreeMode`)
    var t3FreeMode: Bool {
        get { lock.withLock { engine.t3FreeMode } }
        set { lock.withLock { engine.t3FreeMode = newValue } }
    }
    /// Ein von Hand gedrücktes ⌘V übernehmen (App-Shot: Text und Dateien brauchen zwei Einfüge-Schritte). Läuft im Tap-Thread.
    var takesPaste: (@Sendable () -> Bool)?
    /// ⌘V wurde verschluckt: der Empfänger muss einfügen oder die Taste selbst nachreichen
    var onPasteTaken: (@MainActor () -> Void)?

    func forceIdle() { lock.withLock { engine.forceIdle() } }
    /// Aufnahme einer Profil-Kurztaste übernehmen (`TriggerEngine.adoptRecording`)
    func adoptRecording() { lock.withLock { engine.adoptRecording(t: ProcessInfo.processInfo.systemUptime) } }
    /// Ergebnis eines Startversuchs an die Engine melden (`TriggerEngine.settle`)
    func settle(started: Bool) { lock.withLock { engine.settle(started: started) } }

    func startHotkeyIfPossible() {
        let trusted = AXIsProcessTrusted()
        if trusted && mode == .active { return }
        Self.reconcileTap(current: mode, accessibility: trusted, listenEventAccess: CGPreflightListenEventAccess(),
                          start: start, stop: stop)
    }

    /// Startet den Tap; `active` = Auslöser verschlucken (braucht Bedienungshilfen). false = keine Berechtigung.
    @discardableResult
    private func start(active: Bool) -> Bool {
        let want: TapMode = active ? .active : .listenOnly
        if mode == want { return true }
        stop()
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ok = false
        let t = Thread { [weak self] in
            guard let self else { ready.signal(); return }
            ok = self.installTap(active: active)
            ready.signal()
            if ok { CFRunLoopRun() }
        }
        t.name = "SuperWispr.TriggerTap"
        t.qualityOfService = .userInteractive
        t.start()
        ready.wait()
        if ok { lock.withLock { thread = t; _mode = want } }
        return ok
    }

    func stop() {
        let (rl, tp) = lock.withLock { () -> (CFRunLoop?, CFMachPort?) in
            let r = (runLoop, tap); runLoop = nil; tap = nil; thread = nil; _mode = .off; return r
        }
        if let tp { CGEvent.tapEnable(tap: tp, enable: false); CFMachPortInvalidate(tp) }
        if let rl { CFRunLoopStop(rl) }
    }

    /// Einstellungen: nächstes Ereignis als Auslöser melden (und verschlucken, solange aktiv). nil = abbrechen.
    func recordNext(_ cb: (@Sendable (Trigger) -> Void)?) {
        lock.withLock { recorder = cb; recorderModifier = nil }
    }

    private func installTap(active: Bool) -> Bool {
        var mask: CGEventMask = 0
        for t: CGEventType in [.flagsChanged, .keyDown, .keyUp, .otherMouseDown, .otherMouseDragged, .otherMouseUp] {
            mask |= 1 << t.rawValue
        }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<TriggerMonitor>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
        }
        // Aktiv: erst HID-Tap (fängt Maustasten vor Safari/Chrome/Electron „Zurück“ ab), Rückfall auf Session-Tap
        let opts: CGEventTapOptions = active ? .defaultTap : .listenOnly
        let t = (active ? CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: opts,
                                            eventsOfInterest: mask, callback: callback,
                                            userInfo: Unmanaged.passUnretained(self).toOpaque()) : nil)
            ?? CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: opts,
                                 eventsOfInterest: mask, callback: callback,
                                 userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let t else { return false }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        let rl = CFRunLoopGetCurrent()
        CFRunLoopAddSource(rl, src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        lock.withLock { tap = t; runLoop = rl }
        return true
    }

    /// true = Ereignis verschlucken
    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = lock.withLock({ tap }) { CGEvent.tapEnable(tap: tap, enable: true) }
            reconcile(now)
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onTapDisabled?() } }
            return false
        }
        // eigene synthetische Events (⌘V, Return) nie als Auslöser werten: sonst stoppt/sendet ein Return
        // die gerade laufende nächste Aufnahme, und ⌘V zählt als Fremdtaste und verwirft sie
        if Paster.isOwn(event) { return false }
        let flags = event.flags.rawValue
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))

        if let rec = takeRecording(type: type, keyCode: keyCode, button: button, flags: flags) {
            if let trigger = rec.trigger { rec.cb(trigger) }
            return lock.withLock { _mode == .active } && rec.swallow
        }

        if type == .keyDown, keyCode == 9, flags & Trigger.relevantMods == CGEventFlags.maskCommand.rawValue,
           event.getIntegerValueField(.keyboardEventAutorepeat) == 0, mode == .active, takesPaste?() == true {
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onPasteTaken?() } }
            return true
        }

        let e: TriggerEngine.Event
        switch type {
        case .flagsChanged: e = .flags(keyCode: keyCode, flags: flags, t: now)
        case .keyDown: e = .keyDown(keyCode: keyCode, flags: flags, isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0, t: now)
        case .keyUp: e = .keyUp(keyCode: keyCode, flags: flags, t: now)
        case .otherMouseDown: e = .mouseDown(button: button, flags: flags, t: now)
        case .otherMouseDragged: e = .mouseDrag(button: button)
        case .otherMouseUp: e = .mouseUp(button: button, flags: flags, t: now)
        default: return false
        }
        let (r, active, t3Recording) = lock.withLock {
            let r = engine.handle(e)
            return (r, _mode == .active, engine.isT3Recording)
        }
        dispatch(r.actions, at: now)
        if type == .flagsChanged, t3Recording { dispatchFlags(flags) }
        return active && r.swallow
    }

    /// Aufnahme-Modus der Einstellungen: Modifier allein = beim Loslassen ohne andere Taste.
    private func takeRecording(type: CGEventType, keyCode: Int, button: Int, flags: UInt64)
        -> (trigger: Trigger?, swallow: Bool, cb: @Sendable (Trigger) -> Void)? {
        lock.lock(); defer { lock.unlock() }
        guard let cb = recorder else { return nil }
        switch type {
        case .flagsChanged:
            guard let mask = Trigger.modifierKeys[keyCode]?.mask else { return (nil, false, cb) }
            if flags & mask != 0 { recorderModifier = keyCode; return (nil, false, cb) }
            if recorderModifier == keyCode { recorder = nil; return (.modifierOnly(keyCode: keyCode), false, cb) }
            return (nil, false, cb)
        case .keyDown:
            recorderModifier = nil
            recorder = nil
            return (.key(keyCode: keyCode, modifiers: flags & Trigger.relevantMods), true, cb)
        case .keyUp: return (nil, true, cb)
        case .otherMouseDown:
            recorder = nil
            return (.mouse(button: button, modifiers: flags & Trigger.relevantMods), true, cb)
        default: return (nil, false, cb)
        }
    }

    /// Tap war aus: echten Tasten-/Maus-Zustand abfragen und die Engine angleichen (verpasstes Loslassen nachholen).
    private func reconcile(_ now: TimeInterval) {
        let flags = CGEventSource.flagsState(.combinedSessionState).rawValue
        let actions = lock.withLock {
            engine.reconcile(isPressed: { t in
                switch t {
                case .modifierOnly(let k): return flags & (Trigger.modifierKeys[k]?.mask ?? 0) != 0
                case .key(let k, _): return CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(k))
                case .mouse(let b, _):
                    guard let mb = CGMouseButton(rawValue: UInt32(b)) else { return false }
                    return CGEventSource.buttonState(.combinedSessionState, button: mb)
                }
            }, flags: flags, t: now)
        }
        dispatch(actions, at: now)
    }

    private func dispatchFlags(_ flags: UInt64) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onFlagsChanged?(flags) }
        }
    }

    private func dispatch(_ actions: [TriggerEngine.Action], at t: TimeInterval) {
        guard !actions.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.lastActionUptime = t
                for a in actions { self?.onAction?(a) }
            }
        }
    }
}
