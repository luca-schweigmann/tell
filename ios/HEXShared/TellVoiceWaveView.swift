import QuartzCore
import SwiftUI
import UIKit

/// Motion-trace compatible pose snapshot for the wave's tests.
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

/// Lightweight, 120 Hz CoreGraphics voice wave.
/// Zero Metal pipelines, zero IOSurfaces, single on-demand `CADisplayLink` paused at rest.
@MainActor
final class TellVoiceWaveView: UIView {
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
        if next == .starting {
            // A tap acknowledges the request. Only the first PCM buffer may move the meter.
            engine.primeStarting()
        } else if old == .hidden, next != .hidden, engine.isHiddenSettled {
            engine.reset(shown: hostFades || reduceMotion)
        }
        if next == .idle, reduceMotion || window == nil {
            engine.settleIdle()
        }
        seedForSnapshotIfNeeded()
        updateAnimatingState()
        setNeedsDisplay()
    }

    private func seedForSnapshotIfNeeded() {
        guard useDemoVoice, !hasSeededSnapshot, bounds.width > 8 else { return }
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
            case .starting:
                wantsFrames = false
            case .recording, .processing, .failed:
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
        let dt = Float(min(0.05, max(1.0 / 240.0, rawDT)))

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

        drawHarmonicBars(in: ctx, activeRect: activeRect, colors: colors)

        ctx.restoreGState()
    }

    // MARK: Harmonic Bars („Tell Präzisions-Balken“, Mac-Pille-Schwester)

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

            let heightNorm =
                liveLevel * engine.live
                + procLevel * engine.cool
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

    private func edgeEnvelope(x: CGFloat, minX: CGFloat, maxX: CGFloat) -> CGFloat {
        guard edgeFade > 0.5 else { return 1 }
        let d = min(x - minX, maxX - x)
        let t = max(0, min(1, d / edgeFade))
        return t * t * (3 - 2 * t)
    }
}

// MARK: - Signal & Asymmetric Spring Engine

extension TellVoiceWaveView {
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

        var time: Float = 0
        var scanPhase: Float = 0
        var opacity: Float = 0
        var live: Float = 0
        var cool: Float = 0
        var fail: Float = 0
        var starting: Float = 0

        var fastEnv: Float = 0
        var bodyEnv: Float = 0

        var barHeights: [Float] = Array(repeating: 0, count: maxBars)

        private var history: [Float] = Array(repeating: 0, count: historySize)
        private var historyCursor = 0
        private var historyAccum: Float = 0

        var isHiddenSettled: Bool { opacity < 0.002 }
        var isIdleSettled: Bool {
            opacity > 0.995 && live < 0.005 && cool < 0.005 && fail < 0.005 && starting < 0.005
                && bodyEnv < 0.005 && barHeights.allSatisfy { $0 < 0.005 }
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
            barHeights = Array(repeating: 0, count: Self.maxBars)
            history = Array(repeating: 0, count: Self.historySize)
            historyCursor = 0
            historyAccum = 0
        }

        /// `.starting` shows at once, not after the phase blend (`phaseTau`).
        mutating func primeStarting() {
            reset(shown: true)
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
            barHeights = Array(repeating: 0, count: Self.maxBars)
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
            guard phase != .starting else { return }
            time += dt
            scanPhase += dt * 0.78

            let phaseTau: Float = reduceMotion ? 0.09 : 0.075
            let targetOpacity: Float = phase == .hidden ? 0 : 1
            let targetLive: Float = phase == .recording ? 1 : 0
            let targetCool: Float = phase == .processing ? 1 : 0
            let targetFail: Float = phase == .failed ? 1 : 0

            if hostFades && phase != .hidden {
                opacity = 1
            } else {
                opacity = follow(opacity, target: targetOpacity, tau: phase == .hidden ? 0.09 : 0.10, dt: dt)
            }
            live = follow(live, target: targetLive, tau: phaseTau, dt: dt)
            cool = follow(cool, target: targetCool, tau: phaseTau, dt: dt)
            fail = follow(fail, target: targetFail, tau: phaseTau, dt: dt)
            starting = follow(starting, target: 0, tau: phaseTau, dt: dt)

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

/// SwiftUI bridge for the call sites in `TellVerlaufView`, `ContentView`, and `KeyboardSurfaceView`.
struct TellVoiceWaveSwiftUI: UIViewRepresentable {
    var phase: DotScopePhase
    var look: DotScopeLook = .ios
    var leadingInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    var edgeFade: CGFloat = 24
    var demoVoice: Bool = ProcessInfo.processInfo.arguments.contains("--snap-state")
    var loudnessProvider: (() -> Float)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    func makeUIView(context: Context) -> TellVoiceWaveView {
        let view = TellVoiceWaveView()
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
