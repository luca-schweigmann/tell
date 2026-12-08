import AVFAudio
import Foundation

/// Tell's own audio-session policy for in-keyboard dictation (D-020 Musik-Stufe 2), apart
/// from Hex's helpers. Pure over `AudioSessionControlling`, so tests check every call.
///
/// The keyboard records through WebKit, whose capture session interrupts Spotify or Apple
/// Music and ends without `.notifyOthersOnDeactivation`, so the player never hears it may
/// resume. Stage 2: while other audio plays, the keyboard first activates its own
/// non-mixable `.playback` session, so iOS registers Tell as the app that interrupted the
/// player. Once WebKit has let go (`resumeDelay` later) the keyboard deactivates that session
/// with `.notifyOthersOnDeactivation`, and the player gets `.shouldResume`.
nonisolated enum TellAudio {
    /// After a capture ends, long enough for WebKit to have let its session go.
    static let resumeDelay: TimeInterval = 0.5

    /// Stage 2 before WebKit's `capture.start`: true when it activated Tell's session, which
    /// `release` must then deactivate. Nothing plays: nothing to interrupt, no call at all.
    static func interruptOtherAudio(_ session: AudioSessionControlling) throws -> Bool {
        guard session.isOtherAudioPlaying else { return false }
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setActive(true, options: [])
        return true
    }

    enum Release: Equatable {
        /// Tell's own session (Stage 2) went inactive and told the player to resume.
        case deactivated
        /// Without Stage 2: the player stopped, so Tell asked it to resume (`InterruptedAudio`).
        case askedToResume
        /// Nothing to do: nothing played, or it kept playing through the capture.
        case nothing
    }

    /// After WebKit released the microphone (triggered `resumeDelay` after WebKit closes its
    /// `AudioContext` so `WebKit.GPU` has finished tearing down its CoreAudio session, or
    /// immediately on keyboard hide / early fail).
    ///
    /// WebKit's GPU process interrupts our `.playback` session as soon as `getUserMedia` opens,
    /// so a bare `setActive(false)` on an already-interrupted session can silently no-op on iOS
    /// without delivering `.shouldResume`. Re-claiming `.playback` briefly once WebKit is gone
    /// and then deactivating with `.notifyOthersOnDeactivation` guarantees a real active ->
    /// inactive transition for Spotify / Apple Music.
    static func release(
        _ session: AudioSessionControlling,
        interrupted: Bool,
        playingAtStart: Bool
    ) throws -> Release {
        guard !session.isOtherAudioPlaying else { return .nothing }
        if interrupted {
            try InterruptedAudio.askToResume(session)
            return .deactivated
        }
        guard InterruptedAudio.shouldAskToResume(playingAtStart: playingAtStart, playingNow: session.isOtherAudioPlaying) else {
            return .nothing
        }
        try InterruptedAudio.askToResume(session)
        return .askedToResume
    }
}

/// One reading of the audio route for `KeyboardProbeLog`: the session's category, mode and
/// options, and every output and input as port type and name.
nonisolated struct TellAudioRoute: Equatable, Sendable {
    struct Port: Equatable, Sendable {
        let type: String
        let name: String
    }

    var category: String
    var mode: String
    var options: AVAudioSession.CategoryOptions
    var outputs: [Port]
    var inputs: [Port]

    /// Reads `AVAudioSession`: round trips to the audio server, so never on a main thread
    /// that draws keys.
    static func current(_ session: AVAudioSession = .sharedInstance()) -> TellAudioRoute {
        let route = session.currentRoute
        return TellAudioRoute(
            category: session.category.rawValue,
            mode: session.mode.rawValue,
            options: session.categoryOptions,
            outputs: route.outputs.map { Port(type: $0.portType.rawValue, name: $0.portName) },
            inputs: route.inputs.map { Port(type: $0.portType.rawValue, name: $0.portName) }
        )
    }

    /// `stage` is `before`, `during` or `after` the capture.
    func line(_ stage: String) -> String {
        func ports(_ list: [Port]) -> String {
            list.isEmpty ? "none" : list.map { "\($0.type) \"\($0.name)\"" }.joined(separator: ", ")
        }
        func short(_ raw: String) -> String {
            raw.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
                .replacingOccurrences(of: "AVAudioSessionMode", with: "")
        }
        return "audio route \(stage): \(short(category))/\(short(mode)) [\(Self.names(options).joined(separator: ","))] out: \(ports(outputs)) in: \(ports(inputs))"
    }

    static func names(_ options: AVAudioSession.CategoryOptions) -> [String] {
        let known: [(AVAudioSession.CategoryOptions, String)] = [
            (.mixWithOthers, "mix"),
            (.duckOthers, "duck"),
            (.interruptSpokenAudioAndMixWithOthers, "interruptSpoken"),
            (.allowBluetoothHFP, "bluetoothHFP"),
            (.allowBluetoothA2DP, "bluetoothA2DP"),
            (.allowAirPlay, "airPlay"),
            (.defaultToSpeaker, "speaker"),
        ]
        return known.filter { options.contains($0.0) }.map(\.1)
    }
}

/// Process-wide owner of the keyboard extension's `AVAudioSession` across overlapping captures,
/// keyed by `captureID`. Solves Oracle P0.4:
/// - Early `fail()` / `endQuietly()` / `cancel()` NEVER drop pending audio release due to
///   stale `session.isHoldingAudioSession` state.
/// - Real WebKit `closed` events and the 400 ms fallback timeout are tracked separately per
///   `captureID` so an old timeout can NEVER release a newer capture's audio session.
nonisolated final class TellAudioSessionOwner: @unchecked Sendable {
    static let shared = TellAudioSessionOwner()

    enum ReleaseAction: Equatable, Sendable {
        case none
        case awaitWebClose(captureID: String, token: UInt64)
        case awaitResumeDelay(captureID: String, token: UInt64)
        case releaseNow(captureID: String, interrupted: Bool, playingAtStart: Bool, reason: String)
    }

    private struct State {
        var activeCaptureID: String?
        var otherAudioAtStart = false
        var interruptedOtherAudio = false
        var awaitingWebClose = false
        var awaitingResumeDelay = false
        var token: UInt64 = 0
    }

    private let lock = NSLock()
    private var state = State()

    /// Claims process-wide ownership for a newly starting capture. If an older capture had a
    /// pending release (waiting for WebKit close or post-close settle delay), its
    /// interrupted-audio flags carry forward so music still resumes once the new capture finishes.
    func beginCapture(captureID: String) {
        lock.withLock {
            let carry = state.awaitingWebClose || state.awaitingResumeDelay
            let carryOther = carry ? state.otherAudioAtStart : false
            let carryInterrupted = carry ? state.interruptedOtherAudio : false
            state.activeCaptureID = captureID
            state.otherAudioAtStart = carryOther
            state.interruptedOtherAudio = carryInterrupted
            state.awaitingWebClose = false
            state.awaitingResumeDelay = false
            state.token &+= 1
        }
    }

    /// Records the pre-capture `isOtherAudioPlaying` and Stage-2 interruption result for `captureID`.
    /// Returns `false` if a newer capture already replaced `captureID` (caller must release immediately
    /// if it activated Stage 2 for an already-abandoned capture).
    @discardableResult
    func recordAudioState(captureID: String, otherAudio: Bool, interrupted: Bool) -> Bool {
        lock.withLock {
            guard state.activeCaptureID == captureID else { return false }
            state.otherAudioAtStart = state.otherAudioAtStart || otherAudio
            state.interruptedOtherAudio = state.interruptedOtherAudio || interrupted
            return true
        }
    }

    /// Requests audio-session release for `captureID` (or the current owner when `captureID == nil`).
    /// Must be called AFTER transitioning the dictation state machine to its end state!
    func requestRelease(captureID: String?, waitForWebClose: Bool, reason: String) -> ReleaseAction {
        lock.withLock {
            guard let active = state.activeCaptureID else { return .none }
            if let captureID, captureID != active {
                // Another newer capture owns the audio session now — do not touch it!
                return .none
            }
            guard state.otherAudioAtStart || state.interruptedOtherAudio else {
                state.activeCaptureID = nil
                state.awaitingWebClose = false
                state.token &+= 1
                return .none
            }
            if waitForWebClose {
                state.awaitingWebClose = true
                state.awaitingResumeDelay = false
                state.token &+= 1
                return .awaitWebClose(captureID: active, token: state.token)
            }
            let interrupted = state.interruptedOtherAudio
            state = State(token: state.token &+ 1)
            return .releaseNow(captureID: active, interrupted: interrupted, playingAtStart: true, reason: reason)
        }
    }

    /// Fires when WebKit emits `"closed"` after `ctx.close()` completes. Schedules the
    /// `TellAudio.resumeDelay` settle window so WebKit's GPU process finishes releasing CoreAudio
    /// before Tell notifies Spotify / Apple Music to resume.
    func webAudioClosed(captureID: String) -> ReleaseAction {
        lock.withLock {
            guard state.activeCaptureID == captureID, state.awaitingWebClose else { return .none }
            state.awaitingWebClose = false
            state.awaitingResumeDelay = true
            state.token &+= 1
            return .awaitResumeDelay(captureID: captureID, token: state.token)
        }
    }

    /// Fires after `TellAudio.resumeDelay` once WebKit's GPU process has torn down its session.
    func resumeDelayElapsed(captureID: String, token: UInt64) -> ReleaseAction {
        lock.withLock {
            guard state.activeCaptureID == captureID,
                  state.awaitingResumeDelay,
                  state.token == token else {
                return .none
            }
            let interrupted = state.interruptedOtherAudio
            state = State(token: state.token &+ 1)
            return .releaseNow(captureID: captureID, interrupted: interrupted, playingAtStart: true, reason: "web-closed")
        }
    }

    /// Fires if the fallback timer expires before WebKit emits `"closed"`.
    func fallbackTimeout(captureID: String, token: UInt64) -> ReleaseAction {
        lock.withLock {
            guard state.activeCaptureID == captureID,
                  state.awaitingWebClose,
                  state.token == token else {
                return .none
            }
            let interrupted = state.interruptedOtherAudio
            state = State(token: state.token &+ 1)
            return .releaseNow(captureID: captureID, interrupted: interrupted, playingAtStart: true, reason: "web-close-timeout")
        }
    }

    /// Resets state (for isolated unit tests).
    func reset() {
        lock.withLock { state = State() }
    }
}
