import Foundation
import XCTest
@testable import SuperWispr

/// Bedient die echten Ansichten mit Klicks in einem nie gezeigten Fenster (`--click-probe`, eigener Prozess).
/// Die Sandbox sperrt die Zwischenablage: Der Lauf kann weder die echte Kopie lesen noch überschreiben.
@MainActor
final class ClickPathTests: XCTestCase {
    func testClicksNeverHideOrOverlapText() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tell-click-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let out = ProcessInfo.processInfo.environment["TELL_CLICK_OUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent("bilder", isDirectory: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", #"(version 1)(allow default)(deny mach-lookup (global-name "com.apple.pasteboard.1"))"#,
                             CLIContracts.testExecutable, "--click-probe", out.path]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "SUPERWISPR_HOME": home.path, "CFFIXED_USER_HOME": home.path, "TELL_DEFAULTS_SUITE": "test.click.\(UUID().uuidString)",
        ]) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = expectation(description: "Klickwege")
        process.terminationHandler = { _ in done.fulfill() }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        wait(for: [done], timeout: 180)
        let checks = try JSONDecoder().decode([ClickProbe.Check].self, from: Data(contentsOf: out.appendingPathComponent("probe.json")))
        XCTAssertGreaterThan(checks.count, 8)
        for c in checks { XCTAssertTrue(c.ok, "\(c.name): \(c.detail)") }
    }

    func testHistoryShowsSentenceStartButKeepsCommands() {
        func shown(_ text: String, app: String = "com.apple.mail", mode: String = "default", corrected: String? = nil) -> String {
            HistoryItem(id: 1, ts: 0, app: app, mode: mode, raw: text, text: text, corrected: corrected).displayText
        }
        XCTAssertEqual(shown(" genau, also los"), "Genau, also los")
        XCTAssertEqual(shown("über uns"), "Über uns")
        XCTAssertEqual(shown(" iPhone laden"), "iPhone laden")
        XCTAssertEqual(shown("name@example.com"), "name@example.com")
        XCTAssertEqual(shown(" git status", mode: "code"), "git status")
        XCTAssertEqual(shown("git status", app: "com.mitchellh.ghostty"), "git status")
        XCTAssertEqual(shown(" alt", corrected: "so gewollt"), "so gewollt")
        XCTAssertEqual(shown("  "), "")
    }
}
