#if DEBUG || TELL_DEV
import AppKit
import SwiftUI
import TellClips
import Vision

/// Bleibt außerhalb jedes Bildschirms, auch wenn macOS es hereinholen will.
private final class OffscreenWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Gibt gepostete Klicks mit ihrem Ort zurück. Die Ereignisschlange rechnet ihn über den Fensterserver um, und der
/// verschiebt Fenster außerhalb des Bildschirms, solange der Mac gesperrt ist: Der Klick träfe dann nichts.
private final class ClickApplication: NSApplication {
    var clicks: [NSEvent] = []

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?, inMode mode: RunLoop.Mode, dequeue: Bool) -> NSEvent? {
        guard let e = super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: dequeue) else { return nil }
        guard let i = clicks.firstIndex(where: { $0.type == e.type && $0.windowNumber == e.windowNumber }) else { return e }
        return dequeue ? clicks.remove(at: i) : clicks[i]
    }
}

private extension NSView {
    @objc func tellAcceptsFirstMouse(_ event: NSEvent?) -> Bool { true }

    /// Diese App wird nie aktiv. Ohne das verschluckt macOS jeden Klick als „Fenster nach vorne holen“.
    static let everyClickCounts: Void = {
        guard let old = class_getInstanceMethod(NSView.self, #selector(NSView.acceptsFirstMouse(for:))),
              let new = class_getInstanceMethod(NSView.self, #selector(NSView.tellAcceptsFirstMouse(_:))) else { return }
        method_setImplementation(old, method_getImplementation(new))
    }()
}

/// Echte Ansicht in einem nie gezeigten Fenster, bedient mit Maus- und Tastenereignissen nur dieses Prozesses.
/// Kein CGEvent, keine fremde App, keine Bedienungshilfen. Koordinaten: Punkte ab oben links.
@MainActor
final class ClickStage {
    struct Line { var text: String; var rect: CGRect }

    let window: NSWindow
    private let host: NSView
    private let app: ClickApplication

    init<V: View>(_ view: V, size: CGSize, dark: Bool = false, styleMask: NSWindow.StyleMask = [.titled, .fullSizeContentView]) {
        app = ClickApplication.shared as! ClickApplication   // vor jedem anderen NSApplication.shared dieses Prozesses
        app.setActivationPolicy(.prohibited)
        NSView.everyClickCounts
        host = NSHostingView(rootView: view.environment(\.controlActiveState, .key).environment(\.displayScale, 2))
        window = OffscreenWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                                 styleMask: styleMask, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        MainWindowController.style(window)
        window.contentView = host
        window.setContentSize(size)
        NSApp.finishLaunching()
        window.setFrameOrigin(CGPoint(x: -20_000, y: -20_000))   // Titelleiste und Inhalt holen es sonst herein
        precondition(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) }, "Testfenster läge auf dem Bildschirm")
        window.orderFrontRegardless()   // SwiftUI nimmt Klicks nur in einem geordneten Fenster an
        settle(0.8)
        precondition(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) }, "Testfenster ist auf den Bildschirm gewandert")
    }

    func close() { window.close() }

    /// Ereignisse dieses Prozesses abarbeiten, bis die Ansicht ruht
    func settle(_ seconds: TimeInterval = 0.5) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
            host.layoutSubtreeIfNeeded()
        }
    }

    func click(_ p: CGPoint, count: Int = 1, right: Bool = false) {
        let at = CGPoint(x: p.x, y: host.bounds.height - p.y)
        for n in 1...count {
            let types: [NSEvent.EventType] = right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
            // Beide über die Ereignisschlange wie eine echte Maus: Textauswahl wartet schon im Drücken auf das Loslassen
            for (i, type) in types.enumerated() {
                guard let e = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime + Double(i) * 0.04, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: i, clickCount: n, pressure: i == 0 ? 1 : 0) else { continue }
                app.clicks.append(e)
                app.postEvent(e, atStart: false)
            }
            settle(0.05)
        }
        settle()
    }

    // With the macOS 26 scroll-edge effect, cacheDisplay on the window can
    // return transparent scroll areas. Capture the visible clip views at their
    // actual window coordinates. Never expand, reorder, or scroll a document.
    var png: Data? {
        let view = window.contentView?.superview ?? host
        guard #available(macOS 26, *) else { return SettingsRenderer.png(of: view) }
        guard let bitmap = SettingsRenderer.bitmap(of: view),
              let graphics = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = graphics

        func drawClips(_ parent: NSView) {
            for child in parent.subviews where !child.isHidden && child.alphaValue > 0 {
                if let scroll = child as? NSScrollView {
                    let clip = scroll.contentView
                    let rect = view.convert(clip.bounds, from: clip)
                    let visible = view.convert(clip.visibleRect, from: clip).intersection(view.bounds)
                    guard !visible.isEmpty, let image = SettingsRenderer.bitmap(of: clip) else { continue }
                    NSGraphicsContext.saveGraphicsState()
                    visible.clip()
                    image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1,
                               respectFlipped: false, hints: nil)
                    NSGraphicsContext.restoreGraphicsState()
                } else {
                    drawClips(child)
                }
            }
        }
        drawClips(host)
        // The window server normally supplies this backdrop. Otherwise Vision
        // sees transparent pixels as black, including behind the black lettering.
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill(using: .destinationOver)
        }
        return bitmap.representation(using: .png, properties: [:])
    }

    func save(_ url: URL) { try? png?.write(to: url) }

    /// Sichtbare Textzeilen mit Ort, von oben nach unten (lokale Texterkennung)
    func lines() -> [Line] {
        guard let png, let src = CGImageSourceCreateWithData(png as CFData, nil), let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return [] }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["de-DE", "en-US"]
        req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([req])
        let size = host.bounds.size
        return (req.results ?? []).compactMap { r in
            guard let t = r.topCandidates(1).first?.string else { return nil }
            let b = r.boundingBox
            return Line(text: t, rect: CGRect(x: b.minX * size.width, y: (1 - b.maxY) * size.height,
                                              width: b.width * size.width, height: b.height * size.height))
        }.sorted { $0.rect.minY < $1.rect.minY }
    }

    func line(_ part: String) -> Line? { lines().first { $0.text.localizedCaseInsensitiveContains(part) } }

    /// Was ⌘C kopieren würde, über eine eigene Ablage (nie die des Nutzers)
    var selection: String? {
        guard let responder = window.firstResponder as? NSObject else { return nil }
        if let t = responder as? NSTextView { return (t.string as NSString).substring(with: t.selectedRange()) }
        let pb = NSPasteboard(name: .init("tell.click.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        guard let s = responder as? NSServicesMenuRequestor, s.writeSelection?(to: pb, types: [.string]) == true else { return nil }
        return pb.string(forType: .string)
    }
}

/// `--click-probe <ordner>`: bedient die Wege, die Vertrauen brechen, und schreibt Befund (`probe.json`) und Bilder.
@MainActor
enum ClickProbe {
    struct Check: Codable { var name: String; var ok: Bool; var detail: String }

    static func run(dir: String) -> Int32 {
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var checks: [Check] = []
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            checks.append(Check(name: name, ok: ok, detail: detail))
            print("\(ok ? "OK    " : "FEHLER") \(name) \(detail)")
        }
        history(out, check)
        videos(out, check)
        guard let data = try? JSONEncoder().encode(checks), (try? data.write(to: out.appendingPathComponent("probe.json"))) != nil else { return 1 }
        return 0
    }

    /// Transkript unter einem Video: Klick klappt auf, „Weniger“ klappt zu, der Eintrag darunter rückt mit
    private static func videos(_ out: URL, _ check: (String, Bool, String) -> Void) {
        guard var prepared = MeetingsRenderer.wait({ await ClipsRenderer.prepare() }) else { return check("Videos: Beispiele", false, "") }
        defer { try? FileManager.default.removeItem(at: prepared.tmp) }
        let segment = ClipTranscriptSegment(start: 0, end: 5, text: longText.trimmingCharacters(in: .whitespaces) + " " + String(repeating: "Dazu kommt noch ein weiterer Satz. ", count: 6) + "Ganz unten steht Zimtschnecke.")
        guard let data = try? JSONEncoder().encode([segment]), (try? data.write(to: prepared.clips[0].transcriptURL)) != nil else {
            return check("Videos: Transkript", false, "")
        }
        prepared.clips[0].manifest.transcript = .ready
        let state = SettingsRenderer.sampleState()
        state.section = .videos
        state.previewClips = prepared.clips
        state.previewExpandedClip = prepared.clips.first?.id
        let stage = ClickStage(MainRootView(state: state, settings: state.settings), size: CGSize(width: 820, height: 1_000))
        defer { stage.close() }
        stage.save(out.appendingPathComponent("videos-1-zu.png"))
        guard let first = stage.line("Eintrag hier"), let next = stage.line("Trainer-Update") else { return check("Videos: Transkript sichtbar", false, "") }
        stage.click(CGPoint(x: first.rect.midX, y: first.rect.midY))
        stage.save(out.appendingPathComponent("videos-2-klick.png"))
        let end = stage.line("Zimtschnecke"), moved = stage.line("Trainer-Update")
        check("Videos: Klick aufs Transkript klappt auf, Nachbar rückt nach unten",
              end != nil && moved.map { $0.rect.minY > next.rect.minY + 10 && $0.rect.minY > (end?.rect.maxY ?? .infinity) } == true,
              "Nachbar \(Int(next.rect.minY)) → \(moved.map { "\(Int($0.rect.minY))" } ?? "verdeckt")")
        if let less = stage.line("Weniger") { stage.click(CGPoint(x: less.rect.midX, y: less.rect.midY)) }
        check("Videos: „Weniger“ klappt wieder zu",
              stage.line("Zimtschnecke") == nil && abs((stage.line("Trainer-Update")?.rect.minY ?? 0) - next.rect.minY) < 3, "")
    }

    static let longText = " genau, also der Eintrag hier ist absichtlich lang, damit er in der Liste nicht in zwei Zeilen passt. "
        + "Wir planen den Umbau in drei Schritten, zuerst die Liste, danach die Suche und am Schluss die Einstellungen. "
        + "Dazwischen testen wir jeden Schritt mit echten Klicks, damit am Ende nichts springt und nichts verdeckt wird. "
        + "Wenn alles passt, schreiben wir die Zusammenfassung und feiern mit Pistazieneis."

    private static func history(_ out: URL, _ check: (String, Bool, String) -> Void) {
        let state = SettingsRenderer.sampleState()
        let now = Date().timeIntervalSince1970
        func item(_ id: Int, _ app: String, _ text: String) -> HistoryItem {
            HistoryItem(id: id, ts: now - Double(10 - id), app: app, mode: "default", raw: text, text: text)
        }
        state.previewHistory = [item(3, "com.apple.mail", "Oben steht eine kurze Nachricht."), item(2, "com.apple.Notes", longText),
                                item(1, "com.apple.MobileSMS", "Darunter folgt der Nachbar.")]
        let stage = ClickStage(MainRootView(state: state, settings: state.settings), size: CGSize(width: 820, height: 600))
        defer { stage.close() }
        stage.save(out.appendingPathComponent("verlauf-1-zu.png"))
        if let words = stage.line("Wörter") ?? stage.line("Worter") { stage.click(CGPoint(x: words.rect.midX, y: words.rect.midY)) }
        check("Sidebar: Klick öffnet den Bereich", state.section == .words, "\(state.section)")
        state.section = .history
        stage.settle()
        guard let first = stage.line("Eintrag hier"), let next = stage.line("Nachbar") else { return check("Verlauf: Beispiel sichtbar", false, "") }
        check("Verlauf: Eintrag beginnt groß und ohne Leerzeichen", first.text.hasPrefix("Genau"), first.text)
        check("Verlauf: eingeklappt ohne Schluss", stage.line("Pistazieneis") == nil, "")

        let word = CGPoint(x: first.rect.midX, y: first.rect.midY)
        stage.click(word)
        stage.save(out.appendingPathComponent("verlauf-2-klick.png"))
        let end = stage.line("Pistazieneis"), moved = stage.line("Nachbar")
        check("Verlauf: Klick auf ein Wort klappt auf, Nachbar rückt nach unten",
              end != nil && moved.map { $0.rect.minY > next.rect.minY + 20 && $0.rect.minY > (end?.rect.maxY ?? .infinity) } == true,
              "Schluss \(end.map { "\(Int($0.rect.maxY))" } ?? "fehlt"), Nachbar \(Int(next.rect.minY)) → \(moved.map { "\(Int($0.rect.minY))" } ?? "verdeckt")")

        stage.click(word, count: 2)
        stage.save(out.appendingPathComponent("verlauf-3-doppelklick.png"))
        let selected = stage.selection ?? ""
        check("Verlauf: Doppelklick wählt ein Wort, Eintrag bleibt offen",
              !selected.isEmpty && longText.contains(selected) && !selected.contains(" ") && stage.line("Pistazieneis") != nil
              && (stage.line("Nachbar")?.rect.minY ?? 0) > (stage.line("Pistazieneis")?.rect.maxY ?? .infinity), "„\(selected)“")

        // neben dem Text, unter der Uhrzeit
        if let end = stage.line("Pistazieneis") { stage.click(CGPoint(x: 790, y: end.rect.midY)) }
        stage.save(out.appendingPathComponent("verlauf-4-wieder-zu.png"))
        check("Verlauf: Klick neben den Text klappt wieder zu",
              stage.line("Pistazieneis") == nil && abs((stage.line("Nachbar")?.rect.minY ?? 0) - next.rect.minY) < 3, "")

        // Doppelklick auf den eingeklappten Eintrag: nie halb offen
        stage.click(word, count: 2)
        stage.save(out.appendingPathComponent("verlauf-5-doppelklick-zu.png"))
        let e = stage.line("Pistazieneis"), n = stage.line("Nachbar")
        check("Verlauf: Doppelklick auf eingeklappten Eintrag lässt ihn offen, nichts überdeckt",
              n != nil && e.map { n!.rect.minY > $0.rect.maxY } == true, "offen=\(e != nil)")
    }
}
#endif
