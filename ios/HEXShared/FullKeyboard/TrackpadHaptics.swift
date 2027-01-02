import CoreHaptics
import os
import Synchronization
import UIKit

/// The crisp Haptic Touch pop as the 0.35 s space bar hold turns the keys into the trackpad.
/// The generator is made for that pop and let go when the trackpad ends, so idle memory and
/// Taptic power stay zero.
@MainActor
final class TrackpadLatchHaptic {
    static let intensity: CGFloat = 0.55

    private var generator: UIImpactFeedbackGenerator?

    func play() {
        let generator = generator ?? UIImpactFeedbackGenerator(style: .rigid)
        self.generator = generator
        generator.impactOccurred(intensity: Self.intensity)
    }

    func tearDown() {
        generator = nil
    }
}

// MARK: - Key ticks

/// How one key tick feels to the Taptic Engine.
nonisolated struct KeyTick: Hashable, Sendable {
    var intensity: Float
    var sharpness: Float

    /// The same three strengths as the UIKit ticks: Light and Medium crisp as a rigid impact,
    /// Strong fuller as a medium one.
    @MainActor
    init(_ strength: KeyHapticStrength, key: KeyKind? = nil) {
        let control: Bool
        switch key {
        case .space, .returnKey, .delete, .shift, .layerSwitch: control = true
        default: control = false
        }
        let base = Float(FullKeyboardView.keyTickIntensity(strength))
        intensity = control ? min(1, base + 0.07) : base * 0.9
        sharpness = (strength == .strong ? 0.6 : 0.94) - (control ? 0.12 : 0)
    }
}

/// Scrubs can deliver multiple callbacks per display frame. Discrete key presses
/// never pass through this limiter.
struct SelectionTickGate {
    private var last = -Double.infinity

    mutating func accepts(at time: TimeInterval, allowed: Bool) -> Bool {
        guard allowed, time - last >= 0.035 else { return false }
        last = time
        return true
    }
}

/// What became of the keys' ticks: numbers only, never which key or what was typed. Once nothing
/// is under way, `requested` is the sum of `playedCoreHaptics`, `playedFallback` and
/// `blockedNoFullAccess` and `expired`.
nonisolated struct KeyTickStats: Equatable, Sendable {
    var requested = 0
    var playedCoreHaptics = 0
    var playedFallback = 0
    var expired = 0
    /// Engine starts and ticks that threw. A tick that threw also counts in `playedFallback`.
    var failed = 0
    /// Starts that brought the engine back after it stopped, was reset or lost a tick.
    var restarted = 0
    /// Haptics were not allowed: no Full Access, or Haptics off in Settings › Keyboard.
    var blockedNoFullAccess = 0
}

/// The haptic engine behind the key ticks. The driver calls it on its own serial queue only,
/// because every call may wait on the haptic server.
nonisolated protocol KeyTickHapticBackend: AnyObject, Sendable {
    var supportsHaptics: Bool { get }
    /// `onHalt` may be called on any thread once the engine stopped or was reset.
    func start(onHalt: @escaping @Sendable () -> Void) throws
    func play(_ tick: KeyTick) throws
    /// Stops the engine and frees it.
    func stop()
}

/// Ticks while the engine can't.
@MainActor
protocol KeyTickFallback: AnyObject {
    func prepare(_ strength: KeyHapticStrength)
    func play(_ strength: KeyHapticStrength, tick: KeyTick)
    func tearDown()
}

/// Core Haptics. Unchecked because `engine` and `players` are only touched on the driver's queue.
nonisolated final class CoreHapticsKeyTickBackend: KeyTickHapticBackend, @unchecked Sendable {
    private var engine: CHHapticEngine?
    /// One per strength and key class; a stopped or reset engine's players are void.
    private var players: [KeyTick: any CHHapticPatternPlayer] = [:]

    var supportsHaptics: Bool { CHHapticEngine.capabilitiesForHardware().supportsHaptics }

    func start(onHalt: @escaping @Sendable () -> Void) throws {
        players = [:]
        let engine = try self.engine ?? CHHapticEngine()
        engine.playsHapticsOnly = true
        engine.isAutoShutdownEnabled = false
        engine.stoppedHandler = { _ in onHalt() }
        engine.resetHandler = { onHalt() }
        self.engine = nil       // one that fails to start is not tried again
        try engine.start()
        self.engine = engine
    }

    func play(_ tick: KeyTick) throws {
        guard let engine else { throw CHHapticError(.engineNotRunning) }
        let player: any CHHapticPatternPlayer
        if let made = players[tick] {
            player = made
        } else {
            let event = CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: tick.intensity),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: tick.sharpness),
                ],
                relativeTime: 0
            )
            player = try engine.makePlayer(with: CHHapticPattern(events: [event], parameters: []))
            players[tick] = player
        }
        try player.start(atTime: CHHapticTimeImmediate)
    }

    func stop() {
        players = [:]
        engine?.stop()
        engine = nil
    }
}

/// UIKit's impact while Core Haptics is starting or unavailable.
@MainActor
final class UIKitKeyTickFallback: KeyTickFallback {
    private var made: (strength: KeyHapticStrength, generator: UIImpactFeedbackGenerator)?

    private func generator(for strength: KeyHapticStrength) -> UIImpactFeedbackGenerator {
        if let made, made.strength == strength { return made.generator }
        let generator = UIImpactFeedbackGenerator(style: FullKeyboardView.keyTickStyle(strength))
        made = (strength, generator)
        return generator
    }

    func prepare(_ strength: KeyHapticStrength) { generator(for: strength).prepare() }

    func play(_ strength: KeyHapticStrength, tick: KeyTick) {
        let generator = generator(for: strength)
        generator.impactOccurred(intensity: CGFloat(tick.intensity))
        generator.prepare()
    }

    func tearDown() { made = nil }
}

/// Every key's touch-down tick, on both keyboards.
///
/// UIKit's generators don't say when their engine stops, and don't start it again while the
/// typing goes on: the ticks were gone after three or four words. This engine reports its stops,
/// and the next key starts it again. Starting and playing can wait on the haptic server for
/// seconds, so both run on a serial queue and `play` never waits for them: a key pressed while
/// the engine is starting ticks through UIKit instead. Each key ticks once, by one of the two.
@MainActor
final class CoreHapticsKeyTickDriver {
    private nonisolated enum Phase { case idle, starting, running, unsupported }

    private nonisolated struct State {
        var phase = Phase.idle
        /// Counts starts and teardowns, so nothing late from an earlier engine changes this one.
        var epoch: UInt64 = 0
        /// Ticks handed to the queue and not played yet.
        var inFlight = 0
        /// The engine went away by itself: the next start is a restart.
        var halted = false
        /// Started since the last teardown, so there is something to free.
        var engaged = false
        var retryAt: TimeInterval = -.infinity
        var stats = KeyTickStats()
    }

    private enum Route { case none, engine(epoch: UInt64), fallback(starts: Bool) }

    /// More ticks than this waiting mean the haptic server hangs: the next ones go to UIKit.
    nonisolated static let maxInFlight = 3
    /// An engine that failed to start isn't tried again on every key.
    nonisolated static let retryInterval: TimeInterval = 1

    private nonisolated static let logger = Logger(subsystem: "app.usetell.Tell.keyboard", category: "key-ticks")

    private nonisolated let state = Mutex(State())
    private nonisolated let backend: any KeyTickHapticBackend
    private nonisolated let queue: DispatchQueue
    private nonisolated let now: @Sendable () -> TimeInterval
    private let fallback: any KeyTickFallback

    init(
        backend: any KeyTickHapticBackend = CoreHapticsKeyTickBackend(),
        fallback: (any KeyTickFallback)? = nil,
        queue: DispatchQueue = DispatchQueue(label: "app.usetell.keyboard.key-ticks", qos: .userInteractive),
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.backend = backend
        self.fallback = fallback ?? UIKitKeyTickFallback()
        self.queue = queue
        self.now = now
    }

    deinit {
        // Freeing a running engine may wait too: not on the main thread.
        queue.async { [backend] in backend.stop() }
    }

    var stats: KeyTickStats { state.withLock { $0.stats } }

    /// The keyboard appears: starts the engine, so the first key ticks through it.
    func warmUp(_ strength: KeyHapticStrength = .light) {
        start()
        fallback.prepare(strength)
    }

    /// A key went down. `allowed`: Full Access and Haptics are on.
    func play(_ strength: KeyHapticStrength, allowed: Bool, key: KeyKind? = nil) {
        let route: Route = state.withLock { state in
            state.stats.requested += 1
            guard allowed else {
                state.stats.blockedNoFullAccess += 1
                return .none
            }
            switch state.phase {
            case .running where state.inFlight < Self.maxInFlight:
                state.inFlight += 1
                return .engine(epoch: state.epoch)
            case .running, .starting, .unsupported:
                return .fallback(starts: false)
            case .idle:
                return .fallback(starts: true)
            }
        }
        switch route {
        case .none:
            break
        case .engine(let epoch):
            playOnEngine(strength, tick: KeyTick(strength, key: key), epoch: epoch)
        case .fallback(let starts):
            playFallback(strength, tick: KeyTick(strength, key: key))
            if starts { start() }
        }
    }

    /// The keyboard hides or iOS warns about memory: frees the engine. The next `warmUp` or key
    /// starts a new one.
    func tearDown() {
        fallback.tearDown()
        let stats: KeyTickStats? = state.withLock { state in
            guard state.engaged else { return nil }
            state.engaged = false
            state.halted = false
            state.retryAt = -.infinity
            state.epoch += 1
            if state.phase != .unsupported { state.phase = .idle }
            return state.stats
        }
        guard let stats else { return }
        queue.async { [backend] in backend.stop() }
        Self.logger.notice("""
            requested \(stats.requested) engine \(stats.playedCoreHaptics) fallback \(stats.playedFallback) \
            failed \(stats.failed) restarted \(stats.restarted) blocked \(stats.blockedNoFullAccess) expired \(stats.expired)
            """)
    }

    private func start() {
        let time = now()
        let epoch: UInt64? = state.withLock { state in
            guard state.phase == .idle, time >= state.retryAt else { return nil }
            state.phase = .starting
            state.epoch += 1
            state.inFlight = 0
            state.engaged = true
            return state.epoch
        }
        guard let epoch else { return }
        queue.async { [weak self] in self?.startOnQueue(epoch: epoch) }
    }

    private nonisolated func startOnQueue(epoch: UInt64) {
        // Torn down while this waited behind a hanging start.
        guard state.withLock({ $0.epoch == epoch }) else { return }
        guard backend.supportsHaptics else {
            state.withLock { if $0.epoch == epoch { $0.phase = .unsupported } }
            return
        }
        do {
            try backend.start { [weak self] in self?.engineHalted(epoch: epoch) }
            state.withLock { state in
                // Not if it was torn down or stopped again meanwhile.
                guard state.epoch == epoch, state.phase == .starting else { return }
                state.phase = .running
                if state.halted { state.stats.restarted += 1 }
                state.halted = false
            }
        } catch {
            let retryAt = now() + Self.retryInterval
            state.withLock { state in
                state.stats.failed += 1
                guard state.epoch == epoch else { return }
                state.phase = .idle
                state.retryAt = retryAt
            }
        }
    }

    /// The engine stopped, was reset or lost a tick: the next key starts it again.
    private nonisolated func engineHalted(epoch: UInt64) {
        state.withLock { state in
            guard state.epoch == epoch else { return }
            state.phase = .idle
            state.halted = true
        }
    }

    private func playOnEngine(_ strength: KeyHapticStrength, tick: KeyTick, epoch: UInt64) {
        let deadline = now() + 0.050
        queue.async { [self] in
            let isLive = state.withLock { state in
                guard state.epoch == epoch else { return false }
                state.inFlight -= 1
                return state.phase == .running
            }
            guard now() <= deadline, state.withLock({ $0.epoch == epoch }) else {
                state.withLock { $0.stats.expired += 1 }
                return
            }
            if isLive {
                do {
                    try backend.play(tick)
                    state.withLock { $0.stats.playedCoreHaptics += 1 }
                    return
                } catch {
                    state.withLock { $0.stats.failed += 1 }
                    engineHalted(epoch: epoch)
                }
            }
            // The engine went away between the key and here: the key still ticks.
            Task { @MainActor in
                guard self.now() <= deadline, self.state.withLock({ $0.epoch == epoch }) else {
                    self.state.withLock { $0.stats.expired += 1 }
                    return
                }
                self.playFallback(strength, tick: tick)
            }
        }
    }

    private func playFallback(_ strength: KeyHapticStrength, tick: KeyTick) {
        state.withLock { $0.stats.playedFallback += 1 }
        fallback.play(strength, tick: tick)
    }
}
