import Foundation
import Testing
import TellCore
@testable import TellSync

struct DeviceOnlySyncTests {
    actor Counter: SyncTransport {
        nonisolated let durableCursor = false
        var calls = 0
        let onList: @Sendable () -> Void
        init(onList: @escaping @Sendable () -> Void = {}) { self.onList = onList }

        func list(after cursor: String?) -> (items: [BlobMeta], nextCursor: String?) {
            calls += 1
            onList()
            return ([], nil)
        }
        func download(_ name: String) -> Data { calls += 1; return Data() }
        func upload(_ name: String, _ data: Data) { calls += 1 }
        func delete(names: [String]) { calls += 1 }
    }

    @Test("Gekoppelter Tresor mit wartenden Änderungen startet im Geräteschutz keinen Transport")
    func locked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TellSyncStore(dir: root, device: "test", deviceOnly: { true })
        try store.enable(key: .random())
        let transport = Counter()
        let snapshot = SyncSnapshot(glossary: .init(terms: ["Birke"]))
        _ = try store.stage(local: snapshot)
        await #expect(throws: TellSyncStore.Failure.notEnabled) {
            try await store.sync(local: snapshot, remotes: [("relay", transport)], apply: { _ in Issue.record("Kein Empfang") })
        }
        await #expect(throws: TellSyncStore.Failure.notEnabled) {
            try await store.replicate(with: transport, id: "relay")
        }
        await #expect(throws: CancellationError.self) { try await store.wipeAfterRotation(transport) }
        #expect(await transport.calls == 0)
    }

    @Test("Geräteschutz nach dem Auflisten verhindert den anstehenden Upload")
    func midTransfer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let flag = root.appendingPathComponent("private")
        let store = TellSyncStore(dir: root, device: "test", deviceOnly: { FileManager.default.fileExists(atPath: flag.path) })
        try store.enable(key: .random())
        _ = try store.stage(local: SyncSnapshot(glossary: .init(terms: ["Birke"])))
        let transport = Counter { _ = FileManager.default.createFile(atPath: flag.path, contents: nil) }
        await #expect(throws: CancellationError.self) {
            try await store.replicate(with: transport, id: "relay")
        }
        #expect(await transport.calls == 1)
    }

    @Test("Lokales Meeting sperrt auch falsch markierte Notizen", arguments: [MeetingPrivacyProfile.point, .kunde])
    func isolation(_ profile: MeetingPrivacyProfile) {
        var replica = SyncReplica(device: "test")
        let m = SyncMeeting(id: "m", title: "Test", started: 1, profile: profile)
        let note = SyncMeetingNote(id: "m/n", meetingID: "m", title: "Test", text: "Privat", profile: .privat)
        let staged = SyncExport.stage(.init(notes: [note], meetings: [m]), into: &replica)
        #expect(staged.refused == 2 && staged.changed == 0)
        #expect(SyncExport.snapshot(of: replica) == SyncSnapshot())
    }
}
