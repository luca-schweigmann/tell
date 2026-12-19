import AppKit
import XCTest
@testable import SuperWispr

/// Die vier Bereichssymbole der nativen Sidebar (macOS 26+) müssen sich wie das Zahnrad „Einstellungen“ vom
/// Hintergrund abheben: im Dunkelmodus helle Striche, im Hellmodus dunkle. Zeichnet das echte Hauptfenster in einem
/// eigenen Prozess offscreen (`--render-settings`, je Bereich ausgewählt, hell und dunkel) und misst die Pixel der
/// Symbolspalte. Vorher zeichnete die Sidebar-Liste die Symbole schwarz, im Dunkelmodus fast unsichtbar auf Anthrazit.
@MainActor
final class SidebarIconContrastTests: XCTestCase {
    /// Mindestabstand der Symbolstriche zur Zeilenfarbe (relative Luminanz 0…1); das Zahnrad liegt bei ~0.55
    private static let minContrast = 0.35

    func testSidebarSymbolsStandOutInDarkAndLight() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("native Sidebar erst ab macOS 26") }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tell-sidebar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let process = Process()
        let program = OneTimeProgram()
        try program.create()
        defer { program.remove() }
        process.executableURL = program.url
        process.arguments = ["--render-settings", home.appendingPathComponent("s.png").path]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "SUPERWISPR_HOME": home.path, "CFFIXED_USER_HOME": home.path, "TELL_DEFAULTS_SUITE": "test.sidebar.\(UUID().uuidString)",
        ]) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = expectation(description: "Offscreen-Abzug")
        process.terminationHandler = { _ in done.fulfill() }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        wait(for: [done], timeout: 180)
        XCTAssertEqual(process.terminationStatus, 0)

        for selected in MainSection.primary {
            for dark in [true, false] {
                let url = home.appendingPathComponent("s-\(selected.rawValue)-\(dark ? "dark" : "light").png")
                let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)), url.lastPathComponent)
                XCTAssertEqual(rep.pixelsWide, Int(MainWindowController.size.width * 2))
                let label = "\(dark ? "dunkel" : "hell"), Auswahl \(selected.title)"
                // Zeilen bei 2×: 56-px-Raster ab y = 60, Symbolspalte x 30…76; Einstellungen unten angeheftet
                let gear = Self.contrast(rep, rowTop: rep.pixelsHigh - 76, dark: dark)
                XCTAssertGreaterThan(gear, Self.minContrast, "Zahnrad als Referenz unsichtbar (\(label))")
                for (i, section) in MainSection.primary.enumerated() {
                    let c = Self.contrast(rep, rowTop: 60 + 56 * i, dark: dark)
                    XCTAssertGreaterThan(c, Self.minContrast, "Symbol „\(section.title)“ verschwindet (\(label)): Kontrast \(c)")
                }
            }
        }
        for (selectedIndex, selected) in SettingsTab.allCases.enumerated() {
            for dark in [true, false] {
                let url = home.appendingPathComponent("s-settings-\(selected.rawValue)-\(dark ? "dark" : "light").png")
                let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)), url.lastPathComponent)
                XCTAssertEqual(rep.pixelsWide, 1560)
                XCTAssertEqual(rep.pixelsHigh, 1160)
                // Das native Zeilenraster hängt vom verlinkten SDK ab. Rechts vom Text
                // zeigt die Auswahl ihre volle Höhe, auf dem Test-Mac 56 bzw. 64 Pixel.
                let background = Self.luminance(rep, x: 290, y: 510)
                let highlight = (96..<440).filter { abs(Self.luminance(rep, x: 290, y: $0) - background) > 0.04 }
                XCTAssertTrue((52...68).contains(highlight.count), url.lastPathComponent)
                XCTAssertEqual(highlight.first, 104 + selectedIndex * highlight.count, url.lastPathComponent)
                for (index, tab) in SettingsTab.allCases.enumerated() {
                    let value = Self.contrast(rep, rowTop: 104 + highlight.count * index, dark: dark)
                    XCTAssertGreaterThan(value, Self.minContrast, "\(url.lastPathComponent): Symbol „\(tab.title)“ hat Kontrast \(value)")
                }
            }
        }
    }

    /// Wie weit sich die Symbolstriche in Gegenrichtung zum Hintergrund abheben: im Dunkelmodus heller, im
    /// Hellmodus dunkler. Ein schwarzes Symbol auf Anthrazit ergibt im Dunkelmodus 0.
    private static func contrast(_ rep: NSBitmapImageRep, rowTop: Int, dark: Bool) -> Double {
        let bg = luminance(rep, x: 200, y: rowTop + 5)
        var extreme = bg
        for y in rowTop..<min(rowTop + 50, rep.pixelsHigh) {
            for x in 30..<76 {
                let l = luminance(rep, x: x, y: y)
                extreme = dark ? max(extreme, l) : min(extreme, l)
            }
        }
        return abs(extreme - bg)
    }

    private static func luminance(_ rep: NSBitmapImageRep, x: Int, y: Int) -> Double {
        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return 0 }
        return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
    }
}
