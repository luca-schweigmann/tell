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

    func testFiveWaitingDictationsStayInMenuWithoutTakingOverHUD() throws {
        let buffer = RescueBuffer()
        for index in 1...5 {
            buffer.keep("Satz \(index)", isPrivate: false, reason: .appSwitched)
        }
        let entries = buffer.menuEntries()
        XCTAssertEqual(entries.count, 5)
        XCTAssertEqual(entries.compactMap { buffer.item(id: $0.id)?.text }, ["Satz 5", "Satz 4", "Satz 3", "Satz 2", "Satz 1"])

        let model = HUDModel()
        let current = AppController.isCurrentSession(id: 5, recordingActive: false, sessionCounter: 6)
        let delayed = AppController.rescuePhase(.appSwitched, current: current, in: buffer)
        XCTAssertNil(delayed)
        if let delayed { model.phase = delayed }
        XCTAssertEqual(model.phase, .hidden)

        let immediate = try XCTUnwrap(AppController.rescuePhase(.appSwitched, current: true, in: buffer))
        XCTAssertEqual(immediate, .rescued(.appSwitched, id: entries.first?.id))

        guard let path = ProcessInfo.processInfo.environment["TELL_PENDING_HUD_PNG"] else { return }
        let proof = VStack(spacing: 0) {
            Text("Ruhezustand · 5 Diktate im Tell-Menü")
            HUDPill(phase: model.phase, levels: [], vibrancy: false)
                .opacity(model.phase == .hidden ? 0 : 1)
                .frame(width: 500, height: 78)
            Divider().frame(width: 450)
            Text("Aktive Aufnahme · Esc einmal gedrückt").padding(.top, 14)
            HUDPill(phase: .recording(mode: .default, locked: true), levels: HUDRenderer.sampleLevels(),
                    elapsed: 62, vibrancy: false, cancelHint: true, legendEdge: .top)
                .frame(width: 500, height: 110)
            Divider().frame(width: 450)
            Text("Aktuelles Diktat · App gewechselt").padding(.top, 14)
            HUDPill(phase: immediate, levels: [], vibrancy: false)
                .frame(width: 500, height: 90)
        }
        .padding(.top, 20)
        .environment(\.colorScheme, .light)
        .background(Color(white: 0.92))
        .environment(\.pillClock, 0.3)
        let renderer = ImageRenderer(content: proof)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path))
    }

    func testPillsFitPanel() async throws {
        let cases: [HUDPhase] = [.rescued(.secureField, privateUntil: "23:59:58"), .rescued(.appSwitched), .rescued(.clipboardChanged),
                                 .rescued(.fieldUnreadable), .rescued(.saveFailed),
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
