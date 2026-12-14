import Foundation
import Sparkle
import XCTest
@testable import SuperWispr

final class UpdateCheckTests: XCTestCase {
    let old = UpdateCheck.Version(build: 43, name: "5.5.6")
    let new = UpdateCheck.Version(build: 46, name: "5.8.0")

    func testFreshCheckReplacesOnlyAnIdleDownload() {
        let waiting = UpdateCheck.Pending(version: old, stage: .downloaded)
        let installing = UpdateCheck.Pending(version: old, stage: .installing)
        let onQuit = UpdateCheck.Pending(version: old, stage: .onQuit)
        XCTAssertEqual(UpdateCheck.decide(pending: onQuit, latest: new, sessionActive: false, capturing: false), .keepPending)
        XCTAssertTrue(onQuit.status.contains("beim Beenden"))
        XCTAssertNotEqual(onQuit.status, installing.status)
        XCTAssertEqual(UpdateCheck.decide(pending: waiting, latest: new, sessionActive: false, capturing: false), .fresh)
        XCTAssertEqual(UpdateCheck.decide(pending: waiting, latest: new, sessionActive: true, capturing: false), .keepPending)
        XCTAssertEqual(UpdateCheck.decide(pending: installing, latest: new, sessionActive: false, capturing: false), .keepPending)
        XCTAssertEqual(UpdateCheck.decide(pending: waiting, latest: nil, sessionActive: false, capturing: false), .keepPending)
        XCTAssertEqual(UpdateCheck.decide(pending: waiting, latest: old, sessionActive: false, capturing: false), .showPending)
        XCTAssertEqual(UpdateCheck.decide(pending: waiting, latest: new, sessionActive: false, capturing: true), .waitForCapture)
        XCTAssertEqual(UpdateCheck.decide(pending: nil, latest: nil, sessionActive: false, capturing: true), .waitForCapture)
    }

    func testOpenDialogWaitsForCaptureAndSave() {
        let gate = UpdateCheck.Installation()
        var calls = 0
        XCTAssertFalse(gate.blockTermination(busy: true))
        XCTAssertTrue(gate.postpone(ifBusy: true) { calls += 1 })
        XCTAssertTrue(gate.postpone(ifBusy: true) { XCTFail("zweiter Aufruf") })
        XCTAssertFalse(gate.blockTermination(busy: true), "aufgeschobenes Update hält „Beenden“ und Abmelden nicht auf")
        gate.continueIfIdle(busy: true)
        XCTAssertEqual(calls, 0)
        gate.continueIfIdle(busy: false)
        gate.continueIfIdle(busy: false)
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(gate.blockTermination(busy: false))
        XCTAssertTrue(gate.blockTermination(busy: true)) // zweites Diktat vor dem Beenden
        gate.cancel()
        XCTAssertFalse(gate.blockTermination(busy: true))
    }

    func testAbortDiscardsDeferredInstallation() {
        let gate = UpdateCheck.Installation()
        XCTAssertFalse(gate.postpone(ifBusy: false) { XCTFail() })
        XCTAssertTrue(gate.postpone(ifBusy: true) { XCTFail() })
        gate.cancel()
        gate.continueIfIdle(busy: false)
        XCTAssertFalse(gate.deferred)
        gate.willInstall() // Sparkle kann den Aufschub überspringen
        XCTAssertTrue(gate.blockTermination(busy: true))
    }

    func testRetainedUpdaterPreventsSecondInstance() {
        var updater: NSObject? = NSObject()
        var other = updater
        XCTAssertFalse(UpdateCheck.releaseIfIdle(&updater))
        XCTAssertTrue(updater === other)
        other = nil
        XCTAssertTrue(UpdateCheck.releaseIfIdle(&updater))
        XCTAssertNil(updater)
    }

    func testNewestPermittedBuildInUnsortedFeed() {
        let signature = Data(repeating: 1, count: 64).base64EncodedString()
        func item(_ build: Int, _ extra: String = "") -> String {
            """
            <item><sparkle:version>\(build)</sparkle:version><sparkle:shortVersionString>5.\(build).0</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>\(extra)
            <enclosure url="https://usetell.app/download/Test.dmg" sparkle:edSignature="\(signature)"/></item>
            """
        }
        let feed = """
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
        \(item(49, "<sparkle:channel>beta</sparkle:channel>"))
        \(item(50, "<sparkle:minimumUpdateVersion>41</sparkle:minimumUpdateVersion>"))
        \(item(46, "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>"))
        \(item(47, "<sparkle:maximumSystemVersion>14.2</sparkle:maximumSystemVersion>"))
        \(item(43))</channel></rss>
        """
        func selected(_ text: String, _ major: Int = 15, _ arm64: Bool = true) -> Int? {
            UpdateCheck.newest(in: Data(text.utf8), system: .init(majorVersion: major, minorVersion: 0, patchVersion: 0),
                               currentBuild: 39, arm64: arm64)?.build
        }
        XCTAssertEqual(selected(feed), 46)
        XCTAssertEqual(selected(feed, 15, false), 43)
        XCTAssertNil(selected(feed, 13))
        XCTAssertNil(selected(feed.replacingOccurrences(of: signature, with: "")))
        XCTAssertNil(selected("offline"))
    }

    func testRegisteredDefaultRespectsExplicitOff() {
        let suite = "test.tell.update." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let info = ["SUAllowsAutomaticUpdates": true]
        UpdateCheck.registerDefaults(in: defaults, info: info)
        XCTAssertTrue(defaults.bool(forKey: "SUAutomaticallyUpdate"))
        XCTAssertNil(defaults.persistentDomain(forName: suite)?["SUAutomaticallyUpdate"])
        defaults.set(false, forKey: "SUAutomaticallyUpdate")
        defaults.set(false, forKey: "SUEnableAutomaticChecks")
        UpdateCheck.registerDefaults(in: defaults, info: info)
        XCTAssertFalse(defaults.bool(forKey: "SUAutomaticallyUpdate"))
        XCTAssertFalse(defaults.bool(forKey: "SUEnableAutomaticChecks"))
    }

    /// 5.9.0 installiert, 5.8.0 im Feed: Der Dialog nennt nur die installierte Version.
    func testUpToDateNamesOnlyTheInstalledVersion() {
        func error(_ reason: SPUNoUpdateFoundReason) -> NSError {
            NSError(domain: SUSparkleErrorDomain, code: 1001, userInfo: [
                NSLocalizedDescriptionKey: "Sparkle", NSLocalizedRecoverySuggestionErrorKey: "Tell 5.8.0",
                SPUNoUpdateFoundReasonKey: NSNumber(value: reason.rawValue)])
        }
        for reason in [SPUNoUpdateFoundReason.onLatestVersion, .onNewerThanLatestVersion] {
            let shown = UpdateDriver.upToDate(error(reason), version: "5.9.0")
            XCTAssertEqual(shown.localizedDescription, "Tell ist aktuell")
            XCTAssertEqual(shown.localizedRecoverySuggestion, "Version 5.9.0")
        }
        XCTAssertEqual(UpdateDriver.upToDate(error(.systemIsTooOld), version: "5.9.0").localizedRecoverySuggestion, "Tell 5.8.0")
    }
}
