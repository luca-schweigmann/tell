import Foundation
import Testing
@testable import TellClips
@testable import TellCore

@Suite("Clip-Import aus Meeting-Video")
struct ClipVideoImportTests {
    @Test("POINT und Kunde werfen, bevor Datei oder Store berührt werden")
    func blockedProfiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-import-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ClipStore(root: root, keys: InMemoryJournalKey())
        for p in [MeetingPrivacyProfile.point, .kunde] {
            await #expect(throws: ClipVideoImport.ImportError.blocked(p)) {
                try await ClipVideoImport.importVideo(at: root.appendingPathComponent("gibt-es-nicht.mp4"), profile: p, title: nil, store: store)
            }
        }
        await #expect(throws: ClipVideoImport.ImportError.missingVideo) {
            try await ClipVideoImport.importVideo(at: root.appendingPathComponent("gibt-es-nicht.mp4"), profile: .privat, title: nil, store: store)
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
