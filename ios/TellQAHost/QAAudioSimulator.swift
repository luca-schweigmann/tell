import AVFAudio
import Observation

/// Background music stand-in: a looping 440 Hz tone through `AVAudioEngine` in the `.playback` category
/// (not mixable), so Tell's recording session really interrupts it. The interruption observer is the same
/// path for real interruptions on an iPhone and for the self-test injection.
@MainActor
@Observable
final class QAAudioSimulator {
    enum State: String {
        case stopped, playing, interrupted, resumed
    }

    private(set) var state: State = .stopped
    private(set) var interruptionCount = 0
    private(set) var resumeCount = 0
    /// QA measurement only: milliseconds from iOS handing the session back (`.ended`) until
    /// the player is running again (`setActive` + `play` succeeded).
    private(set) var resumeLatencyMs: Int?
    var resumeLatencySuffix: String { resumeLatencyMs.map { " resume \($0) ms" } ?? "" }
    private(set) var lastEvent = "–" {
        didSet {
            // Measurements read when the player was interrupted and whether it got shouldResume.
            let url = URL.cachesDirectory.appendingPathComponent("qa-audio.log")
            let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            try? (old.suffix(20_000) + "\(Date().ISO8601Format()) \(lastEvent)\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    var isRunning: Bool { state != .stopped }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var observer: NSObjectProtocol?

    init() {
        engine.attach(player)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        engine.connect(player, to: engine.mainMixerNode, format: format)
        #if targetEnvironment(simulator)
        // Silent on the simulator so the lab never plays through the Mac's speakers.
        engine.mainMixerNode.outputVolume = 0
        #else
        engine.mainMixerNode.outputVolume = 0.15
        #endif
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            MainActor.assumeIsolated { self?.handleInterruption(type: type, options: options) }
        }
    }

    /// Player clock, independent of session notifications. A stalled engine can still say playing.
    var playbackSeconds: Double? {
        guard engine.isRunning, player.isPlaying, let render = player.lastRenderTime,
              let position = player.playerTime(forNodeTime: render), position.sampleRate > 0 else { return nil }
        return Double(position.sampleTime) / position.sampleRate
    }

    func toggle() {
        isRunning ? stop() : start()
    }

    func start(audible: Bool = true) {
        if !audible { engine.mainMixerNode.outputVolume = 0 }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
            try play()
            state = .playing
            lastEvent = "start"
        } catch {
            lastEvent = "start fehlgeschlagen: \(error.localizedDescription)"
            state = .stopped
        }
    }

    func stop() {
        player.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .stopped
        lastEvent = "stop"
    }

    /// Posts `.began` then `.ended(.shouldResume)` through the real notification path.
    func injectInterruption() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        center.post(name: AVAudioSession.interruptionNotification, object: session, userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
        ])
        center.post(name: AVAudioSession.interruptionNotification, object: session, userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
            AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
        ])
    }

    private func handleInterruption(type rawType: UInt?, options rawOptions: UInt) {
        guard isRunning,
              let rawType,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            player.pause()
            engine.pause()
            interruptionCount += 1
            resumeLatencyMs = nil
            state = .interrupted
            lastEvent = "began"
        case .ended:
            let handedBackAt = ProcessInfo.processInfo.systemUptime
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            guard options.contains(.shouldResume) else {
                lastEvent = "ended ohne shouldResume"
                return
            }
            do {
                try AVAudioSession.sharedInstance().setActive(true)
                try play()
                resumeCount += 1
                state = .resumed
                resumeLatencyMs = max(0, Int(((ProcessInfo.processInfo.systemUptime - handedBackAt) * 1000).rounded()))
                lastEvent = "ended+shouldResume"
            } catch {
                lastEvent = "resume fehlgeschlagen: \(error.localizedDescription)"
            }
        @unknown default:
            break
        }
    }

    private func play() throws {
        if !engine.isRunning {
            try engine.start()
        }
        if !player.isPlaying {
            player.scheduleBuffer(Self.tone, at: nil, options: .loops)
            player.play()
        }
    }

    private static let tone: AVAudioPCMBuffer = {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let frames = AVAudioFrameCount(44_100)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let samples = buffer.floatChannelData![0]
        for i in 0..<Int(frames) {
            samples[i] = 0.2 * sin(2 * .pi * 440 * Float(i) / 44_100)
        }
        return buffer
    }()
}
