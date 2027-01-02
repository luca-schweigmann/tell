import TellClips
import XCTest
@testable import SuperWispr

@MainActor
final class CommandSearchLoadingTests: XCTestCase {
    func testDebounceKeepsTranscriptSnapshotAndOpensLatestResult() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript = dir.appendingPathComponent(ClipPackage.transcriptName)
        let segments = [ClipTranscriptSegment(start: 0, end: 2, text: "Sonnenhafenprobe")]
        try JSONEncoder().encode(segments).write(to: transcript)
        let clip = ClipPackage(url: dir, manifest: ClipManifest(id: UUID(), createdAt: Date(), duration: 2,
            pixelWidth: 1920, pixelHeight: 1080, source: .display(displayID: 1), audio: ClipAudio(),
            profile: .privat, state: .ready, transcript: .ready, title: "Wolkenprobe"))
        let state = AppState()
        state.previewClips = [clip]
        let search = state.search
        search.present()
        search.query = "Wolkenprobe"
        XCTAssertTrue(search.loadingHistory && search.hits.isEmpty)
        try await waitUntil { !search.loadingHistory }
        try FileManager.default.removeItem(at: transcript)
        search.query = "KeinTrefferErwartet"
        search.activateSelection()
        search.query = "Sonnenhafenprobe"
        try await waitUntil { !search.searching }
        XCTAssertTrue(search.isPresented)
        XCTAssertEqual(search.hits.map(\.target), [.video(clip.id)])
        search.query = "Wolkenprobe"
        XCTAssertTrue(search.searching && search.hits.isEmpty)
        search.activateSelection()
        try await waitUntil { !search.isPresented }
        XCTAssertEqual(state.videoHighlight, clip.id)
    }

    func testDismissCancelsPendingSelectionAndReopenStartsEmpty() async throws {
        let state = AppState()
        state.previewClips = []
        let search = state.search
        search.present()
        search.query = "Sonnenhafenprobe"
        search.activateSelection()
        search.dismiss()
        search.present()
        try await waitUntil { !search.loadingHistory }
        XCTAssertTrue(search.isPresented && search.showsSuggestions && !search.searching)
        XCTAssertNil(state.videoHighlight)
        search.dismiss()
        XCTAssertTrue(search.hits.isEmpty)
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
