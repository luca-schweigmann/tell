#if DEBUG
import AppKit
import Metal
import SwiftUI
import TellClips

/// Runs the production views in an offline, disposable LabTest guest. No app launch hooks,
/// event taps, system permissions, audio engine, real pasteboard or system-wide keystrokes.
@MainActor
final class GlassLab: NSObject, NSApplicationDelegate {
    static func run() -> Never {
        guard Bundle.main.bundleURL.path.hasPrefix("/Volumes/LabTest/") else { exit(64) }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        setenv("SUPERWISPR_HOME", home.path, 1)
        setenv("TELL_DEFAULTS_SUITE", "dev.tell.GlassProduct", 1)
        let app = NSApplication.shared
        let delegate = GlassLab()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
        exit(0)
    }

    private lazy var state = SettingsRenderer.sampleState()
    private lazy var main = MainWindowController(state: state)
    private lazy var preferences = SettingsWindowController(state: state)
    private lazy var hud = HUDController()
    private var board: NSWindow?
    private var background: NSWindow?
    private var item: NSStatusItem?
    private lazy var menuOwner = AppController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let bar = NSMenu()
        let root = bar.addItem(withTitle: "Tell", action: nil, keyEquivalent: "")
        root.submenu = NSMenu()
        root.submenu?.addItem(withTitle: "Tell beenden", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = bar
        item = NSStatusBar.system.statusItem(withLength: 30)
        item?.button?.image = MenuBarIcon.image(recording: false)
        NSApp.activate()
        let screen = NSScreen.main!.frame
        let back = NSWindow(contentRect: screen, styleMask: .borderless, backing: .buffered, defer: false)
        back.contentView = NSHostingView(rootView: LinearGradient(colors: [.indigo, .cyan, .orange],
                                                                   startPoint: .bottomLeading, endPoint: .topTrailing))
        back.orderFront(nil)
        background = back
        let clickTest = Bundle.main.object(forInfoDictionaryKey: "TellClickTest") as? Bool == true
        if clickTest {
            let text = "Ausflug am Samstag\nWir starten am See.\nDanach wandern wir zum Hafen.\nPistazieneis"
            let now = Date().timeIntervalSince1970
            state.previewHistory = [
                HistoryItem(id: 3, ts: now - 60, app: "com.apple.mail", mode: "default", raw: text, text: text),
                HistoryItem(id: 2, ts: now - 90, app: "com.apple.Notes", mode: "default",
                            raw: "Danach nach Hause", text: "Danach nach Hause")
            ]
        }
        if let win = main.window {
            let frame = NSScreen.main!.visibleFrame
            win.setFrame(CGRect(x: frame.midX - 453, y: frame.maxY - 520, width: 906, height: 520), display: true)
            win.makeKeyAndOrderFront(nil)
        }
        if Bundle.main.object(forInfoDictionaryKey: "TellToolbarTest") as? Bool == true {
            showToolbar(0)
        } else if !clickTest { show(0) }
    }

    /// Gleiche Testdaten, je vier Seiten bei Start- und Mindestbreite, hell und dunkel.
    private func showToolbar(_ step: Int) {
        let pages: [MainSection] = [.history, .meetings, .videos, .words]
        guard step < pages.count * 4 else {
            state.section = .history
            return
        }
        let group = step / pages.count
        if step.isMultiple(of: pages.count), let win = main.window, let screen = win.screen {
            let frame = screen.visibleFrame
            let width = group < 2 ? MainWindowController.size.width : MainWindowController.minSize.width
            let height = MainWindowController.minSize.height
            win.setFrame(CGRect(x: frame.midX - width / 2, y: frame.maxY - height,
                                width: width, height: height), display: true)
            NSApp.appearance = NSAppearance(named: group.isMultiple(of: 2) ? .aqua : .darkAqua)
        }
        state.section = pages[step % pages.count]
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.showToolbar(step + 1) }
    }

    func show(_ step: Int) {
        var delay = 3.5
        func listen(_ audio: AudioWatchdog.State, locked: Bool = false) {
            hud.show(.recording(mode: .default, locked: locked))
            hud.setAudio(audio)
            for i in 0..<18 { hud.push(level: Float(abs(sin(Double(i) * 0.53)))) }
        }
        switch step {
        case 0: NSApp.appearance = NSAppearance(named: .aqua)
        case 1: listen(.waiting); delay = 2.2
        case 2:
            item?.button?.image = MenuBarIcon.image(recording: true)
            listen(.live)
            delay = 3.2
        case 3:
            item?.button?.image = MenuBarIcon.image(recording: false)
            hud.show(.processing(mode: .default))
            delay = 2.3
        case 4: hud.show(.done(ms: 80), hideAfter: 1.05); delay = 1.8
        case 5: state.search.present()
        case 6:
            state.search.dismiss()
            state.section = .meetings
        case 7: NSApp.appearance = NSAppearance(named: .darkAqua)
        case 8: state.section = .videos
        case 9: NSApp.appearance = NSAppearance(named: .aqua)
        case 10:
            state.section = .meetings
            MeetingsRenderer.active(state, archive: SuperWisprHome.url.appendingPathComponent("meetings"))
        case 11: NSApp.appearance = NSAppearance(named: .darkAqua)
        case 12: state.section = .words
        case 13: state.section = .videos
        case 14:
            state.section = .history
            main.window?.makeFirstResponder(nil)
        case 15:
            state.settingsTab = .dictation
            preferences.window?.makeKeyAndOrderFront(nil)
        case 16: NSApp.appearance = NSAppearance(named: .aqua)
        case 17, 18:
            preferences.window?.orderOut(nil)
            board?.orderOut(nil)
            let dark = step == 18
            NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let win = NSWindow(contentRect: .init(x: 0, y: 0, width: 820, height: 494),
                               styleMask: .borderless, backing: .buffered, defer: false)
            win.contentView = NSHostingView(rootView: WarningSamples(dark: dark))
            win.center()
            win.orderFront(nil)
            board = win
        case 19:
            board?.orderOut(nil)
            let win = NSWindow(contentRect: .init(x: 0, y: 0, width: 840, height: 480),
                               styleMask: .borderless, backing: .buffered, defer: false)
            if #available(macOS 26, *) { win.contentView = NSHostingView(rootView: GlassComparison()) }
            win.center()
            win.orderFront(nil)
            board = win
            delay = 5
        case 20, 21:
            board?.orderOut(nil)
            NSApp.appearance = NSAppearance(named: step == 20 ? .aqua : .darkAqua)
            let samples = NSHostingView(rootView: TrimSamples())
            let win = NSWindow(contentRect: NSRect(origin: .zero, size: samples.fittingSize),
                               styleMask: [.titled, .closable], backing: .buffered, defer: false)
            win.contentView = samples
            win.title = "Ausschnitt"
            win.center()
            win.makeKeyAndOrderFront(nil)
            board = win
        case 22:
            board?.orderOut(nil)
            let about = NSWindow(contentViewController: NSHostingController(rootView: AboutTellView(playPreview: true)))
            about.styleMask = [.titled, .closable, .fullSizeContentView]
            about.title = "Über Tell"
            about.titleVisibility = .hidden
            about.titlebarAppearsTransparent = true
            about.center()
            about.makeKeyAndOrderFront(nil)
            board = about
            delay = 5
        case 23...26:
            board?.orderOut(nil)
            let dark = step.isMultiple(of: 2)
            NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let win = NSWindow(contentRect: .init(x: 0, y: 0, width: 820, height: 564),
                               styleMask: .borderless, backing: .buffered, defer: false)
            win.contentView = NSHostingView(rootView: AppShotSamples(hints: step >= 25, dark: dark))
            win.center()
            win.orderFront(nil)
            board = win
            delay = 5
        case 27:
            board?.orderOut(nil)
            main.window?.makeKeyAndOrderFront(nil)
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.appearance = NSAppearance(named: .darkAqua)
            menuOwner.populateStatusMenu(menu, state: state)
            item?.menu = menu
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.item?.button?.performClick(nil) }
            return
        default: return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.show(step + 1) }
    }
}

/// Control and HUD in the same window, at the same backing scale and position on each background.
@available(macOS 26, *)
private struct GlassComparison: View {
    private let metal = MTLCreateSystemDefaultDevice() != nil
    private let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    private let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<4) { row in
                HStack(spacing: DS.GlassSample.columnGap) {
                    Text("Systemglas").font(.body.weight(.medium)).frame(width: 117, height: 36)
                        .glassEffect(.regular, in: .capsule)
                    HUDPill(phase: .processing(mode: .default), levels: [])
                    HUDPill(phase: .recording(mode: .default, locked: true),
                            levels: HUDRenderer.sampleLevels(), elapsed: 75)
                    HUDPill(phase: .message("Das Mikrofon fehlt"), levels: [])
                }
                .fixedSize()
                .frame(width: 840, height: 110)
                .background {
                    switch row {
                    case 0: Color.white
                    case 1: Color.black
                    case 2: DS.GlassSample.neutral
                    default:
                        LinearGradient(colors: [.indigo, .cyan, .yellow, .orange, .pink, .indigo],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                }
                .environment(\.colorScheme, row == 1 ? .dark : .light)
            }
            Text("Metal \(metal ? "an" : "aus"),  Transparenz reduzieren \(reduced ? "an" : "aus"),  Kontrast erhöhen \(contrast ? "an" : "aus")")
                .font(.caption).foregroundStyle(.secondary).frame(height: 40)
        }
        .environment(\.pillClock, 0.3)
    }
}

private struct WarningSamples: View {
    let dark: Bool
    var body: some View {
        VStack(spacing: DS.GlassSample.rowGap) {
            HUDPill(phase: .recording(mode: .default, locked: false), levels: [], audio: .silent)
            HUDPill(phase: .recording(mode: .default, locked: false), levels: [], audio: .noSignal)
            HUDPill(phase: .recording(mode: .default, locked: true), levels: HUDRenderer.sampleLevels(), elapsed: 75)
            HUDPill(phase: .message("Das Mikrofon fehlt"), levels: [])
            HUDPill(phase: .rescued(.appSwitched, id: UUID()), levels: [])
            HUDPill(phase: .recordingT3(target: "Atelier", withScreenshot: true, screenPermMissing: false),
                    levels: HUDRenderer.sampleLevels())
            HUDPill(phase: .done(ms: 75), levels: [])
        }
        .environment(\.pillClock, 0.3)
        .frame(width: 820, height: 494)
        .background(dark ? DS.GlassSample.dark : DS.GlassSample.light)
    }
}

/// Die echte Schnittleiste mit gleichförmigen und wechselnden synthetischen Videobildern.
private struct TrimSamples: View {
    private static let frames: [NSImage] = [NSColor.white, .black].map { tint in
        NSImage(size: .init(width: 92, height: 54), flipped: false) { rect in
            tint.setFill()
            rect.fill()
            return true
        }
    }

    var body: some View {
        VStack(spacing: DS.pageHorizontal) {
            ForEach(0..<3) { row in
                ClipTrimBar(trim: .constant(Self.selection),
                            frames: (0..<10).map { Self.frames[row < 2 ? row : $0 % 2] })
                    .frame(height: DS.Clip.trimHeight)
            }
        }
        .padding(DS.pageHorizontal)
        .frame(width: 640)
    }

    private static var selection: ClipTrim {
        var selection = ClipTrim(duration: 10)
        selection.setStart(1)
        selection.setEnd(9)
        return selection
    }
}

/// Nur in der netzlosen Testhülle. Die Ansichten sind dieselben wie im schwebenden Panel.
private struct AppShotSamples: View {
    let hints: Bool
    let dark: Bool

    private static let notices = [
        "Bild 3 verworfen", "Passwortfeld, kein Bild", "Ausgeschlossene App, kein Bild",
        "Verpixeln", "Stift", "Ohne Bild", "Foto hat nicht geklappt, ⌘ für ein neues"
    ]

    var body: some View {
        Group {
            if hints {
                VStack(spacing: DS.GlassSample.columnGap / 2) {
                    ForEach(Self.notices, id: \.self) { text in
                        let drawing = text == "Verpixeln" || text == "Stift"
                        let empty = text == "Ohne Bild" || text.hasPrefix("Foto") || text.contains("kein Bild")
                        HUDPill(phase: .recordingT3(target: drawing ? "draw:Bild 2" :
                                                    (empty ? "free:Frei bedienen" : "free:Frei bedienen, 2 Bilder"),
                                                    withScreenshot: !empty, screenPermMissing: false),
                                levels: [], t3Hint: text)
                    }
                    HUDPill(phase: .copiedAppShot(withScreenshot: true), levels: [])
                }
            } else {
                VStack(spacing: DS.Shots.gap * 2) {
                    ForEach([1, 2, 6, 10], id: \.self) { count in
                        let draw = count == 1 || count == 6
                        let target = draw ? "draw:Bild \(count)" : "free:Frei bedienen, \(count) Bilder"
                        let legend = count == 1
                        VStack(spacing: DS.Shots.gap) {
                            HUDPill(phase: .recordingT3(target: target, withScreenshot: true, screenPermMissing: false),
                                    levels: HUDRenderer.sampleLevels(), appShotLegend: legend)
                                .padding(.bottom, legend ? AppShotLegend.height + AppShotLegend.gap : 0)
                            AppShotStripView(items: thumbnails(count, draw), canReopen: true,
                                             maxWidth: count == 10 ? 608 : 800, open: { _ in }, discard: { _ in })
                        }
                    }
                }
            }
        }
        .environment(\.pillClock, 0.3)
        .frame(width: 820, height: 564)
        .background(dark ? DS.GlassSample.dark : DS.GlassSample.light)
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    private func thumbnails(_ count: Int, _ draw: Bool) -> [AppShotStripView.Item] {
        (1...count).map { number in
            .init(id: number, number: number, image: Self.images[number - 1], current: draw && number == count, marks: 0)
        }
    }

    // Ausschließlich erfundene Miniaturen. Kein Auslesen von Fenstern, Dateien oder Zwischenablage.
    private static let images: [CGImage?] = [
        ("Fähre", "ferry.fill", Color.teal), ("Zug", "tram.fill", .indigo), ("Hotel", "bed.double.fill", .blue),
        ("Rad", "bicycle", .mint), ("Weg", "map.fill", .green), ("Gipfel", "mountain.2.fill", .orange),
        ("Hütte", "house.fill", .brown), ("Essen", "fork.knife", .purple), ("Bus", "bus.fill", .cyan),
        ("Hafen", "sailboat.fill", .teal)
    ].map { sample($0.0, icon: $0.1, tint: $0.2) }

    private static func sample(_ name: String, icon: String, tint: Color) -> CGImage? {
        let image = VStack(spacing: DS.Shots.gap) {
            Image(systemName: icon).font(.largeTitle).foregroundStyle(tint)
            Text(name).font(.headline)
        }.frame(width: 168, height: 108).background(tint.opacity(0.10)).background(.background)
        let thumbnail = ImageRenderer(content: image.environment(\.colorScheme, .light)).cgImage
        guard name == "Hotel" else { return thumbnail }
        return AppShotRender.plated(thumbnail, bounds: CGRect(x: 0, y: 0, width: 168, height: 108),
                                    blurs: [CGRect(x: 54, y: 64, width: 60, height: 28)])
    }
}
#endif
