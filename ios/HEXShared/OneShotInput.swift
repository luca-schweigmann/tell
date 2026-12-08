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
