import Foundation

/// Persists Tell's chronological dictation history (`Verlauf`) inside the main app's
/// Application Support directory and drains the keyboard's lightweight App-Group spool
/// (`TellDictationSpool`, zero SQLite in keyboard).
nonisolated struct TellHistoryStore: Sendable {
    static let maxEntries = 5_000

    let url: URL
    let spool: TellDictationSpool

    /// Shared per-file state: the loaded sorted history stays in memory and every mutation is
    /// serialized, so a dictation no longer re-reads and re-parses the whole ~4.9 MiB JSON file.
    private final class Cache: NSObject, @unchecked Sendable {
        let lock = NSRecursiveLock()
        var entries: [TellHistoryEntry]?
        var stamp: FileStamp?
    }

    private struct FileStamp: Equatable {
        let exists: Bool
        let size: Int
        let modified: Date?
        let inode: UInt64?

        static let missing = FileStamp(exists: false, size: 0, modified: nil, inode: nil)
    }

    /// One cache per history path for the life of the process. A plain locked map (not an
    /// evictable cache) guarantees that two stores on the same file always share one lock.
    private final class CacheMap: @unchecked Sendable {
        private let lock = NSLock()
        private var caches: [String: Cache] = [:]

        func cache(for path: String) -> Cache {
            lock.withLock {
                if let existing = caches[path] { return existing }
                let created = Cache()
                caches[path] = created
                return created
            }
        }
    }

    private static let cacheMap = CacheMap()
    private let cache: Cache

    init(
        directory: URL = Self.defaultDirectory,
        spool: TellDictationSpool = .shared
    ) {
        let historyURL = directory.appendingPathComponent("history.json")
        self.url = historyURL
        self.spool = spool
        self.cache = Self.cacheMap.cache(for: historyURL.standardizedFileURL.path)
    }

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Tell", isDirectory: true)
    }

    /// History for showing: empty when it can't be read. Never the base of a write; that is
    /// `loadForMutation`.
    func load() -> [TellHistoryEntry] {
        (try? loadForMutation()) ?? []
    }

    /// History as the base of a write. Only a missing `history.json` reads as empty; any other
    /// read or decode error (data protection while locked, an I/O error, a torn file) throws, so
    /// the write is refused and neither the stored history nor the spool files are lost.
    func loadForMutation() throws -> [TellHistoryEntry] {
        try cache.lock.withLock {
            try loadLocked()
        }
    }

    private func loadLocked() throws -> [TellHistoryEntry] {
        TellBackgroundWriter.shared.flush()
        let stamp = Self.fileStamp(of: url)
        if let cached = cache.entries, cache.stamp == stamp,
           !stamp.exists || FileManager.default.isReadableFile(atPath: url.path) {
            return cached
        }
        let entries: [TellHistoryEntry]
        do {
            let data = try Data(contentsOf: url)
            entries = try JSONDecoder.tell.decode([TellHistoryEntry].self, from: data)
                .sorted { $0.createdAt > $1.createdAt }
        } catch {
            if Self.isMissingFile(error) {
                cache.entries = []
                cache.stamp = stamp
                return []
            }
            cache.entries = nil
            cache.stamp = nil
            throw error
        }
        cache.entries = entries
        cache.stamp = stamp
        return entries
    }

    private static func fileStamp(of url: URL) -> FileStamp {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return .missing
        }
        return FileStamp(
            exists: true,
            size: (attributes[.size] as? NSNumber)?.intValue ?? 0,
            modified: attributes[.modificationDate] as? Date,
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        )
    }

    private static func isMissingFile(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError, cocoa.code == .fileReadNoSuchFile || cocoa.code == .fileNoSuchFile {
            return true
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOENT) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(ENOENT) {
            return true
        }
        return false
    }

    func save(_ entries: [TellHistoryEntry]) throws {
        try cache.lock.withLock {
            try saveLocked(entries)
        }
    }

    private func saveLocked(_ entries: [TellHistoryEntry]) throws {
        let bounded = Self.newestFirst(entries)
        let url = url
        try TellBackgroundWriter.shared.perform {
            try Self.writeEntries(bounded, to: url)
        }
        cache.entries = bounded
        cache.stamp = Self.fileStamp(of: url)
    }

    /// Newest first, at most `maxEntries`; equal times keep their order. Sorts only what isn't in order yet.
    private static func newestFirst(_ entries: [TellHistoryEntry]) -> [TellHistoryEntry] {
        let isOrdered = zip(entries, entries.dropFirst()).allSatisfy { $0.createdAt >= $1.createdAt }
        let ordered = isOrdered ? entries : entries.sorted { $0.createdAt > $1.createdAt }
        return ordered.count > maxEntries ? Array(ordered.prefix(maxEntries)) : ordered
    }

    /// `entries` come from `newestFirst`.
    private static func writeEntries(_ entries: [TellHistoryEntry], to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder.tell.encode(entries).write(to: url, options: [.atomic])
    }

    /// Non-blocking update for bursts of edits: coalesces to the newest array per archive.
    func saveCoalesced(_ entries: [TellHistoryEntry]) {
        let url = url
        let bounded = Self.newestFirst(entries)
        cache.lock.withLock {
            cache.entries = bounded
            // Let the next read notice the written file's new stamp (or reload after flush).
            cache.stamp = nil
            TellBackgroundWriter.shared.submit(key: "history:\(url.path)") {
                try Self.writeEntries(bounded, to: url)
            }
        }
    }

    /// Merges the keyboard spool into history (deduping by `id`) and returns the newest-first
    /// list. Spool files are removed only after the merged history is saved: a save that fails
    /// leaves them for the next ingest, and history as it was on disk.
    @discardableResult
    func ingestSpool() -> [TellHistoryEntry] {
        (try? ingestSpoolDurably()) ?? load()
    }

    /// `ingestSpool`, with the save's error. All pending spool entries are merged in one batched
    /// pass and saved once while holding the per-file lock.
    @discardableResult
    func ingestSpoolDurably() throws -> [TellHistoryEntry] {
        try cache.lock.withLock {
            let existing = try loadLocked()
            let pending = spool.peekPending()
            guard !pending.files.isEmpty else { return existing }
            let merged = pending.entries.isEmpty
                ? existing
                : Self.merge(existing: existing, incoming: pending.entries)
            if !pending.entries.isEmpty {
                try saveLocked(merged)
            }
            spool.acknowledge(pending.files)
            return merged
        }
    }

    /// Adds a dictation to history and saves it, with the save's error.
    @discardableResult
    func appendDurably(_ entry: TellHistoryEntry) throws -> [TellHistoryEntry] {
        let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return load() }
        var clean = entry
        clean.text = trimmed
        return try cache.lock.withLock {
            let merged = Self.merge(existing: try loadLocked(), incoming: [clean])
            try saveLocked(merged)
            return merged
        }
    }

    @discardableResult
    func append(_ entry: TellHistoryEntry) -> [TellHistoryEntry] {
        (try? appendDurably(entry)) ?? load()
    }

    /// Removes one entry and returns the saved history. Throws, with `history.json` as it was, when it can't
    /// be read or written, so a deletion is never reported that isn't on disk.
    @discardableResult
    func remove(id: String) throws -> [TellHistoryEntry] {
        try cache.lock.withLock {
            let existing = try loadLocked()
            let updated = existing.filter { $0.id != id }
            guard updated.count != existing.count else { return existing }
            try saveLocked(updated)
            return updated
        }
    }

    /// A stored entry wins over an incoming one with the same `id`. At equal times the incoming one comes first, so a
    /// full history never drops a dictation that just arrived.
    static func merge(existing: [TellHistoryEntry], incoming: [TellHistoryEntry]) -> [TellHistoryEntry] {
        var seen = Set<String>(minimumCapacity: existing.count + incoming.count)
        let stored = existing.reversed().filter { seen.insert($0.id).inserted }     // the last copy of an ID counts
        let added = incoming.filter { seen.insert($0.id).inserted }
        return newestFirst(added + stored.reversed())
    }
}
