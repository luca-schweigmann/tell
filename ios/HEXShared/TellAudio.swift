import AVFAudio
import Foundation

/// Only the local WebKit path needs this. On iPhone 13, if WebKit alone
/// interrupts the player, iOS ends the interruption without shouldResume.
/// The keyboard must own that interruption for its later notification to work.
///
/// `setActive` waits about 750 ms for the player's fade-out. Measured on iOS 27.2.1 (iPhone 13):
/// playback with default, spoken audio, movie, short-form video or long-form policy and solo
/// ambient all fade that long and all give shouldResume; voice and video chat (WebKit's own too)
/// do neither, and taking over later changes nothing. iOS holds WebKit's getUserMedia until our
/// activation is done, so the page starts `pageDelay` after it, in parallel: its setup hides
/// behind the fade and the microphone opens about 140 ms after it (926 instead of 1265 ms).
/// The music always comes back after the dictation.
nonisolated enum TellAudio {
    /// Our activation reaches the audio server first; WebKit's request waits behind it.
    static let pageDelay: TimeInterval = 0.03
    /// How long a cold stop path waits for the page's `.audioClosed` before handing the
    /// interrupted player back anyway. WebKit normally reports it within 10–60 ms.
    static let webCloseFallbackDelay: TimeInterval = 0.45
    /// One delayed retry when mediaserverd still reports WebKit's teardown as other audio
    /// shortly after `.audioClosed`.
    static let releaseRetryDelay: TimeInterval = 0.12

    static func takePlaybackIfNeeded(_ session: AudioSessionControlling, otherAudio: Bool) throws -> Bool {
        guard otherAudio else { return false }
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setActive(true, options: [])
        return true
    }

    /// What a capture does to audio already playing in another app:
    /// - `.none`: nothing was playing (or nothing was claimed), so nothing needs handing back.
    /// - `.mixed`: warm/stereo capture in `.mixWithOthers` (also `WarmHexKeyboardIntent` and
    ///   `TellWarmControl` via the app's warm session). It never touches the player, so no focus
    ///   is claimed, no player is interrupted and no resume notification is sent.
    /// - `.interruptedByUs`: the cold WebKit capture took playback focus explicitly so iOS sends
    ///   the player `shouldResume`; release hands the focus straight back with
    ///   `.notifyOthersOnDeactivation` as soon as the page stopped its tracks.
    enum MusicState: Equatable, Sendable {
        case none
        case mixed
        case interruptedByUs

        var claimsPlayback: Bool { self == .interruptedByUs }
    }

    /// The explicit music state for a capture starting now. `mixed` (warm/stereo mode) wins over
    /// `otherAudio`: it only mixes, so it must never take playback away from another app.
    static func musicStateIfNeeded(
        _ session: AudioSessionControlling,
        otherAudio: Bool,
        mixed: Bool = false
    ) throws -> MusicState {
        guard otherAudio, !mixed else { return mixed ? .mixed : .none }
        return try takePlaybackIfNeeded(session, otherAudio: true) ? .interruptedByUs : .none
    }

    /// The music state after applying a capture category/options. `.mixWithOthers` never
    /// interrupts another app; `.playAndRecord` without mixing would need our release.
    static func musicState(for options: AVAudioSession.CategoryOptions) -> MusicState {
        options.contains(.mixWithOthers) ? .mixed : .none
    }

    enum Release: Equatable {
        case askedToResume
        case nothing
    }

    static func release(_ session: AudioSessionControlling, musicState: MusicState) throws -> Release {
        guard musicState.claimsPlayback else { return .nothing }
        return try InterruptedAudio.askToResume(session) ? .askedToResume : .nothing
    }

    static func release(_ session: AudioSessionControlling, ownsPlayback: Bool) throws -> Release {
        try release(session, musicState: ownsPlayback ? .interruptedByUs : .none)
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
        var names = known.filter { options.contains($0.0) }.map(\.1)
        #if os(iOS)
        if #available(iOS 26.0, *), options.contains(.bluetoothHighQualityRecording) { names.append("bluetoothHQ") }
        #endif
        return names
    }
}

/// Process-wide owner of the keyboard extension's `AVAudioSession` across overlapping captures,
/// keyed by `captureID`. Solves Oracle P0.4:
/// - Early `fail()` / `endQuietly()` / `cancel()` NEVER drop pending audio release due to
///   stale `session.isHoldingAudioSession` state.
/// - The music state is explicit (`none`, `mixed`/warm mode, `interruptedByUs`) so a warm
///   mixed path never claims playback, and a cold WebKit capture releases `.interruptedByUs`
///   with `.notifyOthersOnDeactivation` once its tracks stopped. When the stop path waits for
///   `.audioClosed`, old timers remain fenced per `captureID` so they can never release a newer
///   capture's session.
/// - A release that still saw `isOtherAudioPlaying` (WebKit's media process lingering after
///   `.audioClosed`) can be retried once after `TellAudio.releaseRetryDelay`; the retry is
///   fenced by the same token so a new capture cleanly cancels it.
nonisolated final class TellAudioSessionOwner: @unchecked Sendable {
    static let shared = TellAudioSessionOwner()

    enum ReleaseAction: Equatable, Sendable {
        case none
        case awaitWebClose(captureID: String, token: UInt64)
        case releaseNow(captureID: String, reason: String)
    }

    private struct State {
        var activeCaptureID: String?
        var musicState: TellAudio.MusicState = .none
        var awaitingWebClose = false
        var token: UInt64 = 0
        /// The capture whose last release may still be retried, and the exact token of that
        /// release. Any later transition (beginCapture, release, timeout) changes the token, so
        /// an old retry timer can never touch a newer capture.
        var retryCaptureID: String?
        var retryToken: UInt64 = 0
    }

    private let lock = NSLock()
    private var state = State()

    /// Transitions to an immediate release while the lock is held. `retryable` remembers this
    /// exact release for a single delayed retry if other audio is still reported as playing.
    private func releaseNowLocked(
        captureID: String,
        reason: String,
        retryable: Bool
    ) -> ReleaseAction {
        let nextToken = state.token &+ 1
        var next = State()
        next.token = nextToken
        next.retryCaptureID = retryable ? captureID : nil
        next.retryToken = retryable ? nextToken : 0
        state = next
        return .releaseNow(captureID: captureID, reason: reason)
    }

    /// The state a new capture would inherit (for probe logs and tests).
    var musicState: TellAudio.MusicState {
        lock.withLock { state.musicState }
    }

    /// Whether the next capture would inherit an earlier capture's held playback ownership:
    /// its music pause must be treated as other audio (no 60 s microphone hold).
    func inheritsOtherAudio() -> Bool {
        lock.withLock { state.musicState.claimsPlayback }
    }

    /// A rapid restart inherits any pending resume. The previous timers become stale.
    /// Returns true when this capture inherited other-audio playback ownership from the
    /// capture before it (which started before the previous capture released the session).
    @discardableResult
    func beginCapture(captureID: String, otherAudio ownsPlayback: Bool) -> Bool {
        beginCapture(captureID: captureID, musicState: ownsPlayback ? .interruptedByUs : .none)
    }

    /// Starts tracking a capture with its explicit music state. A mixed/warm capture never
    /// claims playback; an interrupted-by-us state is inherited across a fast restart.
    @discardableResult
    func beginCapture(captureID: String, musicState incoming: TellAudio.MusicState) -> Bool {
        lock.withLock {
            let inherited = state.musicState.claimsPlayback && !incoming.claimsPlayback
            let merged: TellAudio.MusicState
            if state.musicState.claimsPlayback || incoming.claimsPlayback {
                merged = .interruptedByUs
            } else if state.musicState == .mixed || incoming == .mixed {
                merged = .mixed
            } else {
                merged = .none
            }
            state = State(
                activeCaptureID: captureID,
                musicState: merged,
                token: state.token &+ 1
            )
            return inherited
        }
    }

    /// Marks the capture as waiting for WebKit's `.audioClosed` BEFORE the keyboard sends the
    /// page its stop command. An early `closed` event can then never arrive while
    /// `awaitingWebClose` is still false (which used to lose it and wait the full 450 ms fallback).
    func beginWebAudioClose(captureID: String, reason: String) -> ReleaseAction {
        requestRelease(captureID: captureID, waitForWebClose: true, reason: reason)
    }

    /// An idle or superseded keyboard must never release the current capture.
    func requestRelease(captureID: String, waitForWebClose: Bool, reason: String) -> ReleaseAction {
        lock.withLock {
            guard state.activeCaptureID == captureID else { return .none }
            guard state.musicState.claimsPlayback else {
                state = State(token: state.token &+ 1)
                return .none
            }
            if waitForWebClose {
                // A second cancel during transcription must not reset the timeout.
                guard !state.awaitingWebClose else { return .none }
                state.awaitingWebClose = true
                state.retryCaptureID = nil
                state.retryToken = 0
                state.token &+= 1
                return .awaitWebClose(captureID: captureID, token: state.token)
            }
            return releaseNowLocked(captureID: captureID, reason: reason, retryable: true)
        }
    }

    /// The page has released every track and suspended or closed its context.
    /// Release on the same serial queue as activation, invalidating the fallback first.
    func webAudioClosed(captureID: String) -> ReleaseAction {
        lock.withLock {
            guard state.activeCaptureID == captureID, state.awaitingWebClose else { return .none }
            return releaseNowLocked(captureID: captureID, reason: "web-closed", retryable: true)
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
            return releaseNowLocked(captureID: captureID, reason: "web-close-timeout", retryable: true)
        }
    }

    /// One delayed retry for a release that still saw `isOtherAudioPlaying` (WebKit's media
    /// process catching up). Only the immediately preceding release of the same capture can be
    /// retried; a newer capture or release has advanced the token and returns `.none`.
    func retryRelease(captureID: String, reason: String) -> ReleaseAction {
        lock.withLock {
            guard state.retryCaptureID == captureID, state.retryToken == state.token else {
                return .none
            }
            return releaseNowLocked(captureID: captureID, reason: reason, retryable: false)
        }
    }

    /// Resets state (for isolated unit tests).
    func reset() {
        lock.withLock { state = State() }
    }
}

/// After a dictation in the keyboard the microphone may stay open for 60 s by default, so the
/// next one starts in about 10–25 ms from the live parked graph and its 200 ms ring
/// (`KeyboardWebCapture`). Never when the dictation began over other audio (that audio would
/// stay interrupted), over Bluetooth (headphones would stay in call mode) or in Low Power Mode.
/// iOS's orange dot shows the whole time; the strip shows the time left and ✕. Typing and
/// sending never end the hold; only ✕, the 60 s timer, hiding the keyboard, Low Power Mode,
/// Bluetooth, new music, a mute/end or a memory warning closes it (`showsMicHold` is required).
/// A dictation another sound interrupted (music started mid-dictation) never holds at all.
nonisolated enum KeyboardMicHold {
    static let seconds: TimeInterval = 60

    struct Conditions: Equatable, Sendable {
        var instantStart: Bool
        /// The keyboard can show the notice (the full keyboard's strip).
        var shown: Bool
        var startedOverOtherAudio: Bool
        var bluetooth: Bool
        var lowPower: Bool
        /// False when the end-of-dictation route couldn't be read: treat as unsafe.
        var routeKnown: Bool
        /// Another sound took the session during the dictation (`KeyboardCaptureWatch.wasInterrupted`).
        /// Music started mid-dictation is invisible to `startedOverOtherAudio`, and the hold's
        /// `PlaybackMonitor` takes it as its baseline, so only this keeps the hold off it.
        var interrupted: Bool

        init(
            instantStart: Bool,
            shown: Bool,
            startedOverOtherAudio: Bool,
            bluetooth: Bool,
            lowPower: Bool,
            routeKnown: Bool = true,
            interrupted: Bool = false
        ) {
            self.instantStart = instantStart
            self.shown = shown
            self.startedOverOtherAudio = startedOverOtherAudio
            self.bluetooth = bluetooth
            self.lowPower = lowPower
            self.routeKnown = routeKnown
            self.interrupted = interrupted
        }
    }

    /// Nil when the microphone may stay open, else why not (for the probe log). `instantStart`
    /// is kept for callers and logs, but the default 60 s hold is on even without Sofortstart.
    static func refusal(_ conditions: Conditions) -> String? {
        if !conditions.shown { return "no strip to show it in" }
        if !conditions.routeKnown { return "audio route unknown" }
        if conditions.startedOverOtherAudio { return "other audio was playing" }
        if conditions.interrupted { return "another sound took the session" }
        if conditions.bluetooth { return "Bluetooth route" }
        if conditions.lowPower { return "Low Power Mode" }
        return nil
    }

    static func involvesBluetooth(_ route: TellAudioRoute) -> Bool {
        let bluetooth: Set<String> = [
            AVAudioSession.Port.bluetoothHFP.rawValue,
            AVAudioSession.Port.bluetoothA2DP.rawValue,
            AVAudioSession.Port.bluetoothLE.rawValue,
        ]
        return (route.inputs + route.outputs).contains { bluetooth.contains($0.type) }
    }

    /// Whether a route reading is usable: without any input or output the keyboard can't
    /// know whether Bluetooth appeared during the dictation.
    static func routeIsKnown(_ route: TellAudioRoute) -> Bool {
        !(route.inputs.isEmpty && route.outputs.isEmpty)
    }

    /// Hold conditions checking the audio route BOTH when the dictation started and when it
    /// ended. Bluetooth that connected mid-dictation, or an unreadable/empty route at the end,
    /// refuses the 60 s microphone hold.
    static func conditions(
        instantStart: Bool,
        shown: Bool,
        startedOverOtherAudio: Bool,
        bluetoothAtStart: Bool,
        routeAtEnd: TellAudioRoute?,
        lowPower: Bool,
        interrupted: Bool = false
    ) -> Conditions {
        let known = routeAtEnd.map { routeIsKnown($0) } ?? false
        let bluetoothAtEnd = routeAtEnd.map { involvesBluetooth($0) } ?? true
        return Conditions(
            instantStart: instantStart,
            shown: shown,
            startedOverOtherAudio: startedOverOtherAudio,
            bluetooth: bluetoothAtStart || bluetoothAtEnd,
            lowPower: lowPower,
            routeKnown: known,
            interrupted: interrupted
        )
    }

    /// WebKit owns a separate audio session. The first reading can already be true
    /// because of our capture. Only a rising edge within this hold is a new player.
    struct PlaybackMonitor {
        private var deadline: TimeInterval?
        private var playing = false

        mutating func started(during current: TimeInterval, playing now: Bool) -> Bool {
            defer { deadline = current; playing = now }
            return deadline == current && !playing && now
        }
    }

    /// Other audio as the next dictation starts. While the page holds the microphone, iOS
    /// reports WebKit's own held capture as other audio (f16d284, iPhone 13). A hold begins
    /// only without other audio and ends on new playback (`PlaybackMonitor`), so that
    /// reading is ours: taken for music, the keyboard would claim playback ahead of WebKit
    /// (up to 750 ms and the held track interrupted) and refuse the hold after it.
    static func otherAudioAtStart(playing: Bool, holdingMicrophone: Bool) -> Bool {
        playing && !holdingMicrophone
    }

    /// Whole seconds left on a hold ending at `until`, nil once it's over.
    static func secondsLeft(until: TimeInterval?, now: TimeInterval) -> Int? {
        guard let until, until > now else { return nil }
        return Int((until - now).rounded(.up))
    }
}
