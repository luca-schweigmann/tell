#if DEBUG || TELL_DEV
import AppKit
import SwiftUI

/// Bühne für die Abnahme in der Wegwerf-VM (`scripts/appshot-vm.py`): eine synthetische Kasse links, ein Textfeld als Ziel
/// rechts. Echt sind Tastenlogik, Zeichenfläche, Pille, Bilderstreifen, Bildarbeit, Nachricht und Einfügen.
/// Nachgebaut sind Foto (nur das eigene Fenster, ohne Freigabe), Stimme (Wörter mit Zeiten) und gelesenes Element.
/// „1 Bild“ wird von außen mit echten Klicks und Tasten bedient. „6 Bilder“ spielt Ziehen und Zusatztasten selbst ab,
/// mit Ereignissen nur dieses Prozesses, und hakt jeden Griff erst ab, wenn seine Wirkung eingetreten ist.
@MainActor
final class AppShotStage: NSObject, NSApplicationDelegate {
    private static var shared: AppShotStage?

    static func run() -> Never {
        guard ProcessInfo.processInfo.environment["TELL_STAGE_HERE"] != nil || sysctlIsGuest() else {
            print("Nur in der VM: die Bühne öffnet echte Fenster."); exit(2)
        }
        let app = NSApplication.shared, stage = AppShotStage()
        shared = stage
        app.delegate = stage
        app.setActivationPolicy(.regular)
        app.run()
        exit(0)
    }

    private static func sysctlIsGuest() -> Bool {
        var v: Int32 = 0, n = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &v, &n, nil, 0) == 0 && v == 1
    }

    // MARK: Welt

    enum Page: String, CaseIterable { case cart = "Warenkorb", address = "Adresse", pay = "Zahlung", pin = "PIN" }
    struct Grip: Identifiable { var id: String; var ok: Bool }

    final class Model: ObservableObject {
        @Published var page = Page.cart
        @Published var paid = 0
        @Published var spoken = ""
        @Published var grips: [Grip] = []
        @Published var showsGrips = false
    }
    /// Aus jedem Thread lesbar, weil die Sitzung nebenher fragt
    private final class Shared: @unchecked Sendable {
        private let lock = NSLock()
        private var p = Page.cart
        var page: Page { get { lock.withLock { p } } set { lock.withLock { p = newValue } } }
    }

    nonisolated static let size = CGSize(width: 500, height: 330)
    /// Anklickbares je Seite: Rolle, Beschriftung, Wert, Lage im Fensterinhalt
    nonisolated static func elements(_ p: Page) -> [(role: String, label: String, value: String?, rect: CGRect)] {
        let tabs = Page.allCases.enumerated().map { i, t in ("Tab", t.rawValue, String?.none, CGRect(x: 20 + i * 112, y: 12, width: 104, height: 28)) }
        let own: [(String, String, String?, CGRect)] = switch p {
        case .cart: [("Zeile", "Kaffeetasse", "12,90 €", CGRect(x: 20, y: 60, width: 460, height: 40)),
                     ("Zeile", "Notizbuch", "8,50 €", CGRect(x: 20, y: 108, width: 460, height: 40)),
                     ("Hinweis", "Gutschein SOMMER ungültig", nil, CGRect(x: 20, y: 168, width: 280, height: 34)),
                     ("Text", "Gesamt", "21,40 €", CGRect(x: 20, y: 222, width: 200, height: 30)),
                     ("Taste", "Jetzt bezahlen", nil, CGRect(x: 310, y: 270, width: 170, height: 40))]
        case .address: [("Feld", "Name", "Erika Muster", CGRect(x: 20, y: 60, width: 460, height: 40)),
                        ("Feld", "Straße", "Testweg 1", CGRect(x: 20, y: 108, width: 460, height: 40)),
                        ("Feld", "Kundennummer", "4711-0815", CGRect(x: 20, y: 156, width: 460, height: 40)),
                        ("Taste", "Weiter", nil, CGRect(x: 310, y: 270, width: 170, height: 40))]
        case .pay: [("Auswahl", "Rechnung", nil, CGRect(x: 20, y: 60, width: 220, height: 60)),
                    ("Auswahl", "Karte", nil, CGRect(x: 260, y: 60, width: 220, height: 60)),
                    ("Text", "Betrag", "21,40 €", CGRect(x: 20, y: 222, width: 200, height: 30)),
                    ("Taste", "Bestellen", nil, CGRect(x: 310, y: 270, width: 170, height: 40))]
        case .pin: [("Feld", "PIN", "••••", CGRect(x: 20, y: 60, width: 220, height: 40))]
        }
        return (tabs + own).map { (role: $0.0, label: $0.1, value: $0.2, rect: $0.3) }
    }

    private let model = Model(), world = Shared(), overlay = AppShotDrawOverlay(), strip = AppShotStrip()
    private lazy var hud = HUDController()
    private var shop: NSWindow!, chat: NSWindow!, text: NSTextView!, panel: NSView!
    private var engine = TriggerEngine(config: {
        var c = TriggerConfig()
        c.t3Quick = DictationBinding(trigger: .key(keyCode: 96, modifiers: 0), mode: .toggle)   // F5
        return c
    }())
    private var session: AppShotSession?
    private var words: [AppShotReferences.Word] = []
    private var began = 0.0
    private var now: Double { ProcessInfo.processInfo.systemUptime - began }
    private var hintTask: Task<Void, Never>?
    /// Handlauf: nächster Satzteil, sobald eine Markierung sitzt
    private var phrases: [String] = []
    private var seenMarks = 0
    private var aborted = false

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.presentationOptions = [.autoHideDock]
        let bar = NSMenu(), item = NSMenuItem(), menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.submenu = menu; bar.addItem(item); NSApp.mainMenu = bar

        let f = NSScreen.main!.frame
        shop = window("Kasse, Testshop", CGRect(x: 12, y: f.maxY - 205 - Self.size.height - 28, width: Self.size.width, height: Self.size.height),
                      NSHostingView(rootView: ShopView(model: model, go: { [weak self] in self?.model.page = $0; self?.world.page = $0 })))
        let side = NSView(frame: CGRect(x: 0, y: 0, width: f.width - 536, height: Self.size.height))
        let scroll = NSTextView.scrollableTextView()
        text = scroll.documentView as? NSTextView
        text.isRichText = true; text.importsGraphics = true; text.font = .systemFont(ofSize: 12)
        scroll.frame = CGRect(x: 0, y: 0, width: side.frame.width, height: side.frame.height - 44)
        panel = NSHostingView(rootView: GripView(model: model))
        panel.frame = scroll.frame
        let head = NSHostingView(rootView: HStack {
            Button("1 Bild") { [weak self] in self?.byHand() }
            Button("6 Bilder") { [weak self] in Task { await self?.sixImages() } }
        }.padding(DS.pillSpacing))
        head.frame = CGRect(x: 0, y: side.frame.height - 44, width: side.frame.width, height: 44)
        side.addSubview(scroll); side.addSubview(panel); side.addSubview(head)
        panel.isHidden = true
        chat = window("Chat mit dem Agenten", CGRect(x: 524, y: shop.frame.minY, width: side.frame.width, height: side.frame.height), side)
        let caption = window("", CGRect(x: 12, y: 8, width: f.width - 24, height: 24), NSHostingView(rootView: SpeechView(model: model)), style: .borderless)
        caption.isOpaque = false; caption.backgroundColor = .clear

        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown]) { [weak self] e in
            guard let self else { return e }
            let flags = UInt64(e.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue), code = Int(e.type == .leftMouseDown ? 0 : e.keyCode)
            let r: TriggerEngine.Result = switch e.type {
            case .keyDown: engine.handle(.keyDown(keyCode: code, flags: flags, isRepeat: e.isARepeat, t: e.timestamp))
            case .keyUp: engine.handle(.keyUp(keyCode: code, flags: flags, t: e.timestamp))
            case .flagsChanged: engine.handle(.flags(keyCode: code, flags: flags, t: e.timestamp))
            default: engine.handle(.mouseDown(button: 0, flags: flags, t: e.timestamp))
            }
            for a in r.actions { perform(a) }
            return r.swallow ? nil : e
        }
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        NSApp.activate(ignoringOtherApps: true)
        shop.makeKeyAndOrderFront(nil)
    }

    private func window(_ title: String, _ r: CGRect, _ view: NSView, style: NSWindow.StyleMask = [.titled]) -> NSWindow {
        let w = NSWindow(contentRect: r, styleMask: style, backing: .buffered, defer: false)
        w.title = title; w.isReleasedWhenClosed = false; w.contentView = view
        w.setContentSize(r.size); w.setFrameOrigin(r.origin); w.orderFront(nil)
        return w
    }

    // MARK: Aufnahme, gleiche Griffe wie `AppController.handle`

    private func perform(_ a: TriggerEngine.Action) {
        switch a {
        case .startT3: start()
        case .t3ToggleScreenshot: session?.toggleShots()
        case .t3Delete: session?.delete()
        case .t3UndoDraw: overlay.undo()
        case .t3RedoDraw: overlay.redo()
        case .t3ClearDraw: overlay.clear()
        case .t3CaptureFrame: session?.nextPhoto()
        case .t3ToggleBlur: session?.toggleBlur()
        case .t3ToggleDrawPause, .t3CommandTap: session?.tapCommand()
        case .stop: Task { await finish() }
        case .discard, .cancel:
            session?.cancel(); session = nil; strip.close(); aborted = true
            hud.show(.message("Verworfen"), hideAfter: 1.2)
        default: break
        }
    }

    private func shopBounds() -> CGRect {
        let f = shop.frame, h = NSScreen.screens[0].frame.height
        return CGRect(x: f.minX, y: h - f.maxY, width: f.width, height: f.height)
    }

    private func shopPhoto() -> AppShotPhoto? {
        guard let v = shop.contentView?.superview, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
        v.cacheDisplay(in: v.bounds, to: rep)
        return rep.cgImage.map { AppShotPhoto(image: $0, bounds: shopBounds(), isWindow: true) }
    }

    private func start() {
        words = []; model.spoken = ""; seenMarks = 0; aborted = false
        began = ProcessInfo.processInfo.systemUptime
        let w = world, t0 = began, box = shopBounds(), top = box.height - Self.size.height
        let s = AppShotSession(options: .init(), overlay: overlay, system: .init(
            now: { ProcessInfo.processInfo.systemUptime - t0 },
            front: { FrontApp(pid: 0, bundleID: "com.example.kasse", name: "Testshop", bundleURL: nil) },
            target: { _, _ in .init(window: nil, display: box, windowBounds: box) },
            mouse: { nil }, isDark: { false },
            photo: { [weak self] _, _ in (await MainActor.run { self?.shopPhoto() }).map { .success($0) } ?? .failure(.failed("kein Foto")) },
            secure: { _ in w.page == .pin },
            facts: { _, _, _, dark in
                let p = w.page
                var c = DictationContext(bundleID: "com.example.kasse", appName: "Testshop")
                c.windowTitle = p.rawValue; c.secure = p == .pin
                guard !c.secure else { return AppShotFacts(ctx: c) }
                return AppShotFacts(ctx: c, appVersion: "1.0", dark: dark, text: Self.texts(p))
            },
            element: { p, _, _ in
                let local = CGPoint(x: p.x - box.minX, y: p.y - box.minY - top)
                return Self.hit(w.page, local).map { MouseTarget(cgPoint: p, role: $0.role, label: $0.label, value: $0.value) }
            },
            textUnder: { _, _ in [] }))
        s.onFreeMode = { [weak self] in self?.engine.t3FreeMode = $0 }
        s.onHint = { [weak self] in self?.hint($0) }
        s.onChange = { [weak self] in self?.refresh() }
        session = s
        hud.model.appShotLegend = true
        hud.model.t3Hint = nil
        s.start(withPhoto: true)
        refresh()
        if let p = phrases.first { phrases.removeFirst(); say(p) }
    }

    nonisolated private static func texts(_ p: Page) -> [String] { elements(p).map { [$0.label, $0.value].compactMap { $0 }.joined(separator: " ") } }
    nonisolated private static func hit(_ p: Page, _ at: CGPoint) -> (role: String, label: String, value: String?)? {
        elements(p).first { $0.rect.contains(at) }.map { ($0.role, $0.label, $0.value) }
    }

    private func refresh() {
        guard let s = session else { return }
        hud.show(.recordingT3(target: s.pillTarget(""), withScreenshot: s.count > 0, screenPermMissing: s.denied))
        strip.update(s, beside: hud.pillScreenRect, on: hud.pillScreen, legend: hud.model.appShotLegend)
    }

    private func hint(_ t: String) {
        hud.model.t3Hint = t
        hintTask?.cancel()
        hintTask = Task { try? await Task.sleep(for: .seconds(2.2)); if !Task.isCancelled { hud.model.t3Hint = nil } }
    }

    private func say(_ t: String) {
        let from = max(now, (words.last?.end ?? 0) + 0.04)
        for (k, x) in t.split(separator: " ").enumerated() { words.append(.init(text: String(x), start: from + Double(k) * 0.28, end: from + Double(k) * 0.28 + 0.24)) }
    }

    private func tick() {
        guard session != nil else { return }
        let heard = words.filter { $0.start <= now }
        let line = heard.map(\.text).joined(separator: " ")
        if line != model.spoken { model.spoken = line }
        hud.push(level: words.contains { $0.start <= now && ($0.end ?? 0) >= now } ? 0.6 : 0.05)
        let marks = overlay.drawing.count
        if marks > seenMarks, let p = phrases.first { phrases.removeFirst(); say(p) }
        seenMarks = marks
    }

    private func finish() async {
        guard let s = session else { return }
        session = nil; strip.close()
        hud.show(.processing(mode: .default))
        let t0 = ProcessInfo.processInfo.systemUptime, said = words
        let got = await AppShotMessage.collect(await s.finish().value)
        let pkg = AppShotMessage.package(text: said.map(\.text).joined(separator: " "), words: said, items: got.items, only: got.only, result: got.result)
        let ms = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
        let files = AppShotDelivery.write(got.result, root: FileManager.default.temporaryDirectory.appendingPathComponent("TellStage", isDirectory: true)) { names, _ in
            var items = got.items
            for i in items.indices { items[i].fileNames = names[items[i].number] ?? [] }
            return AppShotMessage.document(pkg.annotated, words: said, items: items, only: got.only, date: Date())
        }
        let d = AppShotDelivery(pkg, files: files)
        func since() -> Int { Int((ProcessInfo.processInfo.systemUptime - t0) * 1000) }
        await d.copy()
        let copied = since()
        hud.show(.copiedAppShot(withScreenshot: pkg.imageCount > 0), hideAfter: 4)
        _ = await files.value
        text.string = ""
        panel.isHidden = true
        chat.makeKeyAndOrderFront(nil)
        chat.makeFirstResponder(text)
        let before = since()
        text.paste(nil)
        let pasted = since() - before
        await pause(0.2)
        text.scrollRangeToVisible(NSRange(location: 0, length: 0))
        chat.title = "Chat: \(AppShotChipMode.shots(pkg.imageCount)), Text \(ms), kopiert \(copied), eingefügt +\(pasted) ms"
    }

    // MARK: 1 Bild, von außen bedient

    private func byHand() {
        shop.makeKeyAndOrderFront(nil)
        phrases = ["Schieb das", "hier hinter das", "hier und mach es grün."]
        key(96)
    }

    // MARK: 6 Bilder, selbst gespielt

    private func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    private func post(_ type: NSEvent.EventType, _ cg: CGPoint, _ mods: NSEvent.ModifierFlags) {
        let p = NSPoint(x: cg.x, y: NSScreen.screens[0].frame.height - cg.y)
        let n = NSWindow.windowNumber(at: p, belowWindowWithWindowNumber: 0)
        guard let w = NSApp.window(withWindowNumber: n),
              let e = NSEvent.mouseEvent(with: type, location: w.convertPoint(fromScreen: p), modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: n, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
        NSApp.postEvent(e, atStart: false)
    }

    private var cursor = CGPoint(x: 480, y: 300)
    private func glide(_ to: CGPoint, _ seconds: Double = 0.35, drag: NSEvent.ModifierFlags? = nil, bend: CGFloat = 0) async {
        let from = cursor, n = max(2, Int(seconds * 60))
        for k in 1...n {
            let u = CGFloat(k) / CGFloat(n), e = u * u * (3 - 2 * u)
            let p = CGPoint(x: from.x + (to.x - from.x) * e, y: from.y + (to.y - from.y) * e - sin(u * .pi) * bend)
            CGWarpMouseCursorPosition(p)
            if let drag { post(.leftMouseDragged, p, drag) }
            try? await Task.sleep(for: .milliseconds(16))
        }
        cursor = to
    }
    private func click(_ p: CGPoint, _ mods: NSEvent.ModifierFlags = []) async {
        await glide(p)
        post(.leftMouseDown, p, mods); await pause(0.06); post(.leftMouseUp, p, mods); await pause(0.25)
    }
    private func drag(_ a: CGPoint, _ b: CGPoint, _ mods: NSEvent.ModifierFlags = []) async {
        await glide(a)
        post(.leftMouseDown, a, mods); await pause(0.03)
        await glide(b, 0.5, drag: mods)
        post(.leftMouseUp, b, mods); await pause(0.25)
    }
    private func circle(_ r: CGRect) async {
        func at(_ g: Double) -> CGPoint { CGPoint(x: r.midX + r.width / 2 * CGFloat(cos(g)), y: r.midY + r.height / 2 * CGFloat(sin(g))) }
        await glide(at(0))
        post(.leftMouseDown, at(0), []); await pause(0.03)
        for k in 1...40 { let p = at(Double(k) / 40 * 2 * .pi); CGWarpMouseCursorPosition(p); post(.leftMouseDragged, p, []); await pause(0.016) }
        cursor = at(0)
        post(.leftMouseUp, cursor, []); await pause(0.25)
    }
    private func key(_ code: UInt16, _ mods: NSEvent.ModifierFlags = []) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                                        context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code) { NSApp.postEvent(e, atStart: false) }
        }
    }
    private func press(_ code: UInt16, _ mods: NSEvent.ModifierFlags = []) async { key(code, mods); await pause(0.5) }
    private func tapCommand() async {
        for flags in [NSEvent.ModifierFlags.command, []] {
            if let e = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                                        context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55) { NSApp.postEvent(e, atStart: false) }
            await pause(0.08)
        }
        await pause(0.5)
    }
    /// Mitte eines Elements in globalen Koordinaten
    private func at(_ label: String, dx: CGFloat = 0, dy: CGFloat = 0) -> CGPoint {
        let r = box(label)
        return CGPoint(x: r.midX + dx, y: r.midY + dy)
    }
    private func box(_ label: String) -> CGRect {
        let b = shopBounds(), top = b.height - Self.size.height
        let r = Self.elements(model.page).first { $0.label == label }?.rect ?? .zero
        return r.offsetBy(dx: b.minX, dy: b.minY + top)
    }
    private func check(_ what: String, _ ok: Bool) { model.grips.append(Grip(id: what, ok: ok)) }
    /// Markierung gesetzt UND auf der Zeichenfläche gemalt
    private func checkInk(_ what: String, _ ok: Bool) { check(what, ok && overlay.debugInkCurrent) }
    private var marks: Int { overlay.drawing.count }
    private var frames: Int { session?.count ?? 0 }
    /// Lage einer Miniatur im echten Streifen
    private func tile(_ i: Int, close: Bool = false) -> CGPoint? {
        guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView is NSHostingView<AppShotStripView> }) else { return nil }
        let h = NSScreen.screens[0].frame.height, content = CGFloat(frames) * 92 + 8
        // Der Streifen steht am rechten Ende, wenn er nicht ganz passt
        let x = w.frame.minX + 8 + CGFloat(i) * 92 - max(0, content - w.frame.width), y = h - w.frame.maxY + 8
        return close ? CGPoint(x: x + 84 - 13, y: y + 13) : CGPoint(x: x + 40, y: y + 34)
    }

    private func sixImages() async {
        guard session == nil else { return }
        phrases = []; model.grips = []; panel.isHidden = false; text.string = ""
        shop.makeKeyAndOrderFront(nil)
        // Vorspiel: abbrechen und „Ohne Bild“
        let before = NSPasteboard.general.changeCount
        await press(96)
        check("Start: Rahmen und Stift sofort da", overlay.debugPanelsCapturing && frames == 1)
        await press(1); check("S: alle Bilder weg", frames == 0)
        await press(1); check("S noch einmal: wieder ein Foto", frames == 1 || session?.mode == .free)
        await press(53); check("Esc: abgebrochen, nichts kopiert", aborted && session == nil && NSPasteboard.general.changeCount == before)
        await pause(1.4)

        // Bild 1: Nummer, Kreis, zurück, wieder her, leeren
        await press(96)
        say("Im Warenkorb muss das hier weg")
        await pause(0.7); await click(at("Gutschein SOMMER ungültig")); checkInk("Klick: Nummer 1", marks == 1)
        say("und das hier ist falsch.")
        await circle(box("Gesamt").insetBy(dx: -6, dy: -6)); checkInk("Ziehen: Kreis", marks == 2)
        await press(51); checkInk("⌫: letzte Markierung weg", marks == 1)
        await press(6, [.command, .shift]); checkInk("⇧⌘Z: Markierung wieder da", marks == 2)
        await press(6, [.command]); checkInk("⌘Z: zurück", marks == 1)
        await press(6, [.command, .shift])

        // Frei bedienen, dann Bild 2
        await tapCommand(); check("⌘: frei bedienen, Zeichenfläche weg", session?.mode == .free && overlay.debugPanelsOrderedOut)
        let paid = model.paid
        await click(at("Jetzt bezahlen")); check("Klick geht an die App", model.paid == paid + 1)
        await click(at("Adresse")); check("Seite gewechselt", model.page == .address)
        await tapCommand(); check("⌘ noch einmal: Bild 2", frames == 2 && session?.mode == .drawing)
        say("Auf der Seite Adresse gehört dieses Feld hier")
        await pause(1.2); await drag(at("Name", dx: 120), at("Straße", dx: 60), [.shift]); checkInk("⇧ Ziehen: Pfeil", marks == 1 && isArrow)
        say("unter die Straße, die Nummer darf keiner sehen.")
        let secret = box("Kundennummer")
        await drag(CGPoint(x: secret.minX + 130, y: secret.minY + 4), CGPoint(x: secret.maxX - 4, y: secret.maxY - 4), [.option])
        checkInk("⌥ Ziehen: verpixelt", overlay.drawing.blurRects.count == 1)
        await press(11); check("B: Verpixeln an", overlay.blurMode)
        await drag(CGPoint(x: secret.minX + 2, y: secret.minY + 4), CGPoint(x: secret.minX + 120, y: secret.maxY - 4))
        checkInk("B und Ziehen: verpixelt", overlay.drawing.blurRects.count == 2)
        await press(11); check("B: Stift zurück", !overlay.blurMode)

        // Bild 3 mit Leertaste, sofort verwerfen
        await press(49); check("Leertaste: nächstes Bild", frames == 3)
        await press(51); check("⌫ ohne Markierung: Bild verworfen", frames == 2)

        // Bild 3: Rahmen
        await click(at("Zahlung")); await tapCommand()
        say("Bei Zahlung soll diese Auswahl hier")
        let card = box("Karte").insetBy(dx: -5, dy: -5)
        await pause(0.6); await drag(card.origin, CGPoint(x: card.maxX, y: card.maxY), [.control]); checkInk("⌃ Ziehen: Rahmen", marks == 1)
        say("schon gewählt sein.")
        await press(8); checkInk("C: alles leeren", marks == 0)
        await drag(card.origin, CGPoint(x: card.maxX, y: card.maxY), [.control])

        // Passwortfeld
        await tapCommand(); await click(at("PIN")); let had = frames
        await tapCommand(); await pause(0.6)
        check("Passwortfeld: kein Bild", frames == had && session?.mode == .free)

        // Bild 4 bis 7, eins davon über die Übersicht wieder weg
        await click(at("Warenkorb")); await tapCommand()
        say("Die Kaffeetasse hier"); await pause(0.5); await click(at("Kaffeetasse"))
        await press(49)
        say("und das Notizbuch hier"); await pause(0.5); await click(at("Notizbuch"))
        await press(49); await press(49)
        check("Übersicht: \(frames) Bilder", frames == had + 4 && tile(0) != nil)
        if let p = tile(frames - 1, close: true) { await click(p); await pause(0.3) }
        check("Kreuz auf der Miniatur: Bild weg", frames == had + 3)
        if let p = tile(1) { await click(p); await pause(0.3) }
        checkInk("Klick auf Miniatur: Bild 2 wieder offen", session?.currentNumber == 2 && marks == 3)
        say("Das hier noch fett."); await pause(0.1); await click(at2(x: 120, y: 80)); checkInk("Im alten Bild weiter markieren", marks == 4)
        if let p = tile(frames - 1) { await click(p); await pause(0.3) }
        say("und hier Platz lassen."); await click(at("Jetzt bezahlen", dx: -200))
        await pause(1.2)
        let expected = frames
        await press(36)
        for _ in 0..<40 where session != nil || chat.title == "Chat mit dem Agenten" { await pause(0.25) }
        await pause(0.5)
        check("Enter: \(expected) Bilder und Text eingefügt", session == nil && expected == 6 && text.string.contains("Bild 6"))
        // Ergebnis zeigen, dann die Liste
        await pause(5)
        for k in 1...4 { text.scrollToVisible(NSRect(x: 0, y: CGFloat(k) * 260, width: 10, height: 260)); await pause(1.6) }
        panel.isHidden = false
        chat.title = model.grips.allSatisfy(\.ok) ? "Fertig: alle \(model.grips.count) Griffe gehen" : "Fertig: \(model.grips.filter { !$0.ok }.count) Fehler"
    }
    private func at2(x: CGFloat, y: CGFloat) -> CGPoint { let b = shopBounds(); return CGPoint(x: b.minX + x, y: b.maxY - Self.size.height + y) }
    private var isArrow: Bool { if case .arrow? = overlay.drawing.marks.last { true } else { false } }
}

private struct ShopView: View {
    @ObservedObject var model: AppShotStage.Model
    var go: (AppShotStage.Page) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.white
            ForEach(Array(AppShotStage.elements(model.page).enumerated()), id: \.offset) { _, e in
                element(e.role, e.label, e.value)
                    .frame(width: e.rect.width, height: e.rect.height)
                    .offset(x: e.rect.minX, y: e.rect.minY)
            }
        }
        .frame(width: AppShotStage.size.width, height: AppShotStage.size.height)
        .environment(\.colorScheme, .light)
    }

    @ViewBuilder private func element(_ role: String, _ label: String, _ value: String?) -> some View {
        switch role {
        case "Tab":
            Button { if let p = AppShotStage.Page(rawValue: label) { go(p) } } label: {
                Text(label).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(model.page.rawValue == label ? Color.blue.opacity(0.15) : Color.gray.opacity(0.08)).contentShape(Rectangle())
            }.buttonStyle(.plain)
        case "Taste":
            Button { model.paid += 1 } label: {
                Text(model.paid > 0 && label == "Jetzt bezahlen" ? "\(label) (\(model.paid))" : label).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.blue).contentShape(Rectangle())
            }.buttonStyle(.plain)
        default:
            HStack { Text(label); Spacer(); Text(value ?? "") }
                .foregroundStyle(role == "Hinweis" ? Color.red : .black).padding(.horizontal, DS.pillPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.gray.opacity(0.08))
        }
    }
}

private struct GripView: View {
    @ObservedObject var model: AppShotStage.Model
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: DS.textLineGap) {
                    ForEach(Array(model.grips.enumerated()), id: \.offset) { i, g in
                        Label(g.ok ? g.id : "FEHLER \(g.id)", systemImage: g.ok ? "checkmark" : "xmark")
                            .foregroundStyle(g.ok ? Color.primary : .red).id(i)
                    }
                }.font(DS.Typo.rowTitle).padding(DS.pillSpacing).frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: model.grips.count) { _, n in proxy.scrollTo(n - 1) }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

private struct SpeechView: View {
    @ObservedObject var model: AppShotStage.Model
    var body: some View {
        Text(model.spoken.isEmpty ? " " : "Gesprochen: \(String(model.spoken.suffix(110)))")
            .font(DS.Typo.rowTitle).foregroundStyle(.white).lineLimit(1)
            .padding(.horizontal, DS.pillPadding).frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.7))
    }
}
#endif
