import AppKit
import TellCore
import ApplicationServices

/// Warum ein fertiges Diktat im Rettungs-Puffer liegt (Reliability P0 #5).
enum RescueReason: String, Sendable, Equatable {
    /// nach dem Loslassen in eine andere App gewechselt: nie am falschen Ziel einfügen
    case appSwitched
    /// Passwortfeld / Secure Input
    case secureField
    case clipboardChanged
    /// Das Feld hat den Schreibversuch noch nicht bestätigt.
    case notDelivered
    case privateCopyRequired
    /// Der Fokus wechselte vor dem Einfügen. Es gab noch keinen Versuch.
    case focusChanged
    /// Einfügen versucht, aber nicht sicher genug für automatisches Return.
    case sendUnconfirmed
    /// Während des ersten Modell-Downloads diktiert und nach dem Laden automatisch nachgeholt
    case modelWasLoading

    var mayAlreadyBeInserted: Bool { self == .sendUnconfirmed || self == .notDelivered }
    /// Tell hat noch nichts eingefügt, also auch noch nichts in die Zwischenablage gelegt.
    var beforeAnyPaste: Bool { self == .appSwitched || self == .focusChanged || self == .modelWasLoading }
    var copyOnly: Bool { mayAlreadyBeInserted || self == .privateCopyRequired }
    var actionTitle: String { copyOnly ? "Kopieren" : "Einfügen" }
    func message(privateUntil: String?) -> String {
        if let privateUntil {
            if self == .privateCopyRequired { return "Nicht eingefügt. Privat bis \(privateUntil)" }
            let prefix = self == .sendUnconfirmed ? "Nicht gesendet" : copyOnly ? "Feld prüfen" : "Tell-Menü"
            return "\(prefix). Privat bis \(privateUntil)"
        }
        switch self {
        case .sendUnconfirmed: return "Nicht gesendet. Feld prüfen."
        case .notDelivered: return "Feld prüfen."
        case .privateCopyRequired: return "Nicht eingefügt. Privat gesichert."
        case .clipboardChanged: return "Nicht eingefügt. Diktat gesichert."
        case .appSwitched: return "App gewechselt. Im Tell-Menü gesichert."
        case .focusChanged: return "Feld gewechselt. Im Tell-Menü gesichert."
        case .modelWasLoading: return "Diktat bereit. Im Tell-Menü gesichert."
        case .secureField: return "Privates Diktat im Tell-Menü"
        }
    }

    /// Bedienungshilfen und Verlauf
    var detail: String {
        switch self {
        case .appSwitched: return "App gewechselt"
        case .secureField: return "Passwortfeld"
        case .notDelivered: return "Einfügen unklar, bitte Feld prüfen"
        case .privateCopyRequired: return "Nur auf Wunsch für 30 Sekunden kopieren"
        case .clipboardChanged: return "Zwischenablage nicht verfügbar"
        case .focusChanged: return "Feld gewechselt"
        case .sendUnconfirmed: return "Nicht gesendet, bitte Feld prüfen"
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

/// Das Kürzel folgt nur dem jüngsten Ergebnis. Ältere Unterbrechungen bleiben gezielt über das
/// Tell-Menü zugänglich. Ein privates Diktat hat keine zweite Kopie im Verlauf.
@MainActor
final class RescueBuffer {
    struct Item: Equatable, Sendable {
        let id = UUID()
        let text: String
        let isPrivate: Bool
        var reason: RescueReason
        let at: Date

        var privateUntil: String? {
            guard isPrivate else { return nil }
            return at.addingTimeInterval(RescueBuffer.privateLifetime).formatted(.dateTime.hour().minute().second())
        }
    }

    /// Das Menü behält nur ID und neutrale Beschriftung, nie Text oder App-Namen.
    struct MenuEntry: Equatable {
        let id: UUID
        let title: String
    }

    enum Shortcut: Equatable {
        case lastPublic, saved(UUID), unavailable
    }

    nonisolated static let privateLifetime: TimeInterval = 600
    static let historyLimit = PendingModelCatchup.maxItems
    private var items: [Item] = []
    private(set) var shortcut: Shortcut = .lastPublic
    private var latestResult = Date.distantPast

    func keep(_ text: String, isPrivate: Bool, reason: RescueReason, now: Date = Date(), queuedAt: Date? = nil) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        prune(now)
        let at = isPrivate ? now : (queuedAt ?? now)
        let item = Item(text: text, isPrivate: isPrivate, reason: reason, at: at)
        // Ein beim Modellstart nachgeholter Satz gehört zu seiner Aufnahmezeit.
        let position = items.firstIndex(where: { $0.at > at }) ?? items.endIndex
        items.insert(item, at: position)
        if queuedAt == nil || at > latestResult {
            latestResult = at
            shortcut = .saved(item.id)
        }
        if isPrivate {
            // Auch ohne erneuten Aufruf freigeben. Die Aufgabe hält ausschließlich die ID.
            let id = item.id
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(RescueBuffer.privateLifetime))
                self?.remove(id)
            }
        } else if items.lazy.filter({ !$0.isPrivate }).count > Self.historyLimit,
                  let oldest = items.firstIndex(where: { !$0.isPrivate }) {
            items.remove(at: oldest)
        }
    }

    private func prune(_ now: Date) {
        items.removeAll { $0.isPrivate && now.timeIntervalSince($0.at) >= Self.privateLifetime }
        if case .saved(let id) = shortcut, !items.contains(where: { $0.id == id }) { shortcut = .unavailable }
    }

    func current(now: Date = Date()) -> Item? {
        prune(now)
        guard case .saved(let id) = shortcut else { return nil }
        return items.first { $0.id == id }
    }

    func menuEntries(now: Date = Date()) -> [MenuEntry] {
        prune(now)
        return items.reversed().enumerated().map { index, item in
            let time = item.at.formatted(.dateTime.hour().minute().second())
            let detail = item.privateUntil.map { "Privat bis \($0)" } ?? item.reason.detail
            return MenuEntry(id: item.id, title: "\(index + 1).  \(time)    \(detail)")
        }
    }

    enum Action: Equatable {
        case unavailable, offerCopy, copied(isPrivate: Bool), copyFailed, insert(Item)
    }

    /// Das Menü kopiert genau die gewählte ID. Kein Einfügen in das inzwischen aktive Fenster.
    func copySaved(id: UUID, now: Date = Date(), copy: (String, Bool) -> Bool) -> Action {
        prune(now)
        guard let item = items.first(where: { $0.id == id }) else { return .unavailable }
        return copy(item.text, item.isPrivate) ? .copied(isPrivate: item.isPrivate) : .copyFailed
    }

    func recover(buttonID: UUID?, copy: (String, Bool) -> Bool) -> Action {
        guard let item = current(), buttonID == nil || buttonID == item.id else { return .unavailable }
        guard item.reason.copyOnly else { return .insert(item) }
        guard buttonID != nil else { return .offerCopy }
        return copySaved(id: item.id, copy: copy)
    }

    func didDeliver(isPrivate: Bool = false, now: Date = Date()) {
        latestResult = now
        shortcut = isPrivate ? .unavailable : .lastPublic
    }

    func updateReason(id: UUID, to reason: RescueReason) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].reason = reason
    }

    /// „Steht schon da“: kein zweites Einfügen über den Umweg des letzten Verlaufs-Eintrags.
    @discardableResult
    func dismiss(id: UUID) -> Bool {
        guard let item = current(), item.id == id, item.reason.mayAlreadyBeInserted else { return false }
        if item.isPrivate {
            // Der einzige Text bleibt bis zum Ablauf über das Menü erreichbar.
            shortcut = .unavailable
        } else {
            remove(id)
        }
        return true
    }

    private func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        if shortcut == .saved(id) { shortcut = .unavailable }
    }

    func take(now: Date = Date()) -> Item? {
        guard let item = current(now: now) else { return nil }
        remove(item.id)
        return item
    }

    func clear() {
        items.removeAll()
        latestResult = .distantPast
        shortcut = .unavailable
    }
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
            if let result = await Paster.insertDirectAX(replacement, app: front) { return result == .pasted }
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

/// Ein natives Feld beim Loslassen festhalten. Nur Return braucht zusätzlich den exakten Feldwert.
/// Die Identität stammt vom Loslassen, die erwartete Änderung aus der Auswahl unmittelbar vor dem Einfügen.
@MainActor
struct ReturnTarget {
    let focused: () -> Bool
    let state: () -> (value: String?, range: CFRange?)

    static func capture() -> ReturnTarget? {
        guard Paster.accessibilityTrusted, let app = FrontApp.current(), !Paster.directAXUnsupported(app),
              let field = ContextCapture.focusedElement() else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(field, &pid) == .success, pid == app.pid else { return nil }
        return ReturnTarget(focused: {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid,
                  let current = ContextCapture.focusedElement() else { return false }
            return CFEqual(current, field)
        }, state: {
            guard !ContextCapture.isSecureInputRelevantNow(pid: app.pid), !ContextCapture.isSecure(field) else {
                return (nil, nil)
            }
            return ContextCapture.cursorState(of: field)
        })
    }

    func confirmation(for text: String) -> (() -> Bool)? {
        let snapshot = state()
        guard let before = snapshot.value,
              let expected = DeliveryProbe.expectedValue(before: before, range: snapshot.range, text: text) else { return nil }
        return {
            guard self.focused(), let value = self.state().value, value == expected else { return false }
            return self.focused()
        }
    }
}

/// Exakter Ersatz der Auswahl in einem lesbaren nativen Feld. Den Inhalt nur während dieses
/// Einfügeversuchs halten. Keine Feldwerte im Rettungspuffer, im Menü oder in der Diagnose.
@MainActor
struct DeliveryProbe {
    let before: String
    let expected: String?
    let read: () -> String?

    init(before: String, range: CFRange?, text: String, read: @escaping () -> String?) {
        self.before = before
        expected = Self.expectedValue(before: before, range: range, text: text)
        self.read = read
    }

    static func expectedValue(before: String, range: CFRange?, text: String) -> String? {
        guard let range, range.location >= 0, range.length >= 0,
              range.location <= before.utf16.count, range.length <= before.utf16.count - range.location,
              let selection = Range(NSRange(location: range.location, length: range.length), in: before) else { return nil }
        let value = before.replacingCharacters(in: selection, with: text)
        return value == before ? nil : value
    }

    static func begin(text: String, element: AXUIElement? = nil, app: FrontApp?) -> DeliveryProbe? {
        guard Paster.accessibilityTrusted, let app, !Paster.directAXUnsupported(app),
              let field = element ?? ContextCapture.focusedElement(),
              !ContextCapture.isSecureInputRelevantNow(pid: app.pid), !ContextCapture.isSecure(field) else { return nil }
        let snapshot = ContextCapture.cursorState(of: field)
        guard let before = snapshot.value else { return nil }
        return DeliveryProbe(before: before, range: snapshot.range, text: text) {
            guard !ContextCapture.isSecureInputRelevantNow(pid: app.pid), !ContextCapture.isSecure(field) else { return nil }
            return ContextCapture.value(of: field, timeout: 0.1)
        }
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

    /// Direktes Schreiben liest sofort. Nur solange der alte Wert sichtbar ist, denselben Prüftakt
    /// wie bei ⌘V nutzen. Bei fremdem Inhalt, Abbruch oder unlesbarem Feld sofort aufhören.
    func confirmed(immediate: Bool, timeoutMs: Int = 350) async -> Bool {
        guard let expected else { return false }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(timeoutMs))
        var attempt = 0
        while !Task.isCancelled {
            if !immediate || attempt > 0 {
                let wait = Self.pollDelayMs(attempt: immediate ? attempt - 1 : attempt)
                guard ContinuousClock.now.advanced(by: .milliseconds(wait)) <= deadline else { return false }
                do { try await Task.sleep(for: .milliseconds(wait)) } catch { return false }
            }
            guard !Task.isCancelled, let now = read() else { return false }
            if now != before { return now == expected }
            attempt += 1
        }
        return false
    }
}
