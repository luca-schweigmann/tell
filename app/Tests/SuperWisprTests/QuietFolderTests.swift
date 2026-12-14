import XCTest
@testable import SuperWispr

/// „Geräte-Sync aktivieren“ und „Meeting löschen“ fragten nach dem Ordner „Dokumente“ und hielten Tell bis zur Antwort an.
final class QuietFolderTests: XCTestCase {
    func testWithoutExportNothingLooksIntoDocuments() throws {
        let name = "test.export.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        XCTAssertNil(MeetingExportLocation.known(defaults: suite))
        suite.set("/tmp/Tell Meetings", forKey: MeetingExportLocation.defaultsKey)
        XCTAssertEqual(MeetingExportLocation.known(defaults: suite)?.path, "/tmp/Tell Meetings")
        XCTAssertEqual(MeetingExportLocation.folder(defaults: suite).path, "/tmp/Tell Meetings")
    }
}
