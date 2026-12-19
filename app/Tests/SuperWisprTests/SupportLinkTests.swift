import Foundation
import XCTest
@testable import SuperWispr

/// Welle R1 (macOS): „Tell unterstützen“ öffnet nur auf Klick eine feste HTTPS-Seite, kein Hintergrund-Netz.
final class SupportLinkTests: XCTestCase {
    func testSupportURLIsFixedHTTPSPageOnUsetell() throws {
        let url = AboutTell.supportURL
        XCTAssertEqual(url.absoluteString, "https://usetell.app/support#unterstuetzen")
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host(), "usetell.app")
        XCTAssertEqual(url.path(), "/support")
        XCTAssertEqual(url.fragment(), "unterstuetzen")
        XCTAssertNil(url.query(), "Keine Tracking-Parameter am Unterstützen-Link")
    }
}
