import Foundation
import XCTest
@testable import Tell

/// Host-only static source-audit assertions (Oracle 2nd Audit P1.6).
///
/// Kept strictly separate from on-device runtime suites because these checks read Swift source files
/// via `#filePath` on the build Mac. `run-tell-qa-lab.sh` runs this suite on the host/simulator and
/// reports it in its own `hostSourceAudit` section rather than attempting Mac file I/O on an iPhone.
@MainActor
final class TellHostSourceAuditTests: XCTestCase {
    private func iosRoot() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("HEXMobile").path) else {
            throw XCTSkip("Host source files are not present on this runtime filesystem")
        }
        return root
    }

    func testAudioTapBridgeNeverSwallowsSpoolErrorsWithTryOptional() throws {
        let src = try String(
            contentsOf: try iosRoot().appendingPathComponent("HEXMobile/Tell/TellMeetingRecorder.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(src.contains("try? spool.start("))
        XCTAssertFalse(src.contains("try? spool.append("))
        XCTAssertFalse(src.contains("try? spool.flushCurrentChunk("))
        XCTAssertFalse(src.contains("try? spool.finalize("), "P0.3: finalizeSync must propagate errors")
    }

    func testKeyboardFailAndEndQuietlyTransitionBeforeReleaseAndNeverDoubleDispatch() throws {
        let src = try String(
            contentsOf: try iosRoot().appendingPathComponent("HEXKeyboard/KeyboardLocalDictation.swift"),
            encoding: .utf8
        )
        // Build-15 sensitivity counter-proof: reconstructed Build-15 source MUST fail the order check,
        // and current production source MUST pass with 0 violations.
        let build15 = QALabGates.releaseOrderViolations(source: QALabGates.Build15.keyboardLocalDictationExcerpt)
        XCTAssertGreaterThanOrEqual(build15.count, 3, "Build-15 source must be caught releasing before setSession")
        let current = QALabGates.releaseOrderViolations(source: src)
        XCTAssertEqual(current, [], "Current fail()/endQuietly() must transition BEFORE releasing audio")

        // Oracle 2nd Audit P1.2: performAudioReleaseActionOnQueue must run TellAudio.release inline
        // on `audioSessionQueue` without re-enqueueing `.releaseNow` via `audioSessionQueue.async`.
        let fnStart = try XCTUnwrap(src.range(of: "performAudioReleaseActionOnQueue("))
        let fnEnd = try XCTUnwrap(src.range(of: "private static func microphone(", range: fnStart.upperBound..<src.endIndex))
        let body = String(src[fnStart.lowerBound..<fnEnd.lowerBound])
        let releaseCase = try XCTUnwrap(body.range(of: "case .releaseNow("))
        let releaseBody = String(body[releaseCase.lowerBound...])
        XCTAssertFalse(
            releaseBody.contains("audioSessionQueue.async"),
            "P1.2: .releaseNow must execute synchronously inside the current audioSessionQueue block"
        )
    }

    func testRouteBSettingsUIAndHomeHaveSingleToggleAndNoV2Card() throws {
        let root = try iosRoot()
        let settingsSrc = try String(
            contentsOf: root.appendingPathComponent("HEXMobile/Settings/DictationSettingsPage.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(settingsSrc.contains("Präzise · Denglisch"))
        XCTAssertFalse(settingsSrc.contains("SpeechModelChoiceRow("))
        let homeSrc = try String(
            contentsOf: root.appendingPathComponent("HEXMobile/Tell/TellVerlaufView.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(homeSrc.contains("SpeechModelHomeCard("))
    }

    func testDeviceSyncViewOffersConfirmedRelayDeleteWithExplicitScope() throws {
        let src = try String(
            contentsOf: try iosRoot().appendingPathComponent("HEXMobile/Tell/TellDeviceSyncView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(src.contains("Text(\"Vom Relay löschen\")"))
        XCTAssertTrue(src.contains("accessibilityIdentifier(\"sync-relay-delete\")"))
        XCTAssertTrue(src.contains("auf diesem iPhone"), "P2.1: scope must state this iPhone explicitly")
        let alert = try XCTUnwrap(src.range(of: ".alert(\"Vom Tell Relay löschen?\""))
        let call = try XCTUnwrap(src.range(of: "await sync.deleteFromRelay()"))
        XCTAssertLessThan(alert.lowerBound, call.lowerBound)
        XCTAssertEqual(src.components(separatedBy: "sync.deleteFromRelay(").count - 1, 1)
    }

    func testSummaryAndCalendarStayLocalAndCalendarAccessNeedsATap() throws {
        let tell = try iosRoot().appendingPathComponent("HEXMobile/Tell")
        let summary = try String(contentsOf: tell.appendingPathComponent("TellMeetingSummary.swift"), encoding: .utf8)
        let calendar = try String(contentsOf: tell.appendingPathComponent("TellCalendarMonitor.swift"), encoding: .utf8)
        for forbidden in ["URLSession", "import Network", "PrivateCloudCompute", "CloudPermit("] {
            XCTAssertFalse(summary.contains(forbidden), forbidden)
            XCTAssertFalse(calendar.contains(forbidden), forbidden)
        }
        XCTAssertFalse(calendar.contains("startMeeting"), "§ 201 StGB: the calendar never starts a recording")

        let view = try String(contentsOf: tell.appendingPathComponent("TellMeetingsView.swift"), encoding: .utf8)
        XCTAssertEqual(view.components(separatedBy: "requestAccess()").count - 1, 1)
        XCTAssertTrue(view.contains("calendarButton(\"Verbinden\") {\n                    Task { await calendar.requestAccess() }"))
    }

    /// App Review 4.4.1: a keyboard must not launch other apps, also not through the responder chain.
    func testKeyboardNeverOpensAnotherApp() throws {
        let root = try iosRoot()
        for folder in ["HEXKeyboard", "HEXShared"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let source = try String(contentsOf: file, encoding: .utf8)
                for banned in ["openURL", "sharedApplication", "UIApplication.self", "extensionContext?.open", "LSApplicationWorkspace"] {
                    XCTAssertFalse(source.contains(banned), "\(file.lastPathComponent): \(banned)")
                }
            }
        }
    }

    /// A tap block written in a `@MainActor` method traps on CoreAudio's thread (TestFlight builds
    /// 15 and 17): the microphone's tap is installed in one place, outside every actor.
    func testTapsAreInstalledOnlyFromANonisolatedFunction() throws {
        let root = try iosRoot()
        var sites = 0
        for folder in ["HEXMobile", "HEXKeyboard", "HEXShared", "HEXWidgets", "HEXActivity"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let source = try String(contentsOf: file, encoding: .utf8)
                for call in source.ranges(of: ".installTap(") {
                    sites += 1
                    let function = try XCTUnwrap(source[..<call.lowerBound].split(separator: "\n").last { $0.contains("func ") })
                    XCTAssertTrue(function.contains("nonisolated static func"), "\(file.lastPathComponent): \(function)")
                }
            }
        }
        XCTAssertEqual(sites, 1)
    }

    /// The variant with a block may call it on another thread, where one written on the main actor traps.
    func testMicrophonePermissionIsOnlyAskedForWithAwait() throws {
        let root = try iosRoot()
        var sites = 0
        for folder in ["HEXMobile", "HEXKeyboard", "HEXShared", "HEXWidgets", "HEXActivity"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let source = try String(contentsOf: file, encoding: .utf8)
                let asked = source.ranges(of: "requestRecordPermission").count
                XCTAssertEqual(asked, source.ranges(of: "await AVAudioApplication.requestRecordPermission()").count, file.lastPathComponent)
                sites += asked
            }
        }
        XCTAssertEqual(sites, 2)
    }

    /// The keyboard's microphone page opens the microphone once when WebKit picked the right one.
    func testTheCapturePageKeepsAFirstStreamFromTheWantedMicrophone() throws {
        let source = try String(
            contentsOf: try iosRoot().appendingPathComponent("HEXKeyboard/KeyboardWebCapture.swift"),
            encoding: .utf8
        )
        let kept = try XCTUnwrap(source.range(of: "id = first.getSettings().deviceId"))
        let second = try XCTUnwrap(source.range(of: "deviceId: { exact: id } } });"))
        XCTAssertLessThan(kept.lowerBound, second.lowerBound)
    }
}
