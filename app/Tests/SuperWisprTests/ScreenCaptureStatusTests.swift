import XCTest
@testable import SuperWispr

final class ScreenCaptureStatusTests: XCTestCase {
    func testHotkeyNeverRequestsInputMonitoring() {
        for (ax, listen, expected) in [(false, false, TriggerMonitor.TapMode.off), (false, true, .listenOnly),
                                       (true, false, .active), (true, true, .active)] {
            XCTAssertEqual(TriggerMonitor.desiredTapMode(accessibility: ax, listenEventAccess: listen), expected)
            var starts: [Bool] = []
            var stops = 0
            func tick(_ current: TriggerMonitor.TapMode) {
                TriggerMonitor.reconcileTap(current: current, accessibility: ax, listenEventAccess: listen,
                                            start: { starts.append($0); return false }, stop: { stops += 1 })
            }
            tick(.off)
            tick(expected)
            XCTAssertEqual(starts, ax ? (listen ? [true, false] : [true]) : (listen ? [false] : []))
            XCTAssertEqual(stops, 0)
            if expected == .off {
                tick(.listenOnly)
                XCTAssertEqual(stops, 1)
                XCTAssertTrue(starts.isEmpty)
            }
        }
    }

    func testEveryPermissionStateNamesTheNextStep() {
        func status(_ granted: Bool, launch: Bool = false, requested: Bool = false) -> ScreenCaptureStatus {
            .init(granted: granted, grantedAtLaunch: launch, requested: requested)
        }
        XCTAssertEqual(status(false), .missing)
        XCTAssertEqual(status(false, requested: true), .requested)
        XCTAssertEqual(status(true, requested: true), .needsRelaunch)
        XCTAssertEqual(status(true, launch: true), .allowed)
    }

    /// Nur ein früher gültiger Eintrag unter anderer Signatur wird beim Start repariert.
    func testOnlyAGrantFromAnotherSignatureIsRepaired() {
        XCTAssertTrue(AppPermission.needsRepair(granted: false, grantedUnder: "Development", signature: "Developer ID"))
        XCTAssertFalse(AppPermission.needsRepair(granted: true, grantedUnder: "Development", signature: "Developer ID"), "gültig bleibt")
        XCTAssertFalse(AppPermission.needsRepair(granted: false, grantedUnder: "Developer ID", signature: "Developer ID"), "abgelehnt oder schon gefragt")
        XCTAssertFalse(AppPermission.needsRepair(granted: false, grantedUnder: nil, signature: "Developer ID"), "nie erlaubt")
        XCTAssertFalse(AppPermission.needsRepair(granted: false, grantedUnder: "Development", signature: nil))
    }

    /// Ohne Bundle-ID setzte `tccutil` die Freigaben aller Apps zurück.
    func testResetNeverTouchesOtherApps() {
        XCTAssertEqual(AppPermission.screen.resetArguments(bundleID: "test.app"), ["reset", "ScreenCapture", "test.app"])
        XCTAssertEqual(AppPermission.accessibility.resetArguments(bundleID: "test.app"), ["reset", "Accessibility", "test.app"])
        XCTAssertNil(AppPermission.screen.resetArguments(bundleID: nil))
        XCTAssertNil(AppPermission.screen.resetArguments(bundleID: ""))
    }

    func testKeyNamesCarryNoInternalCode() throws {
        let character = try XCTUnwrap(Trigger.layoutCharacter(10))
        XCTAssertEqual(Trigger.key(keyCode: 10, modifiers: CGEventFlags.maskCommand.rawValue).title, "⌘" + character.uppercased())
    }

    func testArrowKeysMoveTheAnchorAndStopAtTheEdge() {
        XCTAssertEqual(HUDAnchor.topCenter.moved(.left), .topLeft)
        XCTAssertEqual(HUDAnchor.topLeft.moved(.left), .topLeft)
        XCTAssertEqual(HUDAnchor.topRight.moved(.down), .bottomRight)
        XCTAssertEqual(HUDAnchor.bottomCenter.moved(.up), .topCenter)
        XCTAssertEqual(HUDAnchor.bottomRight.moved(.right), .bottomRight)
    }
}
