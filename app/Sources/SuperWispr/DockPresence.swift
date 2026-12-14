import AppKit

/// Tell ist eine richtige App, solange ein echtes Fenster offen ist (Hauptfenster, Einstellungen, Einrichtung): Symbol im
/// Dock und in ⌘-Tab, eigene Menüleiste. Minimiert oder mit ⌘H ausgeblendet zählt als offen. Sonst nur die Menüleiste oben.
/// Pille, App-Shot und Aufnahme-Leisten melden sich hier nie an.
@MainActor
final class DockPresence {
    static let shared = DockPresence()

    /// Grenze zum System, in Prüfungen ersetzt
    struct System {
        var isActive: @MainActor () -> Bool = { NSApp.isActive }
        var setRegular: @MainActor (Bool) -> Void = { NSApp.setActivationPolicy($0 ? .regular : .accessory) }
        /// Nicht `activate()`: Das verweigert macOS beim Start, das Fenster landet dann hinter dem Finder (VM-Test `dock`)
        var activate: @MainActor () -> Void = { NSApp.activate(ignoringOtherApps: true) }
        var hide: @MainActor () -> Void = { NSApp.hide(nil) }
        var unhideQuietly: @MainActor () -> Void = { if NSApp.isHidden { NSApp.unhideWithoutActivation() } }
    }
    private let system: System
    /// Schnell zu und wieder auf: Das Dock-Symbol bleibt stehen, statt zu flackern.
    private let linger: Duration
    /// Ein Diktat läuft oder wird gerade eingefügt: Fokus und Cursor gehören der App davor.
    var dictating: @MainActor () -> Bool = { false }
    /// zuletzt benutztes Fenster am Ende
    private(set) var open: [NSWindow] = []
    private(set) var inDock = false
    private var leaving: Task<Void, Never>?

    init(system: System = System(), linger: Duration = .milliseconds(400)) {
        self.system = system
        self.linger = linger
    }

    func show(_ window: NSWindow) {
        leaving?.cancel()
        open.removeAll { $0 === window }
        open.append(window)
        if !inDock { inDock = true; system.setRegular(true) }   // vor dem Aktivieren, sonst reagiert die Menüleiste erst nach App-Wechsel
        if dictating(), !system.isActive() {
            // sichtbar, aber ohne Fokus: Das Diktat landet dort, wo der Cursor steht
            system.unhideQuietly()
            if !window.isMiniaturized { window.orderFrontRegardless() }
            return
        }
        system.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    /// Klick aufs Dock-Symbol oder erneuter Start. false = kein Fenster offen
    func reopen() -> Bool {
        guard let window = open.last(where: { $0.isVisible && !$0.isMiniaturized }) ?? open.last else { return false }
        show(window)
        return true
    }

    /// ⌘Q: alle Fenster zu wie mit ⌘W, auch minimierte. false = es war keines offen
    @discardableResult
    func closeAll() -> Bool {
        let all = open
        for window in all where window.delegate?.windowShouldClose?(window) ?? true { window.close() }
        return !all.isEmpty
    }

    func closed(_ window: NSWindow) {
        guard open.contains(where: { $0 === window }) else { return }
        open.removeAll { $0 === window }
        guard open.isEmpty else { return }
        if system.isActive() { system.hide() }   // Fokus sofort zurück an die App davor
        leaving?.cancel()
        leaving = Task { [weak self, linger] in
            try? await Task.sleep(for: linger)
            guard !Task.isCancelled, let self, self.open.isEmpty, self.inDock else { return }
            self.inDock = false
            self.system.setRegular(false)
        }
    }
}
