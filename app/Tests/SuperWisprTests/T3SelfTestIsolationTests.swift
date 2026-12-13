import Foundation
import XCTest
@testable import SuperWispr

final class T3SelfTestIsolationTests: XCTestCase {
    @MainActor
    func testSyntheticDiscoveryAndPrivateReports() async throws {
        var checks = 0
        await T3DiscoveryContracts.run { name, passed, detail in
            if name.hasPrefix("T3-Chats:") { checks += 1 }
            // Keine Inhalte in der Fehlermeldung des Tests selbst.
            if !detail.isEmpty || name.contains("T3_SENTINEL") { XCTFail("Inhalt in der Testausgabe") }
            XCTAssertTrue(passed)
        }
        XCTAssertGreaterThanOrEqual(checks, 7)
    }
}
