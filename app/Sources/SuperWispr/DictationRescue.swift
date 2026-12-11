import AppKit
import TellCore
import ApplicationServices

/// Warum ein fertiges Diktat nicht eingefügt, sondern gerettet wurde (Reliability P0 #5).
enum RescueReason: String, Sendable, Equatable {
    /// nach dem Loslassen in eine andere App gewechselt: nie am falschen Ziel einfügen
    case appSwitched
    /// Passwortfeld / Secure Input
    case secureField
    /// ⌘V kam nachweislich nicht an (Feldwert unverändert)
    case notDelivered
    /// Während des ersten Modell-Downloads diktiert und nach dem Laden automatisch nachgeholt
    case modelWasLoading

    /// Bedienungshilfen und Verlauf (die Pille zeigt nur „Diktat gesichert“)
    var detail: String {
        switch self {
        case .appSwitched: return "App gewechselt"
        case .secureField: return "Passwortfeld"
        case .notDelivered: return "Einfügen kam nicht an"
        case .modelWasLoading: return "Nach Modellstart nachgeholt"
        }
    }
}

/// Merkt sich nicht-private Aufnahmen, die diktiert wurden, während das Sprachmodell beim Start noch lud.
/// Sobald das Modell bereit ist, holt `AppController` sie automatisch nach (ohne in ein fremdes Fenster einzufügen).
struct PendingModelCatchup: Sendable {
    struct Item: Equatable, Sendable {
        var url: URL
        var app: String?
        var mode: String
        var queuedAt: Date
    }

    static let maxItems = 5
    static let maxAge: TimeInterval = 600
    private(set) var items: [Item] = []

    var isEmpty: Bool { items.isEmpty }

    mutating func enqueue(url: URL, app: String?, mode: String, now: Date = Date()) {
        let key = url.standardizedFileURL
        items.removeAll { $0.url.standardizedFileURL == key || now.timeIntervalSince($0.queuedAt) > Self.maxAge }
        items.append(Item(url: key, app: app, mode: mode, queuedAt: now))
        if items.count > Self.maxItems {
            items.removeFirst(items.count - Self.maxItems)
        }
    }

    mutating func takeEligible(now: Date = Date(),
                               exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
                               isDone: (URL) -> Bool = {
                                   $0.lastPathComponent.hasSuffix(".done.wav")
                                       || FileManager.default.fileExists(atPath: $0.deletingPathExtension().appendingPathExtension("done.wav").path)
                               }) -> [Item] {
        let all = items
        items.removeAll()
        return all.filter { item in
            now.timeIntervalSince(item.queuedAt) <= Self.maxAge && exists(item.url) && !isDone(item.url)
        }
    }

    mutating func clear() { items.removeAll() }
}

/// Geschützter Rettungs-Puffer für genau ein Diktat: nur im Speicher, nie in der Zwischenablage, bis der Nutzer es
/// bewusst einfügt (Klick, ⌃⌥V). Private Diktate (Passwortfeld, Inkognito, ausgeschlossene App) verfallen nach 10 min
/// und enden mit dem Prozess; normale stehen zusätzlich im Verlauf.
@MainActor
final class RescueBuffer {
    struct Item: Equatable, Sendable {
        var text: String
        var isPrivate: Bool
        var reason: RescueReason
        var at: Date
    }

    static let privateLifetime: TimeInterval = 600
    private var item: Item?

    func keep(_ text: String, isPrivate: Bool, reason: RescueReason, now: Date = Date()) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        item = Item(text: text, isPrivate: isPrivate, reason: reason, at: now)
    }

    func current(now: Date = Date()) -> Item? {
        if let i = item, i.isPrivate, now.timeIntervalSince(i.at) > Self.privateLifetime { item = nil }
        return item
    }

    /// Herausnehmen (genau einmal einfügen)
    func take(now: Date = Date()) -> Item? {
        let i = current(now: now)
        item = nil
        return i
    }

    func clear() { item = nil }
}

/// Eben eingefügten Text gezielt ersetzen oder markieren, ohne die Zwischenablage zu brauchen: zuerst über AX
/// (Text links vom Cursor muss exakt dem Eingefügten entsprechen, sonst passiert nichts), sonst über ⇧← und Einfügen.
/// Für `Wörtlich` (Snippet), `Original` (Chamäleon) und die stehende Markierung nach dem Voice-Edit (D-007).
@MainActor
enum TextReplacer {
    /// Mehr Zeichen markiert Tell nie per Tastatur (danach wäre ⇧← zu langsam und zu unsicher)
    static let keyboardLimit = 1_500

    /// Wo steht `inserted` direkt links vom Cursor? (UTF-16, rein, testbar). nil = Feld wurde inzwischen geändert.
    nonisolated static func rangeOfJustInserted(_ inserted: String, value: String, cursor: Int) -> NSRange? {
        let ns = value as NSString
        let len = (inserted as NSString).length
        guard len > 0, cursor >= len, cursor <= ns.length else { return nil }
        let r = NSRange(location: cursor - len, length: len)
        return ns.substring(with: r) == inserted ? r : nil
    }

    /// Nur ein Anhängsel fehlt (z. B. der Schlusspunkt kommt zurück): dann reicht es, den Rest am Cursor einzufügen.
    nonisolated static func appendOnly(from inserted: String, to replacement: String) -> String? {
        guard replacement.count > inserted.count, replacement.hasPrefix(inserted) else { return nil }
        return String(replacement.dropFirst(inserted.count))
    }

    /// Ersetzt den eben eingefügten Text. `app`: Bundle-ID beim Einfügen (vorne muss noch dieselbe sein).
    static func replaceJustInserted(_ inserted: String, with replacement: String, app: String?,
                                    paste: @MainActor (String) async -> PasteResult) async -> Bool {
        guard inserted != replacement, let front = FrontApp.current(), front.bundleID == app, !ContextCapture.secureNow() else { return false }
        if let tail = appendOnly(from: inserted, to: replacement) {
            return await paste(tail) == .pasted
        }
        if ModeTable.isTerminal(app) { return false }   // ⇧← markiert im Terminal nichts
        if !ContextCapture.isChromiumBased(front), select(inserted, viaAXIn: front) {
            if Paster.insertDirectAX(replacement, app: front) { return true }
            return await paste(replacement) == .pasted
        }
        guard selectByKeyboard(inserted) else { return false }
        return await paste(replacement) == .pasted
    }

    /// Nach dem Voice-Edit: neuen Text markiert lassen, damit „noch kürzer“ direkt weiterarbeitet.
    @discardableResult
    static func selectJustInserted(_ inserted: String, app: String?) -> Bool {
        guard let front = FrontApp.current(), front.bundleID == app, !ModeTable.isTerminal(app), !ContextCapture.secureNow() else { return false }
        if !ContextCapture.isChromiumBased(front), select(inserted, viaAXIn: front) { return true }
        return selectByKeyboard(inserted)
    }

    private static func select(_ inserted: String, viaAXIn app: FrontApp) -> Bool {
        guard Paster.accessibilityTrusted, let el = ContextCapture.focusedElement(), !ContextCapture.isSecure(el) else { return false }
        let (value, range) = ContextCapture.cursorState(of: el)
        guard let value, let range, range.length == 0,
              let r = rangeOfJustInserted(inserted, value: value, cursor: range.location) else { return false }
        guard ContextCapture.setSelectedRange(el, CFRange(location: r.location, length: r.length)) else { return false }
        // gegenprüfen: hat das Feld die Auswahl wirklich übernommen?
        return ContextCapture.cursorState(of: el).range.map { $0.location == r.location && $0.length == r.length } ?? false
    }

    private static func selectByKeyboard(_ inserted: String) -> Bool {
        let n = inserted.count
        guard Paster.accessibilityTrusted, n > 0, n <= keyboardLimit else { return false }
        for e in shiftLeftEvents(count: n) { e.post(tap: .cghidEventTap) }
        return true
    }

    /// ⇧← als markierte eigene Events (im Selftest nur gebaut, nie gesendet)
    nonisolated static func shiftLeftEvents(count: Int) -> [CGEvent] {
        let src = CGEventSource(stateID: .hidSystemState)
        var out: [CGEvent] = []
        for _ in 0..<max(0, count) {
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 123, keyDown: down) else { continue }
                e.flags = .maskShift
                e.setIntegerValueField(.eventSourceUserData, value: Paster.eventTag)
                out.append(e)
            }
        }
        return out
    }
}

/// Bestätigung nach ⌘V: Bei nativen Feldern mit lesbarem Wert prüft Tell, ob sich das Feld geändert hat. Unverändert
/// = nachweislich nicht angekommen (dann retten, kein Return). Chromium/Electron melden Werte verzögert, Terminals
/// gar nicht: dort bleibt die Zustellung „unbekannt“ und gilt wie bisher als eingefügt.
@MainActor
struct DeliveryProbe {
    let element: AXUIElement
    let before: String

    static func begin() -> DeliveryProbe? {
        guard Paster.accessibilityTrusted, let app = FrontApp.current(), !Paster.directAXUnsupported(app),
              let el = ContextCapture.focusedElement(), !ContextCapture.isSecure(el),
              let v = ContextCapture.value(of: el, timeout: 0.1), v.utf16.count <= 200_000 else { return nil }
        return DeliveryProbe(element: el, before: v)
    }

    /// Adaptiver Poll-Takt (2 → 4 → 8 → 15 ms): native Apps verarbeiten ⌘V in 1–3 ms, statt blind 15 ms zu warten.
    static func pollDelayMs(attempt: Int) -> Int {
        switch attempt {
        case 0: return 2
        case 1: return 4
        case 2: return 8
        default: return 15
        }
    }

    /// true = Feld hat sich geändert, false = nach `timeoutMs` unverändert
    func changed(timeoutMs: Int = 350) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        var attempt = 0
        while Date() < deadline {
            let wait = Self.pollDelayMs(attempt: attempt)
            attempt += 1
            try? await Task.sleep(for: .milliseconds(wait))
            if let now = ContextCapture.value(of: element, timeout: 0.1), now != before { return true }
        }
        // unlesbar geworden = nicht sicher gescheitert
        return ContextCapture.value(of: element, timeout: 0.1) == nil
    }
}
