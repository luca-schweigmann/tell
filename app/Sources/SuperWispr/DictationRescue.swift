import AppKit
import TellCore
import ApplicationServices

/// Warum ein fertiges Diktat im Rettungs-Puffer liegt (Reliability P0 #5).
enum RescueReason: String, Sendable, Equatable, CaseIterable {
    /// nach dem Loslassen in eine andere App gewechselt: nie am falschen Ziel einfügen
    case appSwitched
    /// Passwortfeld / Secure Input
    case secureField
    case fieldUnreadable
    case saveFailed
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
    var beforeAnyPaste: Bool {
        switch self {
        case .appSwitched, .focusChanged, .modelWasLoading, .fieldUnreadable, .saveFailed: true
        default: false
        }
    }
    var copyOnly: Bool { mayAlreadyBeInserted || self == .privateCopyRequired || self == .saveFailed }
    var actionTitle: String { copyOnly ? "Kopieren" : "Einfügen" }
    func message(privateUntil: String?) -> String {
        if let privateUntil {
            if self == .privateCopyRequired { return "Nicht eingefügt. Privat bis \(privateUntil)" }
            let prefix = self == .sendUnconfirmed ? "Nicht gesendet" : copyOnly ? "Feld prüfen" : "Tell-Menü"
            return "\(prefix). Privat bis \(privateUntil)"
        }
        switch self {
        case .fieldUnreadable: return "Feld nicht lesbar. Text im Menü."
        case .saveFailed: return "Text nicht gespeichert. Jetzt kopieren."
        case .sendUnconfirmed: return "Nicht gesendet. Feld prüfen."
        case .notDelivered: return "Feld prüfen."
        case .privateCopyRequired: return "Nicht eingefügt. Privat gesichert."
        case .clipboardChanged: return "Nicht eingefügt. Diktat gesichert."
        case .appSwitched: return "App gewechselt. Diktat gesichert."
        case .focusChanged: return "Feld gewechselt. Diktat gesichert."
        case .modelWasLoading: return "Diktat bereit. Im Menü gesichert."
        case .secureField: return "Privates Diktat im Tell-Menü"
        }
    }

    /// Bedienungshilfen und Verlauf
    var detail: String {
        switch self {
        case .appSwitched: return "App gewechselt"
        case .fieldUnreadable: return "Feld nicht lesbar"
        case .saveFailed: return "Text nicht gespeichert"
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
/// Sobald das Modell bereit ist, holt `ModelCatchup` sie automatisch nach (ohne in ein fremdes Fenster einzufügen).
struct PendingModelCatchup: Sendable {
    struct Item: Equatable, Sendable {
        var url: URL
        var app: String?
        var mode: String
        var queuedAt: Date
        /// gescheiterte Erkennungen
        var failures = 0
    }

    static let maxItems = 5
    static let maxAge: TimeInterval = 600
    private(set) var items: [Item] = []
    /// Nicht nachgeholt (verdrängt, abgelaufen oder ohne Text). Die Aufnahme liegt weiter im Tell-Menü.
    private(set) var missed: [Item] = []

    var isEmpty: Bool { items.isEmpty }

    static func fileExists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    static func isDone(_ url: URL) -> Bool {
        url.lastPathComponent.hasSuffix(".done.wav")
            || fileExists(url.deletingPathExtension().appendingPathExtension("done.wav"))
    }

    mutating func enqueue(url: URL, app: String?, mode: String, now: Date = Date()) {
        let key = url.standardizedFileURL
        items.removeAll { $0.url.standardizedFileURL == key }
        missed += items.filter { now.timeIntervalSince($0.queuedAt) > Self.maxAge }
        items.removeAll { now.timeIntervalSince($0.queuedAt) > Self.maxAge }
        items.append(Item(url: key, app: app, mode: mode, queuedAt: now))
        dropOverflow()
    }

    mutating func takeEligible(now: Date = Date(), exists: (URL) -> Bool = Self.fileExists,
                               isDone: (URL) -> Bool = Self.isDone) -> [Item] {
        let open = items.filter { exists($0.url) && !isDone($0.url) }
        items.removeAll()
        missed += open.filter { now.timeIntervalSince($0.queuedAt) > Self.maxAge }
        return open.filter { now.timeIntervalSince($0.queuedAt) <= Self.maxAge }
    }

    /// Entnommenes zurücklegen, vor inzwischen neu Eingereihtes. `queuedAt` bleibt, der Verfall läuft also weiter.
    mutating func putBack(_ taken: [Item]) {
        items = taken.filter { old in !items.contains { $0.url == old.url } } + items
        dropOverflow()
    }

    mutating func miss(_ item: Item) { missed.append(item) }

    /// Anzahl der nicht nachgeholten Aufnahmen, die noch offen im Menü liegen (von Hand Umgewandeltes zählt nicht)
    mutating func takeMissed(exists: (URL) -> Bool = Self.fileExists, isDone: (URL) -> Bool = Self.isDone) -> Int {
        defer { missed.removeAll() }
        return Set(missed.map(\.url)).filter { exists($0) && !isDone($0) }.count
    }

    private mutating func dropOverflow() {
        guard items.count > Self.maxItems else { return }
        missed += items.prefix(items.count - Self.maxItems)
        items.removeFirst(items.count - Self.maxItems)
    }
}

/// Holt wartende Aufnahmen nach. Jede endet als Text oder zählt als nicht nachgeholt, keine fällt still weg.
@MainActor
final class ModelCatchup {
    struct Text: Equatable, Sendable {
        var raw: String
        var text: String
        var ms: Double
    }

    enum Attempt: Equatable, Sendable {
        case text(Text)
        /// Stille, nichts erkannt, nicht verstanden oder Datei unlesbar: ein neuer Versuch brächte dasselbe
        case nothing
        /// Erkennung abgebrochen: ein neuer Versuch lohnt sich
        case failed
    }

    static let maxFailures = 2
    private(set) var queue = PendingModelCatchup()

    var isEmpty: Bool { queue.isEmpty }

    func enqueue(url: URL, app: String?, mode: String, now: Date = Date()) {
        queue.enqueue(url: url, app: app, mode: mode, now: now)
    }

    /// Rückgabe: Anzahl der Aufnahmen, die nicht nachgeholt wurden.
    func drain(isReady: @MainActor () -> Bool, isPrivate: @MainActor () -> Bool,
               allows: @MainActor (PendingModelCatchup.Item) -> Bool,
               attempt: @MainActor (PendingModelCatchup.Item) async -> Attempt,
               deliver: @MainActor (PendingModelCatchup.Item, Text) -> Void) async -> Int {
        while isReady(), !isPrivate() {
            let batch = queue.takeEligible()
            guard !batch.isEmpty else { break }
            items: for (index, item) in batch.enumerated() {
                let rest = Array(batch[index...])
                guard isReady(), !isPrivate() else { queue.putBack(rest); break items }
                guard allows(item) else { queue.miss(item); continue }
                let result = await attempt(item)
                // Inkognito kam während der Erkennung: nichts speichern, später erneut
                guard !isPrivate() else { queue.putBack(rest); break items }
                guard allows(item) else { queue.miss(item); continue }
                switch result {
                case .text(let found): deliver(item, found)
                case .nothing: queue.miss(item)
                case .failed:
                    guard isReady() else { queue.putBack(rest); break items }
                    var again = item
                    again.failures += 1
                    if again.failures < Self.maxFailures { queue.putBack([again]) } else { queue.miss(again) }
                }
            }
        }
        return queue.takeMissed()
    }

    static func attempt(_ url: URL, terms: [String], aliases: [String: String], speechGate: Bool = SpeechGate.enabled,
                        transcribe: @MainActor ([Float]) async throws -> LocalSTT.Output) async -> Attempt {
        guard let pcm = try? WavReader.read16kMono(url.path), !pcm.isEmpty else { return .nothing }
        if speechGate, SpeechGate.pre(pcm) != nil { return .nothing }
        guard let output = try? await transcribe(LocalSTT.floats(pcm)) else { return .failed }
        guard output.status != .notUnderstood else { return .nothing }
        let raw = StreamCut.collapseRepetitionLoops(output.text).trimmingCharacters(in: .whitespacesAndNewlines)
        let text = LocalPostprocess.process(raw, terms: terms, aliases: aliases).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty || text.isEmpty ? .nothing : .text(Text(raw: raw, text: text, ms: output.ms))
    }

    static func missedMessage(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return "\(count == 1 ? "Eine Aufnahme" : "\(count) Aufnahmen") nicht nachgeholt. Im Menü gesichert."
    }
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
    /// Meldet Änderungen an den Einträgen (nur im Speicher, für die Karte im Verlauf).
    var onChange: (() -> Void)?

    private func changed() { onChange?() }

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
        changed()
    }

    private func prune(_ now: Date) {
        let count = items.count
        items.removeAll { $0.isPrivate && now.timeIntervalSince($0.at) >= Self.privateLifetime }
        if case .saved(let id) = shortcut, !items.contains(where: { $0.id == id }) { shortcut = .unavailable }
        if items.count != count { changed() }
    }

    func current(now: Date = Date()) -> Item? {
        prune(now)
        guard case .saved(let id) = shortcut else { return nil }
        return items.first { $0.id == id }
    }

    /// Jüngster Eintrag im Puffer, auch wenn ein späteres Diktat den Kurzbefehl abgelöst hat.
    func latest(now: Date = Date()) -> Item? {
        prune(now)
        return items.last
    }

    func item(id: UUID, now: Date = Date()) -> Item? {
        prune(now)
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

    /// Nur die sichtbare Karte darf handeln. Alte Klicks nach einem Wechsel sind wirkungslos.
    func insertableCard(id: UUID, now: Date = Date()) -> Item? {
        guard let item = latest(now: now), item.id == id, !item.reason.copyOnly else { return nil }
        return item
    }

    func copyCard(id: UUID, now: Date = Date(), copy: (String, Bool) -> Bool) -> Action {
        guard latest(now: now)?.id == id else { return .unavailable }
        let result = copySaved(id: id, now: now, copy: copy)
        // Die private Zwischenablage läuft nach 30 s ab. Die einzige Rettung bleibt bis zum × oder Ablauf.
        if result == .copied(isPrivate: false) { remove(id) }
        return result
    }

    /// Anders als „Steht schon da“ in der Pille verwirft das × auch private Einträge ausdrücklich.
    func discardCard(id: UUID) -> Bool {
        guard latest()?.id == id else { return false }
        remove(id)
        return true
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
        changed()
    }

    func updateReason(id: UUID, to reason: RescueReason) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].reason = reason
        changed()
    }

    /// „Steht schon da“: kein zweites Einfügen über den Umweg des letzten Verlaufs-Eintrags.
    @discardableResult
    func dismiss(id: UUID) -> Bool {
        guard let item = current(), item.id == id, item.reason.mayAlreadyBeInserted else { return false }
        if item.isPrivate {
            // Der einzige Text bleibt bis zum Ablauf über das Menü erreichbar.
            shortcut = .unavailable
            changed()
        } else {
            remove(id)
        }
        return true
    }

    private func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        if shortcut == .saved(id) { shortcut = .unavailable }
        changed()
    }

    func take(now: Date = Date()) -> Item? {
        guard let item = current(now: now) else { return nil }
        remove(item.id)
        return item
    }

    @discardableResult
    func take(id: UUID, now: Date = Date()) -> Item? {
        guard let found = self.item(id: id, now: now) else { return nil }
        remove(found.id)
        return found
    }

    func clear() {
        items.removeAll()
        latestResult = .distantPast
        shortcut = .unavailable
        changed()
    }
}

/// Eben eingefügter Text wird nur ersetzt oder markiert, wenn Prozess, Feld und Textbereich/Text eindeutig belegt sind:
/// derselbe Prozess, dasselbe AX-Feld, unveränderter Feldwert und genau der eingefügte Text am belegten Bereich.
struct InsertionProof: Sendable {
    let app: String?
    let pid: pid_t
    let element: AXRef
    let rangeLocation: Int
    let rangeLength: Int
    let valueAfter: String
    let inserted: String

    var range: NSRange { NSRange(location: rangeLocation, length: rangeLength) }

    /// Direkt nach erfolgreichem Einfügen aufnehmen. nil = kein positiver Beleg (z. B. kein lesbares AX-Feld).
    @MainActor static func capture(inserted: String, app: String?) -> InsertionProof? {
        guard !inserted.isEmpty, let front = FrontApp.current() else { return nil }
        if let app, front.bundleID != app { return nil }
        guard !ContextCapture.secureNow(pid: front.pid, bundleID: front.bundleID),
              let el = ContextCapture.focusedElement(), !ContextCapture.isSecure(el) else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid == front.pid else { return nil }
        let (value, range) = ContextCapture.cursorState(of: el)
        guard let value, let range, range.length == 0,
              let r = TextReplacer.rangeOfJustInserted(inserted, value: value, cursor: range.location) else { return nil }
        return InsertionProof(app: front.bundleID ?? app, pid: front.pid, element: AXRef(element: el),
                              rangeLocation: r.location, rangeLength: r.length, valueAfter: value, inserted: inserted)
    }

    /// Rein & testbar: Prozess, Feld, Textstelle und unveränderter Text müssen übereinstimmen.
    nonisolated static func verifies(app: String?, pid: pid_t?, inserted: String, range: NSRange, valueAfter: String,
                                     currentApp: String?, currentPID: pid_t?, sameField: Bool,
                                     currentValue: String?, secure: Bool) -> Bool {
        guard !secure, sameField, currentPID == pid, app == nil || currentApp == app,
              let currentValue, currentValue == valueAfter else { return false }
        let ns = currentValue as NSString
        let len = (inserted as NSString).length
        guard len > 0, range.location >= 0, range.length == len,
              range.location <= ns.length, range.location + range.length <= ns.length else { return false }
        return ns.substring(with: range) == inserted
    }

    /// Positive Prüfung am lebenden Feld. nil = Ziel nicht mehr eindeutig -> nichts automatisch ersetzen.
    @MainActor func verify() -> VerifiedInsertion? {
        guard let current = FrontApp.current(),
              !ContextCapture.secureNow(pid: current.pid, bundleID: current.bundleID),
              let el = ContextCapture.focusedElement(), !ContextCapture.isSecure(el) else { return nil }
        let sameField = CFEqual(el, element.element)
        let (value, _) = ContextCapture.cursorState(of: el)
        guard Self.verifies(app: app, pid: pid, inserted: inserted, range: range, valueAfter: valueAfter,
                            currentApp: current.bundleID, currentPID: current.pid, sameField: sameField,
                            currentValue: value, secure: false) else { return nil }
        return VerifiedInsertion(element: element.element, app: current, range: range, inserted: inserted)
    }
}

struct VerifiedInsertion {
    let element: AXUIElement
    let app: FrontApp
    let range: NSRange
    let inserted: String
}

/// Eben eingefügten Text gezielt ersetzen, ohne die Zwischenablage zu brauchen: nur über einen
/// positiven Einfügebeleg (Prozess, Feld, Textbereich/Text). Blindes ⇧← gibt es nicht mehr; ohne Beleg bleibt der
/// Text unangetastet und die App bietet sicheres Kopieren an.
/// Für `Wörtlich` (Snippet) und `Original` (Chamäleon).
@MainActor
enum TextReplacer {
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

    /// Ersetzt den eben eingefügten Text nur, wenn der Einfügebeleg noch exakt auf dasselbe Feld und denselben
    /// Textbereich zeigt. `app`: Bundle-ID beim Einfügen (vorne muss noch dieselbe sein).
    static func replaceJustInserted(_ inserted: String, with replacement: String, app: String?,
                                    proof: InsertionProof?,
                                    paste: @MainActor (String) async -> PasteResult) async -> Bool {
        guard inserted != replacement, let proof, proof.inserted == inserted,
              let target = proof.verify(), app == nil || target.app.bundleID == app,
              !ModeTable.isTerminal(target.app.bundleID) else { return false }
        if let tail = appendOnly(from: inserted, to: replacement) {
            let end = proof.range.location + proof.range.length
            guard selectRange(CFRange(location: end, length: 0), in: target.element) else { return false }
            if let result = await Paster.insertDirectAX(tail, target: target.element, app: target.app) { return result == .pasted }
            return await paste(tail) == .pasted
        }
        guard selectRange(CFRange(location: proof.range.location, length: proof.range.length), in: target.element) else {
            return false
        }
        if let result = await Paster.insertDirectAX(replacement, target: target.element, app: target.app) { return result == .pasted }
        return await paste(replacement) == .pasted
    }

    private static func selectRange(_ range: CFRange, in element: AXUIElement) -> Bool {
        guard ContextCapture.setSelectedRange(element, range),
              let read = ContextCapture.selectedRange(of: element),
              read.location == range.location, read.length == range.length else { return false }
        return true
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

    /// Adaptiver Poll-Takt: sehr schnelle Erstchecks (native Apps bestätigen ⌘V oft in 1–8 ms), danach
    /// feinere späte Stufen bis 120 ms. Die letzte Wartezeit wird am 350-ms-Budget gekappt, damit auch
    /// träge Electron-/Chromium-Apps das volle Fenster behalten und nicht vorzeitig als Fehlschlag gelten.
    static let pollDelaysMs = [2, 4, 8, 15, 25, 45, 80, 120]
    static let confirmTimeoutMs = 350

    static func pollDelayMs(attempt: Int) -> Int {
        pollDelaysMs[min(max(0, attempt), pollDelaysMs.count - 1)]
    }

    /// Direktes Schreiben liest sofort. Nur solange der alte Wert sichtbar ist, denselben Prüftakt
    /// wie bei ⌘V nutzen. Bei fremdem Inhalt, Abbruch oder unlesbarem Feld sofort aufhören.
    func confirmed(immediate: Bool, timeoutMs: Int = 350) async -> Bool {
        guard let expected else { return false }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(timeoutMs))
        var attempt = 0
        while !Task.isCancelled {
            if !immediate || attempt > 0 {
                let waitMs = Self.pollDelayMs(attempt: immediate ? attempt - 1 : attempt)
                let remaining = clock.now.duration(to: deadline)
                guard remaining > .zero else { return false }
                let planned = Duration.milliseconds(waitMs)
                let sleepFor = planned < remaining ? planned : remaining
                do { try await Task.sleep(for: sleepFor) } catch { return false }
            }
            guard !Task.isCancelled, let now = read() else { return false }
            if now != before { return now == expected }
            attempt += 1
        }
        return false
    }
}
