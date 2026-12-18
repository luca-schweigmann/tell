import SwiftUI
import XCTest
@testable import SuperWispr

final class GlassSurfaceTests: XCTestCase {
    @MainActor
    func testRealCapsuleHoldsItsWidthAcrossTimerAndLock() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Liquid Glass requires macOS 26") }
        func rendered(_ phase: HUDPhase, _ audio: AudioWatchdog.State, _ elapsed: TimeInterval) throws -> CGSize {
            let view = HUDPill(phase: phase, levels: HUDRenderer.sampleLevels(), elapsed: elapsed,
                               vibrancy: false, audio: audio)
            let renderer = ImageRenderer(content: view.environment(\.pillClock, 0.3))
            return try XCTUnwrap(renderer.nsImage).size
        }
        let live = HUDPhase.recording(mode: .default, locked: false)
        let ready = try rendered(live, .waiting, 0)
        XCTAssertEqual(ready, CGSize(width: 36, height: 36))
        XCTAssertEqual(try rendered(.done(ms: 80), .live, 0), ready)
        let width = try rendered(live, .live, 2)
        XCTAssertGreaterThan(width.width, ready.width)
        XCTAssertEqual(try rendered(live, .live, 5), width)
        let locked = try rendered(.recording(mode: .default, locked: true), .live, 1200)
        XCTAssertEqual(locked.width, width.width + DictationGlass.lockWidth + DS.pillSpacing)
        XCTAssertEqual(locked.height, width.height)
        for phase in [HUDPhase.rescued(.appSwitched, id: UUID()), .message("Das Mikrofon fehlt"),
                      .recordingT3(target: "Atelier", withScreenshot: true, screenPermMissing: false)] {
            XCTAssertFalse(HUDPill(phase: phase, levels: []).usesStandardDictation)
            XCTAssertLessThanOrEqual(try rendered(phase, .live, 0).width,
                                     HUDController.panelSize.width - 2 * HUDController.inset)
        }
        for state in [AudioWatchdog.State.silent, .noSignal] {
            XCTAssertFalse(HUDPill(phase: live, levels: [], audio: state).usesStandardDictation)
            XCTAssertGreaterThan(try rendered(live, state, 10).width, width.width)
        }
    }
}
