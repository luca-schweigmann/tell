import AVFAudio

/// The `AVAudioSession` calls Hex makes, so tests can check how it records and lets go.
protocol AudioSessionControlling: AnyObject {
    var isOtherAudioPlaying: Bool { get }
    var category: AVAudioSession.Category { get }
    var mode: AVAudioSession.Mode { get }
    var categoryOptions: AVAudioSession.CategoryOptions { get }
    /// The inputs the current category offers.
    var microphones: [Microphone] { get }
    /// The inputs currently active on the audio route.
    var currentInputs: [Microphone] { get }
    /// Whether sound plays through Bluetooth: headphones, a headset or a car.
    var playsOverBluetooth: Bool { get }
    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws
    /// Records from `microphone`, or from iOS's choice for nil.
    func prefer(_ microphone: Microphone?) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

extension AudioSessionControlling {
    var playsOverBluetooth: Bool { false }
}

extension AVAudioSession: AudioSessionControlling {
    var playsOverBluetooth: Bool {
        currentRoute.outputs.contains { [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains($0.portType) }
    }

    var microphones: [Microphone] {
        (availableInputs ?? []).map(Microphone.init)
    }

    var currentInputs: [Microphone] {
        currentRoute.inputs.map(Microphone.init)
    }

    func prefer(_ microphone: Microphone?) throws {
        try setPreferredInput(microphone.flatMap { wanted in
            availableInputs?.first { $0.uid == wanted.uid }
        })
    }
}

/// WebKit may interrupt the keyboard's own session when the microphone opens.
/// Reclaim it only while the player is still silent, then always let go.
nonisolated enum InterruptedAudio {
    static func askToResume(_ session: AudioSessionControlling) throws -> Bool {
        do {
            var needsResume = !session.isOtherAudioPlaying
            if needsResume {
                try session.setCategory(.playback, mode: .default, options: [])
                needsResume = !session.isOtherAudioPlaying
                if needsResume { try session.setActive(true, options: []) }
            }
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            return needsResume
        } catch {
            // The pre-capture activation may still be ours even if reclaim failed.
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }
    }
}
