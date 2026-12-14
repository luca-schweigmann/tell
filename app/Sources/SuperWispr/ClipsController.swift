import AppKit
import AVFoundation
import Combine
import SwiftUI
import TellClips
import TellMCP
import TellCore

/// Lokale Erkennung der Sprecher-Spur in 15-s-Abschnitten mit Zeitbereich (Parakeet über `LocalSTT`).
/// Ohne geladenes Modell: `.unavailable`, der Clip bleibt voll nutzbar.
struct LocalClipTranscriber: ClipTranscriber {
    static let chunkSeconds = 15.0

    func transcribe(voiceWAV: URL) async throws -> [ClipTranscriptSegment] {
        let data = try Data(contentsOf: voiceWAV)
        guard data.count > 44 else { return [] }
        let pcm: [Int16] = data.dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let chunk = Int(Self.chunkSeconds * 16_000)
        var out: [ClipTranscriptSegment] = []
        var start = 0
        while start < pcm.count {
            let end = min(pcm.count, start + chunk)
            let text = try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(Array(pcm[start..<end])), gate: .off).text
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                out.append(ClipTranscriptSegment(start: Double(start) / 16_000, end: Double(end) / 16_000, text: trimmed))
            }
            start = end
        }
        return out
    }
}

/// Tell Clips (D-012): eigenes Feature (Bereich Videos, Menüleiste, Video-Taste) von der Aufnahme-Leiste über Bereichswahl und Aufnahme bis ins Paket.
/// Diktat und App-Shot bleiben unberührt: dieser Controller lebt nur, solange ein Clip vorbereitet oder aufgenommen wird.
@MainActor
final class ClipsController: ObservableObject {
    enum Phase: Equatable { case idle, setup, pickingRegion, starting, recording, finishing }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var drawing = false
    @Published private(set) var cameraLayout = CameraBoxLayout()
    /// Kamera fiel mitten in der Aufnahme aus: Bubble weg, Kamera-Knöpfe weg, Bildschirm und Ton laufen weiter
    @Published private(set) var cameraLost = false
    let options = ClipOptions()
    let store = ClipStore.standard

    /// Video gesichert: `fresh` direkt nach dem Ende, später noch einmal mit fertigem Transkript
    var onFinished: ((_ clip: ClipPackage, _ fresh: Bool) -> Void)?
    /// Aufnahme-Leiste zu oder Aufnahme verworfen, ohne dass ein Video entstand
    var onDismissed: (() -> Void)?
    /// ruhige Zeile in der Pille (Fehler, Hinweise)
    var onMessage: ((String) -> Void)?
    /// Name des Diktat-Mikrofons für die Setup-Karte
    var micName: () -> String = { "Mikrofon" }

    private let drawOverlay: AppShotDrawOverlay
    private var setupPanel: ClipHostedPanel<ClipSetupView>?
    private var barPanel: ClipHostedPanel<ClipControlBar>?
    private var bubblePanel: ClipFloatingPanel?
    private var bubbleView: ClipBubbleView?
    private let regionPicker = ClipRegionPicker()
    private var cameraFeed: AVCaptureSession?
    private var recorder: ClipRecorder?
    private var plan: ClipRecorder.Plan?
    private var startedAt: Date?
    private var tick: Timer?
    private var cursorTimer: Timer?
    private var mouseMonitor: Any?
    private var bag: Set<AnyCancellable> = []
    /// Quelle fiel schon während des Starts weg: direkt nach dem Start sauber abschließen
    private var pendingInterruption: ClipInterruption?

    init(drawOverlay: AppShotDrawOverlay) {
        self.drawOverlay = drawOverlay
        options.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.refreshSetup() }
        }.store(in: &bag)
        options.$camera.combineLatest(options.$kind).sink { [weak self] cam, kind in
            Task { @MainActor in
                guard let self, self.phase == .setup else { return }
                if cam || kind == .camera { self.startCameraFeed() } else { self.stopCameraFeed() }
            }
        }.store(in: &bag)
    }

    var isActive: Bool { phase != .idle }

    // MARK: Setup

    /// Aufnahme-Leiste zeigen, das vordere Fenster vorwählen
    func presentSetup(preferWindow: CGWindowID?) {
        guard phase == .idle else { return }
        phase = .setup
        Task {
            await options.refresh()
            options.prefer(windowID: preferWindow)
            showSetup()
            if options.camera || options.kind == .camera { startCameraFeed() }
        }
    }

    private var setupView: ClipSetupView {
        ClipSetupView(options: options, micName: micName(), actions: ClipSetupActions(
            start: { [weak self] in Task { await self?.start() } },
            cancel: { [weak self] in self?.cancelSetup() },
            pickRegion: { [weak self] in self?.pickRegion() },
            openScreenSettings: { ScreenCaptureAccess.requestAndOpenSettings() },
            layoutChanged: { [weak self] in
                Task { @MainActor in
                    guard let self, let panel = self.setupPanel else { return }
                    panel.place(on: NSScreen.main, top: true, margin: 56)
                }
            }))
    }

    private func showSetup() {
        let panel = setupPanel ?? ClipHostedPanel(setupView, acceptsKey: true, movable: true)
        setupPanel = panel
        panel.update(setupView)
        panel.place(on: NSScreen.main, top: true, margin: 56)
        panel.show(key: true)
    }

    private func refreshSetup() {
        guard phase == .setup, let setupPanel else { return }
        setupPanel.update(setupView)
    }

    func cancelSetup() {
        setupPanel?.close()
        setupPanel = nil
        regionPicker.end()
        stopCameraFeed()
        phase = .idle
        onDismissed?()
    }

    func pickRegion() {
        guard phase == .setup else { return }
        phase = .pickingRegion
        setupPanel?.close()
        regionPicker.begin(initial: options.region) { [weak self] r in
            guard let self else { return }
            if let r {
                self.options.region = r
                self.options.kind = .region
            } else if self.options.region == nil, self.options.kind == .region {
                self.options.kind = .window
            }
            self.phase = .setup
            self.showSetup()
        }
    }

    // MARK: Kamera-Vorschau

    private func startCameraFeed() {
        guard cameraFeed == nil else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            // Just-in-time: Kamera erst fragen, wenn sie wirklich eingeschaltet wird
            Task {
                if await AVCaptureDevice.requestAccess(for: .video) { self.startCameraFeed() } else { self.options.camera = false }
            }
            return
        default:
            options.camera = false
            onMessage?("Kamera nicht erlaubt, Video ohne Kamera")
            return
        }
        guard let device = ClipRecorder.cameraDevice(), let input = try? AVCaptureDeviceInput(device: device) else { return }
        let cs = AVCaptureSession()
        cs.beginConfiguration()
        if cs.canAddInput(input) { cs.addInput(input) }
        if cs.canSetSessionPreset(.hd1280x720) { cs.sessionPreset = .hd1280x720 }
        cs.commitConfiguration()
        cameraFeed = cs
        let box = UncheckedSendableBox(cs)
        DispatchQueue.global(qos: .userInitiated).async { box.value.startRunning() }
    }

    private func stopCameraFeed() {
        guard let cs = cameraFeed else { return }
        cameraFeed = nil
        let box = UncheckedSendableBox(cs)
        DispatchQueue.global(qos: .utility).async { box.value.stopRunning() }
    }

    // MARK: Aufnahme

    /// Plan aus der Setup-Wahl: Aufnahmefläche (global), Ausgabegröße (≤ 1080p, gerade), Retina-Faktor, Kamera-Layout
    func makePlan() -> ClipRecorder.Plan? {
        let o = options
        var rect: CGRect
        var scale: CGFloat = 2
        let source: ClipSource
        switch o.kind {
        case .display:
            guard let d = o.selectedDisplay else { return nil }
            rect = d.frame
            scale = d.scale
            source = .display(displayID: d.id)
        case .window:
            guard let w = o.selectedWindow else { return nil }
            rect = w.frame
            scale = ClipScreenSpace.screen(containing: w.frame)?.backingScaleFactor ?? 2
            source = .window(windowID: w.id, title: w.title, bundleID: w.bundleID)
        case .region:
            guard let r = o.region, let d = ClipRegionPicker.display(for: r) else { return nil }
            rect = r
            scale = ClipScreenSpace.screen(containing: r)?.backingScaleFactor ?? 2
            source = .region(displayID: d.id, rect: ClipGeometry.displayLocal(r, displayFrame: d.frame))
        case .camera:
            rect = ClipScreenSpace.cg(NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 720))
            source = .cameraOnly
        }
        let size = o.kind == .camera ? (width: 1280, height: 720) : ClipGeometry.outputSize(points: rect.size, scale: scale)
        let canvas = CGSize(width: size.width, height: size.height)
        let camera: CameraBoxLayout? = (o.camera || o.kind == .camera)
            ? CameraBoxLayout.cornered(size: o.cameraSize, shape: o.cameraShape, canvas: canvas) : nil
        if o.kind == .camera { rect = CGRect(origin: rect.origin, size: CGSize(width: rect.width, height: rect.width * 9 / 16)) }
        return ClipRecorder.Plan(source: source, captureRect: rect, width: size.width, height: size.height,
                                 pointScale: CGFloat(size.width) / max(1, rect.width),
                                 audio: ClipAudio(microphone: o.microphone, systemAudio: o.systemAudio && o.kind != .camera),
                                 camera: camera, profile: AgentPrivacyStore().load().deviceOnly && !o.profile.isLocalOnly ? .kunde : o.profile, autoZoom: o.autoZoom && o.kind != .camera, title: nil)
    }

    func start() async {
        guard phase == .setup, let plan = makePlan() else { return }
        phase = .starting
        setupPanel?.close()
        pendingInterruption = nil
        cameraLost = false
        var made: ClipRecorder?
        do {
            let r = try ClipRecorder(plan: plan, cameraFeed: cameraFeed, store: store)
            made = r
            r.onStop = { [weak self] interruption in
                Task { @MainActor in await self?.interrupted(interruption) }
            }
            r.onCameraLost = { [weak self] in self?.cameraDropped() }
            try await r.start()
            recorder = r
            self.plan = plan
            cameraLayout = plan.camera ?? CameraBoxLayout()
            beginRecordingUI(plan)
            phase = .recording
            if r.session.isCameraLost { cameraDropped() }
            if let pending = pendingInterruption { await interrupted(pending) }
        } catch {
            // halb gestartete Aufnahme nicht als kaputte Teilaufnahme liegen lassen
            await made?.cancel()
            recorder = nil
            stopCameraFeed()
            phase = .idle
            setupPanel = nil
            onMessage?("Video startet nicht: \(error)")
        }
    }

    /// Fenster zu, Display weg, macOS stoppt: Clip bis hierhin sichern, ruhiger Satz statt Fehler
    private func interrupted(_ interruption: ClipInterruption) async {
        switch phase {
        case .starting: pendingInterruption = interruption
        case .recording: await stop(interruption: interruption)
        default: break
        }
    }

    /// Kamera weg, Bildschirm läuft weiter: Bubble ausblenden, Kamera-Knöpfe weg, einmal Bescheid sagen.
    /// Nur-Kamera-Clip: ohne Kamera gibt es nichts mehr aufzunehmen, also sauber als Teilaufnahme abschließen.
    private func cameraDropped() {
        // während des Starts prüft `start()` danach selbst (`isCameraLost`)
        guard phase == .recording, !cameraLost, let plan, plan.camera != nil else { return }
        if plan.source.kind == .camera {
            Task { await interrupted(.cameraGone) }
            return
        }
        cameraLost = true
        bubblePanel?.orderOut(nil)
        bubblePanel?.close()
        bubblePanel = nil
        bubbleView = nil
        refreshBar()
        onMessage?(ClipInterruption.cameraDroppedNotice)
    }

    private func beginRecordingUI(_ plan: ClipRecorder.Plan) {
        startedAt = Date()
        elapsed = 0
        tick = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let s = self.startedAt else { return }
                self.elapsed = Date().timeIntervalSince(s)
                self.refreshBar()
            }
        }
        // Stift: dasselbe Overlay wie App-Shot, startet im Bedien-Modus (Klicks gehen an die App)
        if plan.source.includesScreen {
            drawOverlay.begin(frameBounds: plan.captureRect)
            drawOverlay.blurMode = false
            drawOverlay.drawPaused = true
            drawOverlay.onChanged = { [weak self] _ in self?.pushMarks() }
        }
        drawing = false
        showBar(plan)
        if plan.camera != nil, plan.source.includesScreen, !cameraLost { showBubble(plan) }
        startInputTracking(plan)
    }

    private var barView: ClipControlBar {
        ClipControlBar(elapsed: elapsed, drawing: drawing, hasCamera: plan?.camera != nil && !cameraLost, cameraFullscreen: cameraLayout.fullscreen,
                       cameraSize: cameraLayout.size, cameraShape: cameraLayout.shape, cameraOnly: plan?.source.kind == .camera,
                       actions: ClipControlActions(
                        stop: { [weak self] in Task { await self?.stop() } },
                        discard: { [weak self] in Task { await self?.discard() } },
                        toggleDraw: { [weak self] in self?.toggleDraw() },
                        toggleCameraFullscreen: { [weak self] in self?.toggleCameraFullscreen() },
                        cycleCameraSize: { [weak self] in self?.updateCamera { $0.size = $0.size.next } },
                        toggleCameraShape: { [weak self] in self?.updateCamera { $0.shape = $0.shape == .circle ? .roundedRect : .circle } }))
    }

    private func showBar(_ plan: ClipRecorder.Plan) {
        let panel = ClipHostedPanel(barView, movable: true)
        barPanel = panel
        panel.place(on: ClipScreenSpace.screen(containing: plan.captureRect), top: false, margin: 28)
        panel.show()
    }

    private func refreshBar() { barPanel?.update(barView) }

    // MARK: Kamera-Bubble

    private func showBubble(_ plan: ClipRecorder.Plan) {
        let view = ClipBubbleView(session: recorder?.captureSession ?? cameraFeed)
        let panel = ClipFloatingPanel(size: NSSize(width: 160, height: 160), level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 2))
        panel.contentView = view
        view.shape = cameraLayout.shape
        view.onDragged = { [weak self] origin in self?.dragBubble(to: origin) }
        bubbleView = view
        bubblePanel = panel
        placeBubble(animated: false)
        panel.orderFrontRegardless()
    }

    private var canvas: CGSize { CGSize(width: plan?.width ?? 1920, height: plan?.height ?? 1080) }

    /// Bubble dort, wo der Compositor die Kamera hinsetzt (Bild-Pixel → Bildschirmpunkte der Aufnahmefläche)
    private func placeBubble(animated: Bool) {
        guard let plan, let panel = bubblePanel else { return }
        var l = cameraLayout
        l.fullscreen = false
        let f = l.bubbleFrame(in: canvas)
        let k = plan.captureRect.width / canvas.width
        let global = CGRect(x: plan.captureRect.minX + f.minX * k, y: plan.captureRect.minY + f.minY * k, width: f.width * k, height: f.height * k)
        let target = ClipScreenSpace.appKit(global)
        bubbleView?.shape = l.shape
        bubbleView?.fullscreenBadge = cameraLayout.fullscreen
        if animated && !DS.reducedMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = ClipCameraTrack.transitionDuration
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.33, 0, 0.2, 1)
                panel.animator().setFrame(target, display: true)
            }
        } else {
            panel.setFrame(target, display: true)
        }
    }

    private func dragBubble(to origin: NSPoint) {
        guard let plan, let panel = bubblePanel else { return }
        panel.setFrameOrigin(origin)
        let global = ClipScreenSpace.cg(panel.frame)
        let k = canvas.width / plan.captureRect.width
        let center = CGPoint(x: (global.midX - plan.captureRect.minX) * k / canvas.width, y: (global.midY - plan.captureRect.minY) * k / canvas.height)
        var l = cameraLayout
        l.center = center
        l = l.clamped(in: canvas)
        guard l != cameraLayout else { return }
        cameraLayout = l
        recorder?.session.setCameraLayout(l, animated: false)
    }

    private func updateCamera(_ change: (inout CameraBoxLayout) -> Void) {
        guard plan?.camera != nil, !cameraLost else { return }
        var l = cameraLayout
        change(&l)
        l = l.clamped(in: canvas)
        cameraLayout = l
        recorder?.session.setCameraLayout(l, animated: true)
        placeBubble(animated: true)
        refreshBar()
    }

    func toggleCameraFullscreen() { updateCamera { $0.fullscreen.toggle() } }

    // MARK: Stift, Klicks, Cursor

    func toggleDraw() {
        guard drawOverlay.isActive else { return }
        drawOverlay.drawPaused.toggle()
        drawing = !drawOverlay.drawPaused
        refreshBar()
    }

    /// Was auf dem Bildschirm zu sehen ist, landet zur selben Zeit im Video (normiert auf die Aufnahmefläche)
    private func pushMarks() {
        guard let plan, let recorder else { return }
        recorder.session.setMarks(Self.clipMarks(drawOverlay.drawing.marks, in: plan.captureRect))
    }

    static func clipMarks(_ marks: [AppShotDrawing.Mark], in capture: CGRect) -> [ClipMark] {
        func n(_ p: CGPoint) -> CGPoint { ClipGeometry.normalize(p, in: capture) }
        return marks.compactMap { m in
            switch m {
            case .stroke(let s): .stroke(s.points.map(n))
            case .pin(let p): .pin(number: p.number, point: n(p.point))
            case .arrow(let a, let b): .arrow(start: n(a), end: n(b))
            case .rect(let r):
                .rect(CGRect(origin: n(r.origin), size: CGSize(width: r.width / max(1, capture.width), height: r.height / max(1, capture.height))))
            // Video-Schwärzung braucht eine eigene Abnahme (V1: nur Zeigen)
            case .blur: nil
            }
        }
    }

    private func startInputTracking(_ plan: ClipRecorder.Plan) {
        guard plan.source.includesScreen else { return }
        let rect = plan.captureRect
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            let p = ClipGeometry.normalize(ClipScreenSpace.cgPoint(NSEvent.mouseLocation), in: rect)
            let button: ClickEvent.Button = e.type == .rightMouseDown ? .right : .left
            Task { @MainActor in self?.recorder?.session.click(at: p, button: button) }
        }
        cursorTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.recorder?.session.cursor(at: ClipGeometry.normalize(ClipScreenSpace.cgPoint(NSEvent.mouseLocation), in: rect))
            }
        }
    }

    // MARK: Ende

    private func teardownUI() {
        tick?.invalidate(); tick = nil
        cursorTimer?.invalidate(); cursorTimer = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        if drawOverlay.isActive { _ = drawOverlay.finish() }
        drawOverlay.onChanged = nil
        barPanel?.close(); barPanel = nil
        bubblePanel?.orderOut(nil); bubblePanel?.close(); bubblePanel = nil
        bubbleView = nil
        setupPanel?.close(); setupPanel = nil
        stopCameraFeed()
    }

    func stop(interruption: ClipInterruption? = nil) async {
        guard phase == .recording, let recorder else { return }
        phase = .finishing
        pendingInterruption = nil
        pushMarks()
        teardownUI()
        do {
            let pkg = try await recorder.stop(interruption: interruption)
            self.recorder = nil
            plan = nil
            phase = .idle
            onFinished?(pkg, true)
            WebhookService.shared.emitClip(pkg.manifest)   // `clip.created`: nie Pfad, nie Lokal-Profil (WebhookPermit)
            if let interruption { onMessage?(interruption.notice) }
            transcribe(pkg)
        } catch {
            self.recorder = nil
            plan = nil
            phase = .idle
            // was auf der Platte angekommen ist, sofort als Teilaufnahme in den Verlauf statt still zu verschwinden
            let recovered = store.recoverPartials()
            recovered.forEach { onFinished?($0, true) }
            onMessage?(recovered.isEmpty ? "Video konnte nicht abgeschlossen werden: \(error)"
                                         : "Video als Teilaufnahme gesichert (\(error)).")
        }
    }

    func discard() async {
        guard phase == .recording, let recorder else { return }
        teardownUI()
        await recorder.cancel()
        self.recorder = nil
        plan = nil
        phase = .idle
        onDismissed?()
    }

    /// Lokales Transkript nachgelagert; Marker bekommen ihr Zitat. Ohne Modell bleibt der Clip sofort nutzbar.
    private func transcribe(_ pkg: ClipPackage) {
        guard pkg.manifest.transcript == .pending else { return }
        let store = store
        Task { [weak self] in
            let final = await Self.transcribed(pkg, store: store)
            self?.onFinished?(final, false)
        }
    }

    /// Videos ohne Transkript nachholen: Modell war noch nicht da, Tell wurde dabei beendet oder die Aufnahme kam aus
    /// der Rettung. Eins nach dem anderen und nie neben einer Aufnahme.
    func catchUpTranscripts() {
        guard catchUp == nil else { return }
        let store = store
        catchUp = Task { [weak self] in
            defer { self?.catchUp = nil }
            let open = await Task.detached(priority: .utility) {
                store.list().filter { [.pending, .unavailable].contains($0.manifest.transcript) && FileManager.default.fileExists(atPath: $0.voiceURL.path) }
            }.value
            for pkg in open {
                while self?.phase != .idle { try? await Task.sleep(for: .seconds(5)); if self == nil { return } }
                guard await LocalSTT.shared.isReady else { return }
                let final = await Self.transcribed(pkg, store: store)
                self?.onFinished?(final, false)
            }
        }
    }
    private var catchUp: Task<Void, Never>?

    /// Schreibt nie das Manifest von Aufnahmeende zurück: Status und Zitate landen auf dem aktuellen Manifest der Platte,
    /// ein inzwischen gesicherter Trim oder Titel bleibt (`ClipStore.applyTranscript`).
    nonisolated private static func transcribed(_ pkg: ClipPackage, store: ClipStore) async -> ClipPackage {
        guard await LocalSTT.shared.isReady else {
            return (try? store.setTranscriptState(.unavailable, for: pkg)) ?? store.load(pkg.url) ?? pkg
        }
        // Ein Fehler ist kein leeres Transkript: sonst wäre der gesprochene Text still und für immer weg
        guard let segments = try? await LocalClipTranscriber().transcribe(voiceWAV: pkg.voiceURL) else {
            return (try? store.setTranscriptState(.unavailable, for: pkg)) ?? store.load(pkg.url) ?? pkg
        }
        return (try? store.applyTranscript(segments, to: pkg)) ?? store.load(pkg.url) ?? pkg
    }
}
