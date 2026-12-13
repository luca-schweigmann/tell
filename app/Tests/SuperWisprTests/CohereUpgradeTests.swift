import Foundation
import XCTest
@testable import SuperWispr

final class CohereUpgradeTests: XCTestCase {
    private func profile(_ run: (UserDefaults) -> Void) {
        let suite = "test.tell.upgrade." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        run(defaults)
    }

    private func start(_ defaults: UserDefaults, supported: Bool = true, metal: Bool = true,
                       gpu: Bool = false, ane: Bool = false, parakeet: Bool = true) -> CohereUpgrade? {
        CohereUpgrade.begin(defaults, supported: supported, metal4: metal, metalInstalled: gpu,
                            coreMLInstalled: ane, parakeetInstalled: parakeet)
    }

    func testFreshStartUsesForegroundDownloadOnBothSystems() {
        for metal in [true, false] {
            profile { d in
                XCTAssertEqual(start(d, metal: metal, parakeet: false), CohereUpgrade(loadParakeetFirst: false, download: false))
                XCTAssertTrue(CohereUpgrade.usesDefault(d, supported: true))
                XCTAssertNil(d.object(forKey: ASREngine.defaultsKey))
            }
        }
    }

    func testLegacyParakeetOfflineOrCancelledDoesNotLoop() {
        for metal in [true, false] {
            profile { d in
                XCTAssertEqual(start(d, metal: metal), CohereUpgrade(loadParakeetFirst: true, download: true))
                XCTAssertTrue(CohereUpgrade.usesDefault(d, supported: true))
                XCTAssertNil(start(d, metal: metal))
                XCTAssertNil(d.object(forKey: ASREngine.defaultsKey))
                d.set("parakeet", forKey: ASREngine.defaultsKey)
                XCTAssertFalse(CohereUpgrade.usesDefault(d, supported: true))
                XCTAssertNil(start(d, metal: !metal))
            }
        }
    }

    func testExplicitChoiceAlwaysWinsEvenBeforeFirstLaunch() {
        for engine in ASREngine.allCases {
            profile { d in
                d.set(engine.rawValue, forKey: ASREngine.defaultsKey)
                XCTAssertNil(start(d))
                XCTAssertNil(start(d, metal: false, ane: true))
                XCTAssertFalse(CohereUpgrade.usesDefault(d, supported: true))
                XCTAssertEqual(d.string(forKey: ASREngine.defaultsKey), engine.rawValue)
            }
        }
    }

    func testCompatibilityAndUpgradeToMetal() {
        profile { d in
            XCTAssertNil(start(d, supported: false))
            XCTAssertFalse(CohereUpgrade.usesDefault(d, supported: true))
            XCTAssertEqual(start(d, metal: false, gpu: true)?.download, true)
            XCTAssertNil(start(d, metal: false, ane: true))
            XCTAssertEqual(start(d, ane: true)?.download, true)
            XCTAssertNil(start(d, ane: true))
        }
        profile { d in XCTAssertEqual(start(d, gpu: true), CohereUpgrade(loadParakeetFirst: true, download: false)) }
        profile { d in XCTAssertEqual(start(d, metal: false, ane: true)?.download, false) }
    }
}
