#if DEBUG || TELL_DEV
import AppKit
import SwiftUI
import TellClips
import TellCore

/// `SuperWispr --render-clips <ordner>`: Tell Clips offscreen in Hell und Dunkel (Retina, nie ein sichtbares Fenster).
/// App-Shot-Pille (nur Foto), Setup-Karte, Aufnahme-Leiste mit Kamera-Bubble und Vollbild, Bereichswahl, Bereich Videos.
/// Clips sind echte, synthetisch aufgenommene Pakete (ClipSynth → AVAssetWriter) in einem Temp-Ordner.
@MainActor
enum ClipsRenderer {
    struct Prepared {
        var tmp: URL
        var clips: [ClipPackage]
        /// echte Export-Frames im Studio-Look (aus share.mp4 gelesen)
        var studio: [(name: String, image: CGImage)] = []
    }

    /// Renders fassen den echten Schlüsselbund nie an
    static let renderKeys = InMemoryJournalKey()

    /// Schritt 1 (async): echte Clip-Pakete synthetisch aufnehmen, Filmstreifen vorladen
    static func prepare() async -> Prepared? {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-render-clips-\(UUID().uuidString)", isDirectory: true)
        do {
            let clips = try await sampleClips(store: ClipStore(root: tmp, keys: renderKeys))
            for c in clips { _ = await ClipFrameCache.shared.loadFrames(for: c) }
            return Prepared(tmp: tmp, clips: clips, studio: try await studioFrames(clips[0]))
        } catch {
            print("FEHLER Clips: \(error)")
            try? FileManager.default.removeItem(at: tmp)
            return nil
        }
    }

    /// Schritt 2 (synchron, außerhalb jedes Tasks): SwiftUI-`.task` und Layout brauchen die freie Main-Queue
    static func render(dir: String, _ p: Prepared) -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)
        defer { try? FileManager.default.removeItem(at: p.tmp) }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var ok = true
        func write(_ name: String, _ data: Data?) {
            let url = out.appendingPathComponent("\(name).png")
            let done = data.map { (try? $0.write(to: url)) != nil } ?? false
            print("\(done ? "OK" : "FEHLER") \(url.path)")
            ok = ok && done
        }
        let suite = "tell.render.clips.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            write("01-pille-app-shot-\(mode)", shot(pillScene(dark: dark), dark: dark))
            write("02-setup-\(mode)", shot(setupScene(options(suite: suite, profile: .privat), dark: dark), dark: dark))
            write("03-aufnahme-bubble-\(mode)", shot(recordingScene(dark: dark, fullscreen: false, shape: .circle, size: .medium, drawing: true), dark: dark))
            write("04-aufnahme-kamera-vollbild-\(mode)", shot(recordingScene(dark: dark, fullscreen: true, shape: .circle, size: .medium, drawing: false), dark: dark))
            write("05-aufnahme-rechteck-gross-\(mode)", shot(recordingScene(dark: dark, fullscreen: false, shape: .roundedRect, size: .large, drawing: false), dark: dark))
            write("06-bereich-waehlen-\(mode)", shot(regionScene(dark: dark), dark: dark))
        }
        write("02-setup-point-dark", shot(setupScene(options(suite: suite, profile: .point), dark: true), dark: true))
        write("02-setup-details-dark", shot(setupScene(options(suite: suite, profile: .privat), dark: true, expanded: true), dark: true))
        if let shared = p.clips.first(where: { $0.manifest.profile == .privat }),
           let locked = p.clips.first(where: { $0.manifest.profile == .point }) {
            let saved = ClipWorkerAccess.credentials
            ClipWorkerAccess.credentials = InMemoryClipWorkerCredentials()
            defer { ClipWorkerAccess.credentials = saved }
            for dark in [false, true] {
                let mode = dark ? "dark" : "light"
                for (name, state) in linkStates(shared) {
                    write("\(name)-\(mode)", shot(detailScene(shared, link: ClipLinkModel(clip: shared, state: state)), dark: dark))
                }
                write("13-clip-point-gesperrt-\(mode)", shot(detailScene(locked, link: nil), dark: dark))
                write("14-clip-worker-einrichten-\(mode)", shot(setupWorkerScene(), dark: dark))
                write("15-clip-worker-test-ok-\(mode)", shot(setupWorkerScene(test: .ok(host: "clips.example.com")), dark: dark))
                write("16-clip-worker-test-token-\(mode)", shot(setupWorkerScene(test: .unauthorized), dark: dark))
                write("19-clip-an-coding-agent-\(mode)",
                      shot(detailScene(shared, link: ClipLinkModel(clip: shared, state: .idle),
                                       agentStatus: ClipAgentBridge.status(.pasted("T3 Code"), moment: ClipMoment.at(shared, time: ClipMoment.keyMoment(shared.manifest)))),
                           dark: dark))
            }
        }
        for (name, image) in p.studio { write(name, ClipFrameGrab.pngData(image)) }
        ok = SettingsRenderer.render(historyJobs(p.clips), into: out) && ok
        return ok ? 0 : 1
    }

    /// Echter Export im Studio-Look, Bild kurz nach einem Klick (Ring sichtbar, Auto-Zoom fährt). Zeiten im Ausschnitt.
    static func studioFrames(_ clip: ClipPackage) async throws -> [(name: String, image: CGImage)] {
        var out: [(name: String, image: CGImage)] = []
        let start = clip.manifest.trim.start
        for (name, style, click) in [("17-studio-obsidian-klick", ClipStudioStyle.obsidian, 2.1), ("18-studio-warmstein-klick", .warmStone, 5.2)] {
            let r = try await ClipExporter.export(clip, style: style)
            if let img = await ClipExporter.thumbnail(of: r.url, at: click - start + 0.2, maxWidth: 1920) { out.append((name, img)) }
            r.discard()
        }
        return out
    }

    // MARK: Beispiel-Clips

    static func sampleClips(store: ClipStore) async throws -> [ClipPackage] {
        var b = ClipSynth.Script()
        b.seconds = 5
        b.source = .cameraOnly
        b.camera = CameraBoxLayout(fullscreen: true)
        b.systemAudio = false
        b.profile = .point
        b.title = "Trainer-Update Studio"
        let pb = try await ClipSynth.record(b, store: store)

        var c = ClipSynth.Script()
        c.seconds = 6
        c.source = .region(displayID: 1, rect: CGRect(x: 120, y: 80, width: 960, height: 540))
        c.camera = CameraBoxLayout(shape: .roundedRect)
        c.profile = .kunde
        c.title = "Bereich: Angebot Kunde Nord"
        var pc = try await ClipSynth.record(c, store: store)
        // Randfall im Verlauf: Fenster mitten in der Aufnahme geschlossen, Clip bis dahin gesichert
        pc.manifest.state = .partial(reason: ClipInterruption.sourceGone.reason)
        try store.update(pc)
        var a = ClipSynth.Script()
        a.seconds = 8
        a.source = .window(windowID: 4711, title: "Landingpage Review", bundleID: "com.apple.Safari")
        a.title = "Safari: Landingpage Review"
        a.clicks = [(2.1, CGPoint(x: 0.62, y: 0.34)), (5.2, CGPoint(x: 0.28, y: 0.71))]
        a.marks = [(3.0, [.arrow(start: CGPoint(x: 0.3, y: 0.3), end: CGPoint(x: 0.55, y: 0.42))]),
                   (4.4, [.arrow(start: CGPoint(x: 0.3, y: 0.3), end: CGPoint(x: 0.55, y: 0.42)), .pin(number: 1, point: CGPoint(x: 0.7, y: 0.6))])]
        a.autoZoomOnClick = true
        var pa = try await ClipSynth.record(a, store: store)
        var t = ClipTrim(duration: pa.manifest.duration)
        t.setStart(0.8)
        t.setEnd(7.2)
        pa.manifest.trim = t
        try store.update(pa)

        return [pa, pb, pc]
    }

    static func historyJobs(_ clips: [ClipPackage]) -> [SettingsRenderer.Job] {
        [false, true].flatMap { dark -> [SettingsRenderer.Job] in
            let mode = dark ? "dark" : "light"
            return [
                SettingsRenderer.Job(name: "07-videos-\(mode)", section: .videos, size: SettingsRenderer.windowSize, dark: dark) { s in
                    s.previewClips = clips
                },
                SettingsRenderer.Job(name: "07-videos-leer-\(mode)", section: .videos, size: SettingsRenderer.windowSize, dark: dark) { s in
                    s.previewClips = []
                },
                SettingsRenderer.Job(name: "08-video-detail-trim-\(mode)", section: .videos, size: SettingsRenderer.windowSize, dark: dark) { s in
                    s.previewClips = clips
                    s.previewExpandedClip = clips.first?.id
                },
            ]
        }
    }

    /// Link-Zustände eines teilbaren Clips (echte Fehlertexte aus `ClipShareError`)
    static func linkStates(_ clip: ClipPackage) -> [(String, ClipLinkModel.State)] {
        let id = "Rk9sQ2xpcFNoYXJlMjAyNg"
        let link = ClipShareLink(remoteID: id, url: URL(string: "https://clips.example.com/c/\(id)"), workerHost: "clips.example.com", state: .live)
        return [
            ("09-clip-link-aktiv", .live(link)),
            ("10-clip-link-laedt", .working(ClipLinkModel.stepText(.video))),
            ("11-clip-link-offline", .failed(message: ClipLinkModel.message(for: .offline), canRetry: true, tokenProblem: false)),
            ("12-clip-link-token", .failed(message: ClipLinkModel.message(for: .unauthorized), canRetry: true, tokenProblem: true)),
        ]
    }

    /// Ausgeklappter Clip wie im Verlauf (echtes `ClipDetail`), feste Breite
    static func detailScene(_ clip: ClipPackage, link: ClipLinkModel?, agentStatus: String? = nil) -> some View {
        ClipDetail(clip: clip, store: ClipStore(root: clip.url.deletingLastPathComponent(), keys: renderKeys), link: link, agentStatus: agentStatus)
            .padding(DS.Clip.panelPadding)
            .frame(width: 640)
            .background(Color(nsColor: .windowBackgroundColor))
    }

    static func setupWorkerScene(test: ClipConnectionStatus? = nil) -> some View {
        ClipWorkerSetupView(address: "clips.example.com", token: "tell-upload-token", test: test)
            .background(Color(nsColor: .windowBackgroundColor))
    }

    private static func options(suite: String, profile: MeetingPrivacyProfile) -> ClipOptions {
        let o = ClipOptions(defaults: UserDefaults(suiteName: suite) ?? .standard)
        o.displays = [ClipOptions.DisplayOption(id: 1, name: "Studio Display", frame: CGRect(x: 0, y: 0, width: 2560, height: 1440), scale: 2)]
        o.windows = [
            ClipOptions.WindowOption(id: 4711, title: "Landingpage Review", appName: "Safari", bundleID: "com.apple.Safari",
                                     frame: CGRect(x: 200, y: 120, width: 1440, height: 900)),
            ClipOptions.WindowOption(id: 4712, title: "Tell", appName: "Xcode", bundleID: "com.apple.dt.Xcode",
                                     frame: CGRect(x: 0, y: 0, width: 1800, height: 1100)),
        ]
        o.displayID = 1
        o.windowID = 4711
        o.kind = .window
        o.microphone = true
        o.systemAudio = false
        o.camera = true
        o.cameraSize = .medium
        o.cameraShape = .circle
        o.autoZoom = true
        o.profile = profile
        o.screenPermission = true
        return o
    }

    // MARK: Szenen

    private static func desktop(_ dark: Bool) -> LinearGradient {
        dark
            ? LinearGradient(colors: [Color(red: 0.16, green: 0.17, blue: 0.22), Color(red: 0.05, green: 0.06, blue: 0.09)],
                             startPoint: .topLeading, endPoint: .bottomTrailing)
            : LinearGradient(colors: [Color(red: 0.86, green: 0.89, blue: 0.95), Color(red: 0.66, green: 0.73, blue: 0.86)],
                             startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static func pillScene(dark: Bool) -> some View {
        let phase = HUDPhase.recordingT3(target: AppShotChipMode.label(.draw, "Bild 1"), withScreenshot: true, screenPermMissing: false)
        return ZStack {
            desktop(dark)
            HUDPill(phase: phase, levels: HUDRenderer.sampleLevels(), elapsed: 7, vibrancy: false)
                .environment(\.pillClock, 0.95)
        }
        .frame(width: 640, height: 150)
    }

    static func setupScene(_ o: ClipOptions, dark: Bool, expanded: Bool = false) -> some View {
        ZStack(alignment: .top) {
            desktop(dark)
            ClipSetupView(options: o, micName: "MacBook Pro-Mikrofon", vibrancy: false, expandedDetails: expanded)
                .padding(.top, 36)
        }
        .frame(width: 660, height: expanded ? 320 : 140)
    }

    /// Mock-Desktop mit dem aufgenommenen Fenster, Kamera-Bubble dort, wo der Compositor sie hinsetzt, Steuerleiste unten
    static func recordingScene(dark: Bool, fullscreen: Bool, shape: CameraBoxLayout.Shape, size: CameraBoxLayout.Size, drawing: Bool) -> some View {
        let win = CGRect(x: 90, y: 50, width: 820, height: 500)
        let canvas = CGSize(width: win.width * 2, height: win.height * 2)
        var layout = CameraBoxLayout.cornered(size: size, shape: shape, canvas: canvas)
        layout.fullscreen = false
        let f = layout.bubbleFrame(in: canvas)
        let bubble = CGRect(x: win.minX + f.minX / 2, y: win.minY + f.minY / 2, width: f.width / 2, height: f.height / 2)
        return ZStack(alignment: .topLeading) {
            desktop(dark)
            ZStack(alignment: .topLeading) {
                MockWindow(dark: dark)
                if drawing { MockInk() }
                MockBubble(shape: shape, fullscreenBadge: fullscreen, radius: layout.cornerRadius(in: canvas) / 2)
                    .frame(width: bubble.width, height: bubble.height)
                    .padding(.leading, bubble.minX - win.minX)
                    .padding(.top, bubble.minY - win.minY)
            }
            .frame(width: win.width, height: win.height, alignment: .topLeading)
            .padding(.leading, win.minX)
            .padding(.top, win.minY)
            VStack {
                Spacer()
                ClipControlBar(elapsed: 83, drawing: drawing, hasCamera: true, cameraFullscreen: fullscreen, cameraSize: size,
                               cameraShape: shape, level: 0.55, vibrancy: false)
                    .padding(.bottom, 34)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 1000, height: 660)
    }

    static func regionScene(dark: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            desktop(dark)
            MockWindow(dark: dark)
                .frame(width: 820, height: 500)
                .padding(.leading, 90)
                .padding(.top, 50)
            RegionOverlay(region: CGRect(x: 240, y: 140, width: 520, height: 300))
        }
        .frame(width: 1000, height: 620)
    }

    /// Offscreen-Fenster, Größe aus dem Inhalt (2×)
    static func shot(_ view: some View, dark: Bool) -> Data? {
        let probe = NSHostingView(rootView: view)
        let size = probe.fittingSize
        return SettingsRenderer.snapshot(view, size: size, dark: dark, styleMask: [.borderless], style: { $0.isOpaque = true })
    }
}

// MARK: Mock-Inhalte (nur Render)

/// Ein Browserfenster mit ruhigem Seiteninhalt
private struct MockWindow: View {
    var dark: Bool

    var body: some View {
        let bg = dark ? Color(red: 0.13, green: 0.13, blue: 0.15) : Color.white
        let ink = dark ? Color.white : Color.black
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                ForEach([Color(red: 1, green: 0.37, blue: 0.34), Color(red: 1, green: 0.74, blue: 0.18), Color(red: 0.16, green: 0.79, blue: 0.25)],
                        id: \.self) { c in
                    c.frame(width: 11, height: 11).clipShape(Circle())
                }
                RoundedRectangle(cornerRadius: 6).fill(ink.opacity(0.06)).frame(width: 300, height: 22)
                    .overlay(Text("tell.app/clips").font(.system(size: 11)).foregroundStyle(ink.opacity(0.55)))
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(ink.opacity(dark ? 0.06 : 0.035))
            VStack(alignment: .leading, spacing: 14) {
                Text("Zeig es, statt es zu tippen.").font(.system(size: 30, weight: .bold)).foregroundStyle(ink.opacity(0.9))
                Text("Bildschirm, Kamera und Stimme in einem Clip. Lokal, schnell, ohne Upload-Zwang.")
                    .font(.system(size: 15)).foregroundStyle(ink.opacity(0.55))
                HStack(spacing: 10) {
                    Capsule().fill(Color(red: 0.93, green: 0.30, blue: 0.16)).frame(width: 150, height: 36)
                        .overlay(Text("Kostenlos testen").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white))
                    Capsule().strokeBorder(ink.opacity(0.2)).frame(width: 120, height: 36)
                        .overlay(Text("Demo ansehen").font(.system(size: 13, weight: .medium)).foregroundStyle(ink.opacity(0.75)))
                }
                HStack(spacing: 14) {
                    ForEach(0..<3, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 12).fill(ink.opacity(0.05 + 0.02 * Double(i)))
                            .frame(height: 150)
                    }
                }
                .padding(.top, 10)
            }
            .padding(.horizontal, 44)
            .padding(.top, 40)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(bg)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.28), radius: 24, y: 14)
    }
}

/// Live-Stift wie im App-Shot: Kreis um den Knopf und Pfeil
private struct MockInk: View {
    var body: some View {
        ZStack {
            Ellipse()
                .stroke(DS.vermilion, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .frame(width: 190, height: 62)
                .rotationEffect(.degrees(-4))
                .offset(x: -253, y: -12)
                .shadow(color: DS.vermilion.opacity(0.45), radius: 6)
            Path { p in
                p.move(to: CGPoint(x: 470, y: 330))
                p.addQuadCurve(to: CGPoint(x: 300, y: 268), control: CGPoint(x: 400, y: 260))
                p.move(to: CGPoint(x: 300, y: 268))
                p.addLine(to: CGPoint(x: 322, y: 256))
                p.move(to: CGPoint(x: 300, y: 268))
                p.addLine(to: CGPoint(x: 318, y: 286))
            }
            .stroke(DS.vermilion, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            .shadow(color: DS.vermilion.opacity(0.45), radius: 6)
        }
    }
}

/// Kamera-Bubble als Standbild (keine echte Kamera im Render)
private struct MockBubble: View {
    var shape: CameraBoxLayout.Shape
    var fullscreenBadge: Bool
    var radius: CGFloat

    var body: some View {
        let s: AnyShape = shape == .circle ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        ZStack {
            LinearGradient(colors: [Color(red: 0.42, green: 0.36, blue: 0.33), Color(red: 0.20, green: 0.19, blue: 0.22)],
                           startPoint: .top, endPoint: .bottom)
            Image(systemName: "person.fill")
                .resizable().scaledToFit()
                .foregroundStyle(Color(red: 0.86, green: 0.72, blue: 0.62).opacity(0.9))
                .padding(.top, 18).padding(.horizontal, 22)
                .frame(maxHeight: .infinity, alignment: .bottom)
            if fullscreenBadge {
                Text("Vollbild im Video")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.55), in: Capsule())
            }
        }
        .clipShape(s)
        .overlay(s.stroke(.white.opacity(0.9), lineWidth: 2.5))
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }
}

/// Die echte Zeichnung der Bereichswahl (`ClipRegionPicker.draw`) in einer Ansicht
private struct RegionOverlay: NSViewRepresentable {
    var region: CGRect

    final class V: NSView {
        var region = CGRect.zero
        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            let h = bounds.height
            ClipRegionPicker.draw(region: region, in: ctx, bounds: bounds) { r in
                CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
            }
        }
    }

    func makeNSView(context: Context) -> V {
        let v = V()
        v.region = region
        return v
    }

    func updateNSView(_ v: V, context: Context) {
        v.region = region
        v.needsDisplay = true
    }
}
#endif
