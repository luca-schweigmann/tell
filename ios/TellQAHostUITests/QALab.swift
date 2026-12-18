import XCTest

/// Shared launch rules for the QA Lab UI tests.
///
/// - Simulator: Tell starts with its in-memory `--snap-state` fixtures (no onboarding, demo data that is
///   never persisted).
/// - iPhone: Tell starts as installed, with the user's real data; scenarios only read or cancel and never
///   confirm a destructive action.
enum QALab {
    static let tellBundleID = "app.usetell.Tell"
    static let hostBundleID = "app.usetell.TellQAHost"

    static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    /// `run-tell-qa-lab.sh` installs Tell before the run and sets `TELL_QA_TELL_INSTALLED=1`
    /// (`TEST_RUNNER_TELL_QA_TELL_INSTALLED`). Launching a missing app would fail opaquely.
    static func requireTellInstalled() throws {
        guard ProcessInfo.processInfo.environment["TELL_QA_TELL_INSTALLED"] == "1" else {
            throw XCTSkip("Tell scenarios run via scripts/run-tell-qa-lab.sh, which installs Tell.app first")
        }
    }

    /// Before anything that records: Tell must have said that it hears the host's file, not the
    /// microphone. Only a Debug build does, so with any other build the test stops here.
    @MainActor
    static func requireDigitalAudio(_ listener: String, in host: XCUIApplication) throws {
        let state = host.descendants(matching: .any)["qa-digital-audio"].firstMatch
        let ready = NSPredicate(format: "label BEGINSWITH 'bereit' AND label CONTAINS %@", listener)
        let waiting = XCTNSPredicateExpectation(predicate: ready, object: state)
        guard XCTWaiter.wait(for: [waiting], timeout: 15) == .completed else {
            throw NoDigitalAudio(state: state.exists ? state.label : "host not open")
        }
    }

    struct NoDigitalAudio: Error { let state: String }

    @MainActor
    static func launchTell(fixture: String?) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: tellBundleID)
        app.terminate()
        app.launchArguments = []
        if isSimulator, let fixture {
            app.launchArguments = ["--snap-state", fixture]
        }
        app.launch()
        return app
    }
}

extension XCUIElement {
    /// Waits for the element, then fails with the scenario's own message.
    @discardableResult
    func qaWait(_ timeout: TimeInterval = 8, _ message: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(waitForExistence(timeout: timeout), message, file: file, line: line)
        return self
    }

    var qaText: String {
        (value as? String) ?? label
    }
}
