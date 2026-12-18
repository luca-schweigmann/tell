import Foundation
import XCTest

extension XCTestCase {
    func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func makeDefaults() throws -> UserDefaults {
        let suite = "device.sync.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }

    /// Observe the real state on the main run loop. Fail at the caller if the producer stalls.
    @MainActor
    func waitUntil(
        seconds: Double = 5, file: StaticString = #filePath, line: UInt = #line,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        if condition() { return }
        let changed = XCTestExpectation(description: "State changed at \(file):\(line)")
        changed.assertForOverFulfill = false
        let observer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                if condition() { changed.fulfill() }
            }
        }
        RunLoop.main.add(observer, forMode: .common)
        defer { observer.invalidate() }
        guard await XCTWaiter.fulfillment(of: [changed], timeout: seconds) == .completed else {
            XCTFail("State did not change within \(seconds) s", file: file, line: line)
            throw CancellationError()
        }
    }
}

/// A speech service that never replies. Only the production watchdog can cancel it.
func waitForCancellation() async throws {
    let (events, continuation) = AsyncStream<Void>.makeStream()
    defer { continuation.finish() }
    for await _ in events {}
    try Task.checkCancellation()
}
