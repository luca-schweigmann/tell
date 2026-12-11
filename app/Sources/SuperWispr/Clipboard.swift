import AppKit
import ApplicationServices
import TellCore

/// Voller Schnappschuss eines Pasteboards: jedes Item mit jedem Typ.
/// Enthält ein Item bereits verlustfreies `public.png`, entfällt das redundante unkomprimierte `public.tiff`
/// (bei Retina-Screenshots 10–50× größer; macOS synthetisiert TIFF bei Bedarf verlustfrei aus PNG).
struct PasteboardSnapshot {
    let items: [[(type: NSPasteboard.PasteboardType, data: Data)]]

    init(_ pb: NSPasteboard) {
        items = (pb.pasteboardItems ?? []).map { item in
            let types = item.types
            let skipRedundantTIFF = types.contains(.png)
            return types.compactMap { t in
                if skipRedundantTIFF && t == .tiff { return nil }
                return item.data(forType: t).map { (t, $0) }
            }
        }
    }

    func restore(to pb: NSPasteboard) {
        pb.clearContents()
        let objs: [NSPasteboardItem] = items.compactMap { entries in
            guard !entries.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for e in entries { item.setData(e.data, forType: e.type) }
            return item
        }
        if !objs.isEmpty { pb.writeObjects(objs) }
    }
}

enum PasteResult: Sendable {
    case pasted, clipboardOnly
    /// ⌘V nachweislich ohne Wirkung (natives Feld, Wert unverändert): Diktat geht in den Rettungs-Puffer, kein Return
    case notDelivered
}

@MainActor
enum Paster {
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    /// nspasteboard.org: sensibler Inhalt, Verlaufs-Apps (Raycast, Paste, Maccy) speichern und zeigen ihn nicht
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    static var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    /// Wie das letzte Diktat ins Feld kam (Diagnose, Selftest)
    enum InsertMethod: String, Sendable { case directAX, commandV, clipboard }
    private(set) static var lastInsertMethod: InsertMethod?

    /// Schreibt `text` ins Pasteboard und gibt dessen changeCount zurueck. `transient` (gleich wieder weg) markiert
    /// immer auch `concealed`; `concealed` allein: bleibt liegen, aber kein Verlaufs-Eintrag.
    /// Private Inhalte (`transient`/`concealed`) bleiben auf diesem Mac (`.currentHostOnly`: kein Universal Clipboard).
    @discardableResult
    static func write(_ text: String, to pb: NSPasteboard, transient: Bool, concealed: Bool = false) -> Int {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if transient { item.setData(Data(), forType: transientType) }
        if transient || concealed { item.setData(Data(), forType: concealedType) }
        let count = (transient || concealed) ? pb.prepareForNewContents(with: .currentHostOnly) : pb.clearContents()
        return pb.writeObjects([item]) && pb.changeCount == count ? count : -1
    }

    /// Schreibt PNG-Bilddaten (ohne text/plain) ins Pasteboard, z. B. für echtes Bild-Attachment im T3-Composer.
    @discardableResult
    static func writeImage(_ pngData: Data, to pb: NSPasteboard, transient: Bool) -> Int {
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        if transient { item.setData(Data(), forType: transientType) }
        let count = pb.clearContents()
        return pb.writeObjects([item]) && pb.changeCount == count ? count : -1
    }

    /// Multi-Representation App-Shot für ein einzelnes ⌘V in T3 Code (und anderen Apps + Raycast):
    /// `public.png` (echtes Bild-Attachment) + `public.utf8-plain-text` (Transkript & Kontext) + `public.html`
    /// (`<img>` + Text -> T3 Codes `onPaste` erkennt `image-and-text` und fügt Bild-Thumbnail UND Text gleichzeitig ein!).
    @discardableResult
    static func writeAppShot(text: String, pngData: Data?, to pb: NSPasteboard, transient: Bool = false) -> Int {
        guard let pngData, !pngData.isEmpty else {
            return write(text, to: pb, transient: transient)
        }
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        item.setString(text, forType: .string)
        let html = appShotHTML(text: text, pngData: pngData)
        item.setString(html, forType: .html)
        if transient { item.setData(Data(), forType: transientType) }
        let count = pb.clearContents()
        return pb.writeObjects([item]) && pb.changeCount == count ? count : -1
    }

    /// HTML mit `<img>` und Text, damit T3 Codes `dse(html)` exakt `image-and-text` meldet (und Rich-Text-Apps das Bild zeigen).
    static func appShotHTML(text: String, pngData: Data) -> String {
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\n", with: "<br>")
        // Bis 3 MB echtes PNG inline (klappt auch in Notes/Mail); darüber 1×1-GIF-Tag (T3 liest das echte PNG aus public.png)
        let src: String
        if pngData.count <= 3_000_000 {
            src = "data:image/png;base64,\(pngData.base64EncodedString())"
        } else {
            src = "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"
        }
        return "<img src=\"\(src)\" alt=\"App-Shot\" /><p>\(escaped)</p>"
    }

    /// `directAX`: zuerst `insertDirectAX` (kein ⌘V); mit `keepInClipboard` liegt der Text danach trotzdem normal in der
    /// Zwischenablage (Raycast-Verlauf bleibt Wahrheit), ohne nur per AX. `incognito`: wie Direct AX, nie im Pasteboard
    /// liegen lassen (`keepInClipboard` gilt dann nicht), alles Transient + Concealed + nur dieser Mac.
    /// `verify`: nach ⌘V prüfen, ob ein natives Feld den Text bekommen hat (`DeliveryProbe`), sonst `.notDelivered`.
    /// Die alte Zwischenablage kommt nach `restoreDelay(…)` zurück: Electron/Chromium/Browser lesen ⌘V verzögert.
    static func paste(_ text: String, restoreDelayMs: Int, pasteEnabled: Bool, keepInClipboard: Bool,
                      directAX: Bool = false, incognito: Bool = false, verify: Bool = false,
                      app: FrontApp? = FrontApp.current()) async -> PasteResult {
        let pb = NSPasteboard.general
        guard pasteEnabled, accessibilityTrusted else {
            write(text, to: pb, transient: false, concealed: incognito)   // muss liegen bleiben, sonst ist der Text weg
            lastInsertMethod = .clipboard
            return .clipboardOnly
        }
        if directAX || incognito, insertDirectAX(text) {
            lastInsertMethod = .directAX
            if keepInClipboard && !incognito { write(text, to: pb, transient: false) }
            return .pasted
        }
        lastInsertMethod = .commandV
        let probe = verify ? DeliveryProbe.begin() : nil
        if keepInClipboard && !incognito {
            write(text, to: pb, transient: false)
            sendCommandV()
            if let probe, !(await probe.changed()) { return .notDelivered }
            return .pasted
        }
        let snapshot = PasteboardSnapshot(pb)
        let ours = write(text, to: pb, transient: true)
        sendCommandV()
        scheduleRestore(snapshot, to: pb, ours: ours, delayMs: restoreDelay(setting: restoreDelayMs, app: app))
        if let probe, !(await probe.changed()) { return .notDelivered }
        return .pasted
    }

    /// zuletzt gewähltes Fenster bis zum Zurücklegen (Diagnose, Selftest)
    private(set) static var lastRestoreDelayMs: Int?

    /// Wartezeit vor dem Zurücklegen für die Ziel-App (`ClipboardRestorePolicy`): native Apps die Einstellung,
    /// Electron/Chromium/Browser mindestens 380 ms. Bekannte Bundle-IDs entscheiden ohne Blick ins Bundle, sonst
    /// einmal je App (`ContextCapture.frameworkCache`).
    static func restoreDelay(setting: Int, app: FrontApp?) -> Int {
        ClipboardRestorePolicy.delayMs(setting: setting, bundleID: app?.bundleID,
                                       chromiumFramework: app.map(ContextCapture.isChromiumBased) ?? false)
    }

    /// Alte Zwischenablage nach `delayMs` zurücklegen, aber nur, wenn sie noch Tells eigener Stand ist: hat der Nutzer
    /// inzwischen selbst kopiert (`changeCount` anders), bleibt seine Kopie. Rückgabe: zurückgelegt ja/nein.
    @discardableResult
    static func scheduleRestore(_ snapshot: PasteboardSnapshot, to pb: NSPasteboard, ours: Int, delayMs: Int) -> Task<Bool, Never> {
        lastRestoreDelayMs = delayMs
        return Task { @MainActor in
            if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
            guard ClipboardRestorePolicy.shouldRestore(currentChangeCount: pb.changeCount, ours: ours) else { return false }
            snapshot.restore(to: pb)
            return true
        }
    }

    /// Nur in die Zwischenablage (Passwortfeld, Ziel stimmt nicht mehr). `concealed`: kein Eintrag in Verlaufs-Apps.
    static func copyOnly(_ text: String, concealed: Bool) {
        write(text, to: .general, transient: false, concealed: concealed)
        lastInsertMethod = .clipboard
    }

    // MARK: Direct AX Insert

    /// Apps, in denen `AXSelectedText` setzen oft „success“ meldet, ohne (sofort) einzufügen: Chromium/Electron
    /// übernehmen den Wert asynchron, eine Rücklese-Prüfung sähe „unverändert“ und ⌘V würde doppelt einfügen.
    static func directAXUnsupported(_ app: FrontApp?) -> Bool {
        guard let app else { return true }
        if ModeTable.isTerminal(app.bundleID) { return true }   // Terminals haben kein AXSelectedText-Feld
        return ContextCapture.isChromiumBased(app)
    }

    /// Text an der Cursor-Position einsetzen (ersetzt eine Auswahl), ganz ohne Pasteboard. true nur, wenn das Feld
    /// den Text nachweislich hat: natives, nicht sicheres Textfeld, `AXSelectedText` setzbar, `AXValue` vorher und
    /// nachher lesbar und verändert. Unverändert -> false (dann gefahrlos ⌘V, es wurde nichts eingefügt).
    static func insertDirectAX(_ text: String, target: AXUIElement? = nil, app: FrontApp? = FrontApp.current()) -> Bool {
        guard accessibilityTrusted, !text.isEmpty, !directAXUnsupported(app),
              let el = target ?? ContextCapture.focusedElement(), !ContextCapture.isSecure(el) else { return false }
        AXUIElementSetMessagingTimeout(el, 0.15)
        var roleRef: CFTypeRef?
        let role = AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success ? roleRef as? String : nil
        guard let role, ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) else { return false }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(el, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue else {
            return false
        }
        // ohne lesbaren Wert keine Prüfung möglich: lieber ⌘V als ein unsicheres „hat geklappt“
        guard let before = ContextCapture.value(of: el, timeout: 0.15), before.utf16.count <= 200_000 else { return false }
        guard AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success else { return false }
        guard let after = ContextCapture.value(of: el, timeout: 0.15) else { return true }   // gesetzt, nur nicht lesbar: nie doppelt
        return after != before
    }

    /// Enter senden (Shift beim Loslassen: einfügen + abschicken)
    static func sendReturn() {
        for e in returnEvents() { e.post(tap: .cghidEventTap) }
    }

    static func sendCommandV() {
        for e in commandVEvents() { e.post(tap: .cghidEventTap) }
    }

    /// Markierung in `eventSourceUserData`: unser eigener TriggerMonitor lässt solche Events sofort durch.
    nonisolated static let eventTag: Int64 = 0x5357_5752   // „SWWR“

    nonisolated static func isOwn(_ e: CGEvent) -> Bool { e.getIntegerValueField(.eventSourceUserData) == eventTag }

    /// Events bauen, nicht senden (im Selftest prüfbar).
    nonisolated static func returnEvents() -> [CGEvent] { keyEvents(36, flags: []) }
    nonisolated static func commandVEvents() -> [CGEvent] { keyEvents(9, flags: .maskCommand) }

    nonisolated private static func keyEvents(_ key: CGKeyCode, flags: CGEventFlags) -> [CGEvent] {
        let src = CGEventSource(stateID: .hidSystemState)
        return [true, false].compactMap { down in
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down) else { return nil }
            if !flags.isEmpty { e.flags = flags }
            e.setIntegerValueField(.eventSourceUserData, value: eventTag)
            return e
        }
    }
}
