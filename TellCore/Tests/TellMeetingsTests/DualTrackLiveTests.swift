#if os(macOS)
import Foundation
import Testing
@testable import TellMeetings

@Suite("DualTrackCapture · echte macOS-Aufnahme & Voice-Processing-Rückfall")
struct DualTrackLiveTests {
    @Test("DualTrackCapture startet auf echtem Mac trotz VP-Fehler (-10875) und räumt sauber ab")
    func liveStartFallsBackCleanlyFromVoiceProcessingFailure() throws {
        guard #available(macOS 14.2, *) else { return }
        // Auf virtuellen CI-Runnern ohne Eingabegerät gibt es kein Mikrofon; dort nur den Typvertrag prüfen.
        guard CoreAudioProcesses.defaultDevice(input: true) != nil else { return }

        var session = MeetingSessionState()
        let consent = ConsentRecord(mode: .memoryOnlyTranscript, givenAt: nil, by: .none, noticeText: "")
        try session.userStarted(consent: consent)

        let micSink = MemoryOnlyAudioBuffer(blockSeconds: 4)
        let sysSink = MemoryOnlyAudioBuffer(blockSeconds: 4)
        let capture = DualTrackCapture(micSink: micSink, systemSink: sysSink, target: .global, voiceProcessing: true)

        try capture.start(session: session)
        defer { capture.stop() }

        #expect(capture.markers.contains(where: { $0.kind == .trackStarted }))
        // Kurz laufen lassen, damit IOProc/Engine stabil stehen und kein Absturz passiert
        Thread.sleep(forTimeInterval: 0.25)
        capture.stop()

        #expect(capture.markers.contains(where: { $0.kind == .trackStopped }))
    }
}
#endif
