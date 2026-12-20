import AppKit
import ImageIO
import ApplicationServices
import TellCore

/// Was Tell von einer Zwischenablage braucht. Prüfungen nehmen eine im Speicher: Der Ablage-Dienst des Macs kann
/// minutenlang auf ein anderes Gerät warten (Universal Clipboard).
protocol Clipboard: AnyObject {
    var name: NSPasteboard.Name { get }
    var changeCount: Int { get }
    var types: [NSPasteboard.PasteboardType]? { get }
    var pasteboardItems: [NSPasteboardItem]? { get }
    @discardableResult func clearContents() -> Int
    @discardableResult func prepareForNewContents(with options: NSPasteboard.ContentsOptions) -> Int
    @discardableResult func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool
}
extension NSPasteboard: Clipboard {}

/// Text und Bilder als Rich Text, im Hintergrund gebaut. Das Pasteboard hält den Lieferanten, bis der Inhalt ersetzt wird.
final class AppShotRTFD: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let done = DispatchGroup()
    private var data: Data?   // geschrieben vor `leave`, gelesen nach `wait`

    init(text: String, images: [URL]) {
        super.init()
        DispatchQueue.global(qos: .userInitiated).async(group: done) { [self] in
            data = Self.package(text: text, images: images)
        }
    }

    /// RTFD von Hand: `NSAttributedString.rtfd` entpackt jedes Bild, nur um seine Größe zu notieren (100 ms je Foto,
    /// nach einem Neustart mehrere Sekunden). Die Größe steht im Dateikopf, die Bilddatei geht unverändert mit.
    static func package(text: String, images: [URL]) -> Data? {
        let plain = NSAttributedString(string: text + "\n")
        guard var rtf = plain.rtf(from: NSRange(location: 0, length: plain.length)), let end = rtf.lastIndex(of: UInt8(ascii: "}")) else { return nil }
        rtf.removeSubrange(end...)
        let root = FileWrapper(directoryWithFileWrappers: [:])
        for url in images {
            guard let data = try? Data(contentsOf: url), let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = p[kCGImagePropertyPixelWidth] as? Double, let h = p[kCGImagePropertyPixelHeight] as? Double else { continue }
            let dpi = p[kCGImagePropertyDPIWidth] as? Double ?? 72, twips = 20 * 72 / max(1, dpi)
            let name = root.addRegularFile(withContents: data, preferredFilename: url.lastPathComponent)
            rtf.append(Data("{{\\NeXTGraphic \(name) \\width\(Int(w * twips)) \\height\(Int(h * twips))\n}".utf8))
            rtf.append(0xAC)   // Platzhalter, den AppKit an der Stelle des Bildes erwartet
            rtf.append(Data("}\\\n".utf8))
        }
        rtf.append(UInt8(ascii: "}"))
        root.addRegularFile(withContents: rtf, preferredFilename: "TXT.rtf")
        return root.serializedRepresentation
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        done.wait()
        if let data { item.setData(data, forType: type) }
    }
}

/// Voller Schnappschuss eines Pasteboards: jedes Item mit jedem Typ.
/// Enthält ein Item bereits verlustfreies `public.png`, entfällt das redundante unkomprimierte `public.tiff`
/// (bei Retina-Screenshots 10–50× größer; macOS synthetisiert TIFF bei Bedarf verlustfrei aus PNG).
struct PasteboardSnapshot {
    /// Universal Clipboard kennzeichnet eine vom iPhone/iPad übernommene Kopie mit diesem Typ.
    static let remoteType = NSPasteboard.PasteboardType("com.apple.is-remote-clipboard")
    let items: [[(type: NSPasteboard.PasteboardType, data: Data)]]
    /// Der Schnappschuss stammt von einem anderen Gerät (Universal Clipboard). Er darf nie als lokaler Inhalt
    /// zurückgeschrieben werden; die Daten werden dafür gar nicht erst abgeholt.
    let isRemote: Bool

    /// Eine bewusst kopierte private Rettung darf nach einer weiteren Übergabe nicht wieder auftauchen.
    init() { items = []; isRemote = false }

    init(_ pb: any Clipboard) {
        if pb.types?.contains(Self.remoteType) == true {
            items = []
            isRemote = true
            return
        }
        isRemote = false
        items = (pb.pasteboardItems ?? []).map { item in
            let types = item.types
            let skipRedundantTIFF = types.contains(.png)
            return types.compactMap { t in
                if skipRedundantTIFF && t == .tiff { return nil }
                return item.data(forType: t).map { (t, $0) }
            }
        }
    }

    static func isRemoteClipboard(_ pb: any Clipboard) -> Bool { pb.types?.contains(remoteType) == true }

    func restore(to pb: any Clipboard) {
        // Eine fremde Remote-Kopie (gerade vom iPhone/iPad gekommen) nie überschreiben und einen Remote-Schnappschuss
        // nie als lokalen Inhalt zurückspielen.
        guard !isRemote, !Self.isRemoteClipboard(pb) else { return }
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

/// Wenn zwei temporäre Kopien überlappen, gehört zur zweiten weiterhin das Original vor der ersten.
/// Bei einer fremden Änderung beginnt eine neue Folge. Werte liegen nur bis zur Rückgabe im Speicher.
struct PendingClipboard<Value> {
    private var entries: [String: (count: Int, original: Value)] = [:]

    func original(board: String, count: Int, snapshot: () -> Value) -> Value {
        if let entry = entries[board], entry.count == count { return entry.original }
        return snapshot()
    }

    mutating func remember(_ original: Value, board: String, ours: Int) {
        guard ours >= 0 else { return }
        entries[board] = (ours, original)
    }

    mutating func finish(board: String, ours: Int, current: Int) -> Value? {
        guard let entry = entries[board], entry.count == ours else { return nil }
        entries.removeValue(forKey: board)
        return ClipboardRestorePolicy.shouldRestore(currentChangeCount: current, ours: ours) ? entry.original : nil
    }
}

enum PasteResult: Sendable {
    case pasted, clipboardOnly
    /// ⌘V wurde gesendet, aber das Feld ließ sich nicht per AX verifizieren (Chromium/Electron/Terminal).
    /// Der Text muss im flüchtigen Rettungs-Puffer bleiben.
    case sentUnconfirmed
    /// Keine verlässliche eigene Kopie. Es wurde kein ⌘V ausgelöst.
    case clipboardChanged
    /// Schreibversuch ohne Bestätigung. Auch ein später Erfolg ist möglich.
    case notDelivered
    /// Ohne automatisches Einfügen entscheidet der Nutzer über die private Kopie.
    case privateCopyRequired

    /// 3-stufige Klassifikation des Paster-Ergebnisses: bestätigt, gesendet-unbestätigt oder fehlgeschlagen.
    enum Outcome: Sendable, Equatable {
        case confirmed
        case sentUnconfirmed
        case failed
    }

    var outcome: Outcome {
        switch self {
        case .pasted: return .confirmed
        case .sentUnconfirmed: return .sentUnconfirmed
        case .clipboardOnly, .clipboardChanged, .notDelivered, .privateCopyRequired: return .failed
        }
    }

    var rescueReason: RescueReason? {
        switch self {
        case .pasted, .clipboardOnly: return nil
        case .sentUnconfirmed, .notDelivered: return .notDelivered
        case .clipboardChanged: return .clipboardChanged
        case .privateCopyRequired: return .privateCopyRequired
        }
    }
}

@MainActor
enum Paster {
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    /// nspasteboard.org: sensibler Inhalt, Verlaufs-Apps (Raycast, Paste, Maccy) speichern und zeigen ihn nicht
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    static var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    /// Grenze zum System. Prüfungen setzen eine eigene Ablage und ein eigenes Feld ein: keine Tasten, nie die echte Zwischenablage.
    @MainActor struct System {
        var board: any Clipboard
        var trusted: @MainActor () -> Bool = { Paster.accessibilityTrusted }
        var direct: @MainActor (String, FrontApp?) async -> PasteResult? = { await Paster.insertDirectAX($0, app: $1) }
        var probe: @MainActor (String, FrontApp?) -> DeliveryProbe? = { DeliveryProbe.begin(text: $0, app: $1) }
        var commandV: @MainActor () -> Void = { Paster.sendCommandV() }
    }
    /// Nur Prüfungen setzen das; nil = die Zwischenablage des Macs
    static var testSystem: System?
    static var system: System { testSystem ?? System(board: NSPasteboard.general) }

    /// Wie das letzte Diktat ins Feld kam (Diagnose, Selftest)
    enum InsertMethod: String, Sendable { case directAX, commandV, clipboard }
    private(set) static var lastInsertMethod: InsertMethod?

    /// Schreibt `text` ins Pasteboard und gibt dessen changeCount zurueck. `transient` (gleich wieder weg) markiert
    /// immer auch `concealed`; `concealed` allein: bleibt liegen, aber kein Verlaufs-Eintrag.
    /// Private Inhalte (`transient`/`concealed`) und `hostOnly` bleiben auf diesem Mac (`.currentHostOnly`: kein Universal Clipboard).
    @discardableResult
    static func write(_ text: String, to pb: any Clipboard, transient: Bool, concealed: Bool = false, hostOnly: Bool = false) -> Int {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string) else { return -1 }
        if transient, !item.setData(Data(), forType: transientType) { return -1 }
        if transient || concealed, !item.setData(Data(), forType: concealedType) { return -1 }
        let count = (transient || concealed || hostOnly) ? pb.prepareForNewContents(with: .currentHostOnly) : pb.clearContents()
        return pb.writeObjects([item]) && pb.changeCount == count ? count : -1
    }

    /// Schreibt PNG-Bilddaten (ohne text/plain) ins Pasteboard, z. B. für echtes Bild-Attachment im T3-Composer.
    @discardableResult
    static func writeImage(_ pngData: Data, to pb: any Clipboard, transient: Bool) -> Int {
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        if transient { item.setData(Data(), forType: transientType) }
        let count = pb.prepareForNewContents(with: .currentHostOnly)
        return pb.writeObjects([item]) && pb.changeCount == count ? count : -1
    }

    /// Multi-Representation App-Shot für ein einzelnes ⌘V in T3 Code (und anderen Apps + Raycast):
    /// `public.png` (echtes Bild-Attachment) + `public.utf8-plain-text` (Transkript & Kontext) + `public.html`
    /// (`<img>` + Text -> T3 Codes `onPaste` erkennt `image-and-text` und fügt Bild-Thumbnail UND Text gleichzeitig ein!).
    @discardableResult
    static func writeAppShot(text: String, pngData: Data?, to pb: any Clipboard, transient: Bool = false) -> Int {
        guard let pngData, !pngData.isEmpty else {
            return write(text, to: pb, transient: transient, hostOnly: true)
        }
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        item.setString(text, forType: .string)
        let html = appShotHTML(text: text, pngData: pngData)
        item.setString(html, forType: .html)
        if transient { item.setData(Data(), forType: transientType) }
        let count = pb.prepareForNewContents(with: .currentHostOnly)
        return pb.writeObjects([item]) && pb.changeCount == count ? count : -1
    }

    /// App-Shot mit beliebig vielen Dateien. Chromium-Apps nehmen davon die Dateien, Klartextfelder den Text und native
    /// Rich-Text-Felder (Mail, Notizen) über RTFD beides in einem ⌘V.
    @discardableResult
    static func writeFiles(text: String, files: [URL], to pb: any Clipboard, transient: Bool = false) -> Int {
        guard let first = files.first else { return write(text, to: pb, transient: transient) }
        let items = files.map { url -> NSPasteboardItem in
            let i = NSPasteboardItem()
            i.setString(url.absoluteString, forType: .fileURL)
            return i
        }
        items[0].setString(text, forType: .string)
        let images = files.filter { $0.pathExtension != "md" && !$0.lastPathComponent.contains("Ausschnitte") }
        let bytes = images.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        if first.isFileURL, !images.isEmpty, bytes <= 40_000_000 {
            // Bis 40 MB: vorbereitet wird nebenher, geliefert erst, wenn ein Ziel es verlangt
            items[0].setDataProvider(AppShotRTFD(text: text, images: images), forTypes: [.rtfd])
        }
        if transient {
            for item in items {
                guard item.setData(Data(), forType: transientType),
                      item.setData(Data(), forType: concealedType) else { return -1 }
            }
        }
        let count = transient ? pb.prepareForNewContents(with: .currentHostOnly) : pb.clearContents()
        return pb.writeObjects(items) && pb.changeCount == count ? count : -1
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

    /// `keepInClipboard`: normal in die Zwischenablage (Raycast-Verlauf) und ⌘V; der Text bleibt dort, auch wenn das Feld
    /// ihn nicht bestätigt. Sonst zuerst `insertDirectAX` ohne Zwischenablage, ⌘V nur als Ausweg.
    /// `incognito`: nie im Pasteboard liegen lassen (`keepInClipboard` gilt dann nicht), alles
    /// Transient + Concealed + nur dieser Mac. `hostOnly`: kein Universal Clipboard, sonst wie eingestellt.
    /// `verify`: nach ⌘V prüfen, ob ein natives Feld den Text bekommen hat (`DeliveryProbe`), sonst `.notDelivered`;
    /// ohne AX-Lesemöglichkeit `.sentUnconfirmed` (⌘V gesendet, Text bleibt im Rettungs-Puffer).
    /// Die alte Zwischenablage kommt nach `restoreDelay(…)` zurück: Electron/Chromium/Browser lesen ⌘V verzögert.
    static func paste(_ text: String, restoreDelayMs: Int, pasteEnabled: Bool, keepInClipboard: Bool,
                      incognito: Bool = false, hostOnly: Bool = false, verify: Bool = false,
                      app: FrontApp? = FrontApp.current()) async -> PasteResult {
        let system = system, pb = system.board
        let insert = pasteEnabled && system.trusted()
        let keep = keepInClipboard && !incognito
        if insert, !keep, let result = await system.direct(text, app) {
            lastInsertMethod = .directAX
            return result
        }
        let probe = insert && verify ? system.probe(text, app) : nil
        let transient = insert && !keep
        let initial = pb.changeCount
        let snapshot = transient ? originalSnapshot(pb, count: initial) : nil
        lastInsertMethod = nil
        let result = handoff(insert: insert, incognito: incognito, initial: initial, count: { pb.changeCount }, writeText: {
            write(text, to: pb, transient: transient, concealed: incognito, hostOnly: hostOnly)
        }, paste: system.commandV, restore: { ours in
            if let snapshot {
                scheduleRestore(snapshot, to: pb, ours: ours, delayMs: restoreDelay(setting: restoreDelayMs, app: app))
            }
        })
        if result == .clipboardOnly { lastInsertMethod = .clipboard }
        guard result == .pasted else { return result }
        lastInsertMethod = .commandV
        guard verify else { return .pasted }
        // Ohne lesbaren AX-Beleg (Chromium/Electron/Terminal, kein Fokusfeld) ist ⌘V gesendet, aber nicht bestätigt.
        guard let probe else { return .sentUnconfirmed }
        // Adaptiver Poll: native Apps sind meist in wenigen ms bestätigt, träge Chromium-Apps behalten volle 350 ms.
        if !(await probe.confirmed(immediate: false)) { return .notDelivered }
        return .pasted
    }

    /// Zwischen Schnappschuss und Schreiben sowie direkt vor ⌘V prüfen. Eine fremde Kopie nie zurücksetzen.
    static func handoff(insert: Bool, incognito: Bool, initial: Int, count: () -> Int, writeText: () -> Int,
                        paste: () -> Void, restore: (Int) -> Void) -> PasteResult {
        // „Concealed“ ist nur ein Hinweis an Verlaufs-Apps. Ohne ⌘V gäbe es keine Wiederherstellung.
        guard insert || !incognito else { return .privateCopyRequired }
        guard count() == initial else { return .clipboardChanged }
        let ours = writeText()
        guard ours >= 0, count() == ours else { return .clipboardChanged }
        guard insert else { return .clipboardOnly }
        paste()
        restore(ours)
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

    private static var pending = PendingClipboard<PasteboardSnapshot>()

    static func originalSnapshot(_ pb: any Clipboard, count: Int) -> PasteboardSnapshot {
        pending.original(board: pb.name.rawValue, count: count) { PasteboardSnapshot(pb) }
    }

    /// Alte Zwischenablage nach `delayMs` zurücklegen, aber nur, wenn sie noch Tells eigener Stand ist: hat der Nutzer
    /// inzwischen selbst kopiert (`changeCount` anders), bleibt seine Kopie. Rückgabe: zurückgelegt ja/nein.
    @discardableResult
    static func scheduleRestore(_ snapshot: PasteboardSnapshot, to pb: any Clipboard, ours: Int, delayMs: Int) -> Task<Bool, Never> {
        lastRestoreDelayMs = delayMs
        let board = pb.name.rawValue
        pending.remember(snapshot, board: board, ours: ours)
        return Task { @MainActor in
            if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
            guard let original = pending.finish(board: board, ours: ours, current: pb.changeCount) else { return false }
            if original.isRemote {
                // Universal-Clipboard-Inhalt lässt sich nicht lokal zurückspielen. Unseren transienten privaten Text
                // aber nie liegen lassen: nur entfernen, wenn die Ablage noch uns gehört (fremde Kopie bleibt).
                guard pb.changeCount == ours else { return false }
                pb.clearContents()
                return true
            }
            original.restore(to: pb)
            return true
        }
    }

    /// Nur in die Zwischenablage (Passwortfeld, Ziel stimmt nicht mehr). `concealed`: kein Eintrag in Verlaufs-Apps.
    static func copyOnly(_ text: String, concealed: Bool) {
        write(text, to: system.board, transient: false, concealed: concealed)
        lastInsertMethod = .clipboard
    }

    /// Nach bewusstem Klick auf „Kopieren“. Private Texte: lokal, verborgen und nach 30 s wieder weg. Kein Tastendruck.
    static func copyRescue(_ text: String, isPrivate: Bool, hostOnly: Bool = false) -> Bool {
        let pb = system.board
        let ours = write(text, to: pb, transient: isPrivate, hostOnly: hostOnly)
        guard ours >= 0, pb.changeCount == ours else { return false }
        if isPrivate {
            scheduleRestore(PasteboardSnapshot(), to: pb, ours: ours, delayMs: 30_000)
        }
        return true
    }

    // MARK: Direct AX Insert

    /// Apps, in denen `AXSelectedText` setzen oft „success“ meldet, ohne (sofort) einzufügen: Chromium/Electron
    /// übernehmen den Wert asynchron, eine Rücklese-Prüfung sähe „unverändert“ und ⌘V würde doppelt einfügen.
    static func directAXUnsupported(_ app: FrontApp?) -> Bool {
        guard let app else { return true }
        if ModeTable.isTerminal(app.bundleID) { return true }   // Terminals haben kein AXSelectedText-Feld
        return ContextCapture.isChromiumBased(app)
    }

    /// nil nur vor dem Schreibversuch. Nach einem Timeout oder verzögerten Echo könnte der Text noch
    /// ankommen. Kein zweiter Versuch per ⌘V und kein automatisches Return.
    static func insertDirectAX(_ text: String, target: AXUIElement? = nil, app: FrontApp? = FrontApp.current()) async -> PasteResult? {
        guard accessibilityTrusted, !text.isEmpty, !directAXUnsupported(app),
              let el = target ?? ContextCapture.focusedElement(), !ContextCapture.isSecure(el) else { return nil }
        AXUIElementSetMessagingTimeout(el, 0.15)
        var roleRef: CFTypeRef?
        let role = AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success ? roleRef as? String : nil
        guard let role, ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) else { return nil }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(el, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue else {
            return nil
        }
        // ohne lesbaren Wert keine Prüfung möglich: lieber ⌘V als ein unsicheres „hat geklappt“
        guard let probe = DeliveryProbe.begin(text: text, element: el, app: app) else { return nil }
        return await attemptDirect(probe: probe) {
            AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success
        }
    }

    static func attemptDirect(probe: DeliveryProbe, set: () -> Bool) async -> PasteResult {
        guard !Task.isCancelled, set(), await probe.confirmed(immediate: true) else { return .notDelivered }
        return .pasted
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
