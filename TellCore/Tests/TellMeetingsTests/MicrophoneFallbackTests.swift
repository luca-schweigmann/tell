#if os(macOS)
import Testing
@testable import TellMeetings

struct MicrophoneFallbackTests {
    enum Failure: Error { case unavailable }

    @Test func failedProcessingRetriesOnceWithoutProcessing() throws {
        guard #available(macOS 14.2, *) else { return }
        var attempts: [Bool] = []
        var fallback = false
        try MicrophoneTrack.startEngine(voiceProcessing: true, fallback: { fallback = true }) { processing in
            attempts.append(processing)
            if processing { throw Failure.unavailable }
        }
        #expect(attempts == [true, false])
        #expect(fallback)
    }

    @Test(arguments: [true, false])
    func successStartsOnlyOnceAndPlainFailurePropagates(processing: Bool) throws {
        guard #available(macOS 14.2, *) else { return }
        var attempts: [Bool] = []
        try MicrophoneTrack.startEngine(voiceProcessing: processing, fallback: { Issue.record("unexpected retry") }) {
            attempts.append($0)
        }
        #expect(attempts == [processing])
        attempts = []
        #expect(throws: Failure.unavailable) {
            try MicrophoneTrack.startEngine(voiceProcessing: processing, fallback: {}) {
                attempts.append($0)
                throw Failure.unavailable
            }
        }
        #expect(attempts == (processing ? [true, false] : [false]))
    }
}
#endif
