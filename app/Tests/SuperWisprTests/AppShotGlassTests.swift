import AppKit
import SwiftUI
import XCTest
@testable import SuperWispr

@MainActor
final class AppShotGlassTests: XCTestCase {
    func testStripAndLegendFitAtBothEdgesIncludingOffsetDisplays() throws {
        for width: CGFloat in [480, 640, 800, 960, 1024, 1440] {
            let screen = CGRect(x: -width, y: 58, width: width, height: 420)
            for count in [1, 2, 6, 10, AppShotSession.maxFrames] {
                let items = (1...count).map {
                    AppShotStripView.Item(id: $0, number: $0, image: nil, current: $0 == count, marks: 0)
                }
                let view = AppShotStripView(items: items, canReopen: true, maxWidth: screen.width - 32,
                                            open: { _ in }, discard: { _ in })
                let size = NSHostingView(rootView: view).fittingSize
                XCTAssertGreaterThan(size.width, 0)
                XCTAssertGreaterThanOrEqual(view.tileWidth, 52)
                XCTAssertLessThanOrEqual(size.width, width - 32)
                if width >= 640 && count <= 10 {
                    XCTAssertGreaterThanOrEqual(size.width, CGFloat(count) * (view.tileWidth + 8) + 8)
                } else if count == AppShotSession.maxFrames {
                    XCTAssertLessThan(size.width, CGFloat(count) * view.tileWidth)
                }
                for top in [true, false] {
                    for x in [screen.minX + 14, screen.midX - 100, screen.maxX - 214] {
                        let pill = CGRect(x: x, y: top ? screen.maxY - 50 : screen.minY + 14, width: 200, height: 36)
                        for legend in [true, false] {
                            let strip = AppShotStrip.frame(size: size, beside: pill, in: screen, legend: legend)
                            XCTAssertTrue(screen.insetBy(dx: 8, dy: 8).contains(strip))
                            let gap = top ? pill.minY - strip.maxY : strip.minY - pill.maxY
                            XCTAssertEqual(gap, 8 + (legend ? AppShotLegend.height + AppShotLegend.gap : 0))
                        }
                    }
                }
            }
        }
    }

    func testToolChangesAndDiscardKeepTheMarkWhileCaptureFailuresWarn() {
        for hint in ["Verpixeln", "Stift", "Ohne Bild", "Bild 3 verworfen", "Bild 10 verworfen"] {
            XCTAssertFalse(PillContent.shotWarning(hint, permissionMissing: false), hint)
        }
        for hint in ["Foto hat nicht geklappt, ⌘ für ein neues", "Passwortfeld, kein Bild",
                     "Ausgeschlossene App, kein Bild", "Ohne Bild, Freigabe fehlt"] {
            XCTAssertTrue(PillContent.shotWarning(hint, permissionMissing: false), hint)
        }
        XCTAssertFalse(PillContent.shotWarning(nil, permissionMissing: false))
        XCTAssertTrue(PillContent.shotWarning(nil, permissionMissing: true))
    }

    func testHintFitsWithModeAndPhotoAndLegendAppearsOnlyThreeTimes() throws {
        let suite = "dev.tell.shot-test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        XCTAssertEqual((0..<4).map { _ in settings.consumeAppShotHint() }, [true, true, true, false])
        XCTAssertFalse(Settings(defaults: defaults).consumeAppShotHint())
        let limit = HUDController.panelSize.width - 2 * HUDController.inset
        let legend = NSHostingView(rootView: AppShotLegend()).fittingSize
        XCTAssertLessThanOrEqual(legend.width, limit)
        XCTAssertLessThanOrEqual(legend.height + AppShotLegend.gap, HUDController.inset)
        XCTAssertEqual(AppShotLegend.text, "⌘ bedienen / nächstes Bild, ⇧ Pfeil, ⌃ Rahmen, B Verpixeln, ⌫ zurück")
        for mode in ["draw:Bild 10", "free:Frei bedienen, 10 Bilder", "draw:WWWWWWWWWWWWWWWWWWWWWW, Bild 10"] {
            for hint in ["Bild 3 verworfen", "Passwortfeld, kein Bild", "Ausgeschlossene App, kein Bild",
                         "Verpixeln", "Stift", "Ohne Bild", "Foto hat nicht geklappt, ⌘ für ein neues"] {
                let view = HUDPill(phase: .recordingT3(target: mode, withScreenshot: true, screenPermMissing: false),
                                   levels: [], t3Hint: hint, appShotLegend: true)
                let size = NSHostingView(rootView: view).fittingSize
                XCTAssertLessThanOrEqual(size.width, limit, mode + " · " + hint)
            }
        }
    }
}
