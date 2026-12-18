import QuartzCore
import SwiftUI
import UIKit

// MARK: - Variant & Persistence

/// Tell's three signature voice visualisations (zero Metal / zero IOSurface overhead).
nonisolated enum TellVoiceWaveStyle: String, CaseIterable, Equatable, Sendable {
    /// Variante A (Build-13-Standard): 23–27 ultrafeine Kapsel-Balken (Mac-Pille-Schwester).
    case harmonicBars
    /// Variante B (Wilhelm-Tell-Signatur): 3 gespannte harmonische Bezier-Saiten.
    case bowstring
    /// Variante C (Tell Silben-Band): zweischichtige transluzente Bezier-Tintenwelle.
    case inkRibbon

    static let defaultStyle: TellVoiceWaveStyle = .harmonicBars
    static let userDefaultsKey = "tell.voiceWaveStyle"

    var label: String {
        switch self {
        case .harmonicBars: return "Balken"
        case .bowstring: return "Sehne"
        case .inkRibbon: return "Band"
        }
    }

    var detail: String {
        switch self {
        case .harmonicBars: return "Tell Präzisions-Balken (Standard)"
        case .bowstring: return "Wilhelm-Tell-Bogensehne mit 3 harmonischen Saiten"
        case .inkRibbon: return "Zweischichtiges organisches Tintenband"
        }
    }

    /// D-018: Tell uses a single fixed voice-wave signature (Variante A · `.harmonicBars`).
    /// Any legacy stored preference from Build 13 preview builds is ignored so every device
    /// renders the unified Tell signature without Settings clutter.
    static func stored(in defaults: UserDefaults = TellAppGroup.defaults) -> TellVoiceWaveStyle {
        _ = defaults
        return defaultStyle
    }

    static func save(_ style: TellVoiceWaveStyle, to defaults: UserDefaults = TellAppGroup.defaults) {
        _ = style
        defaults.removeObject(forKey: userDefaultsKey)
    }

    /// Returns an explicit launch-argument override if `--tell-wave` or `--snap-state ...tell-wave-a|b|c...` is present.
    static func launchArgumentOverride(_ args: [String] = ProcessInfo.processInfo.arguments) -> TellVoiceWaveStyle? {
        if let i = args.firstIndex(of: "--tell-wave"), i + 1 < args.count,
           let parsed = parseToken(args[i + 1]) {
            return parsed
        }
        if let i = args.firstIndex(of: "--snap-state"), i + 1 < args.count {
            let state = args[i + 1].lowercased()
            if state.contains("tell-wave-a") { return .harmonicBars }
            if state.contains("tell-wave-b") { return .bowstring }
            if state.contains("tell-wave-c") { return .inkRibbon }
        }
        return nil
    }

    /// Resolves `--snap-state tell-wave-a|b|c` (incl. `full-keyboard-tell-wave-*` / `-dark`)
    /// or `--tell-wave harmonicBars|bowstring|inkRibbon|a|b|c`, falling back to `.defaultStyle`.
    static func fromLaunchArguments(_ args: [String] = ProcessInfo.processInfo.arguments) -> TellVoiceWaveStyle {
        launchArgumentOverride(args) ?? defaultStyle
    }

    /// Effective style: launch argument overrides App Group preference, defaulting to `.harmonicBars`.
    static func resolved(
        args: [String] = ProcessInfo.processInfo.arguments,
        defaults: UserDefaults = TellAppGroup.defaults
    ) -> TellVoiceWaveStyle {
        launchArgumentOverride(args) ?? stored(in: defaults)
    }

    private static func parseToken(_ raw: String) -> TellVoiceWaveStyle? {
        switch raw.lowercased() {
        case "a", "bars", "harmonicbars", "harmonic-bars": return .harmonicBars
        case "b", "bow", "bowstring": return .bowstring
        case "c", "ink", "ribbon", "inkribbon", "ink-ribbon": return .inkRibbon
        default: return TellVoiceWaveStyle(rawValue: raw)
        }
    }
}

/// Motion-trace compatible pose snapshot (mirrors `DotScopePose` keys used in `HexKeyRecordingPanel`).
nonisolated struct TellVoiceWaveDebugPose: Equatable, Sendable {
    var opacity: Float = 0
    var live: Float = 0
    var cool: Float = 0
    var grid: Float = 0
    var glow: Float = 0
}

// MARK: - Weak DisplayLink Proxy

private final class TellWaveDisplayLinkProxy: NSObject {
    @MainActor var tickHandler: ((CADisplayLink) -> Void)?

    @MainActor
    @objc func tick(_ link: CADisplayLink) {
        tickHandler?(link)
    }
}

// MARK: - UIKit 120 Hz CoreGraphics View

/// Lightweight, 120 Hz CoreGraphics voice wave with drop-in `DotScopeHostView` ergonomics.
/// Zero Metal pipelines, zero IOSurfaces, single on-demand `CADisplayLink` paused at rest.
@MainActor
final class TellVoiceWaveView: UIView {
    var style: TellVoiceWaveStyle = TellVoiceWaveStyle.resolved() {
        didSet {
            if style != oldValue { setNeedsDisplay() }
        }
    }

    var phase: DotScopePhase = .hidden {
        didSet {
            guard phase != oldValue else { return }
            handlePhaseChange(from: oldValue, to: phase)
        }
    }

    var isDark: Bool = true {
        didSet {
            if isDark != oldValue { setNeedsDisplay() }
        }
    }

    var look: DotScopeLook = .strip {
        didSet {
            if look != oldValue { setNeedsDisplay() }
        }
    }

    /// Optional horizontal insets inside the well (e.g. Home/Handoff Cancel & Done buttons).
    var leadingInset: CGFloat = 0 {
        didSet {
            if abs(leadingInset - oldValue) > 0.25 { setNeedsDisplay() }
        }
    }

    var trailingInset: CGFloat = 0 {
        didSet {
            if abs(trailingInset - oldValue) > 0.25 { setNeedsDisplay() }
        }
    }

    /// Soft horizontal fade width (pt) at active edges.
    var edgeFade: CGFloat = 20 {
        didSet {
            if abs(edgeFade - oldValue) > 0.25 { setNeedsDisplay() }
        }
    }

    var reduceMotion: Bool = false {
        didSet {
            if reduceMotion != oldValue {
                updateAnimatingState()
                setNeedsDisplay()
            }
        }
    }

    /// When true, outer host handles enter/exit alpha (e.g. `HexKeyRecordingPanel` + `StripRevealMask`).
    var hostFades: Bool = false
    /// The keyboard can show the first recording frame before the signal engine springs in.
    var onKeyboard = false
    var useDemoVoice: Bool = false
    var loudnessProvider: (() -> Float)?

    var debugIsPaused: Bool { displayLink?.isPaused ?? true }
    /// The tallest bar's level (0...1) before the bell shape and gain-free drawing, for tests.
    var debugTallestBar: Float { engine.barHeights.max() ?? 0 }
    /// The voice envelope (0...1) the bars follow, for tests.
    var debugVoiceEnvelope: Float { engine.bodyEnv }
    var debugPose: TellVoiceWaveDebugPose {
        TellVoiceWaveDebugPose(
            opacity: engine.opacity,
            live: engine.live,
            cool: engine.cool,
            grid: engine.opacity,
            glow: engine.bodyEnv * engine.live
        )
    }

    private var engine = SignalEngine()
    private let proxy = TellWaveDisplayLinkProxy()
    private var displayLink: CADisplayLink?
    private var lastTargetTimestamp: CFTimeInterval?
    private var visibilityObservations: [NSKeyValueObservation] = []
    private var visibilityRefreshScheduled = false
    private var hasSeededSnapshot = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
        proxy.tickHandler = { [weak self] link in
            self?.tick(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp)
        }
    }

    convenience init(style: TellVoiceWaveStyle = TellVoiceWaveStyle.resolved()) {
        self.init(frame: .zero)
        self.style = style
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func tearDown() {
        displayLink?.invalidate()
        displayLink = nil
        lastTargetTimestamp = nil
        visibilityObservations.removeAll()
    }

    /// Deterministic step hook for unit tests and offscreen verification.
    func debugStep(dt: Float, loudnessDB: Float = -120.0) {
        engine.step(dt: dt, phase: phase, loudnessDB: loudnessDB, hostFades: hostFades, reduceMotion: reduceMotion)
        updateAnimatingState()
        setNeedsDisplay()
    }

    // MARK: Visibility & Lifecycle

    var isEffectivelyVisible: Bool {
        guard window != nil else { return false }
        var current: UIView? = self
        while let view = current {
            if view.isHidden || view.layer.opacity <= 0.001 { return false }
            current = view.superview
        }
        return true
    }

    private func observeVisibility() {
        visibilityObservations.removeAll()
        var ancestor: UIView? = self
        while let view = ancestor {
            visibilityObservations.append(
                view.observe(\.isHidden, options: [.new]) { [weak self] _, _ in
                    Task { @MainActor [weak self] in self?.updateAnimatingState() }
                }
            )
            visibilityObservations.append(
                view.layer.observe(\.opacity, options: [.new]) { [weak self] _, _ in
                    Task { @MainActor [weak self] in self?.updateAnimatingState() }
                }
            )
            ancestor = view.superview
        }
    }

    func scheduleVisibilityRefresh() {
        guard !visibilityRefreshScheduled else { return }
        visibilityRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.visibilityRefreshScheduled = false
            self.observeVisibility()
            self.updateAnimatingState()
        }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        observeVisibility()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            observeVisibility()
            updateAnimatingState()
            setNeedsDisplay()
        } else {
            visibilityObservations.removeAll()
            displayLink?.invalidate()
            displayLink = nil
            lastTargetTimestamp = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        seedForSnapshotIfNeeded()
        updateAnimatingState()
        setNeedsDisplay()
    }

    private func handlePhaseChange(from old: DotScopePhase, to next: DotScopePhase) {
        if old == .hidden, next != .hidden, engine.isHiddenSettled {
            engine.reset(shown: hostFades || reduceMotion)
        }
        // Build 44: the tap shows `.starting` until WebKit's first audio, up to about a second.
        // It breathes from its first frame instead of fading up out of a flat line, so the
        // keyboard never looks as if the tap went unheard.
        if next == .starting { engine.primeStarting() }
        if next == .idle, reduceMotion || window == nil {
            engine.settleIdle()
        }
        seedForSnapshotIfNeeded()
        updateAnimatingState()
        setNeedsDisplay()
    }

    private func seedForSnapshotIfNeeded() {
        guard useDemoVoice, !hasSeededSnapshot, bounds.width > 8 else { return }
        let args = ProcessInfo.processInfo.arguments
        let isMotionRecording = args.contains { arg in
            arg.hasSuffix("-sequence") || arg.hasSuffix("-sequence-dark") || arg.contains("tell-wave-")
        }
        guard !isMotionRecording else { return }
        switch phase {
        case .hidden, .starting: return
        case .idle:
            hasSeededSnapshot = true
            engine.settleIdle()
            return
        case .recording, .processing, .failed: break
        }
        hasSeededSnapshot = true
        let dt: Float = 1.0 / 60.0
        for _ in 0..<56 {
            let db = SignalEngine.demoLoudness(at: engine.time)
            engine.step(dt: dt, phase: .recording, loudnessDB: db, hostFades: hostFades, reduceMotion: reduceMotion)
        }
        if phase == .processing {
            for _ in 0..<24 {
                engine.step(dt: dt, phase: .processing, loudnessDB: -120, hostFades: hostFades, reduceMotion: reduceMotion)
            }
        }
    }

    private func ensureDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: proxy, selector: #selector(TellWaveDisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func updateAnimatingState() {
        let wantsFrames: Bool
        if !isEffectivelyVisible {
            wantsFrames = false
        } else {
            switch phase {
            case .hidden:
                wantsFrames = !engine.isHiddenSettled
            case .idle:
                wantsFrames = !engine.isIdleSettled
            case .starting, .recording, .processing, .failed:
                wantsFrames = !reduceMotion || phase == .recording || !engine.isPhaseSettled(for: phase)
            }
        }

        if wantsFrames {
            ensureDisplayLink()
            if displayLink?.isPaused != false {
                lastTargetTimestamp = nil
                displayLink?.isPaused = false
            }
        } else {
            if let link = displayLink {
                link.isPaused = true
                if phase == .hidden || window == nil {
                    link.invalidate()
                    displayLink = nil
                    lastTargetTimestamp = nil
                }
            }
        }
    }

    private func tick(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) {
        let rawDT: CFTimeInterval
        if let prev = lastTargetTimestamp {
            rawDT = targetTimestamp - prev
        } else {
            rawDT = targetTimestamp - timestamp
        }
        lastTargetTimestamp = targetTimestamp
        let dt = Float(min(0.05, max(1.0 / 240.0, rawDT))) / Float(MotionDebug.slow)

        let db: Float
        if phase == .recording {
            let liveDB = loudnessProvider?() ?? -120.0
            if useDemoVoice && liveDB <= -80.0 {
                db = SignalEngine.demoLoudness(at: engine.time)
            } else {
                db = liveDB
            }
        } else {
            db = -120.0
        }

        engine.step(dt: dt, phase: phase, loudnessDB: db, hostFades: hostFades, reduceMotion: reduceMotion)
        setNeedsDisplay()
        updateAnimatingState()
    }

    // MARK: Drawing

    override func draw(_ rect: CGRect) {
        guard bounds.width > 4, bounds.height > 4, engine.opacity > 0.002,
              let ctx = UIGraphicsGetCurrentContext() else { return }

        let activeMinX = max(2, leadingInset + (look == .strip ? 4 : 8))
        let activeMaxX = min(bounds.width - 2, bounds.width - trailingInset - (look == .strip ? 4 : 8))
        guard activeMaxX - activeMinX > 16 else { return }

        let colors = isDark ? WavePalette.dark : WavePalette.light
        let activeRect = CGRect(x: activeMinX, y: 0, width: activeMaxX - activeMinX, height: bounds.height)

        ctx.saveGState()
        ctx.setAlpha(CGFloat(engine.opacity))

        switch style {
        case .harmonicBars:
            drawHarmonicBars(in: ctx, activeRect: activeRect, colors: colors)
        case .bowstring:
            drawBowstring(in: ctx, activeRect: activeRect, colors: colors)
        case .inkRibbon:
            drawInkRibbon(in: ctx, activeRect: activeRect, colors: colors)
        }

        ctx.restoreGState()
    }

    // MARK: Variante A — Harmonic Bars („Tell Präzisions-Balken“, Mac-Pille-Schwester)

    private func drawHarmonicBars(in ctx: CGContext, activeRect: CGRect, colors: WavePalette) {
        let isStrip = look == .strip
        // Build 45: fuller glass capsules, kin to the app's `TellGlassVoiceWave`.
        let barW: CGFloat = isStrip ? 4.0 : 4.2
        let targetPitch: CGFloat = isStrip ? 6.0 : 7.0
        // A wide landscape bar samples the same measured envelope more densely.
        // No extra history, oscillators or timers are needed.
        let capacity = activeRect.width > 300 ? 53 : SignalEngine.maxBars
        let barCount = min(capacity, max(9, Int(activeRect.width / targetPitch) | 1))
        let midIndex = Float(barCount - 1) * 0.5
        let spanW = activeRect.width - barW
        let stepX = barCount > 1 ? spanW / CGFloat(barCount - 1) : 0
        let midY = activeRect.midY
        let minH: CGFloat = isStrip ? 4.5 : 4
        let maxH: CGFloat = min(activeRect.height * 0.94, isStrip ? 32 : 40)

        // A single cached wash, driven by syllable energy. Silence has no halo.
        let darkKeyboard = onKeyboard && isDark && phase == .recording
        if !darkKeyboard, phase == .recording, !reduceMotion, engine.bodyEnv > 0.04, let glow = colors.glow {
            let energy = CGFloat(engine.bodyEnv * engine.live)
            let radius = min(activeRect.width * 0.46, 88) * (0.72 + 0.28 * energy)
            ctx.saveGState()
            ctx.clip(to: activeRect)
            ctx.setAlpha(energy * CGFloat(engine.opacity))
            ctx.translateBy(x: activeRect.midX, y: midY)
            ctx.scaleBy(x: 1, y: min(1, activeRect.height * 0.62 / max(1, radius)))
            ctx.drawRadialGradient(glow, startCenter: .zero, startRadius: 0,
                                   endCenter: .zero, endRadius: radius, options: [])
            ctx.restoreGState()
        }

        // Traveling light wave position in .processing (0...1 across strip).
        let scanCenter = reduceMotion ? 0.5 : (engine.scanPhase.truncatingRemainder(dividingBy: 1.0))

        for i in 0..<barCount {
            let s = barCount > 1 ? Float(i) / Float(barCount - 1) : 0.5
            let u = abs(Float(i) - midIndex) / max(1, midIndex) // 0 at center, 1 at edge
            let bell = exp(-2.35 * u * u)
            let x = activeRect.minX + CGFloat(i) * stepX
            let edgeAlpha = edgeEnvelope(x: x + barW * 0.5, minX: activeRect.minX, maxX: activeRect.maxX)

            let position = s * Float(SignalEngine.maxBars - 1)
            let index = Int(position)
            let sample = engine.barHeights[index]
            let next = engine.barHeights[min(index + 1, SignalEngine.maxBars - 1)]
            let level = sample + (next - sample) * (position - Float(index))
            // No extra gain: the level already spans idle to emphasis (`TellVoiceLevel`).
            // Build 45: a gentler edge taper, so speech breathes across the whole width.
            let liveLevel = Self.harmonicLiveLevel(level: level, u: u)
            // Calm traveling shimmer in .processing.
            let scanDist = s - scanCenter
            let scanWave = exp(-32.0 * scanDist * scanDist)
            let procLevel = (0.12 + 0.36 * scanWave) * (0.35 + 0.65 * bell)
            // Unmistakable Tell bar silhouette at rest (taller in center, tapering at edges — never flat dots).
            let idleSilhouette: Float = isStrip ? (0.06 + 0.14 * bell) : (0.08 + 0.22 * bell)
            let startLevel = Self.startingBreath(time: engine.time, bell: bell, u: u, isStrip: isStrip, reduceMotion: reduceMotion)

            let heightNorm =
                liveLevel * engine.live
                + procLevel * engine.cool
                + startLevel * engine.starting
                + idleSilhouette * max(0, 1 - engine.live - engine.cool - engine.starting - engine.fail)
                + 0.06 * engine.fail

            let h = minH + (maxH - minH) * CGFloat(min(1, max(0, heightNorm)))
            let rect = CGRect(x: x, y: midY - h * 0.5, width: barW, height: h)

            // Color discipline (DESIGN.md §2): center blooms Signal Vermilion while recording, edges blend to System Ink.
            // The core identifies recording even between words. Only measured energy
            // changes the height and spreads the colour out toward the edges.
            let core = min(1, max(0, (0.68 - u) * 3.5 + liveLevel))
            // Build 45: Signal Vermilion from the first `.starting` frame, so every tap reads as Tell.
            let vermilionWeight = CGFloat(Self.harmonicVermilionWeight(
                phase: phase, core: core, starting: engine.starting, u: u
            ))
            let peakWeight = phase == .recording ? CGFloat(max(0, liveLevel - 0.68) * 3) : 0
            let baseColor: UIColor
            if engine.fail > 0.02 {
                baseColor = WavePalette.mix(colors.ink, colors.warning, CGFloat(engine.fail))
            } else {
                let midTone = WavePalette.mix(colors.ink, colors.vermilion, vermilionWeight)
                baseColor = WavePalette.mix(midTone, colors.vermilionPeak, peakWeight * 0.65)
            }

            let baseAlpha: CGFloat = {
                let recA = 0.70 + 0.30 * CGFloat(core)
                let procA = 0.30 + 0.58 * CGFloat(scanWave)
                let restA: CGFloat = isDark ? 0.34 : 0.30
                // `.starting` carries its warm core at near-recording strength, not rest grey.
                let startA = 0.52 + 0.42 * min(1, vermilionWeight)
                return restA * CGFloat(max(0, 1 - engine.live - engine.cool - engine.starting))
                    + recA * CGFloat(engine.live)
                    + procA * CGFloat(engine.cool)
                    + startA * CGFloat(engine.starting)
            }()

            // Keep the #FF5232 core opaque even between words. Preserve the
            // tapered silhouette with lighter outer ink instead of fading to black.
            let alpha = darkKeyboard ? max(0.65, CGFloat(core), baseAlpha * edgeAlpha) : baseAlpha * edgeAlpha
            ctx.setFillColor(baseColor.withAlphaComponent(min(1, alpha)).cgColor)
            let path = CGPath(roundedRect: rect, cornerWidth: barW * 0.5, cornerHeight: barW * 0.5, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()

            // Glass sheen: a fine upper light edge on the vermilion capsules only.
            let sheen = Self.harmonicSheenAlpha(vermilionWeight: Float(vermilionWeight), isDark: isDark)
                * Float(min(1, alpha))
            if sheen > 0.01, h > barW * 1.6, engine.fail < 0.02 {
                let lineW = max(1, barW * 0.38)
                let inset = barW * 0.18
                let sheenH = max(lineW, (h - inset * 2) * 0.46)
                let sheenRect = CGRect(x: x + inset, y: rect.minY + inset, width: lineW, height: sheenH)
                ctx.setFillColor(UIColor.white.withAlphaComponent(CGFloat(sheen)).cgColor)
                ctx.addPath(CGPath(roundedRect: sheenRect, cornerWidth: lineW * 0.5, cornerHeight: lineW * 0.5, transform: nil))
                ctx.fillPath()
            }
        }
    }

    /// Build 45: how much a harmonic bar carries Signal Vermilion (0...1). Recording keeps its
    /// measured core; `.starting` already shows a warm centre from its first frame.
    nonisolated static func harmonicVermilionWeight(phase: DotScopePhase, core: Float, starting: Float, u: Float) -> Float {
        let recording = phase == .recording ? core : 0
        let warmStart = starting * max(0, (0.76 - u) * 2.4) * 0.88
        return min(1, max(0, max(recording, warmStart)))
    }

    /// Build 45: the edge taper of live speech (centre 1, edge 0.28 + 0.72 · e^−1.55).
    nonisolated static func harmonicLiveLevel(level: Float, u: Float) -> Float {
        let bell = exp(-1.55 * u * u)
        return min(1, max(0, level)) * (0.28 + 0.72 * bell)
    }

    /// Build 45: the glass light edge's opacity on a capsule of this vermilion weight.
    nonisolated static func harmonicSheenAlpha(vermilionWeight: Float, isDark: Bool) -> Float {
        let weight = min(1, max(0, vermilionWeight))
        return weight * (isDark ? 0.30 : 0.40)
    }

    // MARK: Variante B — Bowstring („Tell Bogensehne“, Wilhelm-Tell-Signatur)

    private func drawBowstring(in ctx: CGContext, activeRect: CGRect, colors: WavePalette) {
        let isStrip = look == .strip
        let x0 = activeRect.minX + 3
        let x1 = activeRect.maxX - 3
        let span = x1 - x0
        guard span > 12 else { return }

        let midY = activeRect.midY
        let maxAmp = min(activeRect.height * (isStrip ? 0.39 : 0.33), isStrip ? 10.5 : 15.0)
        let samples = 44

        // Fixed anchor pins at both ends — gives architectural Wilhelm-Tell bowstring tension.
        let pinRadius: CGFloat = isStrip ? 1.35 : 1.6
        let pinAlpha = (isDark ? 0.42 : 0.34) * CGFloat(0.65 + 0.35 * engine.live)
        ctx.setFillColor(colors.ink.withAlphaComponent(pinAlpha).cgColor)
        ctx.fillEllipse(in: CGRect(x: x0 - pinRadius, y: midY - pinRadius, width: pinRadius * 2, height: pinRadius * 2))
        ctx.fillEllipse(in: CGRect(x: x1 - pinRadius, y: midY - pinRadius, width: pinRadius * 2, height: pinRadius * 2))

        // Build smooth quadratic-midpoint Bezier curve pinned at x0 and x1.
        func strokeString(
            lineWidth: CGFloat,
            color: UIColor,
            yAt: (Float, Float) -> CGFloat
        ) {
            var pts: [CGPoint] = []
            pts.reserveCapacity(samples + 1)
            for i in 0...samples {
                let s = Float(i) / Float(samples)
                let pin = pow(sin(.pi * s), 1.32)
                let x = x0 + CGFloat(s) * span
                let y = midY + yAt(s, pin)
                pts.append(CGPoint(x: x, y: y))
            }
            let path = CGMutablePath()
            path.move(to: pts[0])
            for i in 1..<pts.count - 1 {
                let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) * 0.5, y: (pts[i].y + pts[i + 1].y) * 0.5)
                path.addQuadCurve(to: mid, control: pts[i])
            }
            if let last = pts.last { path.addLine(to: last) }

            ctx.saveGState()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()
        }

        let live: Float = phase == .recording ? engine.live : 0
        let cool = engine.cool
        let t = reduceMotion ? 0 : engine.time
        let m1 = engine.mode1.x
        let m2 = engine.mode2.x
        let m3 = engine.mode3.x
        let sustain = engine.bodyEnv

        // Secondary overtone filament #2 (lower harmonics, quiet System Ink depth).
        let filament2Alpha = CGFloat((0.28 * live + 0.18 * cool) * (0.35 + 0.65 * sustain + 0.35 * cool))
        if filament2Alpha > 0.015 {
            strokeString(lineWidth: isStrip ? 0.95 : 1.1, color: colors.ink.withAlphaComponent(filament2Alpha)) { s, pin in
                let recY = pin * (
                    sin(2 * .pi * s + 0.9) * m2 * 0.68
                    + sin(4 * .pi * s - t * 6.2 - 1.1) * sustain * 0.26
                )
                let procY = pin * sin(3.0 * .pi * s - t * 3.1 - 1.2) * 0.24
                return maxAmp * CGFloat(recY * live + procY * cool)
            }
        }

        // Upper overtone filament #1 (3rd harmonic, warm Vermilion→Ink resonance).
        let filament1Alpha = CGFloat((0.46 * live + 0.28 * cool) * (0.30 + 0.70 * sustain + 0.40 * cool))
        if filament1Alpha > 0.015 {
            let filament1Color = WavePalette.mix(
                colors.ink,
                colors.vermilion,
                CGFloat(live * (1 - cool) * (1 - engine.fail) * 0.65)
            )
            strokeString(lineWidth: isStrip ? 1.2 : 1.35, color: filament1Color.withAlphaComponent(filament1Alpha)) { s, pin in
                let recY = pin * (
                    sin(3 * .pi * s + 0.45) * m3 * 0.78
                    - sin(.pi * s) * m1 * 0.32
                )
                let procY = pin * sin(3.0 * .pi * s - t * 3.5 + 0.7) * 0.30
                return maxAmp * CGFloat(recY * live + procY * cool)
            }
        }

        // Primary bowstring: hairline at .idle, taut Signal Vermilion when speaking, traveling sine when .processing.
        let activeMix = CGFloat(live * (1 - cool) * (1 - engine.fail))
        let primaryBase = engine.fail > 0.02
            ? WavePalette.mix(colors.ink, colors.warning, CGFloat(engine.fail))
            : WavePalette.mix(colors.ink, colors.vermilion, max(activeMix, 0.45 * CGFloat(engine.starting)))
        let primaryAlpha = CGFloat(
            0.34 * max(0, 1 - live - cool - engine.starting)
            + 0.66 * engine.starting
            + (0.76 + 0.24 * sustain) * live
            + 0.82 * cool
        )
        let primaryWidth: CGFloat = (isStrip ? 1.15 : 1.25)
            + CGFloat(live) * (isStrip ? 0.85 : 1.0)
            + CGFloat(live * sustain) * 0.35
            + CGFloat(cool) * 0.55

        strokeString(lineWidth: primaryWidth, color: primaryBase.withAlphaComponent(min(1, primaryAlpha))) { s, pin in
            let recY = pin * (
                sin(.pi * s) * (m1 * 0.92 + sin(t * 9.5) * sustain * 0.14)
                + sin(2 * .pi * s) * m2 * 0.38
                + sin(3 * .pi * s) * m3 * 0.20
            )
            let procY = pin * sin(3.0 * .pi * s - t * 4.2) * (reduceMotion ? 0.0 : 0.42)
            let startY = pin * sin(.pi * s) * (reduceMotion ? 0.12 : 0.12 + 0.10 * sin(t * 2.8))
            return maxAmp * CGFloat(recY * live + procY * cool + startY * engine.starting)
        }
    }

    // MARK: Variante C — Ink Ribbon („Tell Silben-Band“)

    private func drawInkRibbon(in ctx: CGContext, activeRect: CGRect, colors: WavePalette) {
        let isStrip = look == .strip
        let x0 = activeRect.minX
        let x1 = activeRect.maxX
        let span = x1 - x0
        guard span > 16 else { return }

        let midY = activeRect.midY
        let maxAmp = min(activeRect.height * (isStrip ? 0.41 : 0.34), isStrip ? 11.0 : 16.0)
        let samples = 40
        let t = reduceMotion ? 0 : engine.time
        let live: Float = phase == .recording ? engine.live : 0
        let cool = engine.cool

        func sampleCurve(phaseShift: Float, lagScale: Float, ampScale: Float) -> [CGPoint] {
            var pts: [CGPoint] = []
            pts.reserveCapacity(samples + 1)
            for i in 0...samples {
                let s = Float(i) / Float(samples)
                let pin = pow(sin(.pi * s), 1.55)
                let distFromCenter = abs(s - 0.5) * 2.0
                let histEnergy = engine.historySample(distanceNormalized: distFromCenter * lagScale)
                let swell = histEnergy * (0.45 + 0.55 * exp(-2.2 * distFromCenter * distFromCenter))
                let recY = -pin * ampScale * (
                    swell * (0.68 + 0.32 * sin(2.6 * .pi * s - t * 5.2 + phaseShift))
                    + engine.fastEnv * 0.18 * sin(5.0 * .pi * s + t * 7.8 + phaseShift)
                )
                let procY = -pin * ampScale * (reduceMotion ? 0.08 : 0.34 * sin(2.5 * .pi * s - t * 3.4 + phaseShift))
                let idleY = -pin * 0.12 * sin(2.0 * .pi * s + phaseShift)
                let y = midY + maxAmp * CGFloat(recY * live + procY * cool + idleY * max(0, 1 - live - cool))
                pts.append(CGPoint(x: x0 + CGFloat(s) * span, y: y))
            }
            return pts
        }

        func smoothPath(through pts: [CGPoint]) -> CGMutablePath {
            let p = CGMutablePath()
            p.move(to: pts[0])
            for i in 1..<pts.count - 1 {
                let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) * 0.5, y: (pts[i].y + pts[i + 1].y) * 0.5)
                p.addQuadCurve(to: mid, control: pts[i])
            }
            if let last = pts.last { p.addLine(to: last) }
            return p
        }

        let corePts = sampleCurve(phaseShift: 0, lagScale: 0.72, ampScale: 1.0)
        let veilPts = sampleCurve(phaseShift: 1.15, lagScale: 1.0, ampScale: 0.76)

        let activeColor = engine.fail > 0.02
            ? WavePalette.mix(colors.ink, colors.warning, CGFloat(engine.fail))
            : WavePalette.mix(colors.ink, colors.vermilion, CGFloat(live * (1 - cool)))

        // Layer 1: Translucent ink fill veil under the crest (mirrored gently across midY).
        let veilStrength = CGFloat(live * (0.20 + 0.80 * engine.slowEnv) + cool * 0.45)
        if veilStrength > 0.03 {
            let fillPath = smoothPath(through: veilPts)
            for pt in veilPts.reversed() {
                let mirroredY = midY + (midY - pt.y) * 0.45
                fillPath.addLine(to: CGPoint(x: pt.x, y: mirroredY))
            }
            fillPath.closeSubpath()

            let topAlpha: CGFloat = (isDark ? 0.28 : 0.20) * veilStrength
            let gradColors = [
                activeColor.withAlphaComponent(topAlpha).cgColor,
                activeColor.withAlphaComponent(topAlpha * 0.35).cgColor,
                activeColor.withAlphaComponent(0).cgColor,
            ] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: gradColors, locations: [0, 0.55, 1]) {
                ctx.saveGState()
                ctx.addPath(fillPath)
                ctx.clip()
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: activeRect.midX, y: midY - maxAmp),
                    end: CGPoint(x: activeRect.midX, y: midY + maxAmp * 0.65),
                    options: []
                )
                ctx.restoreGState()
            }
        }

        // Layer 2a: Soft translucent ink counter-line.
        let counterPath = smoothPath(through: veilPts.map { CGPoint(x: $0.x, y: midY + (midY - $0.y) * 0.55) })
        ctx.saveGState()
        ctx.setStrokeColor(colors.ink.withAlphaComponent(CGFloat(0.20 + 0.16 * live + 0.12 * cool)).cgColor)
        ctx.setLineWidth(isStrip ? 1.0 : 1.15)
        ctx.setLineCap(.round)
        ctx.addPath(counterPath)
        ctx.strokePath()
        ctx.restoreGState()

        // Layer 2b: Crisp Signal Vermilion core ribbon stroke.
        let corePath = smoothPath(through: corePts)
        let coreAlpha = CGFloat(0.36 * max(0, 1 - live - cool) + (0.78 + 0.22 * engine.bodyEnv) * live + 0.78 * cool)
        ctx.saveGState()
        ctx.setStrokeColor(activeColor.withAlphaComponent(min(1, coreAlpha)).cgColor)
        ctx.setLineWidth(isStrip ? 1.95 : 2.2)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.addPath(corePath)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func edgeEnvelope(x: CGFloat, minX: CGFloat, maxX: CGFloat) -> CGFloat {
        guard edgeFade > 0.5 else { return 1 }
        let d = min(x - minX, maxX - x)
        let t = max(0, min(1, d / edgeFade))
        return t * t * (3 - 2 * t)
    }
}

// MARK: - Signal & Asymmetric Spring Engine

extension TellVoiceWaveView {
    /// The bars' height while the microphone opens (`.starting`): never below the resting
    /// silhouette, swelling from the centre at about half a breath per second, so the tap
    /// reads as heard from the first frame. Reduce Motion holds a still, raised silhouette.
    nonisolated static func startingBreath(time: Float, bell: Float, u: Float, isStrip: Bool, reduceMotion: Bool) -> Float {
        let rest: Float = isStrip ? (0.06 + 0.14 * bell) : (0.08 + 0.22 * bell)
        guard !reduceMotion else { return rest + 0.06 * bell }
        let swell = 0.5 + 0.5 * sin(time * 3.1 - u * 3.0)
        return rest + (0.04 + 0.16 * swell) * bell
    }

    /// How far the wave shows `.starting` (0 to 1), for tests.
    var startingMix: Float { engine.starting }
}

private extension TellVoiceWaveView {
    @MainActor struct WavePalette {
        let vermilion: UIColor
        let vermilionPeak: UIColor
        let ink: UIColor
        let warning: UIColor
        let glow: CGGradient?
        static let dark = WavePalette(isDark: true)
        static let light = WavePalette(isDark: false)

        init(isDark: Bool) {
            if isDark {
                self.vermilion = UIColor(red: 1.000, green: 0.322, blue: 0.196, alpha: 1)     // #FF5232
                self.vermilionPeak = UIColor(red: 1.000, green: 0.455, blue: 0.345, alpha: 1) // #FF7458
                self.ink = UIColor(red: 0.945, green: 0.953, blue: 0.973, alpha: 1)           // Platinum
            } else {
                self.vermilion = UIColor(red: 0.780, green: 0.204, blue: 0.110, alpha: 1)     // #C7341C
                self.vermilionPeak = UIColor(red: 1.000, green: 0.322, blue: 0.196, alpha: 1) // #FF5232
                self.ink = UIColor(red: 0.086, green: 0.094, blue: 0.114, alpha: 1)           // Obsidian Ink
            }
            let stops = [vermilion.withAlphaComponent(isDark ? 0.46 : 0.32).cgColor,
                         vermilion.withAlphaComponent(0).cgColor] as CFArray
            glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: stops, locations: [0, 1])
            self.warning = UIColor(red: 1.000, green: 0.624, blue: 0.039, alpha: 1)           // #FF9F0A
        }

        static func mix(_ a: UIColor, _ b: UIColor, _ f: CGFloat) -> UIColor {
            let t = max(0, min(1, f))
            if t <= 0.001 { return a }
            if t >= 0.999 { return b }
            var (r1, g1, b1, a1): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            var (r2, g2, b2, a2): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            a.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
            b.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
            return UIColor(
                red: r1 + (r2 - r1) * t,
                green: g1 + (g2 - g1) * t,
                blue: b1 + (b2 - b1) * t,
                alpha: a1 + (a2 - a1) * t
            )
        }
    }

    struct HarmonicOscillator {
        var x: Float = 0
        var v: Float = 0

        mutating func step(drive: Float, omega: Float, zeta: Float, dt: Float) {
            let a = (drive - x) * omega * omega - 2 * zeta * omega * v
            v += a * dt
            x += v * dt
            x = max(-1.35, min(1.35, x))
        }
    }

    struct SignalEngine {
        static let maxBars = 27
        static let historySize = 28

        // Asymmetric attack (~45 ms) / release (~140 ms), shared with every Tell meter (`TellVoiceLevel`).
        private static let bodyAttack = Float(TellVoiceLevel.attack)
        private static let bodyDecay = Float(TellVoiceLevel.release)
        /// Anti-jitter only: the bars ride `bodyEnv`, which already carries the shared curve.
        static let barAttack: Float = 0.012
        static let barDecay: Float = 0.030
        private static let fastAttack: Float = 0.028
        private static let fastDecay: Float = 0.095
        private static let slowAttack: Float = 0.115
        private static let slowDecay: Float = 0.320

        var time: Float = 0
        var scanPhase: Float = 0
        var opacity: Float = 0
        var live: Float = 0
        var cool: Float = 0
        var fail: Float = 0
        var starting: Float = 0

        var fastEnv: Float = 0
        var bodyEnv: Float = 0
        var slowEnv: Float = 0

        var barHeights: [Float] = Array(repeating: 0, count: maxBars)
        var mode1 = HarmonicOscillator()
        var mode2 = HarmonicOscillator()
        var mode3 = HarmonicOscillator()

        private var history: [Float] = Array(repeating: 0, count: historySize)
        private var historyCursor = 0
        private var historyAccum: Float = 0
        private var prevFastEnv: Float = 0

        var isHiddenSettled: Bool { opacity < 0.002 }
        var isIdleSettled: Bool {
            opacity > 0.995 && live < 0.005 && cool < 0.005 && fail < 0.005 && starting < 0.005
                && bodyEnv < 0.005 && abs(mode1.x) < 0.004 && abs(mode1.v) < 0.01
        }

        func isPhaseSettled(for phase: DotScopePhase) -> Bool {
            let targetOp: Float = phase == .hidden ? 0 : 1
            let targetLive: Float = phase == .recording ? 1 : 0
            let targetCool: Float = phase == .processing ? 1 : 0
            return abs(opacity - targetOp) < 0.01 && abs(live - targetLive) < 0.01 && abs(cool - targetCool) < 0.01
        }

        mutating func reset(shown: Bool) {
            time = 0
            scanPhase = 0
            opacity = shown ? 1 : 0
            live = 0
            cool = 0
            fail = 0
            starting = 0
            fastEnv = 0
            bodyEnv = 0
            slowEnv = 0
            prevFastEnv = 0
            barHeights = Array(repeating: 0, count: Self.maxBars)
            history = Array(repeating: 0, count: Self.historySize)
            mode1 = HarmonicOscillator()
            mode2 = HarmonicOscillator()
            mode3 = HarmonicOscillator()
        }

        /// `.starting` shows at once, not after the phase blend (`phaseTau`).
        mutating func primeStarting() {
            starting = 1
        }

        mutating func settleIdle() {
            opacity = 1
            live = 0
            cool = 0
            fail = 0
            starting = 0
            fastEnv = 0
            bodyEnv = 0
            slowEnv = 0
            barHeights = Array(repeating: 0, count: Self.maxBars)
            mode1 = HarmonicOscillator()
            mode2 = HarmonicOscillator()
            mode3 = HarmonicOscillator()
        }

        /// Natural German speech cadence (brief initial stillness -> syllable peaks -> breath pause -> second phrase)
        /// for `--snap-state` comparison videos.
        static func demoLoudness(at t: Float) -> Float {
            guard t >= 0.22 else { return -60.0 }
            let shifted = t - 0.22
            let phraseDur: Float = 2.05
            let spokenDur: Float = 1.62
            let phrase = floor(shifted / phraseDur)
            let local = shifted - phrase * phraseDur
            guard local <= spokenDur else { return -58.0 }
            let envelope = pow(max(0, sin(.pi * local / spokenDur)), 0.42)
            let sylRate = 2 * Float.pi * (4.1 + 0.55 * sin(phrase * 1.9))
            let syllable = 0.5 + 0.5 * sin(sylRate * local + phrase * 1.3)
            let accent = 0.72 + 0.28 * sin(2 * Float.pi * 1.25 * local + 2.1 * phrase)
            let norm = min(1, max(0, 0.12 + 0.86 * envelope * pow(syllable, 1.45) * accent))
            return -50.0 + 33.0 * norm
        }

        func historySample(distanceNormalized d: Float) -> Float {
            let clamped = max(0, min(1, d))
            let fIdx = clamped * Float(Self.historySize - 2)
            let i0 = Int(floor(fIdx))
            let i1 = min(Self.historySize - 1, i0 + 1)
            let frac = fIdx - Float(i0)
            let a = history[(historyCursor - i0 + Self.historySize * 2) % Self.historySize]
            let b = history[(historyCursor - i1 + Self.historySize * 2) % Self.historySize]
            return a + (b - a) * frac
        }

        mutating func step(dt: Float, phase: DotScopePhase, loudnessDB: Float, hostFades: Bool, reduceMotion: Bool) {
            time += dt
            scanPhase += dt * 0.78

            let phaseTau: Float = reduceMotion ? 0.09 : 0.075
            let targetOpacity: Float = phase == .hidden ? 0 : 1
            let targetLive: Float = phase == .recording ? 1 : 0
            let targetCool: Float = phase == .processing ? 1 : 0
            let targetFail: Float = phase == .failed ? 1 : 0
            let targetStart: Float = phase == .starting ? 1 : 0

            if hostFades && phase != .hidden {
                opacity = 1
            } else {
                opacity = follow(opacity, target: targetOpacity, tau: phase == .hidden ? 0.09 : 0.10, dt: dt)
            }
            live = follow(live, target: targetLive, tau: phaseTau, dt: dt)
            cool = follow(cool, target: targetCool, tau: phaseTau, dt: dt)
            fail = follow(fail, target: targetFail, tau: phaseTau, dt: dt)
            starting = follow(starting, target: targetStart, tau: phaseTau, dt: dt)

            // One absolute dB curve with a soft knee (`TellVoiceLevel`). No auto-level: stretching each
            // take to its own maximum held normal speech at the top (Build 39).
            let rawEnergy: Float
            if phase == .recording {
                rawEnergy = TellVoiceLevel.normalized(dBFS: loudnessDB)
            } else {
                rawEnergy = 0
            }

            fastEnv = followAsymmetric(fastEnv, target: rawEnergy, attack: Self.fastAttack, decay: Self.fastDecay, dt: dt)
            bodyEnv = followAsymmetric(bodyEnv, target: rawEnergy, attack: Self.bodyAttack, decay: Self.bodyDecay, dt: dt)
            slowEnv = followAsymmetric(slowEnv, target: rawEnergy, attack: Self.slowAttack, decay: Self.slowDecay, dt: dt)

            // Fixed-cadence 60 Hz rolling history for center-outward syllable propagation.
            historyAccum += dt
            let step60: Float = 1.0 / 60.0
            while historyAccum >= step60 {
                historyAccum -= step60
                historyCursor = (historyCursor + 1) % Self.historySize
                history[historyCursor] = bodyEnv
            }

            // Update per-bar asymmetric attack/decay states.
            let mid = Float(Self.maxBars - 1) * 0.5
            for i in 0..<Self.maxBars {
                let u = abs(Float(i) - mid) / max(1, mid)
                let delayed = historySample(distanceNormalized: u * 0.72)
                let harmonicRipple: Float = reduceMotion ? 1.0 : (0.86 + 0.14 * cos(Float(i) * 1.15 - time * 7.2))
                let targetBar = min(1, max(0, delayed * harmonicRipple + (1 - u) * fastEnv * 0.16))
                // Build 45: `delayed` is already `bodyEnv` (the `TellVoiceLevel` attack/release).
                // A second follow with the same constants doubled the lag (about 90 ms up,
                // 280 ms down) and flattened syllables; only a light anti-jitter pass stays.
                barHeights[i] = followAsymmetric(
                    barHeights[i],
                    target: targetBar,
                    attack: Self.barAttack,
                    decay: Self.barDecay,
                    dt: dt
                )
            }

            // Elastic pluck physics for Variante B (bowstring).
            let transient = max(0, fastEnv - prevFastEnv) * 18.0
            prevFastEnv = fastEnv
            let excite = (bodyEnv * 0.78 + min(0.55, transient)) * live
            let polarity1 = sin(time * 13.5)
            let polarity2 = cos(time * 19.2 + 0.7)
            let polarity3 = sin(time * 26.4 - 0.5)
            let subDT = min(dt, 1.0 / 60.0)
            mode1.step(drive: excite * polarity1, omega: 24.0, zeta: 0.30, dt: subDT)
            mode2.step(drive: excite * 0.72 * polarity2, omega: 35.0, zeta: 0.26, dt: subDT)
            mode3.step(drive: excite * 0.54 * polarity3, omega: 48.0, zeta: 0.24, dt: subDT)
        }

        private func follow(_ value: Float, target: Float, tau: Float, dt: Float) -> Float {
            value + (target - value) * (1 - exp(-dt / max(1e-4, tau)))
        }

        private func followAsymmetric(_ value: Float, target: Float, attack: Float, decay: Float, dt: Float) -> Float {
            let tau = target > value ? attack : decay
            return follow(value, target: target, tau: tau, dt: dt)
        }
    }
}

// MARK: - SwiftUI Wrapper

/// SwiftUI bridge matching `DotScopeView` call sites in `TellVerlaufView`, `ContentView`, and `KeyboardSurfaceView`.
struct TellVoiceWaveSwiftUI: UIViewRepresentable {
    var phase: DotScopePhase
    var style: TellVoiceWaveStyle? = nil
    var look: DotScopeLook = .ios
    var leadingInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    var edgeFade: CGFloat = 24
    var demoVoice: Bool = ProcessInfo.processInfo.arguments.contains("--snap-state")
    var loudnessProvider: (() -> Float)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var effectiveStyle: TellVoiceWaveStyle {
        style ?? TellVoiceWaveStyle.resolved()
    }

    func makeUIView(context: Context) -> TellVoiceWaveView {
        let view = TellVoiceWaveView(style: effectiveStyle)
        view.look = look
        view.leadingInset = leadingInset
        view.trailingInset = trailingInset
        view.edgeFade = edgeFade
        view.reduceMotion = reduceMotion
        view.isDark = colorScheme == .dark
        view.useDemoVoice = demoVoice
        view.loudnessProvider = loudnessProvider
        view.phase = phase
        return view
    }

    func updateUIView(_ uiView: TellVoiceWaveView, context: Context) {
        uiView.style = effectiveStyle
        uiView.look = look
        uiView.leadingInset = leadingInset
        uiView.trailingInset = trailingInset
        uiView.edgeFade = edgeFade
        uiView.reduceMotion = reduceMotion
        uiView.isDark = colorScheme == .dark
        uiView.useDemoVoice = demoVoice
        uiView.loudnessProvider = loudnessProvider
        uiView.phase = phase
        uiView.scheduleVisibilityRefresh()
    }
}
