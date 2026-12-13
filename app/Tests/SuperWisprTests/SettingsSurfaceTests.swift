import Foundation
import TellCore
import XCTest
@testable import SuperWispr

/// Liest die offscreen gezeichnete Oberfläche (Bedienungshilfen und sichtbarer Text) aus einem eigenen Prozess.
@MainActor
final class SettingsSurfaceTests: XCTestCase {
    private func surfaces() throws -> [String: [SurfaceProbe.Node]] {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tell-surface-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let out = home.appendingPathComponent("surface.json")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CLIContracts.testExecutable)
        process.arguments = ["--render-settings", out.path]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "SUPERWISPR_HOME": home.path, "CFFIXED_USER_HOME": home.path, "TELL_DEFAULTS_SUITE": "test.surface.\(UUID().uuidString)",
        ]) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = expectation(description: "Offscreen-Abzug")
        process.terminationHandler = { _ in done.fulfill() }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        wait(for: [done], timeout: 120)
        XCTAssertEqual(process.terminationStatus, 0)
        return try JSONDecoder().decode([String: [SurfaceProbe.Node]].self, from: Data(contentsOf: out))
    }

    func testEverySettingIsReachableWithoutInternalTerms() throws {
        let nodes = try surfaces()
        func texts(_ key: String) -> [String] { (nodes[key] ?? []).map(\.text).filter { !$0.isEmpty } }

        XCTAssertEqual(MainSection.allCases.map(\.title), ["Verlauf", "Meetings", "Videos", "Wörter"])
        for title in ["Verlauf", "Meetings", "Videos", "Wörter", "Suchen", "Einstellungen"] {
            // Die Texterkennung verliert mitunter Umlaute („Worter“)
            XCTAssertTrue(texts("sidebar").contains { $0.range(of: title, options: .diacriticInsensitive) != nil }, "Sidebar: \(title)")
        }
        // Feedback steht nur in der Titelleiste
        XCTAssertEqual(texts("settings-toolbar"),
                       SettingsTab.allCases.map { "\($0.title) | Symbol" } + ["\(SettingsToolbar.feedbackLabel) | Symbol"])
        let expected: [String: [String]] = [
            "Allgemein": ["Diktieren", "Senden & Tastenkürzel", "Eingang", "Beim Anmelden starten", "In Menüleiste zeigen", "Bestätigungstöne"],
            "Aufnahme & Pille": ["Position", "App-Shots", "Videos", "Video-Taste", "Meetings"],
            "Sprache": ["Politur", "Seitenkontext nutzen", "Still aus Korrekturen lernen"],
            "Datenschutz & Geräte": ["Diktat-Schutz", "Direkt einfügen", "Zwischenablage wiederherstellen", "Geräte-Sync", "Agent & API", "Berechtigungen"],
        ]
        XCTAssertEqual(Set(expected.keys), Set(SettingsTab.allCases.map(\.title)))
        for tab in SettingsTab.allCases {
            let lines = texts("settings-\(tab.rawValue)")
            for label in expected[tab.title] ?? [] {
                // Die Texterkennung verliert mitunter Umlaute
                XCTAssertTrue(lines.contains { $0.range(of: label, options: .diacriticInsensitive) != nil }, "\(tab.title): \(label) fehlt")
            }
            XCTAssertFalse(lines.contains { $0.contains("T3 Code") || $0.hasPrefix("Aus:") || $0.contains("0 MB extra") }, "\(tab.title): interner Name")
        }
        for term in ["FluidAudio", "TDT", "Neural Engine"] {
            XCTAssertFalse(texts("settings-speech").contains { $0.localizedCaseInsensitiveContains(term) }, term)
        }
        for term in ["Token", "Port", "localhost", "127.0.0.1", "/Users/", "~/", "http", "iCloud"] {
            XCTAssertFalse(texts("settings-privacy").contains { $0.contains(term) }, term)
        }
    }

    func testLocalMeetingProfilesStayLocal() {
        XCTAssertEqual(MeetingPrivacyProfile.publicCases, [.privat, .kunde])
        XCTAssertEqual(MeetingPrivacyProfile.publicCases.map(\.unifiedTitle), ["Standard", "Nur auf diesem Gerät"])
        XCTAssertEqual(MeetingPrivacyProfile.publicCases(including: .point), [.privat, .point])
        XCTAssertTrue(MeetingPrivacyProfile.point.isLocalOnly && MeetingPrivacyProfile.kunde.isLocalOnly)
        XCTAssertFalse(MeetingPrivacyProfile.privat.isLocalOnly || MeetingPrivacyProfile.genai.isLocalOnly)
    }
}
