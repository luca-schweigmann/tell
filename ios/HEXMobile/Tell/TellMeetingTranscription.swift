import Foundation

/// Durable per-chunk transcription results inside a meeting's audio folder (Build 21 P1 #5):
/// `transcript-checkpoints.json` gains an entry the moment a chunk is transcribed, so a kill at
/// chunk 239 of 240 resumes with chunk 240 and reuses the rest. An entry only counts while its
/// chunk still has the same length; a damaged file means "transcribe again", never a failure.
/// Build 21 (P1 #5): it holds meeting text, so it is protected like the `Lokal` meeting store
/// (`FileProtectionType.complete`, unreadable while the iPhone is locked, excluded from backup).
/// A file that exists but cannot be read (locked) throws, and transcription waits for the unlock.
nonisolated struct TellTranscriptCheckpoints: Codable, Equatable, Sendable {
    static let filename = "transcript-checkpoints.json"
    static let fileProtection: FileProtectionType = .complete

    struct Entry: Codable, Equatable, Sendable {
        var text: String
        var offsetSeconds: TimeInterval
        var sampleCount: Int
    }

    var chunks: [String: Entry] = [:]

    static func url(in folder: URL) -> URL {
        folder.appendingPathComponent(filename)
    }

    /// No file: nothing transcribed yet. A damaged file: transcribe again. A file that cannot be
    /// read (the iPhone is locked): throws, so nothing is redone or overwritten before the unlock.
    static func load(in folder: URL) throws -> TellTranscriptCheckpoints {
        let target = url(in: folder)
        guard FileManager.default.fileExists(atPath: target.path) else { return TellTranscriptCheckpoints() }
        let data = try Data(contentsOf: target)
        return (try? JSONDecoder().decode(TellTranscriptCheckpoints.self, from: data)) ?? TellTranscriptCheckpoints()
    }

    func save(in folder: URL) throws {
        var target = Self.url(in: folder)
        let data = try JSONEncoder().encode(self)
        try data.write(to: target, options: [.atomic, .completeFileProtection])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    /// Checkpoints from before Build 21 were written readable while locked. Raises every existing
    /// `transcript-checkpoints.json` under `root` (completed meetings too) to `fileProtection` and
    /// keeps it out of backups. Runs at launch and on every foreground; a file the system refuses
    /// now (still locked) is upgraded on the next pass. Returns the files it upgraded.
    @discardableResult
    static func upgradeProtection(inRecordingsRoot root: URL, fileManager: FileManager = .default) -> [URL] {
        let folders = (try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        var upgraded: [URL] = []
        for folder in folders {
            var target = url(in: folder)
            guard fileManager.fileExists(atPath: target.path) else { continue }
            let current = (try? fileManager.attributesOfItem(atPath: target.path))?[.protectionKey] as? FileProtectionType
            guard current != fileProtection else { continue }
            do {
                try fileManager.setAttributes([.protectionKey: fileProtection], ofItemAtPath: target.path)
            } catch {
                continue
            }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? target.setResourceValues(values)
            upgraded.append(target)
        }
        return upgraded
    }

    /// The saved text for `chunk`, if it was transcribed at its current length.
    func entry(for chunk: TellAudioSpool.TimelineChunk) -> Entry? {
        guard let entry = chunks[chunk.url.lastPathComponent], entry.sampleCount == chunk.sampleCount else { return nil }
        return entry
    }
}

/// The one place meeting audio is transcribed (Build 21 P1 #5): jobs run strictly one after the
/// other, across meetings, so at most one chunk is in the speech model at a time and a backlog of
/// recovered meetings never multiplies memory. A meeting waits in the queue at most once; a job
/// reads its folder when it starts, so it sees every chunk that exists by then.
@MainActor
final class TellMeetingTranscriptionWorker {
    static let shared = TellMeetingTranscriptionWorker()

    private struct Job {
        let meetingID: String
        let run: @MainActor () async -> Void
    }

    private var queue: [Job] = []
    private var runner: Task<Void, Never>?
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var runningMeetingID: String?

    var isIdle: Bool { runner == nil }

    func isQueued(meetingID: String) -> Bool {
        queue.contains { $0.meetingID == meetingID }
    }

    /// Queues `run` unless this meeting already waits. Returns whether it was queued.
    @discardableResult
    func enqueue(meetingID: String, _ run: @escaping @MainActor () async -> Void) -> Bool {
        guard !isQueued(meetingID: meetingID) else { return false }
        queue.append(Job(meetingID: meetingID, run: run))
        guard runner == nil else { return true }
        runner = Task { @MainActor in
            while !self.queue.isEmpty {
                let job = self.queue.removeFirst()
                self.runningMeetingID = job.meetingID
                await job.run()
                self.runningMeetingID = nil
            }
            self.runner = nil
            let waiters = self.idleWaiters
            self.idleWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        return true
    }

    /// Drops every job still waiting (not the one running). Their meetings keep `needsTranscription`
    /// and come back with the next `resumePendingTranscriptionsIfPossible()` (P1 #6).
    func cancelQueuedJobs() {
        queue.removeAll()
    }

    /// Returns once every queued job has finished.
    func waitUntilIdle() async {
        guard runner != nil else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }
}
