import SwiftUI
import UIKit

/// Tell's floating glass apple from the landing page (usetell.app, `tell.js`): 17 red glass ribs,
/// a stem and a leaf, drawn from the landing's own 21-cell atlas with real alpha
/// (`TellGlassAppleAtlas`: cells 0...16 ribs, 17–18 stem, 19–20 leaf). Only the app carries the
/// atlas; the keyboard extension never draws it.
///
/// The geometry is the landing's, in apple units (the apple is about 1.8 units wide); motion and
/// voice only scale it.
nonisolated enum TellGlassApple {
    static let ribCount = 17
    static let yaw = 0.228
    static let pitch = 0.165
    /// The landing draws each lens 1.22 % larger so neighbouring ribs meet without a seam.
    static let pad = 1.0122
    /// The landing's CSS `glass-wave`: each rib swells ±3.4 % over 2.55 s, 0.285 s after its neighbour.
    static let breathPeriod = 2.55
    static let breathStagger = 0.285
    static let swell = 0.034
    /// Floating: `sin(t * 1.45) * 6 pt` at full size.
    static let hoverRate = 1.45
    static let hoverPoints = 6.0
    /// Voice: a rib swells up to this much taller (and its glass a bit wider) at full level.
    static let voiceSwell = 0.2
    static let voiceWiden = 0.32
    /// How long the voice takes to travel from the centre rib to the rim.
    static let voiceTravel = 0.22

    /// One textured lens: `cell` (and `cells` wide) of the atlas, centred at x/y with radii rx/ry.
    struct Lens: Equatable, Sendable {
        var cell: Int
        var cells: Int
        var x: Double
        var y: Double
        var rx: Double
        var ry: Double
    }

    /// Rib `j` (0...16) at rest, exactly as on the landing page.
    static func rib(_ j: Int, yaw: Double = yaw) -> Lens {
        let i = Double(j - 8), u = abs(i) / 8
        let top = 0.79 - 0.29 * exp(-pow(u / 0.35, 2)) - 0.44 * pow(u, 5)
        let bottom = -0.76 + 0.145 * exp(-pow(u / 0.32, 2)) + 0.65 * pow(u, 4)
        let projection = hypot(0.047 * cos(yaw), 0.52 * sqrt(max(0.01, 1 - 0.91 * u * u)) * sin(yaw))
        return Lens(cell: j, cells: 1, x: i * 0.108 * cos(yaw), y: -(top + bottom) * 0.5,
                    rx: projection, ry: (top - bottom) * 0.5)
    }

    static let stem = Lens(cell: 17, cells: 2, x: -0.056, y: -0.74, rx: 0.081, ry: 0.31)
    static let leaf = Lens(cell: 19, cells: 2, x: 0.148, y: -0.90, rx: 0.22, ry: 0.158)

    /// Where everything sits for one frame.
    struct Pose: Equatable, Sendable {
        /// Stem and leaf first, then the ribs from left to right (the landing's draw order).
        var lenses: [Lens]
        /// Tilt in radians, drawn as `rotate(-pitch)`.
        var pitch: Double
        /// −1...1, times the hover distance: up is negative.
        var lift: Double
        /// Width of the soft shadow, 1 at rest; it narrows as the apple rises.
        var shadow: Double
    }

    /// `levels`: per-rib voice, 0...1 (all 0 at rest). `moving` false gives the clean still apple
    /// for Reduce Motion and Low Power. `tension` 1 draws the ribs tight as the arrow forms.
    static func pose(seconds t: Double, levels: [Double] = [], tension: Double = 0, moving: Bool = true) -> Pose {
        let tension = min(1, max(0, tension))
        let voice = (0..<ribCount).map { j in j < levels.count ? min(1, max(0, levels[j])) : 0 }
        let average = voice.reduce(0, +) / Double(ribCount)
        let speaking = min(1, average * 3)
        let gather = 1 - 0.32 * tension
        let spread = (1 + 0.05 * average) * gather
        var lenses: [Lens] = []
        lenses.reserveCapacity(ribCount + 2)
        for var part in [stem, leaf] {
            part.x *= spread
            part.y -= 0.02 * average
            lenses.append(part)
        }
        for j in 0..<ribCount {
            var lens = rib(j)
            let u = abs(Double(j - 8)) / 8
            let breath = moving ? 1 - swell * cos(2 * .pi * (t + Double(ribCount - j) * breathStagger) / breathPeriod) : 1
            let v = voice[j]
            lens.x *= spread
            lens.rx *= (1 + voiceWiden * v * (1 - u * u)) * (1 - 0.2 * tension)
            lens.ry *= breath * (1 + voiceSwell * v * (1 - 0.5 * u * u)) * (1 - 0.08 * tension)
            lens.y -= 0.025 * v
            lenses.append(lens)
        }
        let float = moving ? sin(t * hoverRate) * (1 - 0.5 * speaking) : 0
        let tilt = moving ? 0.018 * sin(t * 0.9) : 0
        return Pose(lenses: lenses, pitch: pitch + tilt + 0.02 * average, lift: -float, shadow: 1 - 0.1 * float)
    }
}

/// The atlas, cut once into its 19 lenses.
@MainActor
enum TellGlassAtlas {
    static let lenses: [Int: Image] = {
        guard let atlas = UIImage(named: "TellGlassAppleAtlas")?.cgImage else { return [:] }
        let cell = atlas.width / 21
        var cut: [Int: Image] = [:]
        for (index, width) in (0..<TellGlassApple.ribCount).map({ ($0, 1) }) + [(17, 2), (19, 2)] {
            let rect = CGRect(x: index * cell, y: 0, width: cell * width, height: atlas.height)
            if let lens = atlas.cropping(to: rect) {
                cut[index] = Image(decorative: lens, scale: 1).interpolation(.high).antialiased(true)
            }
        }
        return cut
    }()
}

/// The voice: the glass apple floats and breathes at rest and swells rib by rib with the voice.
/// nil `meter` is the resting breath. Reads the existing meter on the display clock only.
struct TellVoiceSilk: View {
    var meter: (() -> Float)?
    var tension = 0.0
    var still = false
    /// Goes up with each touch on the surrounding screen. A long take without one
    /// draws fewer frames (`frameInterval`).
    var interaction = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var started = Date()
    @State private var saving = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var calm = false
    @State private var visible = false
    @State private var voice = TellGlassVoice()

    /// Seconds without a touch before a live take drops to the calm rate.
    static let calmAfter: Duration = .seconds(6)

    /// 30 fps while someone speaks and just touched the screen, 20 fps on a long
    /// untouched take, 15 fps for the resting breath.
    static func frameInterval(live: Bool, calm: Bool) -> Double {
        guard live else { return 1 / 15 }
        return calm ? 1 / 20 : 1 / 30
    }

    var body: some View {
        let paused = still || reduced || scene != .active || tension == 1 || saving || !visible
        let moving = !(still || reduced || saving)
        TimelineView(.animation(minimumInterval: Self.frameInterval(live: meter != nil, calm: calm), paused: paused)) { tick in
            // A pause for tension, visibility or the scene keeps the last pose; Reduce Motion and Low Power rest still.
            let seconds = moving ? tick.date.timeIntervalSince(started) : 0
            let levels = voice.levels(at: tick.date.timeIntervalSinceReferenceDate,
                                      target: moving ? Self.level(meter?(), at: seconds) : 0)
            TellGlassAppleSurface(tension: tension, seconds: seconds, levels: levels, moving: moving, night: scheme == .dark)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            saving = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task(id: interaction) {
            calm = false
            do { try await Task.sleep(for: Self.calmAfter) } catch { return }
            calm = true
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    /// The voice above the room: 0 in silence, about 0.25 to 0.65 in conversation, 1 for emphasis.
    static func level(_ db: Float?, at time: Double) -> Double {
        guard let db else { return 0 }
        #if DEBUG && targetEnvironment(simulator)
        if OnboardingFixture.isSnapshot {
            return abs(sin(time * 4.6) * cos(time * 1.8)) * 0.75 + 0.1
        }
        #endif
        let idle = TellVoiceLevel.knees[1].level
        return max(0, (TellVoiceLevel.normalized(dBFS: Double(db)) - idle) / (1 - idle))
    }
}

/// The voice envelope (`TellVoiceLevel` attack and release) and a short history, so each rib
/// answers a moment after the centre one. Not observed: the timeline drives it.
@MainActor
final class TellGlassVoice {
    private static let rate = 60.0
    /// How many voices it hands out and how long the voice takes from the centre one to the rim.
    let count: Int
    let travel: Double
    private var follower = TellVoiceLevel.Follower()
    private var history = [Double](repeating: 0, count: 32)
    private var cursor = 0
    private var last: Double?
    private var pending = 0.0

    init(count: Int = TellGlassApple.ribCount, travel: Double = TellGlassApple.voiceTravel) {
        self.count = max(1, count)
        self.travel = min(0.5, max(0, travel))
    }

    func levels(at now: Double, target: Double) -> [Double] {
        let dt = last.map { min(0.1, max(0, now - $0)) } ?? 0
        last = now
        follower.step(toward: target, dt: dt)
        pending += dt
        while pending >= 1 / Self.rate {
            pending -= 1 / Self.rate
            cursor = (cursor + 1) % history.count
            history[cursor] = follower.value
        }
        history[cursor] = follower.value
        guard history.contains(where: { $0 > 0.001 }) else { return [] }
        let mid = Double(count - 1) / 2
        return (0..<count).map { j in
            let back = mid > 0 ? abs(Double(j) - mid) / mid * travel * Self.rate : 0
            let index = Int(back), frac = back - Double(index)
            let a = history[(cursor - index + history.count * 2) % history.count]
            let b = history[(cursor - index - 1 + history.count * 2) % history.count]
            return a + (b - a) * frac
        }
    }
}

@Animatable
private struct TellGlassAppleSurface: View, Animatable {
    var tension: Double
    let seconds: Double
    let levels: [Double]
    let moving: Bool
    let night: Bool

    var body: some View {
        let pose = TellGlassApple.pose(seconds: seconds, levels: levels, tension: tension, moving: moving)
        let lenses = TellGlassAtlas.lenses
        Canvas { context, size in
            // Apple and shadow span about −1.06...0.76 units; centre that span in the view.
            let unit = min(size.width / 2.2, size.height / 2.05)
            guard unit > 0 else { return }
            let hover = min(TellGlassApple.hoverPoints, size.height * 0.03) * pose.lift
            let centre = CGPoint(x: size.width / 2, y: size.height / 2 + 0.15 * unit)

            // A soft shadow on the ground, narrower and lighter while the apple rises.
            var ground = context
            ground.addFilter(.blur(radius: unit * 0.06))
            ground.opacity = (night ? 0.55 : 0.22) * pose.shadow
            let width = 1.15 * unit * pose.shadow
            ground.fill(Path(ellipseIn: CGRect(x: centre.x - width / 2, y: centre.y + 0.66 * unit,
                                               width: width, height: 0.14 * unit)),
                        with: .color(night ? .black : Color(red: 0.42, green: 0.08, blue: 0.03)))

            var glass = context
            glass.translateBy(x: centre.x, y: centre.y + hover)
            glass.rotate(by: .radians(-pose.pitch))
            glass.scaleBy(x: unit, y: unit)
            let pad = TellGlassApple.pad
            for lens in pose.lenses {
                let rect = CGRect(x: lens.x - lens.rx * pad, y: lens.y - lens.ry * pad,
                                  width: 2 * lens.rx * pad, height: 2 * lens.ry * pad)
                if let image = lenses[lens.cell] {
                    glass.draw(image, in: rect)
                } else {
                    glass.fill(Path(ellipseIn: rect), with: .color(HexTheme.warmMic.opacity(0.85)))
                }
            }
        }
    }
}

/// The dictation bar's voice: a row of slim red glass bars cut from the apple's rib lenses
/// (`TellGlassAppleAtlas` cells 0...16, never the stem or leaf), after the landing page's
/// `speechFrame`. The centre bars carry most of the voice (`envelope`), the voice rolls out
/// from the centre, and the bars stay mirrored about the middle line like a waveform.
nonisolated enum TellGlassWave {
    static let barCount = 15
    /// Resting bars breathe between 18 % and 28 % of the bar box.
    static let restHeight = 0.23
    static let restBreath = 0.05
    /// Where a bar never goes below while the wave is live, and its ceiling.
    static let floorHeight = 0.16
    static let peakHeight = 0.96
    /// The voice takes this long from the centre bar to the outer ones.
    static let travel = 0.18
    /// Bar width as a share of its slot: slim glass with air between.
    static let fill = 0.44

    struct Bar: Equatable, Sendable {
        /// Atlas cell: always a rib lens, 0...16.
        var cell: Int
        /// Centre, −1 (left edge of the row) ... 1 (right edge).
        var x: Double
        /// Share of the bar box height, 0...1, centred on the middle line.
        var height: Double
        /// Share of the slot width.
        var width: Double
    }

    /// `0.35 + 0.65 (1 − u²)`: the middle speaks, the rim follows softly.
    static func envelope(_ index: Int, count: Int = barCount) -> Double {
        let mid = Double(count - 1) / 2
        let u = mid > 0 ? abs(Double(index) - mid) / mid : 0
        return 0.35 + 0.65 * (1 - u * u)
    }

    /// Each bar shows one rib lens from left to right across the apple's 17.
    static func cell(_ index: Int, count: Int = barCount) -> Int {
        guard count > 1 else { return 8 }
        return Int((Double(index) * Double(TellGlassApple.ribCount - 1) / Double(count - 1)).rounded())
    }

    /// One frame. `levels`: per-bar voice 0...1 (empty at rest). `tension` 1 gathers the bars
    /// to the middle for the arrow. `moving` false gives calm static bars (Reduce Motion, Low Power).
    static func bars(seconds t: Double, levels: [Double] = [], tension: Double = 0, moving: Bool = true) -> [Bar] {
        let tension = min(1, max(0, tension))
        let mid = Double(barCount - 1) / 2
        return (0..<barCount).map { k in
            let v = k < levels.count ? min(1, max(0, levels[k])) : 0
            let envelope = envelope(k)
            let breath = moving ? restBreath * sin(2 * .pi * t / TellGlassApple.breathPeriod - Double(k) * 0.42) : 0
            let rest = restHeight + breath
            // A voice is never a perfect parabola: a slow shimmer per bar while it speaks.
            let shimmer = moving ? 0.84 + 0.16 * sin(t * 7.1 + Double(k) * 1.93) : 1
            var height = max(floorHeight, rest + (peakHeight - rest) * v * envelope * shimmer)
            height = min(peakHeight, height)
            height += (min(height, 0.2) - height) * tension
            let x = (Double(k) - mid) / mid * (1 - 0.55 * tension)
            return Bar(cell: cell(k), x: x, height: height, width: fill * (1 - 0.25 * tension))
        }
    }
}

/// The big glass wave on the handoff screen keeps clear air at the display edges. Build 42
/// reached almost to them (negative page margin), so the outer lenses looked cut by the glass.
nonisolated enum TellHandoffWaveLayout {
    /// Distance from each display edge to the wave's frame.
    static let edgeInset: CGFloat = 28

    /// The padding inside the page margin that puts the frame `edgeInset` from the display edge.
    static func padding(pageMargin: CGFloat) -> CGFloat { edgeInset - pageMargin }

    /// Gap between a display edge and the outermost lens at rest. The wave lays its
    /// `TellGlassWave.barCount` lenses on equal slots across its width.
    static func outerLensGap(screenWidth: CGFloat, edgeInset: CGFloat = edgeInset) -> CGFloat {
        let width = screenWidth - 2 * edgeInset
        let slot = width / CGFloat(TellGlassWave.barCount)
        let bars = TellGlassWave.bars(seconds: 0, levels: Array(repeating: 0, count: TellGlassWave.barCount),
                                      tension: 0, moving: false)
        let half = (width - slot) / 2
        let centre = screenWidth / 2
        return bars.map { centre + CGFloat($0.x) * half - max(2, slot * CGFloat($0.width)) / 2 }.min() ?? centre
    }
}

/// The glass voice wave in the dictation bar and on the handoff screen. Reads the meter on the
/// display clock only; nil `meter` is the quiet resting breath.
struct TellGlassVoiceWave: View {
    var meter: (() -> Float)?
    var tension = 0.0
    var interaction = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var started = Date()
    @State private var saving = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var calm = false
    @State private var visible = false
    @State private var voice = TellGlassVoice(count: TellGlassWave.barCount, travel: TellGlassWave.travel)

    var body: some View {
        let moving = !(reduced || saving)
        let paused = !moving || scene != .active || tension == 1 || !visible
        TimelineView(.animation(minimumInterval: TellVoiceSilk.frameInterval(live: meter != nil, calm: calm), paused: paused)) { tick in
            let seconds = moving ? tick.date.timeIntervalSince(started) : 0
            let levels = voice.levels(at: tick.date.timeIntervalSinceReferenceDate,
                                      target: moving ? TellVoiceSilk.level(meter?(), at: seconds) : 0)
            TellGlassWaveSurface(tension: tension, seconds: seconds, levels: levels, moving: moving,
                                 night: scheme == .dark)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            saving = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task(id: interaction) {
            calm = false
            do { try await Task.sleep(for: TellVoiceSilk.calmAfter) } catch { return }
            calm = true
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

@Animatable
private struct TellGlassWaveSurface: View, Animatable {
    var tension: Double
    let seconds: Double
    let levels: [Double]
    let moving: Bool
    let night: Bool

    var body: some View {
        let bars = TellGlassWave.bars(seconds: seconds, levels: levels, tension: tension, moving: moving)
        let lenses = TellGlassAtlas.lenses
        Canvas { context, size in
            let count = Double(TellGlassWave.barCount)
            // The row spans the full width with half a slot of air at each end.
            let slot = size.width / count
            // A slim box: never taller than the view, never a wall of glass on wide screens.
            let box = min(size.height * 0.92, slot * 5.6)
            guard slot > 0, box > 0 else { return }
            let half = (size.width - slot) / 2
            let centre = CGPoint(x: size.width / 2, y: size.height / 2)
            if night {
                // A faint warm glow under the glass so it reads on black.
                var glow = context
                glow.addFilter(.blur(radius: box * 0.22))
                glow.opacity = 0.32
                glow.fill(Path(ellipseIn: CGRect(x: centre.x - half * 0.7, y: centre.y - box * 0.22,
                                                 width: half * 1.4, height: box * 0.44)),
                          with: .color(HexTheme.warmMic))
            }
            for bar in bars {
                let width = max(2, slot * bar.width)
                let height = max(width, box * bar.height)
                let rect = CGRect(x: centre.x + bar.x * half - width / 2, y: centre.y - height / 2,
                                  width: width, height: height)
                if let image = lenses[bar.cell] {
                    context.draw(image, in: rect)
                } else {
                    context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(HexTheme.warmMic.opacity(0.85)))
                }
            }
        }
    }
}

/// The same horizontal shaft appears as the silk pulls tight. Its point sweeps
/// across the first line while the transcript takes its place.
struct TellVoiceStage: View {
    let phase: FirstSpeakPhase
    let meter: () -> Float
    /// When set, each word of the result can be tapped to fix its spelling.
    var onTapWord: ((Int) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var drawn = false
    @State private var released = false
    @State private var landed = false
    @State private var live = false

    private var result: String? {
        if case .result(let text) = phase { return text }
        return nil
    }

    var body: some View {
        let done = result != nil && (!live || landed || reduced)
        // Denied, failed or silent: the voice rests as one calm flat line, not a frozen swing.
        let quiet = phase == .micDenied || phase == .failed || phase == .silent
        ZStack {
            if quiet {
                Capsule()
                    .fill(HexTheme.textMuted.opacity(0.4))
                    .frame(height: 3)
                    .padding(.horizontal, 48)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            } else if !done {
                TellVoiceSilk(meter: phase == .listening ? meter : nil,
                              tension: drawn && !reduced ? 1 : 0,
                              still: !live && phase != .needsMic && phase != .ready)
                    .frame(height: 196)
                    .scaleEffect(x: drawn && !reduced ? 0.48 : 1, y: 1)
                    .animation(.easeInOut(duration: 0.20), value: drawn)
                    .opacity(drawn ? 0 : 1)
                    .animation(.easeOut(duration: 0.10).delay(drawn ? 0.15 : 0), value: drawn)
                if !reduced {
                    GeometryReader { proxy in
                        TellShaft()
                            .fill(.linearGradient(colors: [Color(red: 0.76, green: 0.12, blue: 0.04), HexTheme.warmMic,
                                                          Color(red: 1, green: 0.38, blue: 0.16)],
                                                  startPoint: .bottom, endPoint: .top))
                            .frame(width: proxy.size.width * 0.52, height: 22)
                            .position(x: proxy.size.width * (released ? 1.23 : drawn ? 0.37 : 0.5),
                                      y: proxy.size.height / 2)
                            .opacity(drawn ? 1 : 0)
                            .animation(.easeInOut(duration: 0.23), value: drawn)
                            .animation(.timingCurve(0.48, 0, 0.86, 0.65, duration: 0.22), value: released)
                    }
                    .frame(height: 196)
                }
            }
            if let result {
                // 0 ms text release: the words show the moment they exist; the arrow flies over them in parallel.
                Group {
                    if let onTapWord {
                        TellTappableWordsText(text: result, onTap: onTapWord)
                    } else {
                        Text(verbatim: result)
                    }
                }
                .font(.title.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 196)
        .animation(.easeOut(duration: 0.18), value: done)
        .clipped()
        .task(id: phase) {
            switch phase {
            case .listening:
                live = true
                drawn = false
                released = false
                landed = false
            case .transcribing, .result:
                guard live, !reduced else { return }
                drawn = true
                guard result != nil else { return }
                do {
                    try await Task.sleep(for: .milliseconds(235))
                    released = true
                    try await Task.sleep(for: .milliseconds(225))
                    landed = true
                } catch { return }
            default:
                live = false
                drawn = false
                released = false
                landed = false
            }
        }
    }
}

/// The signature where Tell is used every day: the handoff screen and the
/// History recorder. A horizontal glass voice wave (`TellGlassVoiceWave`, never the apple)
/// while Tell listens. On Done it pulls tight into
/// the shaft, which leaves to the right, 0.46 s in all. Reduce Motion fades.
struct TellVoiceRibbon: View {
    enum Phase: Equatable { case resting, live, released }
    let phase: Phase
    let meter: () -> Float
    var interaction = 0
    /// The shaft's height relative to the ribbon's, so it reads at every size.
    var shaftRatio: CGFloat = 0.11
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var drawn = false
    @State private var flown = false
    @State private var wasLive = false

    /// Pull tight, then fly. Together they stay under half a second.
    static let draw: Duration = .milliseconds(235)
    static let flight: Duration = .milliseconds(225)

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                TellGlassVoiceWave(meter: phase == .resting ? nil : meter,
                                   tension: drawn && !reduced ? 1 : 0,
                                   interaction: interaction)
                    .scaleEffect(x: drawn && !reduced ? 0.48 : 1, y: 1)
                    .animation(.easeInOut(duration: 0.20), value: drawn)
                    .opacity(drawn ? 0 : 1)
                    .animation(.easeOut(duration: 0.10).delay(drawn && !reduced ? 0.15 : 0), value: drawn)
                if !reduced {
                    TellShaft()
                        .fill(.linearGradient(colors: [Color(red: 0.76, green: 0.12, blue: 0.04), HexTheme.warmMic,
                                                      Color(red: 1, green: 0.38, blue: 0.16)],
                                              startPoint: .bottom, endPoint: .top))
                        .frame(width: proxy.size.width * 0.52, height: max(9, proxy.size.height * shaftRatio))
                        .position(x: proxy.size.width * (flown ? 1.3 : drawn ? 0.37 : 0.5),
                                  y: proxy.size.height / 2)
                        .opacity(drawn && !flown ? 1 : drawn ? 0.9 : 0)
                        .animation(.easeInOut(duration: 0.23), value: drawn)
                        .animation(.timingCurve(0.48, 0, 0.86, 0.65, duration: 0.22), value: flown)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .clipped()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task(id: phase) {
            switch phase {
            case .live, .resting:
                wasLive = phase == .live
                drawn = false
                flown = false
            case .released:
                // Only a take that was live here flies; a screen that opens mid-transcription stays quiet.
                guard wasLive, !reduced else {
                    var quiet = Transaction()
                    quiet.disablesAnimations = !wasLive
                    withTransaction(quiet) {
                        drawn = true
                        flown = true
                    }
                    return
                }
                drawn = true
                do {
                    try await Task.sleep(for: Self.draw)
                    flown = true
                } catch { return }
            }
        }
    }
}

struct TellShaft: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let w = rect.width, h = rect.height
        let feather = min(w * 0.19, 1.28 * h)
        path.move(to: CGPoint(x: 0, y: h * 0.08))
        for point in [
            CGPoint(x: feather * 0.72, y: h * 0.08), CGPoint(x: feather, y: h * 0.4),
            CGPoint(x: w - feather * 0.78, y: h * 0.4), CGPoint(x: w - feather, y: 0),
            CGPoint(x: w, y: h / 2), CGPoint(x: w - feather, y: h),
            CGPoint(x: w - feather * 0.78, y: h * 0.6), CGPoint(x: feather, y: h * 0.6),
            CGPoint(x: feather * 0.72, y: h * 0.92), CGPoint(x: 0, y: h * 0.92),
            CGPoint(x: feather * 0.28, y: h * 0.5)
        ] { path.addLine(to: point) }
        path.closeSubpath()
        return path
    }
}

struct TellVoiceBackdrop: View {
    /// Where the warm light sits: over the voice.
    var center = UnitPoint(x: 0.51, y: 0.39)
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        RadialGradient(colors: scheme == .dark
            ? [Color(red: 0.19, green: 0.063, blue: 0.049), Color(red: 0.034, green: 0.034, blue: 0.041)]
            : [Color(red: 1, green: 0.91, blue: 0.858), Color(red: 1, green: 0.986, blue: 0.969)],
                       center: center, startRadius: 5, endRadius: 288)
    }
}
