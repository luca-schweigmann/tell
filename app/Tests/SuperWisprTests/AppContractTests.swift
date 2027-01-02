import Foundation
import TellMeetings
import XCTest
@testable import SuperWispr

@MainActor
final class AppContractTests: XCTestCase {
    // Diagnostic strings can contain fixture text or paths. Only report the failed scenario.
    private func check(_ scenario: String, _ passed: Bool, _: String) {
        XCTAssertTrue(passed, scenario)
    }

    func testPipelineAndTimeouts() async { await PipelineContracts.run(report: check) }
    func testTargetAndRecovery() async { await DeliveryContracts.rescue(check) }
    func testPasswordFields() async { DeliveryContracts.secureFocusGuard(check) }
    func testSnippetsAndSelection() async { await DeliveryContracts.snippetsPipeline(check) }
    func testFocusAndFailures() async { await FailureContracts.run(report: check) }
    func testLongDictationAndPrivacy() async { await PostprocessContracts.run(report: check) }
    func testStreamingRecovery() async { await StreamingContracts.run(report: check) }
    func testSpeechGate() async { await GateContracts.run(report: check) }
    func testTriggerSequences() async { TriggerContracts.run(report: check) }
    func testDeviceOnlyAndSync() async { await DeviceSyncContracts.run(report: check) }
    func testMeetingJournalAndConsent() async { await MeetingsContracts.run(report: check) }
    func testInterruptedRecordings() async { await RecoveryContracts.run(report: check) }
    func testResourcePressure() async { await ResourcePressureContracts.run(report: check) }
    func testClipPermissions() async { await ClipAccessContracts.run(report: check) }
    func testCLI() async { await CLIContracts.run(report: check) }
    func testRedaction() async { RedactionContracts.run(report: check) }
    func testPasteTarget() async { await TargetContracts.run(report: check) }
    func testSpeculationAndSilentMicrophone() async { await SpeculationContracts.run(report: check) }
    func testNetworkConsent() async { await NetworkConsentContracts.run(report: check) }
    func testContextPrivacy() async { ContextPrivacyContracts.run(report: check) }

    func testOnlyLearnLocalCorrections() async {
        let old = "Ich nutze Superbase heute"
        XCTAssertEqual(AutoLearnWatcher.learnablePairs(pasted: old, current: "Ich nutze Supabase heute")?.first?.fixed, "Supabase")
        for changed in [old, old + " und morgen", "Ich nutze heute", "Morgen schreiben wir etwas ganz anderes"] {
            XCTAssertNil(AutoLearnWatcher.learnablePairs(pasted: old, current: changed))
        }
    }
}

final class FakeMeetingCapture: MeetingCapture {
    var systemUnavailableReason: String?
    var restarted: [CaptureRouteEvent.Track] = []
    func restartStalledTrack(_ track: CaptureRouteEvent.Track) { restarted.append(track) }
    var started = 0, stopped = 0
    let mic: any TrackSink, system: any TrackSink
    init(mic: any TrackSink, system: any TrackSink) { self.mic = mic; self.system = system }
    func start(session: MeetingSessionState) throws {
        guard session.isRecording else { throw MeetingSessionState.StartError.consentMissing }
        started += 1
    }
    /// läuft mitten im Abschalten, wie ein letzter Callback des Geräts
    var onStop: () -> Void = {}
    func stop() { stopped += 1; onStop() }
    var markers: [TimelineMarker] { [] }
    var onRouteEvent: (@Sendable (CaptureRouteEvent) -> Void)?
}
