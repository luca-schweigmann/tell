#if DEBUG || TELL_DEV
import AppKit
import SwiftUI
import TellCore
import TellMCP
import TellSync

/// Offscreen-Fenster, das sich wie das aktive Fenster zeichnet (aktive Ampel, Akzentfarben statt grauer Inaktiv-Optik).
final class SnapshotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}

/// `SuperWispr --render-settings <ordner | out.png>`: rendert Hauptfenster und Einstellungsfenster offscreen
/// (wird nie gezeigt) mit Beispielzustand, hell und dunkel, Retina 2×.
@MainActor
enum SettingsRenderer {
    /// Echtes Hauptfenster samt (transparenter) Titelleiste, offscreen gezeichnet.
    static func snapshotWindow(state: AppState, size: CGSize, dark: Bool) -> Data? {
        snapshot(MainRootView(state: state, settings: state.settings), size: size, dark: dark,
                 styleMask: MainWindowController.styleMask, style: MainWindowController.style)
    }

    /// Beliebige Fenster-Ansicht offscreen (weit außerhalb jedes Bildschirms, nie gezeigt), inklusive Titelleiste.
    static func snapshot<V: View>(_ view: V, size: CGSize, dark: Bool, styleMask: NSWindow.StyleMask,
                                  style: (NSWindow) -> Void) -> Data? {
        // wie auf einem Retina-Display: Haarlinien und Rundung auf 2× (der Render-Mac hängt evtl. an einem 1×-Monitor)
        let host = NSHostingController(rootView: view.environment(\.controlActiveState, .key).environment(\.displayScale, 2))
        host.sizingOptions = []
        host.sceneBridgingOptions = []
        let win = SnapshotWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                                 styleMask: styleMask, backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        style(win)
        win.contentViewController = host
        win.setContentSize(size)
        defer { win.close() }   // nie gezeigt
        for _ in 0..<4 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            win.contentView?.layoutSubtreeIfNeeded()
        }
        guard let frameView = win.contentView?.superview ?? win.contentView else { return nil }
        return png(of: frameView)
    }

    /// Ansicht als PNG in doppelter Auflösung (scharf auf Retina, unabhängig vom Bildschirm, an dem gerendert wird).
    static func png(of view: NSView, scale: CGFloat = 2) -> Data? {
        bitmap(of: view, scale: scale)?.representation(using: .png, properties: [:])
    }

    static func bitmap(of view: NSView, scale: CGFloat = 2) -> NSBitmapImageRep? {
        let b = view.bounds
        guard b.width > 0, b.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(b.width * scale), pixelsHigh: Int(b.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = b.size
        view.cacheDisplay(in: b, to: rep)
        return rep
    }

    static func sampleState() -> AppState {
        let s = AppState()
        s.persistsSettingsTab = false   // nie in die echten Einstellungen schreiben
        s.sttReady = true
        s.cohereInstalled = true
        s.cohereBackend = .metal
        s.modelsInternal = true
        s.hotkeyActive = true
        s.tapActive = true
        s.accessibility = true
        s.micAuthorized = true
        s.inputDevices = [
            .init(id: 1, uid: "AppleUSBAudioEngine:RODE:PodMic USB", name: "RØDE PodMic USB", bluetooth: false),
            .init(id: 2, uid: "BuiltInMicrophoneDevice", name: "MacBook-Mikrofon", bluetooth: false),
            .init(id: 3, uid: "AA-BB-CC:input", name: "AirPods Pro", bluetooth: true),
        ]
        s.inputInUse = "RØDE PodMic USB"
        // Render liest die echten Einstellungen (nie schreiben): gespeichertes Mikrofon als erstes Beispielgerät zeigen
        let uid = Settings.shared.inputDeviceUID
        if !uid.isEmpty {
            s.inputDevices[0].uid = uid
            if !Settings.shared.inputDeviceName.isEmpty { s.inputDevices[0].name = Settings.shared.inputDeviceName }
            s.inputInUse = s.inputDevices[0].name
        }
        s.recordings = [
            .init(url: URL(fileURLWithPath: "/tmp/a.wav"), date: Date().addingTimeInterval(-120), seconds: 252, done: false),
            .init(url: URL(fileURLWithPath: "/tmp/b.wav"), date: Date().addingTimeInterval(-900), seconds: 8, done: true),
        ]
        // Zeitbasis frühestens 04:30 heute: die Beispiele eines Tages (bis 3,9 h zurück) bleiben in ihrem Kalendertag,
        // sonst rutschen sie zwischen 00:00 und 04:30 über Mitternacht und der Verlauf hätte vier statt drei Tage
        let startOfToday = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        let now = max(Date().timeIntervalSince1970, startOfToday + 16_200)
        let day = 86_400.0
        // Verlauf: dichte Liste über drei Tage aus verschiedenen Apps (synthetisch, keine echten Personen)
        let samples: [(Double, String, String)] = [
            (360, "com.apple.mail", "Hallo Alex, wie besprochen schicke ich dir morgen früh die aktuellen GraphQL-Zahlen für Kunde Nord. Sag Bescheid, wenn du vorher noch etwas brauchst."),
            (1_320, "net.whatsapp.WhatsApp", "Bin in zehn Minuten da, bring den Schlüssel mit."),
            (2_880, "com.t3tools.t3code", "Bau die Supabase Edge Function so um, dass sie den Webhook erst nach erfolgreicher Signaturprüfung verarbeitet, und schreib einen Test dafür."),
            (5_400, "com.apple.Notes", "Idee für den Newsletter: drei kurze Tipps zur Morgenroutine und ein Link zum neuen Kursplan."),
            (9_300, "com.apple.MobileSMS", "Klingt gut, dann sehen wir uns Donnerstag um sieben."),
            (12_200, "com.google.Chrome", "Wie richte ich eine Weiterleitung von der alten Domain auf die neue ein, ohne dass die Seite neu bewertet wird?"),
            (day + 3_000, "com.apple.mail", "Kannst du das Budget für die neuen Fotos bis Freitag freigeben? Dann mache ich den Termin mit dem Studio fix."),
            (day + 6_100, "com.anthropic.claudefordesktop", "Fass mir die drei wichtigsten Punkte aus dem Protokoll zusammen und formuliere daraus eine kurze Mail an das Team."),
            (day + 9_800, "com.apple.Terminal", "git log seit Montag nur für den Ordner app"),
            (day + 14_000, "net.whatsapp.WhatsApp", "Danke dir, das war ein richtig gutes Training heute!"),
            (3 * day + 2_000, "com.apple.iCal", "Zahnarzt auf nächste Woche verschieben"),
            (3 * day + 5_500, "com.apple.Notes", "Budget Q1: Fotos, Website und zwei neue Kursformate."),
            (3 * day + 8_000, "com.t3tools.t3code", "Schreib den Selftest so, dass er ohne echtes Fenster läuft."),
        ]
        let rows: [[String: Any]] = samples.enumerated().map { i, x in
            ["id": samples.count - i, "ts": now - x.0, "app": x.1, "mode": "default", "stt_ms": 61, "polish_ms": 0, "text": x.2]
        }
        if let data = try? JSONSerialization.data(withJSONObject: ["items": rows]) {
            struct R: Decodable { var items: [HistoryItem] }
            s.previewHistory = (try? JSONDecoder().decode(R.self, from: data))?.items
        }
        // Glossar, Vokabel-Modell und Apple Intelligence als fester Beispielzustand (nie Datei oder echtes Gerät)
        s.previewLocalGlossary = true
        s.previewCLIState = .missing
        s.previewScreenCapture = .allowed
        s.previewT3Installed = false
        s.agents = .sample(.updated)
        s.localGlossary = LocalGlossaryData(
            terms: ["GraphQL", "Supabase", "Edge Functions", "PostgreSQL", "FastAPI", "Linear", "ACME-142", "Sprint Planning", "Kunde Nord",
                    "Budgetrahmen"],
            aliases: ["graph ql": "GraphQL", "super base": "Supabase", "post gres": "PostgreSQL"])
        s.ctcModelAvailable = false
        s.ctcLoaded = false
        s.ctcDownloadProgress = nil
        s.ctcDownloadError = nil
        s.previewSnippets = true
        s.snippets = [
            Snippet(id: "a", trigger: "Kalender-Link", text: "https://cal.com/beispiel/30min", rev: 1, device: "render", updated: now),
            Snippet(id: "b", trigger: "Signatur", text: "Viele Grüße und bis bald", rev: 1, device: "render", updated: now),
            Snippet(id: "c", trigger: "Standard-Zusage", text: "Danke für die Einladung, ich bin dabei. Schick mir gern vorab die Agenda.",
                    rev: 1, device: "render", updated: now),
            Snippet(id: "d", trigger: "Budget-Freigabe", text: "Das Budget ist freigegeben, du kannst bestellen.",
                    rev: 1, device: "render", updated: now),
            Snippet(id: "e", trigger: "Adresse", text: "Musterstraße 12\n70173 Stuttgart", rev: 1, device: "render", updated: now),
        ]
        s.appleIntelligenceAvailable = true
        s.appleIntelligenceStatus = "bereit"
        return s
    }

    static func settingsWindow(state: AppState, size: CGSize, dark: Bool, search: SettingsSearch = SettingsSearch()) -> SnapshotWindow {
        let window = SnapshotWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                                    styleMask: SettingsWindowController.styleMask, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let view = SettingsRootView(state: state, settings: state.settings, search: search)
            .environment(\.displayScale, 2)
        SettingsWindowController.install(view, in: window)
        return window
    }

    static func snapshotSettingsWindow(state: AppState, size: CGSize = SettingsWindowController.size, dark: Bool) -> Data? {
        let window = settingsWindow(state: state, size: size, dark: dark)
        defer { window.close() }
        window.becomeMain()
        for _ in 0..<4 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        return settingsImage(window)
    }

    static func settingsImage(_ window: NSWindow) -> Data? {
        guard let host = window.contentView, let frame = host.superview else { return nil }
        return scrollSnapshot(of: frame, host: host, settings: window)
    }

    /// Bei Scroll-Kanten liefert cacheDisplay unter macOS 26 leere Flächen, bei Glas weiße Masken.
    /// Nur die sichtbaren Ausschnitte an ihrer Fensterposition zeichnen, ohne den Inhalt zu verschieben.
    static func scrollSnapshot(of frame: NSView, host: NSView, settings: NSWindow? = nil) -> Data? {
        guard #available(macOS 26, *) else { return png(of: frame) }
        var clips: [NSView] = []
        var searchField: NSSearchField?
        var hasGlass = false
        func collect(_ view: NSView) {
            for child in view.subviews where !child.isHidden && child.alphaValue > 0 {
                if child is SettingsPages.Container {
                    // Der Seitenhost enthält auch die Ausblendung über dem NSClipView.
                    clips.append(child)
                } else if let scroll = child as? NSScrollView {
                    clips.append(scroll.contentView)
                } else {
                    if let field = child as? NSSearchField { searchField = field }
                    if child is NSGlassEffectView { hasGlass = true }
                    collect(child)
                }
            }
        }
        collect(host)
        if settings != nil && !hasGlass { return png(of: frame) }
        guard let image = bitmap(of: frame), let graphics = NSGraphicsContext(bitmapImageRep: image) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = graphics
        func draw(_ view: NSView, clear: Bool = false) {
            let rect = frame.convert(view.bounds, from: view)
            let visible = frame.convert(view.visibleRect, from: view).intersection(frame.bounds).intersection(rect)
            guard !visible.isEmpty, let layer = bitmap(of: view) else { return }
            NSGraphicsContext.saveGraphicsState()
            visible.clip()
            if clear { rect.fill(using: .copy) }
            layer.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        }
        frame.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            frame.bounds.fill(using: settings == nil ? .destinationOver : .copy)
            for clip in clips { draw(clip) }
            if let settings {
                if let searchField { draw(searchField) }
                if let titleBar = settings.standardWindowButton(.closeButton)?.superview { draw(titleBar) }
                for item in settings.toolbar?.items ?? [] {
                    if let view = item.view { draw(view, clear: true) }
                }
            }
        }
        return image.representation(using: .png, properties: [:])
    }

    struct Job {
        var name: String
        var section: MainSection
        var size: CGSize
        var dark: Bool
        /// gesetzt: Einstellungsfenster auf diesem Reiter statt Hauptfenster
        var settingsTab: SettingsTab? = nil
        /// Beispielzustand vor dem Zeichnen anpassen (Segment, ⌘K-Suche …)
        var setup: (@MainActor (AppState) -> Void)? = nil
        /// gesetzt: eigene Ansicht statt Fenster (z. B. Feedback-Sheet), bekommt „dunkel“
        var custom: (@MainActor (Bool) -> Data?)? = nil
    }

    static var windowSize: CGSize { CGSize(width: MainWindowController.size.width, height: MainWindowController.size.height) }

    /// Rendert Jobs als `<dir>/<prefix><name>.png`.
    static func render(_ jobs: [Job], into dir: URL, prefix: String = "") -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var ok = true
        for j in jobs {
            let state = sampleState()
            state.section = j.section
            j.setup?(state)
            let url = dir.appendingPathComponent("\(prefix)\(j.name).png")
            let data: Data?
            if let custom = j.custom {
                data = custom(j.dark)
            } else if let tab = j.settingsTab {
                state.settingsTab = tab
                data = snapshotSettingsWindow(state: state, size: j.size, dark: j.dark)
            } else {
                data = snapshotWindow(state: state, size: j.size, dark: j.dark)
            }
            let done = data.map { (try? $0.write(to: url)) != nil } ?? false
            print("\(done ? "OK" : "FEHLER") \(url.path)")
            ok = ok && done
        }
        return ok
    }

    /// ⌘K offen mit Treffern aus Verlauf, Meetings (synthetisches Archiv im Temp-Ordner) und Wörtern
    static func searchSetup(query: String) -> @MainActor (AppState) -> Void {
        { state in
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-render-search-\(UUID().uuidString)", isDirectory: true)
            MeetingsRenderer.search(state, archive: tmp)
            state.meetings.searchQuery = ""
            state.search.present()
            state.search.query = query
        }
    }

    /// Tell 5.0: Sidebar mit 3 Einträgen, dichter Verlauf, Wörter, Einstellungsfenster, ⌘K (Vorschau-Export)
    static func tell5Jobs() -> [Job] {
        let both: (String, MainSection, SettingsTab?, (@MainActor (AppState) -> Void)?) -> [Job] = { name, section, tab, setup in
            [true, false].map { dark in
                Job(name: "\(name)-\(dark ? "dark" : "light")", section: section, size: tab == nil ? windowSize : SettingsWindowController.size, dark: dark, settingsTab: tab, setup: setup)
            }
        }
        return both("01-sidebar-verlauf", .history, nil, nil)
            + both("03-woerter-woerterbuch", .words, nil, { $0.wordsSegment = .dictionary })
            + both("04-woerter-snippets", .words, nil, { $0.wordsSegment = .snippets })
            + settingsJobs()
            + compactJobs()
            + appShotsPermissionJobs()
            + feedbackSheetJobs()
            + syncSheetJobs()
            + settingsSheetJobs()
            + both("06-cmd-k-suche", .history, nil, searchSetup(query: "budget"))
            + both("06b-cmd-k-leer", .history, nil, { $0.search.present() })
    }

    /// Alle fünf Seiten, dazu „KI-Agents“ in den drei Zuständen und „Allgemein“ mit fehlender Freigabe
    static func settingsJobs() -> [Job] {
        let cases: [(String, SettingsTab, (@MainActor (AppState) -> Void)?)] = [
            ("settings-1-allgemein", .general, nil),
            ("settings-1-allgemein-freigabe-fehlt", .general, { $0.accessibility = false }),
            ("settings-2-diktieren", .dictation, nil),
            ("settings-3-aufnehmen", .capture, nil),
            ("settings-4-agents-neu", .agents, { $0.agents = .sample(.fresh) }),
            ("settings-4-agents-an", .agents, { $0.agents = .sample(.open) }),
            ("settings-4-agents-nach-update", .agents, { $0.agents = .sample(.updated) }),
            ("settings-5-erweitert", .advanced, nil),
        ]
        return cases.flatMap { name, tab, setup in
            [false, true].map { dark in
                Job(name: "\(name)-\(dark ? "dark" : "light")", section: .history, size: SettingsWindowController.size, dark: dark,
                    settingsTab: tab, setup: setup)
            }
        }
    }

    /// Enge Fenster, fehlende Rechte und leere Listen ohne Zugriff auf echte Daten.
    static func compactJobs() -> [Job] {
        [true, false].flatMap { dark -> [Job] in
            let mode = dark ? "dark" : "light"
            let size = MainWindowController.minSize
            return [
                Job(name: "compact-empty-\(mode)", section: .history, size: size, dark: dark,
                    setup: { $0.previewHistory = [] }),
                Job(name: "compact-permission-\(mode)", section: .history, size: size, dark: dark,
                    setup: { $0.micAuthorized = false; $0.accessibility = false }),
                Job(name: "compact-search-\(mode)", section: .history, size: size, dark: dark,
                    setup: searchSetup(query: "Kein solcher Eintrag")),
                Job(name: "compact-settings-\(mode)", section: .history, size: SettingsWindowController.minSize,
                    dark: dark, settingsTab: .dictation, setup: {
                        $0.inputInUse = "Konferenzmikrofon im großen Besprechungsraum am Ende des Flurs"
                        $0.inputDevices[0].name = $0.inputInUse ?? ""
                    }),
            ]
        }
    }

    /// Einstellungen › Aufnehmen in jedem Stand der Bildschirmaufnahme (`settings-appshots-<stand>-hell.png`, `-dunkel.png`).
    /// Liest nie die echte Freigabe.
    static func appShotsPermissionJobs() -> [Job] {
        ScreenCaptureStatus.allCases.flatMap { status in
            [false, true].map { dark in
                Job(name: "settings-appshots-\(status.rawValue)-\(dark ? "dunkel" : "hell")", section: .history,
                    size: SettingsWindowController.size, dark: dark, settingsTab: .capture,
                    setup: { $0.previewScreenCapture = status })
            }
        }
    }

    /// Feedback-Sheet „Problem oder Idee melden“ mit Beispieltext und offener Diagnose (synthetisch, kein Netz)
    static func feedbackSheetJobs() -> [Job] {
        [true, false].map { dark in
            Job(name: "10-settings-feedback-sheet-\(dark ? "dark" : "light")", section: .history, size: windowSize, dark: dark,
                custom: { dark in snapshotFeedbackSheet(dark: dark) })
        }
    }

    static func snapshotFeedbackSheet(dark: Bool) -> Data? {
        let diagnostics = FeedbackDiagnostics.build(
            info: Bundle.main.infoDictionary ?? ["CFBundleShortVersionString": "5.5.1", "CFBundleVersion": "38"],
            os: ProcessInfo.processInfo.operatingSystemVersion, architecture: FeedbackDiagnostics.currentArchitecture,
            memoryBytes: 32 * 1_073_741_824, sttReady: true, sttLoading: false, micAuthorized: true, accessibility: true,
            statusNote: nil, privateTerms: [])
        let model = FeedbackModel(diagnostics: diagnostics)
        model.summary = "Pille bleibt nach dem Einfügen stehen"
        model.details = "Nach einem langen Diktat in Mail bleibt die Pille sichtbar, bis ich erneut die Taste drücke."
        model.showDiagnostics = true
        return snapshotSheet(FeedbackSheet(model: model), width: DS.Feedback.width, dark: dark)
    }

    /// Sheet offscreen in seiner echten Höhe: erst messen (Inhalt misst sich selbst, `CappedScrollView`), dann zeichnen.
    static func snapshotSheet<V: View>(_ view: V, width: CGFloat, dark: Bool) -> Data? {
        let probe = NSHostingController(rootView: view.environment(\.colorScheme, dark ? .dark : .light).environment(\.displayScale, 2))
        let win = SnapshotWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: width, height: 300),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        win.contentViewController = probe
        for _ in 0..<4 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            probe.view.layoutSubtreeIfNeeded()
        }
        let height = probe.view.fittingSize.height
        win.close()
        return snapshot(view, size: CGSize(width: width, height: max(120, height)), dark: dark, styleMask: [.borderless], style: { _ in })
    }

    /// Relay-Attrappe für Renders: jede Anfrage scheitert wie ohne Netz, es verlässt nie ein Byte den Prozess
    private struct OfflineRelay: SyncHTTPClient {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
    }

    /// Geräte-Sync im Temp-Ordner mit eigener Defaults-Suite: nie der echte Schlüssel, nie Netz, kein WLAN-Listener.
    /// Verbunden = Schlüssel direkt im Store (ohne Abgleich), WLAN-Schalter vorher an (Standard nach dem Aktivieren).
    static func renderSync(enabled: Bool, then draw: (DeviceSync) -> Data?) -> Data? {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-render-sync-\(UUID().uuidString)", isDirectory: true)
        let suite = "tell-render-sync-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return nil }
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let sync = DeviceSync(home: root, folder: .some(nil), relay: .some(DeviceSync.builtInRelayURL), relayClient: OfflineRelay(),
                              device: "render", defaults: defaults,
                              glossary: LocalGlossaryStore(url: root.appendingPathComponent("data/glossary.json")),
                              snippets: SnippetStore(url: root.appendingPathComponent("snippets/snippets.json"), device: "render"))
        if enabled {
            sync.lanEnabled = true
            do { try sync.store.enable(key: SyncKey.random()) } catch { return nil }
            sync.refreshPairing()
        }
        return draw(sync)
    }

    /// Geräte-Sync-Sheet: aus, aus mit „Koppeln“ offen, eingerichtet ohne QR, mit „Gerät hinzufügen“ (QR auf Abruf),
    /// mit „Erweitert“ offen (Wörter verborgen) und mit sichtbaren Wiederherstellungs-Wörtern; hell und dunkel
    static func syncSheetJobs() -> [Job] {
        let status = "Zuletzt abgeglichen vor 2 Minuten"
        // „-voll“: dieselbe Ansicht ohne Höhengrenze, damit die Abnahme auch die gescrollten Zeilen sieht
        let full: (DeviceSyncSheet) -> AnyView = { AnyView($0.environment(\.sheetMaxBodyHeight, .infinity)) }
        let cases: [(String, Bool, (DeviceSync) -> AnyView)] = [
            ("11-sync-aus", false, { AnyView(DeviceSyncSheet(sync: $0) {}) }),
            ("12-sync-aus-koppeln", false, { AnyView(DeviceSyncSheet(sync: $0, showPairing: true) {}) }),
            ("13-sync-eingerichtet", true, { AnyView(DeviceSyncSheet(sync: $0, statusOverride: status) {}) }),
            ("13b-sync-geraet-hinzufuegen", true,
             { AnyView(DeviceSyncSheet(sync: $0, statusOverride: status, showDeviceAdder: true) {}) }),
            ("14-sync-eingerichtet-erweitert", true, { AnyView(DeviceSyncSheet(sync: $0, statusOverride: status, showAdvanced: true) {}) }),
            ("14-sync-eingerichtet-erweitert-voll", true, { full(DeviceSyncSheet(sync: $0, statusOverride: status, showAdvanced: true) {}) }),
            ("15-sync-eingerichtet-woerter-voll", true,
             { full(DeviceSyncSheet(sync: $0, statusOverride: status, showAdvanced: true, showWords: true) {}) }),
        ]
        return cases.flatMap { name, enabled, make in
            [false, true].map { dark in
                Job(name: "\(name)-\(dark ? "dark" : "light")", section: .history, size: windowSize, dark: dark,
                    custom: { dark in renderSync(enabled: enabled) { snapshotSheet(make($0), width: DS.Sync.sheetWidth, dark: dark) } })
            }
        }
    }

    /// Die übrigen Einstellungs-Sheets (Ausgeschlossene Apps, Lokale Etiketten, App-Shot-Optionen) mit Beispielwerten
    /// aus einer eigenen Defaults-Suite (nie die echten Einstellungen)
    static func settingsSheetJobs() -> [Job] {
        let sample: (@escaping @MainActor (Settings) -> AnyView) -> (@MainActor (Bool) -> Data?) = { make in
            { dark in
                let suite = "tell-render-sheets-\(UUID().uuidString)"
                guard let defaults = UserDefaults(suiteName: suite) else { return nil }
                defer { defaults.removePersistentDomain(forName: suite) }
                defaults.set(["com.apple.mail", "com.apple.MobileSMS", "com.apple.Notes", "com.apple.Safari"], forKey: "excludedApps")
                defaults.set(["Praxis", "Steuer"], forKey: "customLocalLabels")
                defaults.set(true, forKey: "t3ScreenshotDefault")
                return snapshotSheet(make(Settings(defaults: defaults)), width: DS.Clip.sheetWidth, dark: dark)
            }
        }
        let cases: [(String, @MainActor (Settings) -> AnyView)] = AdvancedTopic.allCases.enumerated().map { i, topic -> (String, @MainActor (Settings) -> AnyView) in
            ("sheet-\(i + 1)-\(topic.rawValue)", { @MainActor s in AnyView(AdvancedSheet(topic: topic, state: sampleState(), settings: s) {}) })
        }
        return cases.flatMap { name, make in
            [false, true].map { dark in
                Job(name: "\(name)-\(dark ? "dark" : "light")", section: .history, size: windowSize, dark: dark, custom: sample(make))
            }
        }
    }

    /// `--render-settings-window <ordner>`: nur das Einstellungsfenster und die Fenster hinter „Erweitert“
    static func runSettingsWindow(dir: String) -> Int32 {
        render(settingsJobs() + settingsSheetJobs(), into: URL(fileURLWithPath: dir)) ? 0 : 1
    }

    /// `--render-earned-invite <ordner>`: Verlauf mit der verdienten Einladung (D-013), hell und dunkel
    /// (`earned-invite-light.png`, `earned-invite-dark.png`). Liest und schreibt keine Einstellungen.
    static func runEarnedInvite(dir: String) -> Int32 {
        let jobs = [false, true].map { dark in
            Job(name: "earned-invite-\(dark ? "dark" : "light")", section: .history, size: windowSize, dark: dark,
                setup: { $0.previewEarnedInviteMinutes = 38 })
        }
        return render(jobs, into: URL(fileURLWithPath: dir)) ? 0 : 1
    }

    /// `--render-settings <ordner>`: Tell-5.0-Satz mit festen Namen. `--render-settings <stem>.png`: jeder Bereich und
    /// jeder Einstellungs-Reiter als `<stem>-<name>-{light,dark}.png` daneben. `--render-settings <datei>.json`:
    /// Bedienungshilfen-Abzug für den Selftest (`SurfaceProbe`).
    static func run(outPath: String) -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let out = URL(fileURLWithPath: outPath)
        // `.json`: Bedienungshilfen-Bäume der Oberflächen für den Selftest (keine Bilder)
        if out.pathExtension == "json" { return SurfaceProbe.dump(to: out) }
        if out.pathExtension.isEmpty {
            return render(tell5Jobs(), into: out) ? 0 : 1
        }
        let dir = out.deletingLastPathComponent(), stem = out.deletingPathExtension().lastPathComponent
        let jobs = MainSection.allCases.flatMap { s in
            [false, true].map { dark in Job(name: "\(s.rawValue)-\(dark ? "dark" : "light")", section: s, size: windowSize, dark: dark) }
        } + SettingsTab.allCases.flatMap { t in
            [false, true].map { dark in
                Job(name: "settings-\(t.rawValue)-\(dark ? "dark" : "light")", section: .history, size: SettingsWindowController.size, dark: dark, settingsTab: t)
            }
        }
        return render(jobs, into: dir, prefix: "\(stem)-") ? 0 : 1
    }

    // MARK: Webhooks (Einstellungen › Erweitert › Für Entwickler)

    /// Beispielzustand für Renders: drei Adressen (zugestellt, fehlgeschlagen, aus), nie Dateien oder Netz
    static func webhooksPreview(empty: Bool = false) -> WebhookService {
        if empty { return .preview(endpoints: [], delivery: [:]) }
        let eps = [
            WebhookEndpoint(id: "a1", url: "https://hooks.example.com/tell/events", events: [.dictationCreated, .clipCreated],
                            payloadMode: .idOnly, enabled: true, secretRef: "r1"),
            WebhookEndpoint(id: "b2", url: "https://automation.example.org/webhook/tell-transkripte",
                            events: [.transcriptReady, .meetingCompleted, .clipCreated], payloadMode: .inline, enabled: true, secretRef: "r2"),
            WebhookEndpoint(id: "c3", url: "http://127.0.0.1:8787/tell", events: WebhookEvent.subscribable, payloadMode: .idOnly,
                            enabled: false, secretRef: "r3"),
        ]
        return .preview(endpoints: eps, delivery: [
            "a1": .init(state: .ok, detail: "Zugestellt, vor 2 Min."),
            "b2": .init(state: .failed, detail: "Fehlgeschlagen: HTTP 500, vor 12 Min."),
        ])
    }

    /// `--render-webhooks <ordner>`: Abschnitt (gefüllt und leer), Hinzufügen-Sheet (leer, Fehler, Secret) und das ganze
    /// Fenster „Für Entwickler“, hell und dunkel
    static func runWebhooks(dir: String) -> Int32 {
        let pageWidth = DS.contentMaxWidth + 2 * DS.pageHorizontal
        let section: (Bool) -> @MainActor (Bool) -> Data? = { empty in
            { dark in
                let view = WebhooksSection(service: webhooksPreview(empty: empty)).padding(DS.pageHorizontal).frame(width: pageWidth)
                    .background(DS.canvas)
                return snapshotSheet(view, width: pageWidth, dark: dark)
            }
        }
        let sheet: (String, WebhookAddSheet.Phase) -> @MainActor (Bool) -> Data? = { url, phase in
            { dark in snapshotSheet(WebhookAddSheet(service: webhooksPreview(empty: true), url: url, phase: phase) {},
                                    width: DS.Clip.sheetWidth, dark: dark) }
        }
        let full: @MainActor (Bool) -> Data? = { dark in
            let saved = WebhookService.shared
            WebhookService.shared = webhooksPreview()
            defer { WebhookService.shared = saved }
            let state = sampleState()
            return snapshotSheet(AdvancedSheet(topic: .developer, state: state, settings: state.settings) {}, width: DS.Clip.sheetWidth, dark: dark)
        }
        let secret = String(repeating: "9f3c1a7e", count: 8)
        let cases: [(String, @MainActor (Bool) -> Data?)] = [
            ("01-section-filled", section(false)), ("02-section-empty", section(true)),
            ("03-add-sheet", sheet("https://hooks.example.com/tell", .form)),
            ("04-add-sheet-error", sheet("http://example.com/tell", .form)),
            ("05-secret-sheet", sheet("", .secret(url: "https://hooks.example.com/tell", secret: secret))),
            ("06-developer-sheet", full),
        ]
        let jobs = cases.flatMap { name, make in
            [true, false].map { dark in
                Job(name: "\(name)-\(dark ? "dark" : "light")", section: .history, size: windowSize, dark: dark, custom: make)
            }
        }
        return render(jobs, into: URL(fileURLWithPath: dir)) ? 0 : 1
    }
}

extension AgentSettings {
    enum Sample { case fresh, open, updated }

    /// Beispielzustände der Seite „KI-Agents“: neu installiert, alles gewählt, nach dem Update mit Einzelfreigaben
    static func sample(_ s: Sample) -> AgentSettings {
        var a = AgentAccess()
        guard s != .fresh else { return AgentSettings(preview: a) }
        a.enabled = true
        a.words = .on
        a.dictations = s == .open ? .on : .off
        a.captures = s == .open ? .on : .selected
        a.meetings = s == .open ? .off : .selected
        return AgentSettings(preview: a, singles: .init(meetings: 2, appShots: 1, videos: 2), connected: ["Claude Code"], available: [.codex])
    }
}
#endif
