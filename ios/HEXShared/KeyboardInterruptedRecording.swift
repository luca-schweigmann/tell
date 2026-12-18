import Foundation

/// The idle keyboard's cadence for looking for a recording an earlier keyboard left without
/// its text. A normal poll waits `interval` (5 s: weak hardware), but reopening the keyboard
/// (`reopen()`) ignores the wait so recovery starts on the first appearance.
nonisolated struct KeyboardLeftRecordingCheck: Equatable, Sendable {
    static let interval: TimeInterval = 5
    private(set) var lastCheck: TimeInterval = -.greatestFiniteMagnitude

    /// The keyboard came back on screen: the next check is due immediately.
    mutating func reopen() {
        lastCheck = -.greatestFiniteMagnitude
    }

    /// True when a check may run at `now`; an allowed check starts the next interval.
    mutating func shouldCheck(now: TimeInterval, interval: TimeInterval = KeyboardLeftRecordingCheck.interval) -> Bool {
        guard now < lastCheck || now - lastCheck >= interval else { return false }
        lastCheck = now
        return true
    }
}

/// An in-keyboard recording whose text isn't stored yet. The keyboard writes this entry before
/// the first audio buffer reaches the file, so a recording iOS ends mid-way (memory, the screen
/// locking, WebKit's process dying) is still found by the next keyboard. Entries form a queue in
/// the App Group: a second interrupted dictation never takes the first one's place. Each stays,
/// with its file in `recordingsDirectory`, until its text is in the spool (`persistTranscript`),
/// it is cancelled or found empty; a failed try leaves it for the next one. After `maxAttempts` tries
/// or past `keptFor` the keyboard stops trying it by itself, and Tell takes it into its own recovery list
/// (`DictationRecordings.adopt`), where it is transcribed or discarded on the person's word:
/// an unrecovered recording is never deleted for its age.
nonisolated struct KeyboardInterruptedRecording: Codable, Equatable, Sendable {
    let jobID: String
    /// The recording's file name in `recordingsDirectory`.
    let fileName: String
    let document: UUID?
    /// The recording's length; 0 while it is still recording.
    var seconds: TimeInterval
    /// Whether the keyboard closed while it recorded, rather than while its text was worked out.
    var cutShort: Bool
    let at: TimeInterval
    /// Written before the first audio: true until the recording stopped in order.
    var inProgress: Bool? = nil
    /// Its text already reached the field (inserted or held for the next keyboard): a later
    /// try only stores it in Verlauf.
    var delivered: Bool? = nil
    /// Its finished text is already in the Verlauf spool while the WAV/entry stay protected as
    /// an open keyboard draft until `insertText` actually succeeds (`markDelivered`).
    var spooled: Bool? = nil
    /// Tries that failed so far, and when the last one did.
    var attempts: Int? = nil
    var lastAttemptAt: TimeInterval? = nil
    /// When the try now running began. Still there in a later process, that try ended with its
    /// keyboard (out of memory, say): it counts as a failed one, or it would repeat forever.
    var tryStartedAt: TimeInterval? = nil

    /// How long a later keyboard still tries a recording an earlier one left by itself; after
    /// that its automatic retries pause and the file waits for Tell (`pausedForManualRecovery`).
    static let keptFor: TimeInterval = 24 * 60 * 60
    /// Tries a recording gets by itself, its own dictation's included. One that is too quiet fails
    /// the same way every time, and each try loads the speech model beside the keyboard.
    static let maxAttempts = 3
    /// The wait after a failed try.
    static let retryInterval: TimeInterval = 30
    /// One UserDefaults key per job so App (`adopt`/`forget`) and Keyboard (`save`/`clear`)
    /// never overwrite each other's concurrent queue mutations across processes.
    private static let itemKeyPrefix = "keyboard.interruptedRecording.item."
    /// Earlier Build-20 snapshots kept an array under this key (migrated once into per-job keys).
    private static let legacyArrayKey = "keyboard.interruptedRecordings"
    /// Builds before 20 kept one recording under this key (migrated once into per-job keys).
    private static let legacyKey = "keyboard.interruptedRecording"

    private static func itemKey(for jobID: String) -> String {
        itemKeyPrefix + jobID
    }

    /// Persistent App Group folder for raw keyboard dictation WAV files (excluded from backup)
    /// so iOS temp-folder purging or extension restarts never discard a user's dictation before
    /// its text is safely stored. Falls back to `temporaryDirectory` only when no App Group exists.
    /// Resolved once per process: the App Group lookup and the backup flag are not repeated on every poll.
    private static let resolvedRecordingsDirectory: URL = {
        let base = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: KeyboardBridge.appGroup)?
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("KeyboardRecordings", isDirectory: true)
        prepare(dir)
        return dir
    }()

    static var recordingsDirectory: URL {
        let dir = resolvedRecordingsDirectory
        // Made again only if something removed it since.
        if !FileManager.default.fileExists(atPath: dir.path) { prepare(dir) }
        return dir
    }

    private static func prepare(_ dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var mutable = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    static func recordingURL(for jobID: String) -> URL {
        recordingsDirectory.appendingPathComponent("keyboard-\(jobID).wav")
    }

    var url: URL {
        let appGroupURL = Self.recordingsDirectory.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: appGroupURL.path) {
            return appGroupURL
        }
        let legacyTempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: legacyTempURL.path) {
            return legacyTempURL
        }
        return appGroupURL
    }

    /// After `maxAttempts` tries or past `keptFor`: no more automatic retries, the file stays.
    func isAutoRetryPaused(at now: TimeInterval) -> Bool {
        if now - at > Self.keptFor || (attempts ?? 0) >= Self.maxAttempts { return true }
        // The last try may still be running in the keyboard; past the watchdog's limit it can't be.
        guard let tryStartedAt, now - tryStartedAt > 2 * KeyboardJobWatchdog.transcription else { return false }
        return triesSoFar >= Self.maxAttempts
    }

    /// Failed tries, and one that ended with its keyboard.
    private var triesSoFar: Int { (attempts ?? 0) + (tryStartedAt == nil ? 0 : 1) }

    /// Whether the wait after the last try is over.
    private func isDue(at now: TimeInterval) -> Bool {
        guard let last = [lastAttemptAt, tryStartedAt].compactMap({ $0 }).max() else { return true }
        return now - last >= Self.retryInterval
    }

    /// The Verlauf entry ID of `jobID`'s text: the same on the first save and on every retry,
    /// so a save that landed before a crash and its retry make one entry (`TellHistoryStore.merge`).
    static func historyEntryID(jobID: String) -> String {
        "kb-\(jobID)"
    }

    /// A job ID as the keyboard makes it (a UUID) or a handoff URL may carry it: 1–128 ASCII letters, digits, `-` and
    /// `_`, a letter or digit at both ends. Only such IDs reach a Verlauf entry ID or a recording's `.entry` link.
    static func isValidJobID<S: StringProtocol>(_ id: S) -> Bool {
        let bytes = Array(id.utf8)
        func alnum(_ b: UInt8) -> Bool { (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) }
        guard (1...128).contains(bytes.count), let first = bytes.first, let last = bytes.last else { return false }
        return alnum(first) && alnum(last) && bytes.allSatisfy { alnum($0) || $0 == 0x2D || $0 == 0x5F }
    }

    /// `jobID`'s text as its Verlauf entry, with the job's stable ID.
    static func historyEntry(
        jobID: String,
        text: String,
        language: String?,
        seconds: TimeInterval,
        createdAt: Date = Date()
    ) -> TellHistoryEntry {
        TellHistoryEntry(
            id: historyEntryID(jobID: jobID),
            text: text,
            createdAt: createdAt,
            source: .keyboard,
            language: language,
            durationSeconds: seconds
        )
    }

    // MARK: - The queue (one key per job for cross-process safety)

    /// Serializes the one-time legacy migration across App and Keyboard Extension so neither
    /// process can re-insert a job the other already migrated and removed. Only acquired when
    /// a legacy key is actually present; closed immediately before returning. If the lock cannot
    /// be acquired, returns without modifying legacy keys so the next attempt can retry safely.
    private static func withMigrationLock(_ body: () -> Void) {
        let lockURL = recordingsDirectory.appendingPathComponent(".queue-migration.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return }
        defer { flock(fd, LOCK_UN) }
        body()
    }

    private static func migrateLegacyIfNeeded(defaults: UserDefaults) {
        guard defaults.data(forKey: legacyArrayKey) != nil || defaults.data(forKey: legacyKey) != nil else {
            return
        }
        withMigrationLock {
            // Re-read inside the lock: if the other process already migrated and removed the
            // legacy key while we waited, we see nil and never resurrect a completed job.
            if let legacyArray = defaults.data(forKey: legacyArrayKey),
               let rawItems = (try? JSONSerialization.jsonObject(with: legacyArray)) as? [Any] {
                var remainingRaw: [Any] = []
                for raw in rawItems {
                    guard JSONSerialization.isValidJSONObject(raw),
                          let itemData = try? JSONSerialization.data(withJSONObject: raw),
                          let record = try? JSONDecoder().decode(Self.self, from: itemData) else {
                        remainingRaw.append(raw)
                        continue
                    }
                    let k = itemKey(for: record.jobID)
                    if defaults.data(forKey: k) != nil {
                        continue
                    }
                    if let encoded = try? JSONEncoder().encode(record) {
                        defaults.set(encoded, forKey: k)
                    } else {
                        remainingRaw.append(raw)
                    }
                }
                if remainingRaw.isEmpty {
                    defaults.removeObject(forKey: legacyArrayKey)
                } else if let remainingData = try? JSONSerialization.data(withJSONObject: remainingRaw) {
                    defaults.set(remainingData, forKey: legacyArrayKey)
                }
            }
            if let legacy = defaults.data(forKey: legacyKey) {
                if let record = try? JSONDecoder().decode(Self.self, from: legacy) {
                    let k = itemKey(for: record.jobID)
                    var wrote = defaults.data(forKey: k) != nil
                    if !wrote, let data = try? JSONEncoder().encode(record) {
                        defaults.set(data, forKey: k)
                        wrote = true
                    }
                    if wrote {
                        defaults.removeObject(forKey: legacyKey)
                    }
                }
            }
        }
    }

    private static func loadItem(jobID: String, defaults: UserDefaults) -> Self? {
        migrateLegacyIfNeeded(defaults: defaults)
        guard let data = defaults.data(forKey: itemKey(for: jobID)) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    /// Every recording left, oldest first. Migrates legacy single/array entries into per-job keys once.
    static func loadAll(defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) -> [Self] {
        guard let defaults else { return [] }
        migrateLegacyIfNeeded(defaults: defaults)
        var list: [Self] = []
        for (k, value) in defaults.dictionaryRepresentation() where k.hasPrefix(itemKeyPrefix) {
            guard let data = value as? Data,
                  let record = try? JSONDecoder().decode(Self.self, from: data) else {
                continue
            }
            list.append(record)
        }
        return list.sorted { $0.at < $1.at }
    }

    /// The oldest recording left, if any.
    static func load(defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) -> Self? {
        loadAll(defaults: defaults).first
    }

    /// Adds this recording to the queue, or updates only its own entry (never rewrites other jobs).
    func save(defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) {
        guard let defaults else { return }
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.itemKey(for: jobID))
        }
    }

    /// Forgets `jobID`'s entry and leaves its file and every other job's entry untouched.
    static func forget(jobID: String, defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) {
        guard let defaults else { return }
        migrateLegacyIfNeeded(defaults: defaults)
        defaults.removeObject(forKey: itemKey(for: jobID))
    }

    /// Forgets `jobID`'s recording and deletes its file; every other job's is left alone.
    static func clear(jobID: String, defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) {
        guard let defaults else { return }
        guard let record = loadItem(jobID: jobID, defaults: defaults) else { return }
        try? FileManager.default.removeItem(at: record.url)
        defaults.removeObject(forKey: itemKey(for: jobID))
    }

    /// A try at `jobID`'s text failed: its file stays for the next one.
    static func noteFailedAttempt(
        jobID: String,
        delivered: Bool = false,
        at now: TimeInterval = Date().timeIntervalSince1970,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) {
        guard let defaults, var record = loadItem(jobID: jobID, defaults: defaults) else { return }
        record.inProgress = false
        record.tryStartedAt = nil
        record.attempts = (record.attempts ?? 0) + 1
        record.lastAttemptAt = now
        if delivered { record.delivered = true }
        record.save(defaults: defaults)
    }

    /// Its text came back empty although words were heard (`EmptyCapture.cleanupEmptiedSpeech`):
    /// trying again gives the same, so its automatic tries end and the file waits for Tell
    /// (`pausedForManualRecovery`), where the person converts or discards it.
    static func keepForTell(
        jobID: String,
        at now: TimeInterval = Date().timeIntervalSince1970,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) {
        guard let defaults, var record = loadItem(jobID: jobID, defaults: defaults) else { return }
        record.inProgress = false
        record.tryStartedAt = nil
        record.attempts = max(record.attempts ?? 0, maxAttempts)
        record.lastAttemptAt = now
        record.save(defaults: defaults)
    }

    /// A try by itself begins: noted first, so one that takes the keyboard down with it counts.
    static func beginTry(
        jobID: String,
        at now: TimeInterval = Date().timeIntervalSince1970,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) {
        guard let defaults, var record = loadItem(jobID: jobID, defaults: defaults) else { return }
        if record.tryStartedAt != nil { record.attempts = record.triesSoFar }
        record.tryStartedAt = now
        record.save(defaults: defaults)
    }

    /// The running try made way for a new dictation or ended with its keyboard's view: it says
    /// nothing about the recording, so it doesn't count.
    static func dropTry(
        jobID: String,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) {
        guard let defaults, var record = loadItem(jobID: jobID, defaults: defaults) else { return }
        record.tryStartedAt = nil
        record.save(defaults: defaults)
    }

    /// The oldest recording due for a try, skipping `busy` jobs (still recording or
    /// transcribing in this process), ones still waiting after their last try (`retryInterval`), and
    /// paused ones (`isAutoRetryPaused`), whose files stay for Tell (`pausedForManualRecovery`). Entries whose
    /// file is gone are dropped.
    static func nextDue(
        now: TimeInterval,
        excluding busy: Set<String>,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) -> Self? {
        for record in loadAll(defaults: defaults) where !busy.contains(record.jobID) {
            guard FileManager.default.fileExists(atPath: record.url.path) else {
                clear(jobID: record.jobID, defaults: defaults)
                continue
            }
            if record.isAutoRetryPaused(at: now) { continue }
            guard record.isDue(at: now) else { continue }
            return record
        }
        return nil
    }

    /// Recordings whose automatic retries paused, with their files: Tell takes
    /// them into its recovery list, where the person retries or discards them.
    static func pausedForManualRecovery(
        now: TimeInterval,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) -> [Self] {
        loadAll(defaults: defaults).filter {
            $0.isAutoRetryPaused(at: now) && FileManager.default.fileExists(atPath: $0.url.path)
        }
    }

    // MARK: - Type as I speak's segments

    /// A new segment of one capture (Type as I speak sent the words so far): its own job ID and
    /// file, queued before its first audio like any recording.
    static func beginSegment(
        document: UUID?,
        at now: TimeInterval = Date().timeIntervalSince1970,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) -> Self {
        let jobID = UUID().uuidString
        let record = Self(
            jobID: jobID,
            fileName: recordingURL(for: jobID).lastPathComponent,
            document: document,
            seconds: 0,
            cutShort: true,
            at: now,
            inProgress: true
        )
        record.save(defaults: defaults)
        return record
    }

    /// A sent segment is finished: its words already went into the field, so it stays queued as
    /// delivered and a later try stores its text in Verlauf only. A segment with no audio goes.
    static func finishSentSegment(
        jobID: String,
        fileName: String,
        document: UUID?,
        seconds: TimeInterval,
        framesWritten: Int64,
        at now: TimeInterval = Date().timeIntervalSince1970,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) {
        guard framesWritten > 0 else {
            clear(jobID: jobID, defaults: defaults)
            return
        }
        var record = defaults.flatMap { loadItem(jobID: jobID, defaults: $0) }
            ?? Self(jobID: jobID, fileName: fileName, document: document, seconds: seconds, cutShort: false, at: now)
        record.seconds = seconds
        record.cutShort = false
        record.inProgress = false
        record.delivered = true
        record.save(defaults: defaults)
    }

    /// Stores a keyboard dictation's text in the App Group spool. With `delivered: true` the
    /// recording and its queue entry may go only after the spool took it. With `delivered:
    /// false` the text is durable as an open keyboard draft (Verlauf spool plus the durable
    /// `KeyboardHeldDictation`), while the WAV and its queue entry stay protected until the
    /// keyboard has actually executed `insertText` and called `markDelivered`.
    /// Returns false when the spool refused it (a full disk): the recording and its entry stay
    /// for a later try, marked `delivered` if its text already went in.
    @discardableResult
    static func persistTranscript(
        _ entry: TellHistoryEntry,
        jobID: String,
        delivered: Bool,
        spool: TellDictationSpool = .shared,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) -> Bool {
        if spool.enqueue(entry) {
            if delivered {
                clear(jobID: jobID, defaults: defaults)
            } else if let defaults, var record = loadItem(jobID: jobID, defaults: defaults) {
                record.inProgress = false
                record.tryStartedAt = nil
                record.delivered = false
                record.spooled = true
                record.save(defaults: defaults)
            }
            return true
        }
        if let defaults, var record = loadItem(jobID: jobID, defaults: defaults) {
            record.inProgress = false
            record.tryStartedAt = nil
            record.attempts = (record.attempts ?? 0) + 1
            record.lastAttemptAt = Date().timeIntervalSince1970
            if delivered { record.delivered = true }
            record.spooled = false
            record.save(defaults: defaults)
        }
        return false
    }

    /// The keyboard executed `insertText` for this recording's draft: clean up its WAV and
    /// recovery entry once its Verlauf text was stored. If the spool was refused (a full disk),
    /// keep the recording marked delivered so a later recovery only stores its history and never
    /// inserts it twice.
    @discardableResult
    static func markDelivered(
        jobID: String,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) -> Bool {
        guard let defaults else { return false }
        guard var record = loadItem(jobID: jobID, defaults: defaults) else { return true }
        if record.spooled == false {
            record.inProgress = false
            record.tryStartedAt = nil
            record.delivered = true
            record.save(defaults: defaults)
            return false
        }
        clear(jobID: jobID, defaults: defaults)
        return true
    }

    /// Delivers a durable keyboard draft after `insertText` succeeded: stores its text in
    /// Verlauf (idempotent by recording job ID) and only then clears the WAV/queue entry.
    static func completeDelivery(
        of draft: KeyboardHeldDictation,
        spool: TellDictationSpool = .shared,
        defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)
    ) {
        guard let recordingID = draft.recordingID else { return }
        let entry = historyEntry(
            jobID: recordingID,
            text: draft.text,
            language: draft.language,
            seconds: draft.seconds ?? 0,
            createdAt: Date(timeIntervalSince1970: draft.finishedAt)
        )
        if !persistTranscript(entry, jobID: recordingID, delivered: true, spool: spool, defaults: defaults) {
            markDelivered(jobID: recordingID, defaults: defaults)
        }
    }

    /// What the keyboard says for a few seconds beside a dictation it offers that the keyboard
    /// closing cut short: where it stopped, and a concise confirmation that the recording was saved.
    static func note(stoppedAfter seconds: TimeInterval) -> (title: String, detail: String) {
        let whole = max(0, Int(seconds))
        let point = String(format: "%d:%02d", whole / 60, whole % 60)
        return (
            String(localized: "Stopped at \(point)"),
            String(localized: "Recording saved")
        )
    }
}
