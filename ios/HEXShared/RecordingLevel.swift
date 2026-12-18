import AVFAudio

/// How loud a recording's loudest moments are, to tell "too quiet" from "not understood".
nonisolated enum RecordingLevel {
    /// From here on quiet speech is loud enough. Measured on 1,360 clips (40 people, synthetic and
    /// whispered speech at -40 to -80 dB over a quiet and an ordinary room): of the 304 Apple's
    /// German model wrote nothing for, 303 were below. Quieter speech that is still understood
    /// never gets here, as this is only asked once there is no text.
    static let enough: Float = -56

    /// The tenth loudest 20 ms in dBFS: 0.2 s, so neither clicks nor long pauses decide. nil when
    /// the file can't be read or is shorter than that.
    static func loudest(in url: URL) -> Float? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let frame = Int(format.sampleRate / 50)
        guard frame > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frame * 50)) else {
            return nil
        }
        var loudest: [Float] = []
        while file.framePosition < file.length {
            guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else {
                return nil
            }
            for at in stride(from: 0, through: Int(buffer.frameLength) - frame, by: frame) {
                var sum: Float = 0
                for i in at..<at + frame { sum += samples[i * buffer.stride] * samples[i * buffer.stride] }
                loudest.append(sum / Float(frame))
            }
            loudest = Array(loudest.sorted(by: >).prefix(10))
        }
        guard loudest.count == 10, let tenth = loudest.last else { return nil }
        return 10 * log10f(tenth + 1e-12)
    }
}
