import AppKit
import os

/// Was ein App-Shot liefert, sobald die Aufnahme endet: je Bild Pixel, Markierungen, Kontext und Zeiten. Rein, ohne UI.
struct AppShotResult: Sendable {
    struct Image: Sendable {
        var number: Int
        var drawing: AppShotDrawing
        var bounds: CGRect
        var scale: CGFloat
        /// Wann Luca bei diesem Bild war (Sekunden ab Aufnahmebeginn); nach dem Wiederöffnen mehrere Abschnitte
        var visits: [(from: Double, to: Double?)]
        var isWindow: Bool
        var automatic: Bool
        /// Was unter den Markierungen liegt, beim Setzen gelesen
        var targets: [Int: MouseTarget]
        var files: Task<[AppShotRender.File], Never>
        var ocr: Task<AppShotSession.Reading, Never>
        var facts: Task<AppShotFacts, Never>
    }
    var images: [Image] = []
    /// Kontext, wenn gar kein Bild dabei ist
    var factsOnly: Task<AppShotFacts, Never>?
    /// Text unter allen Schwärzungen, auch aus verworfenen Bildern
    var hidden: Task<AppShotSession.Hidden, Never>?
    /// Es wurde etwas verpixelt, auch in einem inzwischen verworfenen Bild
    var hasBlur = false
    var duration: Double = 0
    /// Warum ein Bild fehlt („Ohne Bild: …“)
    var missingImage: String?
    /// Fotos, die nicht entstehen durften oder nicht geklappt haben. Der Agent soll wissen, dass etwas fehlt.
    struct Dropped: Sendable, Equatable { var at: Double; var why: String }
    var dropped: [Dropped] = []
}

/// Die Bilder EINES App-Shots während der Aufnahme. Ein Ablauf für alles:
/// zeichnen → ⌘ frei bedienen → ⌘ nächstes Foto → Enter. Leertaste springt direkt zum nächsten Foto.
/// Fotos, Kontext, Texterkennung und Bildarbeit laufen nebenher, damit nach dem Loslassen kaum etwas übrig ist.
@MainActor
final class AppShotSession {
    struct Options: Sendable {
        var excluded: [String] = []
        var wholeDisplay = false
        var cursor = true
        var zoom = true
        var rich = true
        var draw = true
    }
    /// Texterkennung auf dem verpixelten Bild
    struct Reading: Sendable { var lines: [AppShotOCR.Line] = [] }
    struct Hidden: Sendable {
        var texts: [String] = []
        /// Eine Schwärzung, deren Text sich nicht lesen ließ: dann darf kein Fenstertext mit
        var unsure = false
    }

    /// Grenzen zum System, für Prüfungen austauschbar
    @MainActor struct System {
        var now: () -> Double
        var front: @MainActor () -> FrontApp? = { FrontApp.current() }
        var target: @MainActor (FrontApp?, Bool) -> AppShotPhoto.Target = { AppShotSession.target($0, $1) }
        var mouse: @MainActor () -> CGPoint? = { ContextCapture.currentMouseCGPoint() }
        var isDark: @MainActor () -> Bool = { NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
        var photo: @Sendable (AppShotPhoto.Target, [String]) async -> Result<AppShotPhoto, AppShotPhoto.Failure> = { await AppShotPhoto.take($0, excluded: $1) }
        var secure: @Sendable (FrontApp?) async -> Bool = { await ContextCapture.secureNow(pid: $0?.pid, bundleID: $0?.bundleID) }
        var facts: @Sendable (FrontApp?, CGPoint?, AppShotPhoto.Target?, Bool) async -> AppShotFacts = { app, mouse, target, dark in
            await AppShotContext.read(app: app, mouse: mouse, bounds: target?.bounds, isDark: dark, windowID: target?.window)
        }
        var element: @Sendable (CGPoint, CGRect, [String]) async -> MouseTarget? = AppShotSession.element
        var textUnder: @Sendable (CGRect, [String]) async -> [String] = AppShotSession.textUnder
    }

    @MainActor final class Frame: Identifiable {
        let id: Int
        let front: FrontApp?
        let mouse: CGPoint?
        let photoTask: Task<Result<AppShotPhoto, AppShotPhoto.Failure>, Never>
        var photo: AppShotPhoto?
        var drawing: AppShotDrawing
        var visits: [(from: Double, to: Double?)]
        var facts: Task<AppShotFacts, Never>?
        var targets: [(point: CGPoint, found: OSAllocatedUnfairLock<MouseTarget??>, task: Task<MouseTarget?, Never>)] = []
        var files: (key: String, task: Task<[AppShotRender.File], Never>)?
        var ocr: (blurs: [CGRect], task: Task<Reading, Never>)?
        var thumbnail: CGImage?
        var automatic = false

        init(id: Int, front: FrontApp?, mouse: CGPoint?, drawing: AppShotDrawing, from: Double,
             photo: Task<Result<AppShotPhoto, AppShotPhoto.Failure>, Never>) {
            self.id = id; self.front = front; self.mouse = mouse; self.drawing = drawing
            visits = [(from, nil)]; photoTask = photo
        }
    }

    enum Mode: Equatable { case drawing, free }

    /// Technische Grenze, kein Ablauf-Limit: so viele Bilder passen mit Ausschnitten und Kontext in eine T3-Nachricht
    nonisolated static let maxFrames = 60
    static let finalAfter = 0.6

    let options: Options
    private let overlay: AppShotDrawOverlay
    private let system: System
    private(set) var frames: [Frame] = []
    private(set) var current: Frame?
    private(set) var mode: Mode = .drawing
    private(set) var denied = false
    /// Beim Start gesperrt (Passwortfeld, ausgeschlossene App): nie ein Bild und nie Kontext
    let locked: String?
    private var freeSince: Double?
    private var nextID = 1
    private var hiddenReads: [Task<Hidden, Never>] = []
    private var prerender: Task<Void, Never>?
    private var finished = false
    private var dropped: [AppShotResult.Dropped] = []

    var onChange: (() -> Void)?
    var onHint: ((String) -> Void)?
    /// Tastatur gehört der App dahinter
    var onFreeMode: ((Bool) -> Void)?

    var count: Int { frames.count }
    func number(of f: Frame) -> Int { (frames.firstIndex { $0 === f } ?? frames.count) + 1 }
    var currentNumber: Int? { current.map(number(of:)) }

    init(options: Options, overlay: AppShotDrawOverlay, locked: String? = nil, system: System) {
        self.options = options; self.overlay = overlay; self.locked = locked; self.system = system
    }

    // MARK: Ablauf

    func start(withPhoto: Bool) {
        if options.draw, locked == nil {
            let front = system.front()
            overlay.onChanged = { [weak self] _ in self?.drawingChanged() }
            overlay.onBlurCommitted = { [weak self] in self?.readHidden($0) }
            overlay.begin(frameBounds: withPhoto ? system.target(front, options.wholeDisplay).bounds : nil, initiallyHidden: !withPhoto, clock: system.now)
        }
        if withPhoto, locked == nil { nextPhoto() } else { enterFree(hint: nil) }
    }

    /// Leertaste im Zeichnen, ⌘ im freien Modus: aktuelles Bild abschließen und das nächste fotografieren
    func nextPhoto() {
        guard !finished else { return }
        if let locked { onHint?("\(locked), kein Bild"); return }
        let front = system.front()
        guard !Settings.isExcluded(front?.bundleID, in: options.excluded) else {
            dropped.append(.init(at: system.now(), why: "ausgeschlossene App"))
            onHint?("Ausgeschlossene App, kein Bild"); return
        }
        guard frames.count < Self.maxFrames else { onHint?("\(Self.maxFrames) Bilder, mehr passen nicht in eine Nachricht"); return }
        leaveCurrent()
        let f = shoot(front)
        current = f
        freeSince = nil
        if options.draw {
            overlay.activeFrameBounds = system.target(front, options.wholeDisplay).bounds
            overlay.present(nil, drawing: f.drawing)
            overlay.setHiddenTemporarily(false)
            if overlay.drawPaused { overlay.drawPaused = false }
            setMode(.drawing)
        } else { setMode(.free) }
        onChange?()
    }

    /// ⌘-Tipp (und D): zeichnen → frei bedienen → nächstes Foto
    func tapCommand() {
        guard !finished else { return }
        if mode == .drawing { enterFree(hint: nil) } else { nextPhoto() }
    }

    /// ⌫: erst die letzte Markierung, ohne Markierung das ganze Bild
    func delete() {
        guard !finished, mode == .drawing else { return }
        if overlay.isActive, overlay.drawing.canUndo { overlay.undo(); return }
        guard let current else { return }
        discard(current.id)
    }

    func discard(_ id: Int) {
        guard !finished, let i = frames.firstIndex(where: { $0.id == id }) else { return }
        let wasCurrent = frames[i] === current
        frames[i].files?.task.cancel()
        frames.remove(at: i)
        if wasCurrent { current = nil; enterFree(hint: nil) }
        onHint?("Bild \(i + 1) verworfen")
        onChange?()
        schedulePrerender()
    }

    /// Klick auf eine Miniatur: das Bild wieder öffnen und weiter markieren
    func reopen(_ id: Int) {
        guard !finished, options.draw, let f = frames.first(where: { $0.id == id }), f !== current, let photo = f.photo else { return }
        leaveCurrent()
        f.visits.append((system.now(), nil))
        current = f
        freeSince = nil
        overlay.present(photo, drawing: f.drawing)
        overlay.setHiddenTemporarily(false)
        if overlay.drawPaused { overlay.drawPaused = false }
        setMode(.drawing)
        onChange?()
    }

    /// S oder Kamera-Symbol: alle Bilder weg, oder wieder ein Foto
    func toggleShots() {
        guard !finished else { return }
        guard !frames.isEmpty else { nextPhoto(); return }
        for f in frames { f.files?.task.cancel() }
        frames = []; current = nil
        enterFree(hint: "Ohne Bild")
        onChange?()
    }

    func toggleBlur() {
        guard mode == .drawing, overlay.isActive else { return }
        overlay.blurMode.toggle()
        onHint?(overlay.blurMode ? "Verpixeln" : "Stift")
    }

    func cancel() {
        finished = true
        close()
        for f in frames { f.files?.task.cancel(); f.ocr?.task.cancel() }
        frames = []; current = nil
    }

    private func close() {
        prerender?.cancel()
        if options.draw { _ = overlay.finish() }
        overlay.onChanged = nil; overlay.onBlurCommitted = nil
        onFreeMode?(false)
    }

    private func setMode(_ m: Mode) {
        mode = m
        onFreeMode?(m == .free)
    }

    private func enterFree(hint: String?) {
        leaveCurrent()
        current = nil
        if options.draw, overlay.isActive {
            overlay.drawPaused = true
            overlay.blurMode = false
            overlay.present(nil, drawing: AppShotDrawing(numbersAll: true))
        }
        freeSince = system.now()
        setMode(.free)
        if let hint { onHint?(hint) }
        onChange?()
    }

    private func leaveCurrent() {
        guard let f = current else { return }
        if options.draw { f.drawing = overlay.drawing }
        f.visits[f.visits.count - 1].to = system.now()
        prepare(f)
        // Das Rohbild bleibt im Speicher, aber gepackt: zehn Retina-Fotos wären sonst über 500 MB
        if let photo = f.photo {
            Task { [weak f] in
                let packed = await Task.detached(priority: .utility) { photo.packed() }.value
                if let f, let packed { f.photo = packed }
            }
        }
    }

    // MARK: Foto

    private func shoot(_ front: FrontApp?) -> Frame {
        let target = system.target(front, options.wholeDisplay), excluded = options.excluded
        let take = system.photo, secure = system.secure
        let task = Task.detached(priority: .userInitiated) { () -> Result<AppShotPhoto, AppShotPhoto.Failure> in
            // Passwortfeld vor UND nach dem Foto prüfen: dazwischen kann der Fokus springen
            if front?.pid == getpid() {
                guard !(await ContextCapture.OwnWindows.secureFocus(windowID: target.window)) else { return .failure(.secure) }
                let result = await take(target, excluded)
                return await ContextCapture.OwnWindows.secureFocus(windowID: target.window) ? .failure(.secure) : result
            }
            async let before = secure(front)
            let r = await take(target, excluded)
            guard case .success = r else { return r }
            if await before { return .failure(.secure) }
            return await secure(front) ? .failure(.secure) : r
        }
        let f = Frame(id: nextID, front: front, mouse: system.mouse(), drawing: AppShotDrawing(numbersAll: true), from: system.now(), photo: task)
        nextID += 1
        frames.append(f)
        let read = system.facts, rich = options.rich, dark = system.isDark()
        f.facts = Task.detached(priority: .userInitiated) {
            if rich { return await read(front, f.mouse, target, dark) }
            var ctx = DictationContext(bundleID: front?.bundleID, appName: front?.name)
            if front?.pid == getpid() {
                ctx.secure = await ContextCapture.OwnWindows.walk(visible: target.bounds, wantsText: false, windowID: target.window).secure
            }
            return AppShotFacts(ctx: ctx, dark: dark)
        }
        Task { [weak self] in self?.arrived(f, await task.value) }
        Task { [weak self] in
            guard let facts = await f.facts?.value, facts.ctx.secure else { return }
            self?.drop(f, "Passwortfeld", "Passwortfeld, kein Bild")
        }
        return f
    }

    private func arrived(_ f: Frame, _ r: Result<AppShotPhoto, AppShotPhoto.Failure>) {
        guard frames.contains(where: { $0 === f }) else { return }
        switch r {
        case .success(let photo):
            denied = false
            f.photo = photo
            f.thumbnail = AppShotRender.plated(photo.thumbnail(width: 176), bounds: photo.bounds, blurs: f.drawing.blurRects)
            if f === current, options.draw, !finished { overlay.setBackdrop(photo) }
            readText(f)
            if f !== current { prepare(f) }
            if !finished { onChange?(); schedulePrerender() }
        case .failure(.secure): drop(f, "Passwortfeld", "Passwortfeld, kein Bild")
        case .failure(.excluded): drop(f, "ausgeschlossene App", "Ausgeschlossene App, kein Bild")
        case .failure(.denied): denied = true; drop(f, "Freigabe fehlt", "Ohne Bild, Freigabe fehlt")
        case .failure(.failed(let e)):
            NSLog("Tell: Foto fehlgeschlagen: %@", e)
            drop(f, "Foto fehlgeschlagen", "Foto hat nicht geklappt, ⌘ für ein neues")
        }
    }

    private func drop(_ f: Frame, _ reason: String, _ why: String) {
        guard let i = frames.firstIndex(where: { $0 === f }) else { return }
        frames.remove(at: i)
        if !f.automatic { dropped.append(.init(at: f.visits[0].from, why: reason)) }
        guard !finished else { return }
        if f === current { current = nil; enterFree(hint: nil) }
        onHint?(why)
        onChange?()
    }

    // MARK: Nebenher

    private func drawingChanged() {
        guard let f = current else { return }
        let fresh = overlay.drawing.blurRects.filter { !f.drawing.blurRects.contains($0) }
        f.drawing = overlay.drawing
        if let b = f.photo?.bounds { f.thumbnail = AppShotRender.plated(f.thumbnail, bounds: b, blurs: fresh) }
        probe(f)
        readText(f)
        schedulePrerender()
        onChange?()
    }

    /// Das Element unter jeder neuen Markierung sofort lesen: später kann dort etwas anderes stehen
    private func probe(_ f: Frame) {
        // Wieder geöffnet: auf dem Bildschirm steht inzwischen etwas anderes, dann gilt nur der Text im Foto
        guard options.rich, f.visits.count == 1, let area = f.photo?.bounds ?? overlay.activeFrameBounds else { return }
        let read = system.element, excluded = options.excluded
        for s in f.drawing.spots where !f.targets.contains(where: { $0.point == s.point }) {
            guard !f.drawing.blurRects.contains(where: { $0.contains(s.point) }) else { continue }
            let p = s.point
            let found = OSAllocatedUnfairLock<MouseTarget??>(initialState: nil)
            f.targets.append((p, found, Task.detached(priority: .userInitiated) {
                let t = await read(p, area, excluded)
                found.withLock { $0 = .some(t) }
                return t
            }))
        }
    }

    private func readText(_ f: Frame) {
        guard let photo = f.photo, f.ocr?.blurs != f.drawing.blurRects else { return }
        let blurs = f.drawing.blurRects
        f.ocr?.task.cancel()
        // Nicht als Hintergrundarbeit: die verhungert auf einem ausgelasteten Mac, dann fehlt der Text im Bild
        f.ocr = (blurs, Task.detached(priority: .userInitiated) {
            Task.isCancelled ? Reading() : Reading(lines: AppShotOCR.lines(AppShotRender.base(photo, blurs: blurs)))
        })
    }

    /// Was unter einer neuen Schwärzung steht, bleibt nur im Speicher und fliegt später aus jedem Text
    private func readHidden(_ rect: CGRect) {
        guard let f = current else { return }
        let read = system.textUnder, excluded = options.excluded, photo = f.photoTask
        let reopened = f.visits.count > 1
        hiddenReads.append(Task.detached(priority: .userInitiated) {
            let axTexts = reopened ? [] : await read(rect, excluded)
            // Ohne das Element darunter ist Texterkennung allein zu unsicher: dann lieber kein Fenstertext
            let unsure = reopened || DeepAppContext.redactionNeedles(from: axTexts).isEmpty
            let ocrTexts: [String]
            if case .success(let p) = await photo.value { ocrTexts = AppShotOCR.hidden(p, under: [rect]) }
            else { ocrTexts = [] }
            return Hidden(texts: axTexts + ocrTexts, unsure: unsure)
        })
    }

    private func schedulePrerender() {
        prerender?.cancel()
        prerender = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled, !self.finished else { return }
            for f in self.frames { self.prepare(f) }
        }
    }

    /// Fertige Dateien schon während des Sprechens. Der Schlüssel sagt, ob sich seither etwas geändert hat.
    private func prepare(_ f: Frame) {
        let n = number(of: f), d = f.drawing
        let key = "\(n)|\(d.marks)"
        guard f.files?.key != key else { return }
        f.files?.task.cancel()
        let photo = f.photo, pending = f.photoTask, mouse = options.cursor ? f.mouse : nil, zoom = options.zoom
        f.files = (key, Task.detached(priority: .userInitiated) {
            var shot = photo
            if shot == nil, case .success(let p) = await pending.value { shot = p }
            guard let shot, !Task.isCancelled else { return [] }
            return AppShotRender.files(number: n, base: AppShotRender.base(shot, blurs: d.blurRects), bounds: shot.bounds,
                                       drawing: d, mouse: mouse, zoom: zoom)
        })
        guard let photo else { return }
        Task { [weak self, weak f] in
            let small = await Task.detached(priority: .utility) { () -> CGImage? in
                var p = photo
                p.image = d.renderMarks(onto: AppShotRender.base(photo, blurs: d.blurRects), captureBounds: photo.bounds)
                return p.thumbnail(width: 176)
            }.value
            guard let self, let f, let small, f.files?.key == key else { return }
            f.thumbnail = small
            if !self.finished { self.onChange?() }
        }
    }

    // MARK: Ende

    /// Sofort: Zeichenfläche weg, alles Übrige läuft als Aufgabe weiter.
    func finish() -> Task<AppShotResult, Never> {
        let end = system.now()
        leaveCurrent()
        current = nil
        // Nach dem Bedienen direkt beendet: der letzte Stand gehört dazu, wenn er anders aussieht
        var last: Frame?
        if locked == nil, !frames.isEmpty, mode == .free, let freeSince, end - freeSince >= Self.finalAfter,
           frames.count < Self.maxFrames, options.draw {
            let front = system.front()
            if !Settings.isExcluded(front?.bundleID, in: options.excluded) {
                last = shoot(front)
                last?.automatic = true
                last?.visits = [(end, end)]
            }
        }
        finished = true
        close()
        let onlyFacts: Task<AppShotFacts, Never>? = {
            guard locked == nil, frames.isEmpty, options.rich else { return nil }
            let front = system.front()
            guard !Settings.isExcluded(front?.bundleID, in: options.excluded) else { return nil }
            let read = system.facts, dark = system.isDark(), mouse = system.mouse()
            return Task.detached { await read(front, mouse, nil, dark) }
        }()
        let why = locked ?? (denied ? "Freigabe fehlt" : nil), reads = hiddenReads
        return Task { @MainActor in
            // Kontext und Foto dürfen ein Bild noch sperren
            for f in frames {
                switch await f.photoTask.value {
                case .success(let p): if f.photo == nil { f.photo = p }
                case .failure(let e):
                    if e == .denied { self.denied = true }
                    let reason = switch e {
                    case .secure: "Passwortfeld"
                    case .excluded: "ausgeschlossene App"
                    case .denied: "Freigabe fehlt"
                    case .failed: "Foto fehlgeschlagen"
                    }
                    drop(f, reason, "")
                }
            }
            if let last, frames.count > 1, let i = frames.firstIndex(where: { $0 === last }), i > 0,
               let a = last.photo, let b = frames[i - 1].photo, a.looksLike(b) { frames.remove(at: i) }
            var out = AppShotResult(duration: end)
            // Eine Frist für alle Markierungen zusammen: einzeln wären es bei zehn Bildern unter Last mehrere Sekunden
            let deadline = Date().addingTimeInterval(0.25)
            for f in frames {
                guard let photo = f.photo, let facts = f.facts else { continue }
                // Bei Tell ist die Prüfung des ganzen Fensters Teil der Freigabe. Sie
                // darf nicht durch die kürzere Textfrist in collect übersprungen werden.
                if f.front?.pid == getpid(), await facts.value.ctx.secure {
                    drop(f, "Passwortfeld", "")
                    continue
                }
                prepare(f); readText(f); probe(f)
                guard let files = f.files?.task, let ocr = f.ocr?.task else { continue }
                var targets: [Int: MouseTarget] = [:]
                for s in f.drawing.spots where !f.drawing.blurRects.contains(where: { $0.contains(s.point) }) {
                    guard let t = f.targets.first(where: { $0.point == s.point }) else { continue }
                    if let known = t.found.withLock({ $0 }) { targets[s.number] = known; continue }
                    let left = deadline.timeIntervalSinceNow * 1000
                    if left > 0, case .done(let late?) = await LocalSTT.withBudget(ms: left, { await t.task.value }) { targets[s.number] = late }
                }
                out.images.append(.init(number: number(of: f), drawing: f.drawing, bounds: photo.bounds,
                                        scale: CGFloat(photo.image.width) / max(1, photo.bounds.width),
                                        visits: f.visits, isWindow: photo.isWindow, automatic: f.automatic, targets: targets,
                                        files: files, ocr: ocr, facts: facts))
            }
            out.factsOnly = onlyFacts
            out.hasBlur = !reads.isEmpty || out.images.contains { !$0.drawing.blurRects.isEmpty }
            out.missingImage = out.images.isEmpty ? (why ?? (denied ? "Freigabe fehlt" : dropped.last?.why)) : nil
            out.dropped = dropped
            out.hidden = Task.detached {
                var all = Hidden()
                for r in reads { let h = await r.value; all.texts += h.texts; all.unsure = all.unsure || h.unsure }
                return all
            }
            frames = []
            return out
        }
    }

    // MARK: System

    static func target(_ front: FrontApp?, _ wholeDisplay: Bool,
                       windowInfo: @MainActor (pid_t?) -> (id: CGWindowID, bounds: CGRect)? = ContextCapture.frontWindowInfo) -> AppShotPhoto.Target {
        let display = T3Bridge.activeDisplayRect()
        guard !wholeDisplay, let front, let w = windowInfo(front.pid) else {
            return .init(window: nil, display: display)
        }
        return .init(window: w.id, display: display, windowBounds: w.bounds)
    }

    nonisolated private static func owner(at p: CGPoint, _ excluded: [String]) async -> pid_t? {
        guard let pid = await ContextCapture.windowOwnerPID(at: p),
              !Settings.isExcluded(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, in: excluded) else { return nil }
        return pid
    }
    nonisolated static func element(at p: CGPoint, in area: CGRect, excluded: [String]) async -> MouseTarget? {
        guard let pid = await owner(at: p, excluded) else { return nil }
        return await ContextCapture.captureMouseTarget(cgPoint: p, referenceBounds: area, pid: pid)
    }
    nonisolated static func textUnder(_ rect: CGRect, excluded: [String]) async -> [String] {
        guard let pid = await owner(at: CGPoint(x: rect.midX, y: rect.midY), excluded) else { return [] }
        return await ContextCapture.captureTextsInRects([rect], pid: pid)
    }
}
