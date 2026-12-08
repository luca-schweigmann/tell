import Foundation

/// Persists Tell's chronological dictation history (`Verlauf`) inside the main app's
/// Application Support directory and drains the keyboard's lightweight App-Group spool
/// (`TellDictationSpool`, zero SQLite in keyboard).
nonisolated struct TellHistoryStore: Sendable {
    static let maxEntries = 5_000

    let url: URL
    let spool: TellDictationSpool

    init(
        directory: URL = Self.defaultDirectory,
        spool: TellDictationSpool = .shared
    ) {
        self.url = directory.appendingPathComponent("history.json")
        self.spool = spool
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
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if Self.isMissingFile(error) { return [] }
            throw error
        }
        return try JSONDecoder.tell.decode([TellHistoryEntry].self, from: data)
            .sorted { $0.createdAt > $1.createdAt }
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
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let bounded = Array(entries.sorted { $0.createdAt > $1.createdAt }.prefix(Self.maxEntries))
        try JSONEncoder.tell.encode(bounded).write(to: url, options: [.atomic])
    }

    /// Merges the keyboard spool into history (deduping by `id`) and returns the newest-first
    /// list. Spool files are removed only after the merged history is saved: a save that fails
    /// leaves them for the next ingest, and history as it was on disk.
    @discardableResult
    func ingestSpool() -> [TellHistoryEntry] {
        (try? ingestSpoolDurably()) ?? load()
    }

    /// `ingestSpool`, with the save's error.
    @discardableResult
    func ingestSpoolDurably() throws -> [TellHistoryEntry] {
        let existing = try loadForMutation()
        let pending = spool.peekPending()
        guard !pending.files.isEmpty else { return existing }
        let merged = Self.merge(existing: existing, incoming: pending.entries)
        if !pending.entries.isEmpty {
            try save(merged)
        }
        spool.acknowledge(pending.files)
        return merged
    }

    /// Adds a dictation to history and saves it, with the save's error.
    @discardableResult
    func appendDurably(_ entry: TellHistoryEntry) throws -> [TellHistoryEntry] {
        let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return load() }
        var clean = entry
        clean.text = trimmed
        let merged = Self.merge(existing: try loadForMutation(), incoming: [clean])
        try save(merged)
        return merged
    }

    @discardableResult
    func append(_ entry: TellHistoryEntry) -> [TellHistoryEntry] {
        (try? appendDurably(entry)) ?? load()
    }

    /// Removes one entry and returns the saved history. Throws, with `history.json` as it was, when it can't
    /// be read or written, so a deletion is never reported that isn't on disk.
    @discardableResult
    func remove(id: String) throws -> [TellHistoryEntry] {
        let existing = try loadForMutation()
        let updated = existing.filter { $0.id != id }
        guard updated.count != existing.count else { return existing }
        try save(updated)
        return updated
    }

    static func merge(existing: [TellHistoryEntry], incoming: [TellHistoryEntry]) -> [TellHistoryEntry] {
        var byID: [String: TellHistoryEntry] = [:]
        for item in existing { byID[item.id] = item }
        for item in incoming where byID[item.id] == nil { byID[item.id] = item }
        return Array(byID.values.sorted { $0.createdAt > $1.createdAt }.prefix(maxEntries))
    }
}
