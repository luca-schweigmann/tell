import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

#if os(macOS) && compiler(>=6.3)
import CryptoKit
import Darwin

struct MeetingLifecycleTests {
    typealias Fixtures = WeakHardwareMeetingsTests

    private static func archive(_ root: URL) -> MeetingArchive {
        MeetingArchive(dir: root, keys: InMemoryJournalKey(SymmetricKey(data: Data(repeating: 29, count: 32))))
    }

    @Test func threeHoursThenKillDuringDiskFull() async throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await #require(processExitsWith: .signal(SIGKILL)) { [root = root as URL] in
            var m = Fixtures.audioMeeting("longkill", profile: .point)
            m.endedAt = nil
            let archive = Self.archive(root)
            guard archive.begin(m) else { Darwin._exit(70) }
            let folder = MeetingAudioRecovery.directory(m, audioRoot: root.appendingPathComponent("audio"))
            let sink = try ConsentAudioSink(directory: folder.appendingPathComponent("mic"), consent: m.consent)
            let block = Fixtures.silence(30)
            sink.spool.writeChunk = { file, data in
                if try file.offset() >= 44 + 10_800 * 32_000 {
                    try file.write(contentsOf: data.prefix(319))
                    throw POSIXError(.ENOSPC)
                }
                try file.write(contentsOf: data)
            }
            for i in 0..<360 {
                var pcm = block
                pcm[0] = Int16(i + 1)
                sink.append(pcm, t: Double(i * 30))
                sink.spool.flushNow()
                guard sink.spool.writtenSamples == (i + 1) * block.count,
                      sink.spool.pendingSamples == 0, sink.spool.droppedSamples == 0 else { Darwin._exit(71) }
                if (i + 1).isMultiple(of: 120) {
                    let t = Double((i + 1) * 30)
                    m.markers.append(.init(kind: .highlight, t: t, detail: "Checkpoint"))
                    m.segments.append(Fixtures.seg("s\(i)", mic: true, t - 30, t, "Block \(i)"))
                    guard archive.save(m) else { Darwin._exit(72) }
                }
            }
            for i in 0..<3 {
                sink.append(block, t: Double(10_800 + i * 30))
                sink.spool.flushNow()
            }
            guard sink.spool.persistentlyFailing, sink.spool.pendingSamples == RecordingSpool.maxPendingSamples,
                  sink.spool.droppedSamples == block.count else { Darwin._exit(73) }
            // Delivery can lag the syscall. Never return success or close the spool in that window.
            withExtendedLifetime(sink) {
                guard kill(getpid(), SIGKILL) == 0 else { Darwin._exit(74) }
                while true { _ = Darwin.pause() }
            }
        }
        let archive = Self.archive(root)
        let original = try #require(archive.meeting("longkill"))
        let audioRoot = root.appendingPathComponent("audio")
        let dir = MeetingAudioRecovery.directory(original, audioRoot: audioRoot).appendingPathComponent("mic")
        let files = RecordingStore.recoverOrphans(in: dir)
        try #require(files.count == 1)
        let file = try FileHandle(forReadingFrom: files[0])
        defer { try? file.close() }
        #expect(try file.seekToEnd() == 44 + 10_800 * 32_000)
        for i in 0..<360 {
            try file.seek(toOffset: UInt64(44 + i * 30 * 32_000))
            #expect(try file.read(upToCount: 2) == Data([UInt8(truncatingIfNeeded: i + 1), UInt8((i + 1) >> 8)]))
        }
        #expect(archive.recover().count == 1)
        let saved = try #require(Self.archive(root).meeting(original.id))
        #expect(saved.profile == .point && saved.profile.capabilities.networkAllowlist.isEmpty)
        #expect(saved.endedAt?.timeIntervalSince(saved.startedAt) == 10_800)
        #expect(MeetingAudioRecovery.summary(saved, audioRoot: audioRoot).end == 10_800)
        #expect(saved.segments.map(\.text) == ["Block 119", "Block 239", "Block 359"])
        #expect(saved.markers.filter { $0.kind == .highlight }.map(\.t) == [3600, 7200, 10_800])
        #expect(saved.markers.filter { $0.kind == .gap }.count == 1)
        #expect(RecordingStore.recoverOrphans(in: dir).isEmpty)
        #expect(Self.archive(root).recover().isEmpty)
    }
}
#endif
