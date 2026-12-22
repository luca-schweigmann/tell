import AppKit
import ApplicationServices
import TellCore

/// D-011: Ein App-Shot landet zusätzlich im Composer des zuletzt aktiven Coding-Agents (die Zwischenablage bleibt
/// wie bisher gefüllt). Gemerkt wird ereignisgesteuert über `didActivateApplicationNotification`, ohne Takt.
struct CodingAgentTracker: Equatable {
    /// Bekannte Coding-Agent-Apps (Bundle-ID klein → Name). Browser, Tell selbst und alles andere zählen nie.
    static let known: [String: String] = [
        "com.t3tools.t3code": "T3 Code",
        "com.todesktop.230313mzl4w4u92": "Cursor",
        "com.anthropic.claudefordesktop": "Claude",
        "com.openai.codex": "Codex",
        "com.google.antigravity": "Antigravity",
        "com.microsoft.vscode": "VS Code",
        "com.exafunction.windsurf": "Windsurf",
        "dev.zed.zed": "Zed",
        "dev.zed.zed-preview": "Zed",
        "com.mitchellh.ghostty": "Ghostty",
        "com.googlecode.iterm2": "iTerm",
        "com.apple.terminal": "Terminal",
        "dev.warp.warp-stable": "Warp",
    ]

    static func name(_ bundleID: String?) -> String? {
        guard let id = bundleID?.lowercased() else { return nil }
        if let n = known[id] { return n }
        return id.contains("t3code") || id.contains("t3-code") ? "T3 Code" : nil
    }

    static func isAgent(_ bundleID: String?) -> Bool { name(bundleID) != nil }

    /// zuletzt aktive Coding-Agent-App (Bundle-ID wie gemeldet)
    private(set) var last: String?

    /// Eine App wurde aktiv. Nur Coding-Agents überschreiben den Merker; Browser, Finder, Tell ändern nichts.
    mutating func activated(_ bundleID: String?) {
        if Self.isAgent(bundleID) { last = bundleID }
    }

    /// Ziel für den App-Shot: der Merker, solange die App läuft und ein sichtbares Fenster hat. nil = Rückfall.
    func target(isAvailable: (String) -> Bool) -> String? {
        guard let last, isAvailable(last) else { return nil }
        return last
    }
}

/// Zustellung in den Composer: App nach vorn, warten bis sie wirklich vorne ist, Fokus im Composer sicherstellen,
/// dann einfügen. Die Zwischenablage ist vorher schon mit Bild + Text gefüllt und bleibt danach so.
/// Nie lügen: Lässt sich kein editierbarer Composer fokussieren, kommt `.clipboardOnly` (kein ⌘V ins Leere).
@MainActor
enum CodingAgentDelivery {
    enum Outcome: Equatable {
        case pasted(String)
        case noAgent
        case notFrontmost(String)
        case clipboardOnly(String)
        case clipboardChanged
        /// Der Text steht im Composer, die Dateien nicht mehr (Fokus weg, App gewechselt)
        case textOnly(String)
    }

    /// `files` = was beim zweiten Einfügen ankommt, `appShot` = was danach liegen bleibt
    enum Clip: Equatable { case text, files, appShot }

    /// Seiteneffekte für den Headless-Selftest.
    struct Effects<Focus: Equatable> {
        var isFrontmost: () -> Bool
        var activate: () -> Void
        var paste: () -> Void
        var sleep: (Double) async -> Void
        var focusedComposer: () -> Focus?
        var focusComposer: () -> Focus?
        var changeCount: () -> Int
        var write: (Clip) -> Int
        /// Inhalt des Composers, um das Einfügen zu bestätigen; nil = nicht lesbar
        var composerText: () -> String? = { nil }
        /// Wartet, bis die Dateien fertig sind. Läuft erst, wenn der Text schon steht. false = keine Dateien.
        var filesReady: () async -> Bool = { true }
    }

    static let frontmostTimeout = 0.8
    static let settle = 0.08        // Composer bekommt nach dem Aktivieren den Fokus zurück
    static let focusSettle = 0.06   // nach dem Fokussieren, bevor erneut geprüft wird
    static let textTimeout = 0.18   // so lange höchstens auf den sichtbaren Text warten, bevor die Dateien folgen
    static let poll = 0.01
    static let fileSettle = 0.25    // Electron liest ⌘V verzögert: erst danach kommt die volle Zwischenablage zurück

    /// Generische Terminal-Emulatoren (über `ModeTable.terminals` hinaus auch Herdr)
    static let extraTerminals: Set<String> = ["dev.herdr.app", "dev.warp.warp", "dev.warp.warp-preview", "net.kovidgoyal.kitty",
                                              "org.alacritty", "io.alacritty", "com.github.wez.wezterm"]

    /// Terminals haben keinen Composer, nur eine Shell-Eingabe: ein mehrzeiliger App-Shot (Text + Kontext von außen)
    /// würde dort Zeile für Zeile ausgeführt. Darum nie automatisch einfügen, der App-Shot bleibt in der Zwischenablage.
    static func isTerminal(_ bundleID: String) -> Bool {
        ModeTable.isTerminal(bundleID) || extraTerminals.contains(bundleID.lowercased())
    }

    /// Electron-Composer nehmen bei Bild + Text nur die Dateien. Darum zwei Schritte: erst der Text (er wartet nie auf
    /// Bilder), dann die Dateien. Statt fester Pausen zählt, dass der Text im Composer steht.
    static func deliver<Focus: Equatable>(to bundleID: String?, hasImage: Bool = false, clipboardCount: Int,
                                         effects: Effects<Focus>) async -> Outcome {
        guard let id = bundleID, let name = CodingAgentTracker.name(id) else { return .noAgent }
        var ownedCount = clipboardCount
        func ownsClipboard() -> Bool { ownedCount >= 0 && effects.changeCount() == ownedCount }
        func fallback() -> Outcome { ownsClipboard() ? .clipboardOnly(name) : .clipboardChanged }

        guard ownsClipboard() else { return .clipboardChanged }
        // Terminal: weder nach vorn holen noch ⌘V, nur ehrlich „in der Zwischenablage“
        if isTerminal(id) { return .clipboardOnly(name) }
        if !effects.isFrontmost() {
            effects.activate()
            var waited = 0.0
            while !effects.isFrontmost() {
                if waited >= frontmostTimeout { return ownsClipboard() ? .notFrontmost(name) : .clipboardChanged }
                await effects.sleep(0.02)
                waited += 0.02
            }
            await effects.sleep(settle)
        }

        guard ownsClipboard(), effects.isFrontmost() else { return fallback() }
        var expectedFocus = effects.focusedComposer()
        if expectedFocus == nil {
            guard ownsClipboard(), effects.isFrontmost(), let target = effects.focusComposer() else { return fallback() }
            expectedFocus = target
            await effects.sleep(focusSettle)
        }

        func canPaste() -> Bool {
            guard ownsClipboard(), effects.isFrontmost() else { return false }
            guard let expectedFocus, effects.focusedComposer() == expectedFocus else { return false }
            // AX-Abfragen gehen an einen anderen Prozess. Vordergrund und Zwischenablage danach erneut prüfen.
            return ownsClipboard() && effects.isFrontmost()
        }

        guard canPaste() else { return fallback() }
        guard hasImage else {
            effects.paste()
            return .pasted(name)
        }

        ownedCount = effects.write(.text)
        defer { if ownsClipboard() { _ = effects.write(.appShot) } }
        guard canPaste() else { return fallback() }
        let before = effects.composerText()
        effects.paste()
        var waited = 0.0
        while waited < textTimeout, before == nil || effects.composerText() == before {
            await effects.sleep(poll)
            waited += poll
        }
        guard await effects.filesReady() else { return .pasted(name) }
        guard canPaste() else { return ownsClipboard() ? .textOnly(name) : .clipboardChanged }
        ownedCount = effects.write(.files)
        guard canPaste() else { return .textOnly(name) }
        effects.paste()
        await effects.sleep(fileSettle)
        return .pasted(name)
    }

    /// Videos: Text und ein Bild
    static func deliver(to bundleID: String?, text: String, pngData: Data?, clipboardCount: Int) async -> Outcome {
        guard let bundleID, let app = runningApp(bundleID) else { return .noAgent }
        let pb = NSPasteboard.general
        let fx = effects(app) { clip in
            switch clip {
            case .text: Paster.write(text, to: pb, transient: true)
            case .files: Paster.writeImage(pngData ?? Data(), to: pb, transient: true)
            case .appShot: Paster.writeAppShot(text: text, pngData: pngData, to: pb, transient: false)
            }
        }
        return await deliver(to: bundleID, hasImage: pngData?.isEmpty == false, clipboardCount: clipboardCount, effects: fx)
    }

    /// Echte Seiteneffekte für eine laufende App
    static func effects(_ app: NSRunningApplication, write: @escaping (Clip) -> Int) -> Effects<ComposerAX.Focus> {
        let pid = app.processIdentifier, bundleID = app.bundleIdentifier?.lowercased()
        return Effects(
            isFrontmost: {
                guard !app.isTerminated, let front = NSWorkspace.shared.frontmostApplication else { return false }
                return front.processIdentifier == pid && front.bundleIdentifier?.lowercased() == bundleID
            },
            activate: {
                app.activate()
                // Tell ist eine Hintergrund-App: kooperatives Aktivieren kann abgelehnt werden, AXFrontmost greift trotzdem.
                guard let target = ContextCapture.externalApplication(pid) else { return }
                AXUIElementSetAttributeValue(target, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            },
            paste: {
                // Auch ein App-Wechsel zwischen Prüfung und Event-Dispatch kann das Ereignis nicht umleiten.
                for event in Paster.commandVEvents() { event.postToPid(pid) }
            },
            sleep: { seconds in try? await Task.sleep(for: .seconds(seconds)) },
            focusedComposer: { ComposerAX.focusedComposer(pid: pid) },
            focusComposer: { ComposerAX.focusMainComposer(pid: pid) },
            changeCount: { NSPasteboard.general.changeCount },
            write: write,
            composerText: { ComposerAX.focusedComposer(pid: pid).flatMap { ContextCapture.value(of: $0.element) } })
    }

    static func runningApp(_ bundleID: String) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
    }

    /// Läuft und hat ein sichtbares Fenster (Ebene 0) im aktuellen Space
    static func isAvailable(_ bundleID: String) -> Bool {
        guard let app = runningApp(bundleID) else { return false }
        let pid = app.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return true }
        return list.contains { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
    }
}

/// Accessibility rund um den Composer der Ziel-App: ist der Fokus in einem Textfeld, und wenn nicht, das unterste
/// (bei Gleichstand größte) editierbare Feld im aktiven Fenster finden und fokussieren. Begrenzt auf 400 Knoten, 0,15 s.
enum ComposerAX {
    static let maxNodes = 400
    static let deadline = 0.15
    static let timeout: Float = 0.05

    nonisolated static let composerRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox"]

    struct Focus: Equatable {
        let element: AXUIElement

        static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
    }

    /// Suchfelder und Passwortfelder nie. Auch native Textrollen brauchen einen Nachweis, dass sie editierbar sind.
    nonisolated static func isComposer(role: String?, subrole: String?, editable: @autoclosure () -> Bool,
                                       valueSettable: @autoclosure () -> Bool, selectedTextSettable: @autoclosure () -> Bool) -> Bool {
        guard !ContextCapture.isSecure(role: role, subrole: subrole),
              let role, role != "AXSearchField", subrole != "AXSearchField", role != "AXWebArea" else { return false }
        if composerRoles.contains(role) { return editable() || valueSettable() || selectedTextSettable() }
        return editable()
    }

    /// Rein, testbar: Index des untersten, bei Gleichstand größten Felds (AX-Koordinaten: y wächst nach unten)
    nonisolated static func bestComposer(_ frames: [CGRect]) -> Int? {
        frames.indices.max { a, b in
            let fa = frames[a], fb = frames[b]
            if abs(fa.maxY - fb.maxY) > 1 { return fa.maxY < fb.maxY }
            return fa.width * fa.height < fb.width * fb.height
        }
    }

    static func focusedComposer(pid: pid_t) -> Focus? {
        guard let app = appElement(pid) else { return nil }
        guard let el = element(app, kAXFocusedUIElementAttribute), isComposer(el) else { return nil }
        return Focus(element: el)
    }

    static func focusMainComposer(pid: pid_t) -> Focus? {
        guard let app = appElement(pid) else { return nil }
        guard let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute) else { return nil }
        let start = Date()
        var queue: [AXUIElement] = [window]
        var head = 0
        var found: [(AXUIElement, CGRect)] = []
        while head < queue.count, head < maxNodes, Date().timeIntervalSince(start) < deadline {
            let el = queue[head]
            head += 1
            if isComposer(el), let f = frame(el), f.width > 1, f.height > 1 { found.append((el, f)); continue }
            if let kids = copy(el, kAXChildrenAttribute) as? [AXUIElement] { queue += kids }
        }
        guard let i = bestComposer(found.map(\.1)) else { return nil }
        let target = found[i].0
        guard AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
                || AXUIElementPerformAction(target, kAXPressAction as CFString) == .success else { return nil }
        return Focus(element: target)
    }

    private static func appElement(_ pid: pid_t) -> AXUIElement? {
        guard let app = ContextCapture.externalApplication(pid) else { return nil }
        AXUIElementSetMessagingTimeout(app, timeout)
        // Chromium/Electron bauen den AX-Baum erst mit diesem Flag auf
        _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return app
    }

    private static func isComposer(_ el: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(el, timeout)
        return isComposer(role: copy(el, kAXRoleAttribute) as? String, subrole: copy(el, kAXSubroleAttribute) as? String,
                          editable: (copy(el, "AXEditable") as? Bool) == true,
                          valueSettable: isSettable(el, kAXValueAttribute),
                          selectedTextSettable: isSettable(el, kAXSelectedTextAttribute))
    }

    private static func isSettable(_ el: AXUIElement, _ attribute: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(el, attribute as CFString, &settable) == .success && settable.boolValue
    }

    private static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = copy(el, kAXPositionAttribute), let s = copy(el, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        // swiftlint:disable:next force_cast
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func element(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        guard let v = copy(el, attr), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func copy(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v
    }
}
