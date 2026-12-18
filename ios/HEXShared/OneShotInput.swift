import AVFAudio

/// Hands `AVAudioConverter` one buffer, then says there's no more for now, or with `atEnd` ever.
nonisolated final class OneShotInput: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    private let after: AVAudioConverterInputStatus

    init(_ buffer: AVAudioPCMBuffer?, atEnd: Bool = false) {
        self.buffer = buffer
        after = atEnd ? .endOfStream : .noDataNow
    }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let buffer else {
            status.pointee = after
            return nil
        }
        self.buffer = nil
        status.pointee = .haveData
        return buffer
    }
}

extension AVAudioConverter {
    /// Everything `source` becomes. A resampler holding samples back can fill one output before it
    /// even asks for `source`, so this goes on until it has run dry: nothing heard is dropped.
    nonisolated func convertAll(_ source: OneShotInput, capacity: AVAudioFrameCount) -> (outputs: [AVAudioPCMBuffer], error: NSError?) {
        var outputs: [AVAudioPCMBuffer] = []
        while let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) {
            var error: NSError?
            let status = convert(to: output, error: &error) { _, status in source.next(status) }
            if output.frameLength > 0 { outputs.append(output) }
            if status == .error {
                return (outputs, error ?? NSError(domain: NSOSStatusErrorDomain, code: -1))
            }
            if status != .haveData || output.frameLength == 0 { return (outputs, nil) }
        }
        return (outputs, NSError(domain: NSOSStatusErrorDomain, code: -108))
    }
}
