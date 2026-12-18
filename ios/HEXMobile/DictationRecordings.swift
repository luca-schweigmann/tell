import AVFAudio
import Foundation

/// Where the app's dictations record: `Application Support/Tell/Recordings`, excluded from
/// backup, never the temporary folder iOS empties. Each recording gets a small note beside it,
/// written before the microphone opens, so a recording iOS ended mid-way (memory, a crash) is
/// found at the next launch and offered again. A recording goes only once its text is saved in
/// Verlauf (`settle`), or when it is cancelled or too short to hold a word.
nonisolated struct DictationRecordings: Sendable {
    struct Note: Codable, Equatable, Sendable {
        var startedAt: TimeInterval
        var keyboardJobID: String?
        /// Its dictation ended without its text saved (a failed transcription, a lost process).
        var needsRecovery = false
        var attempts = 0
    }

    /// A recording whose text isn't saved yet.
    struct Pending: Identifiable, Equatable, Sendable {
        let url: URL
        let note: Note
        var id: String { url.lastPathComponent }
        var historyEntryID: String { DictationRecordings.historyEntryID(for: url, keyboardJobID: note.keyboardJobID) }
    }

    /// The Verlauf entry ID of a recording's text: one per recording, the same on its first
    /// save and on every retry (a save that landed before a crash and its recovery make one
    /// entry). A keyboard job's recording uses the job's ID (`KeyboardInterruptedRecording`).
    static func historyEntryID(for url: URL, keyboardJobID: String?) -> String {
        if let keyboardJobID, !keyboardJobID.isEmpty {
            return KeyboardInterruptedRecording.historyEntryID(jobID: keyboardJobID)
        }
        return "app-\(url.deletingPathExtension().lastPathComponent)"
    }

    enum StorageError: Error, Equatable {
        case durableDirectoryUnavailable
        /// A recording's `.entry` link exists but holds no valid UTF-8 or no ID a writer makes: whose audio it is stays open.
        case unreadableEntryLink
    }

    /// Unit tests run inside the app, on an iPhone in the real app's container: their recordings
    /// go to a temporary folder there, never among the person's (58 test stubs of 3 bytes
    /// made Verlauf warn about recordings without text).
    static let shared = forProcess(environment: ProcessInfo.processInfo.environment)

    static func forProcess(environment: [String: String]) -> DictationRecordings {
        guard environment["XCTestConfigurationFilePath"] != nil else { return DictationRecordings() }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("TellTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        return DictationRecordings(
            directory: folder.appendingPathComponent("Recordings", isDirectory: true),
            incompleteDirectory: folder.appendingPathComponent("IncompleteDictations", isDirectory: true)
        )
    }

    private let directoryOverride: URL?
    private let incompleteDirectoryOverride: URL?
    private let applicationSupportResolver: @Sendable () -> URL?

    /// Resolves `Application Support/Tell` without ever falling back to `/tmp`.
    static func durableBaseDirectory(
        applicationSupportURL: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ) throws -> URL {
        guard let applicationSupportURL else {
            throw StorageError.durableDirectoryUnavailable
        }
        return applicationSupportURL.appendingPathComponent("Tell", isDirectory: true)
    }

    init(
        applicationSupportResolver: @escaping @Sendable () -> URL? = {
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        }
    ) {
        self.directoryOverride = nil
        self.incompleteDirectoryOverride = nil
        self.applicationSupportResolver = applicationSupportResolver
    }

    init(
        directory: URL,
        incompleteDirectory: URL
    ) {
        self.directoryOverride = directory
        self.incompleteDirectoryOverride = incompleteDirectory
        self.applicationSupportResolver = { nil }
    }

    func resolvedDirectory() throws -> URL {
        if let directoryOverride { return directoryOverride }
        return try Self.durableBaseDirectory(applicationSupportURL: applicationSupportResolver())
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    func resolvedIncompleteDirectory() throws -> URL {
        if let incompleteDirectoryOverride { return incompleteDirectoryOverride }
        return try Self.durableBaseDirectory(applicationSupportURL: applicationSupportResolver())
            .appendingPathComponent("IncompleteDictations", isDirectory: true)
    }

    var directory: URL {
        (try? resolvedDirectory()) ?? URL(fileURLWithPath: "/nonexistent/Tell/Recordings", isDirectory: true)
    }

    /// Partial recordings move here once their text is saved (`DictationController.keepIncomplete`).
    var incompleteDirectory: URL {
        (try? resolvedIncompleteDirectory()) ?? URL(fileURLWithPath: "/nonexistent/Tell/IncompleteDictations", isDirectory: true)
    }

    /// A new recording's file, in the durable folder made ready for it. Never falls back to `/tmp`.
    func makeURL(generation: UInt64) throws -> URL {
        var folder = try resolvedDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        return folder
            .appendingPathComponent("hex-dictation-\(generation)-\(UUID().uuidString)")
            .appendingPathExtension("wav")
    }

    /// Notes the recording before its first audio is written.
    func begin(_ url: URL, startedAt: TimeInterval, keyboardJobID: String?) throws {
        try write(Note(startedAt: startedAt, keyboardJobID: keyboardJobID), for: url)
    }

    /// Its dictation ended without its text saved: it waits for recovery.
    func markNeedsRecovery(_ url: URL, failedAttempt: Bool = false) {
        var note = read(url) ?? Note(startedAt: Date().timeIntervalSince1970)
        note.needsRecovery = true
        if failedAttempt { note.attempts += 1 }
        try? write(note, for: url)
    }

    /// Its text is saved, or it was cancelled: the recording and its note go.
    func settle(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: Self.noteURL(for: url))
    }

    /// Its text is saved and the audio is kept on purpose (a partial recording): only the note goes.
    /// `historyEntryID` names the Verlauf entry holding its text, so deleting that entry deletes this audio too.
    /// The link is on disk before the note goes; when it can't be written this throws and the note stays, so the
    /// recording waits for recovery (which saves into the same entry) instead of losing its link.
    func release(_ url: URL, historyEntryID: String? = nil) throws {
        if let historyEntryID, !historyEntryID.isEmpty {
            try Data(historyEntryID.utf8).write(to: Self.entryURL(for: url), options: [.atomic])
        }
        try? FileManager.default.removeItem(at: Self.noteURL(for: url))
    }

    /// How long a kept partial recording stays once its text is in Verlauf.
    static let keptPartialLifetime: TimeInterval = 14 * 24 * 60 * 60

    /// Kept partial recordings: audio in the incomplete folder whose text is saved (no note beside it).
    /// A recording with a note still waits for recovery and is never listed.
    /// A missing folder holds none; a folder that can't be listed throws.
    private func keptPartials() throws -> [URL] {
        let folder = try resolvedIncompleteDirectory()
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return names.filter { $0.hasSuffix(".wav") }
            .map { folder.appendingPathComponent($0) }
            .filter { !FileManager.default.fileExists(atPath: Self.noteURL(for: $0).path) }
    }

    /// Deletes the kept partial recording whose text is the Verlauf entry `historyEntryID`. Throws, with the audio
    /// and its entry link kept, when the audio could not be deleted (a file already gone counts as deleted).
    /// A link that exists but can't be read, isn't valid UTF-8 or names no valid entry ID throws too: whose audio it is stays open,
    /// so the entry stays.
    func removeKeptPartial(historyEntryID: String) throws {
        for wav in try keptPartials() {
            // Only a missing link (`ENOENT`, a recording from before links) falls back to the app's own entry ID.
            let stored = try TellMeetingStore.readIfPresent(Self.entryURL(for: wav)).map(Self.decodeEntryLink)
            let entryID = stored ?? Self.historyEntryID(for: wav, keyboardJobID: nil)
            guard entryID == historyEntryID else { continue }
            try removeKept(wav)
        }
    }

    /// Deletes kept partial recordings older than `lifetime` (their text stays in Verlauf). Recordings that
    /// still wait for recovery are never touched.
    func pruneKeptPartials(lifetime: TimeInterval = Self.keptPartialLifetime, now: Date = Date()) {
        for wav in (try? keptPartials()) ?? [] {
            let values = try? wav.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            guard let date = values?.contentModificationDate ?? values?.creationDate,
                  now.timeIntervalSince(date) > lifetime else { continue }
            try? removeKept(wav)
        }
    }

    /// The audio first; its entry link only once the audio is gone, so a failed delete can be retried.
    private func removeKept(_ wav: URL) throws {
        try Self.removeIfPresent(wav)
        try Self.removeIfPresent(Self.entryURL(for: wav))
    }

    /// Only `ENOENT` counts as already deleted; every other error throws.
    static func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
        }
    }

    /// Strict: invalid UTF-8 (never repaired with U+FFFD) or anything but an ID `historyEntryID` makes throws
    /// `unreadableEntryLink`.
    static func decodeEntryLink(_ data: Data) throws -> String {
        guard let id = String(validating: data, as: UTF8.self), isValidEntryID(id) else {
            throw StorageError.unreadableEntryLink
        }
        return id
    }

    /// Exactly the forms `historyEntryID` makes: `kb-<job ID>`, or `app-` and the recording's name
    /// (`hex-dictation-<generation>-<UUID>` from `makeURL`, `keyboard-<job ID>[-<UUID>]` from `adopt`).
    static func isValidEntryID(_ id: String) -> Bool {
        if id.hasPrefix("kb-") { return KeyboardInterruptedRecording.isValidJobID(id.dropFirst(3)) }
        guard id.hasPrefix("app-") else { return false }
        let name = id.dropFirst(4)
        if name.hasPrefix("keyboard-") { return KeyboardInterruptedRecording.isValidJobID(name.dropFirst(9)) }
        guard name.hasPrefix("hex-dictation-") else { return false }
        let rest = name.dropFirst(14)
        guard let dash = rest.firstIndex(of: "-") else { return false }
        let generation = rest[..<dash]
        let uuid = String(rest[rest.index(after: dash)...])
        return UInt64(generation).map(String.init) == String(generation)
            && UUID(uuidString: uuid)?.uuidString == uuid
    }

    static func entryURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("entry")
    }

    /// The recording moved (`keepIncomplete`): its note follows.
    func moved(from old: URL, to new: URL) {
        guard old != new else { return }
        try? FileManager.default.removeItem(at: Self.noteURL(for: new))
        try? FileManager.default.moveItem(at: Self.noteURL(for: old), to: Self.noteURL(for: new))
    }

    /// Every noted recording except `busy` ones (recording or transcribing now). One a process
    /// left mid-way is marked for recovery and its header repaired; a note whose recording is
    /// gone is dropped, one whose file holds no audio at all stays on disk but isn't offered:
    /// there is nothing in it to recover. Oldest first.
    func reconcile(excluding busy: Set<URL>) -> [Pending] {
        var found: [Pending] = []
        let folders = [try? resolvedDirectory(), try? resolvedIncompleteDirectory()].compactMap { $0 }
        for folder in folders {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where name.hasSuffix(".json") {
                let wav = folder.appendingPathComponent(name).deletingPathExtension().appendingPathExtension("wav")
                guard !busy.contains(wav.standardizedFileURL), !busy.contains(wav) else { continue }
                guard FileManager.default.fileExists(atPath: wav.path) else {
                    try? FileManager.default.removeItem(at: Self.noteURL(for: wav))
                    continue
                }
                guard var note = read(wav) else { continue }
                if !note.needsRecovery {
                    note.needsRecovery = true
                    try? write(note, for: wav)
                }
                WAVRepair.repairIfNeeded(wav)
                guard !Self.holdsNoAudio(wav) else { continue }
                found.append(Pending(url: wav, note: note))
            }
        }
        return found.sorted { $0.note.startedAt < $1.note.startedAt }
    }

    /// Surely nothing recorded: no more bytes than a WAV header, or a readable file of 0 frames.
    /// A file that can't be read or sized counts as audio.
    static func holdsNoAudio(_ url: URL) -> Bool {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        if size <= 44 { return true }
        guard let file = try? AVAudioFile(forReading: url) else { return false }
        return file.length == 0
    }

    func note(for url: URL) -> Note? { read(url) }

    /// Takes a keyboard recording whose automatic retries paused (`KeyboardInterruptedRecording.
    /// pausedForManualRecovery`) into this list: its note first, then its file, then the keyboard
    /// forgets it. Returns where it is now; nil (and the keyboard's entry and file untouched)
    /// when it couldn't be moved.
    @discardableResult
    func adopt(
        _ record: KeyboardInterruptedRecording,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) -> URL? {
        let source = record.url
        guard FileManager.default.fileExists(atPath: source.path) else { return nil }
        guard let dir = try? resolvedDirectory() else { return nil }
        var target = dir.appendingPathComponent("keyboard-\(record.jobID).wav")
        if FileManager.default.fileExists(atPath: target.path) {
            target = dir.appendingPathComponent("keyboard-\(record.jobID)-\(UUID().uuidString).wav")
        }
        do {
            _ = try makeURL(generation: 0)
            var note = Note(startedAt: record.at, keyboardJobID: record.jobID)
            note.needsRecovery = true
            note.attempts = record.attempts ?? 0
            try write(note, for: target)
            do {
                try FileManager.default.moveItem(at: source, to: target)
            } catch {
                try? FileManager.default.removeItem(at: Self.noteURL(for: target))
                throw error
            }
        } catch {
            return nil
        }
        KeyboardInterruptedRecording.forget(jobID: record.jobID, defaults: defaults)
        return target
    }

    static func noteURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("json")
    }

    private func read(_ url: URL) -> Note? {
        guard let data = try? Data(contentsOf: Self.noteURL(for: url)) else { return nil }
        return try? JSONDecoder().decode(Note.self, from: data)
    }

    private func write(_ note: Note, for url: URL) throws {
        try JSONEncoder().encode(note).write(to: Self.noteURL(for: url), options: [.atomic])
    }
}
