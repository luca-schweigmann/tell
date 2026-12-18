import SwiftUI
import XCTest
@testable import SuperWispr

@MainActor
final class RecoveryRenderTests: XCTestCase {
    /// Ein verspätetes T3-Ergebnis (show, onStatus, hideAfter) darf weder eine laufende Aufnahme überschreiben
    /// noch nach dem Start einer neueren Sitzung das HUD steuern.
    func testStaleT3SessionCannotDriveHUD() {
        XCTAssertTrue(AppController.isCurrentSession(id: 7, recordingActive: false, sessionCounter: 7))
        XCTAssertFalse(AppController.isCurrentSession(id: 7, recordingActive: true, sessionCounter: 7))
        XCTAssertFalse(AppController.isCurrentSession(id: 7, recordingActive: false, sessionCounter: 8))
        XCTAssertFalse(AppController.isCurrentSession(id: 7, recordingActive: true, sessionCounter: 8))
        XCTAssertTrue(AppController.isCurrentSession(id: 0, recordingActive: false, sessionCounter: 8))
        XCTAssertFalse(AppController.isCurrentSession(id: 0, recordingActive: true, sessionCounter: 8))
    }

    func testPillsFitPanel() async throws {
        let cases: [HUDPhase] = [.rescued(.secureField, privateUntil: "23:59:58"), .rescued(.appSwitched), .rescued(.clipboardChanged),
                                 .rescued(.notDelivered), .rescued(.sendUnconfirmed),
                                 .rescued(.privateCopyRequired, privateUntil: "23:59:58"),
                                 .rescued(.sendUnconfirmed, privateUntil: "23:59:58")]
        for dark in [false, true] {
            let pills = cases.map { HUDPill(phase: $0, levels: [], vibrancy: false) }
            for pill in pills {
                let size = try XCTUnwrap(ImageRenderer(content: pill.fixedSize()).nsImage?.size)
                XCTAssertGreaterThan(size.width, 100)
                XCTAssertLessThanOrEqual(size.width, HUDController.panelSize.width - 2 * HUDController.inset)
            }
            guard let out = ProcessInfo.processInfo.environment["TELL_OUTPUT"] else { continue }
            let sheet = VStack(spacing: 20) {
                ForEach(pills.indices, id: \.self) { i in pills[i] }
            }.frame(width: 540).padding(.vertical, 30)
                .background(dark ? Color.black : Color.white)
                .environment(\.colorScheme, dark ? .dark : .light)
            let renderer = ImageRenderer(content: sheet)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.nsImage?.tiffRepresentation)
            let data = try XCTUnwrap(NSBitmapImageRep(data: image)?.representation(using: .png, properties: [:]))
            let dir = URL(fileURLWithPath: out)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: dir.appendingPathComponent(dark ? "dark.png" : "light.png"))
        }
    }
}
