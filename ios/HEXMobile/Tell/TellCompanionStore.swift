import Foundation
import Observation
import TellShared
import UIKit

/// Central companion store for Tell iOS Build 13:
/// - `Verlauf` (app + keyboard spool + Mac dictations)
/// - `Meetings` (1-lock privacy: `Standard` vs. `Lokal` / `POINT` / `Kunde`)
/// - `Wörter` (Wörterbuch synced into Hex's `CustomVocabularySettings` + Snippets)
/// - `Geräte-Sync` (`TellSync` D-017, 0 iCloud)
@MainActor
@Observable
final class TellCompanionStore {
    static let shared = TellCompanionStore()

    let historyStore: TellHistoryStore
    let meetingStore: TellMeetingStore
    let glossaryStore: TellGlossaryStore
    let snippetStore: TellSnippetStore
    let sync: TellSyncController
    let agents: MobileAgents

    private(set) var searchRevision = 0

    var history: [TellHistoryEntry] = [] {
        didSet {
            regroupHistory()
            searchRevision &+= 1
            publishRecentDictationsNow()
        }
    }
    /// `history` by day, made only when `history` or the day changes (never per frame in `TellVerlaufView.body`).
    private(set) var historyGroups: [TellDayGroup<TellHistoryEntry>] = []
    /// The day `historyGroups` was made on: „Heute“ and „Gestern“ are relative to it.
    @ObservationIgnored private var historyGroupsDay: Date?
    /// The clock the day titles follow (tests move it past midnight).
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored nonisolated(unsafe) private var dayChangeObservers: [NSObjectProtocol] = []
    var meetings: [TellMeeting] = [] {
        didSet {
            meetingLookup = Dictionary(meetings.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            searchRevision &+= 1
        }
    }
    /// Meeting lookup by ID for detail views and sync (O(1) instead of scanning the whole list
    /// on every `body` access).
    @ObservationIgnored private var meetingLookup: [String: TellMeeting] = [:]
    var glossary = TellGlossary() {
        didSet {
            wordRows = nil
            searchRevision &+= 1
        }
    }
    @ObservationIgnored private var wordRows: (locale: Locale, entries: [TellWordEntry])?
    var snippets: TellSnippetBook = TellSnippetBook() { didSet { searchRevision &+= 1 } }

    /// Why `Wörter` or the snippets on screen are not what is, or should be, on disk.
    enum StorageProblem: Equatable {
        /// The file exists but can't be read: nothing is written and nothing is synced until it can be.
        case unreadable
        /// The last change could not be written and was not kept.
        case notSaved
    }
    private(set) var glossaryProblem: StorageProblem?
    private(set) var snippetsProblem: StorageProblem?
    /// Whether this process has read `glossary.json` and `snippets.json`. Until then `glossary` and `snippets` are not
    /// what is stored, so they are never written or synced.
    @ObservationIgnored private var glossaryLoaded = true
    @ObservationIgnored private var snippetsLoaded = true
    /// Set to `true` during `--snap-state build13-*` so demo fixtures never overwrite user files.
    private(set) var isSnapshotFixture = false
    /// Reopen the suite after a locked launch. A private defaults store cannot reach the keyboard.
    @ObservationIgnored private let keyboardDefaults: () -> UserDefaults?
    /// Whether the keyboard has the current `history`. Until then every drain tries again.
    @ObservationIgnored private var recentDictationsPublished = false
    /// Meetings being summarized right now.
    private(set) var summarizingMeetingIDs: Set<String> = []

    /// Made per summary: Apple Intelligence can be switched on or off while Tell runs.
    @ObservationIgnored private let makeSummarizer: () -> TellMeetingSummarizer
    private enum LocalMeetings { case loaded, locked, damaged }
    /// Whether this process has read `meetings-local.json`. Until then the file is never replaced.
    @ObservationIgnored private var localMeetings = LocalMeetings.loaded
    /// Whether this process has read `meetings-local-pending.json`. Until then it is never overwritten or removed.
    @ObservationIgnored private var pendingLocalMeetings = LocalMeetings.loaded
    /// `meetings-locked-ids.json`, `nil` while it is unreadable. Nothing tells a `Standard` meeting from a locked one
    /// then, so `meetings-standard.json` is neither loaded nor replaced, and no meeting is synced in either direction.
    @ObservationIgnored private var lockedIDs: [String: String]? = [:]
    /// Whether this process has read `meetings-standard.json`. Until then it is never replaced and no meeting is synced:
    /// an unreadable file is not an empty one, and staging „no meetings“ would delete them on the other devices.
    @ObservationIgnored private var standardMeetings = LocalMeetings.loaded
    /// Meetings exist that `meetings` doesn't have yet: the iPhone was locked at launch, or the lock registry or
    /// `meetings-standard.json` is unreadable.
    var hasLockedLocalMeetings: Bool {
        lockedIDs == nil || localMeetings == .locked || pendingLocalMeetings == .locked || standardMeetings != .loaded
    }
    /// The `Lokal` label of a `Standard` meeting another device deleted (or made `POINT`) while this iPhone still had
    /// audio to transcribe: the recording stays here, the meeting never goes out again.
    static let removedOnMacLabel = "Vom Mac entfernt"

    /// A sync round that began before a meeting was deleted must not bring it back.
    @ObservationIgnored private var deletedMeetingIDs: Set<String> = []
    /// Meetings the Mac removed that left this iPhone (`meetings-removed-ids.json`, kept for good): a late copy with the
    /// same ID is never imported or exported again, also after a relaunch.
    @ObservationIgnored private var removedOnMacIDs: Set<String> = []
    /// Whether `meetings-removed-ids.json` was readable at its last read. Like the lock registry, an unreadable list
    /// keeps `meetings-standard.json` unloaded: a meeting the Mac removed must not come back meanwhile.
    @ObservationIgnored private var removedOnMacIDsReadable = true
    /// Set while a sync round's merged state is written, so those writes don't schedule another round.
    @ObservationIgnored private var isApplyingSync = false
    /// Called after a local change is saved (words, snippets, meetings); the app schedules a debounced sync.
    @ObservationIgnored var onLocalChange: (() -> Void)?
    /// Why the last summary of a meeting failed, by meeting ID (cleared on the next try).
    private(set) var summaryErrors: [String: String] = [:]

    init(
        historyStore: TellHistoryStore = TellHistoryStore(),
        meetingStore: TellMeetingStore = TellMeetingStore(),
        glossaryStore: TellGlossaryStore = TellGlossaryStore(),
        snippetStore: TellSnippetStore = TellSnippetStore(),
        sync: TellSyncController? = nil,
        agents: MobileAgents? = nil,
        makeSummarizer: (() -> TellMeetingSummarizer)? = nil,
        keyboardDefaults: (() -> UserDefaults?)? = nil
    ) {
        self.historyStore = historyStore
        self.meetingStore = meetingStore
        self.glossaryStore = glossaryStore
        self.snippetStore = snippetStore
        let controller = sync ?? TellSyncController()
        self.sync = controller
        self.agents = agents ?? MobileAgents(sync: controller.store, history: historyStore, meetings: meetingStore)
        let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.makeSummarizer = makeSummarizer ?? {
            isTesting ? TellMeetingSummarizer(enricher: ExtractiveEnricher()) : TellMeetingSummarizer()
        }

        self.keyboardDefaults = keyboardDefaults ?? {
            guard !isTesting, FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: TellAppGroup.identifier
            ) != nil else { return nil }
            return TellAppGroup.sharedGroupDefaults ?? UserDefaults(suiteName: TellAppGroup.identifier)
        }
        if !isTesting {
            reloadAll()
        }
        // Past midnight (or back after it), „Heute“ becomes „Gestern“ without waiting for a new dictation.
        dayChangeObservers = [Notification.Name.NSCalendarDayChanged, UIApplication.significantTimeChangeNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor in self?.regroupHistoryIfDayChanged() }
            }
        }
    }

    deinit {
        for observer in dayChangeObservers { NotificationCenter.default.removeObserver(observer) }
    }

    private func publishRecentDictationsNow() {
        guard !isSnapshotFixture else { return }
        recentDictationsPublished = KeyboardRecentDictations.publish(history, defaults: keyboardDefaults())
    }

    private func regroupHistory() {
        let today = now()
        historyGroups = TellDayGroup.make(history, date: \.createdAt, now: today)
        historyGroupsDay = Calendar.current.startOfDay(for: today)
    }

    /// Makes the day groups again when the calendar day moved on since they were made.
    func regroupHistoryIfDayChanged() {
        guard historyGroupsDay != Calendar.current.startOfDay(for: now()) else { return }
        regroupHistory()
    }

    var words: [TellWordEntry] {
        // Read the observable property even on a hit so SwiftUI tracks subsequent edits.
        let source = glossary
        let locale = Locale.current
        if let wordRows, wordRows.locale == locale { return wordRows.entries }
        let entries = TellWordEntry.list(source)
        wordRows = (locale, entries)
        return entries
    }

    func meeting(id: String) -> TellMeeting? {
        meetingLookup[id] ?? meetings.first { $0.id == id }
    }

    /// A menu can outlive its transcript row. Resolve both the lock and the text again on tap.
    func clipboardText(meetingID: String, turn: TellTranscriptTurn) -> String? {
        guard let locks = try? meetingStore.loadLockedIDs(), locks[meetingID] == nil,
              let current = meeting(id: meetingID), !current.isLocalOnly else { return nil }
        return current.transcript.first { $0.id == turn.id && $0.text == turn.text }?.text
    }

    func reloadAll() {
        guard !isSnapshotFixture else { return }
        refreshHistory()
        lockedIDs = try? meetingStore.loadLockedIDs()
        let removedIsReadable = refreshRemovedOnMacIDs()
        let rawStandard: [TellMeeting]
        if lockedIDs == nil || !removedIsReadable {
            // Read once both registries are readable again (`refreshLockRegistry`).
            standardMeetings = .locked
            rawStandard = []
        } else {
            rawStandard = loadStandardMeetings() ?? []
        }
        let stored = (loadLocalMeetings() ?? [])
            + (loadPendingLocalMeetings() ?? [])
            + rawStandard.filter { !removedOnMacIDs.contains($0.id) || lockedIDs?[$0.id] != nil }
                .map { honoringLocks($0, lockedIDs: lockedIDs ?? [:]) }
        meetings = TellMeetingStore.resolvingDuplicates(stored)
        // A copy that belongs to a `Lokal` meeting, or one the Mac removed, leaves the syncable file right away.
        if standardMeetings == .loaded, meetings.filter({ !$0.isLocalOnly }).count != rawStandard.count { persistMeetings() }
        retryPendingFolderDeletions()
        glossaryLoaded = false
        snippetsLoaded = false
        refreshGlossary()
        refreshSnippets()
    }

    private func refreshHistory() {
        // A locked launch could wipe the keyboard's recent items.
        // On a failed write keep showing the readable archive, with the spool still pending.
        guard let latest = (try? historyStore.ingestSpoolDurably()) ?? (try? historyStore.loadForMutation()) else { return }
        if latest != history {
            history = latest
        } else {
            regroupHistoryIfDayChanged()
            if !recentDictationsPublished { publishRecentDictationsNow() }
        }
    }

    func drainKeyboardSpool() {
        guard !isSnapshotFixture else { return }
        refreshHistory()
        // Tell comes to the front: a file that was unreadable at launch may be readable now.
        if !glossaryLoaded { refreshGlossary() }
        if !snippetsLoaded { refreshSnippets() }
    }

    /// Whether `glossary.json` is missing or readable, taking its words over if this process hasn't yet.
    @discardableResult
    private func refreshGlossary() -> Bool {
        guard !isSnapshotFixture else { return true }
        guard let stored = try? glossaryStore.loadForMutation() else {
            glossaryProblem = .unreadable
            return false
        }
        if glossaryProblem == .unreadable { glossaryProblem = nil }
        guard !glossaryLoaded else { return true }
        glossaryLoaded = true
        // Words the keyboard added on its own join the glossary first, so the mirror below never drops them.
        glossary = glossaryStore.adoptingKeyboardWords(stored)
        if glossary != stored {
            try? glossaryStore.save(glossary, defaults: glossaryStore.vocabularySuite.flatMap(UserDefaults.init(suiteName:)))
        }
        // „Wörter“ a sync or an older build wrote reach dictation without waiting for a save.
        TellGlossaryStore.mirrorToCustomVocabulary(glossary)
        return true
    }

    /// Whether `snippets.json` is missing or readable, taking its snippets over if this process hasn't yet.
    @discardableResult
    private func refreshSnippets() -> Bool {
        guard !isSnapshotFixture else { return true }
        guard let stored = try? snippetStore.loadForMutation() else {
            snippetsProblem = .unreadable
            return false
        }
        if snippetsProblem == .unreadable { snippetsProblem = nil }
        guard !snippetsLoaded else { return true }
        snippetsLoaded = true
        snippets = stored
        return true
    }

    /// Whether `glossary` and `snippets` may be synced. An unreadable file would go out as „all deleted“.
    func wordsReadyForSync() -> Bool {
        let glossaryReady = refreshGlossary()
        return refreshSnippets() && glossaryReady
    }

    // MARK: - Verlauf

    /// Returns whether the dictation is saved on disk; the caller keeps its recording until it is.
    /// `id` is the recording's stable Verlauf entry ID: a retry after a save that already landed
    /// (a crash between save and cleanup) merges into the same entry instead of adding a second.
    @discardableResult
    func recordDictation(
        id: String = UUID().uuidString,
        text: String,
        source: TellHistoryEntry.Source,
        language: String? = nil,
        durationSeconds: TimeInterval? = nil,
        shareable: Bool = false,
        createdAt: Date = Date()
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let entry = TellHistoryEntry(
            id: id,
            text: trimmed,
            createdAt: createdAt,
            source: source,
            language: language,
            durationSeconds: durationSeconds
        )
        if isSnapshotFixture {
            if !history.contains(where: { $0.id == id }) { history.insert(entry, at: 0) }
            return true
        }
        do {
            history = try historyStore.appendDurably(entry)
            if shareable, source == .app {
                agents.dictation(entry)
                if agents.settings.syncDictations { noteLocalChange() }
            }
            return true
        } catch {
            if !history.contains(where: { $0.id == id }) { history.insert(entry, at: 0) }
            return false
        }
    }

    /// Deletes a Verlauf entry and the partial recording kept for it: the audio first, the entry only once the audio
    /// is gone. Returns `false`, with the entry still shown, when the audio could not be deleted or `history.json`
    /// could not be written.
    @discardableResult
    func deleteHistory(_ entry: TellHistoryEntry, recordings: DictationRecordings = .shared) -> Bool {
        if isSnapshotFixture {
            history.removeAll { $0.id == entry.id }
            return true
        }
        do {
            try recordings.removeKeptPartial(historyEntryID: entry.id)
            history = try historyStore.remove(id: entry.id)
        } catch {
            return false
        }
        return true
    }

    /// Changes the text of one Verlauf entry (a word fixed by tapping it). `false` when `history.json` could not be
    /// read or written; the shown entry then stays as it was.
    @discardableResult
    func correctHistoryText(_ entry: TellHistoryEntry, to text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if isSnapshotFixture {
            guard let idx = history.firstIndex(where: { $0.id == entry.id }) else { return false }
            history[idx].text = trimmed
            return true
        }
        do {
            var entries = try historyStore.loadForMutation()
            guard let idx = entries.firstIndex(where: { $0.id == entry.id }) else { return false }
            entries[idx].text = trimmed
            try historyStore.save(entries)
            history = entries
            return true
        } catch {
            return false
        }
    }

    func copyHistoryText(_ text: String) {
        UIPasteboard.general.string = text
        KeyboardClipboardTracker().markOwnedCopy()
    }

    // MARK: - Wörterbuch & Snippets

    /// `false`, with `glossary` as it was, when the word is refused or could not be saved (`glossaryProblem`).
    @discardableResult
    func addTerm(_ raw: String) -> Bool {
        guard refreshGlossary() else { return false }
        var updated = glossary
        guard updated.addTerm(raw) else { return false }
        return persistGlossary(updated)
    }

    /// What onboarding's „Mauritz-Moment“ did with a word.
    enum RememberedWord: Equatable {
        /// Added (or its „gehört als“ added): the written form as it is now in `Wörter`.
        case saved(String)
        /// Already in `Wörter` exactly so: nothing changed.
        case alreadyKnown(String)
        /// Not kept: empty, too long, more than one line, or not saved (`glossaryProblem`).
        case invalid
    }

    /// One tap keeps a name or a word every app gets wrong (`Mauritz`), optionally with how
    /// dictation hears it (`Moritz`), in the same glossary `Wörter`, the keyboard and sync use.
    /// Saves once; a word that's already there only gains its alias.
    @discardableResult
    func rememberWord(_ rawTerm: String, heardAs rawHeard: String = "") -> RememberedWord {
        let term = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        let heard = rawHeard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard refreshGlossary() else { return .invalid }
        let known = glossary.terms.first { $0.caseInsensitiveCompare(term) == .orderedSame }
        var updated = glossary
        if known == nil {
            guard updated.addTerm(term) else { return .invalid }
        }
        let written = known ?? term
        if !heard.isEmpty, heard.caseInsensitiveCompare(written) != .orderedSame {
            _ = updated.setAlias(heard: heard, written: written)
        }
        guard updated != glossary else { return .alreadyKnown(written) }
        return persistGlossary(updated) ? .saved(written) : .invalid
    }

    func removeWord(_ entry: TellWordEntry) {
        guard refreshGlossary() else { return }
        var updated = glossary
        updated.removeTerm(entry.written)
        persistGlossary(updated)
    }

    @discardableResult
    func setAlias(heard: String, written: String) -> Bool {
        guard refreshGlossary() else { return false }
        var updated = glossary
        guard updated.setAlias(heard: heard, written: written) else { return false }
        return persistGlossary(updated)
    }

    func removeAlias(heard: String) {
        guard refreshGlossary() else { return }
        var updated = glossary
        updated.removeAlias(heard: heard)
        persistGlossary(updated)
    }

    /// `false`, with `snippets` as they were, when the snippet is refused or could not be saved (`snippetsProblem`).
    @discardableResult
    func addSnippet(trigger: String, text: String) -> Bool {
        guard refreshSnippets() else { return false }
        var updated = snippets
        guard updated.add(trigger: trigger, text: text) else { return false }
        return persistSnippets(updated)
    }

    func removeSnippet(_ snippet: TellSnippet) {
        guard refreshSnippets() else { return }
        var updated = snippets
        updated.remove(id: snippet.id)
        persistSnippets(updated)
    }

    // MARK: - Meetings (1-Lock Privacy System U5)

    /// Upserts and saves; `false` when the save failed (the meeting stays in memory and goes out
    /// with the next save, its recording is rescued on the next launch).
    @discardableResult
    func addMeeting(_ added: TellMeeting) -> Bool {
        (try? commitMeeting(added)) != nil
    }

    /// Upserts and saves durably, throwing when the meeting is not on disk (Build 21 P0 #4).
    /// The recorder only reports "Meeting gesichert" after this returned.
    func commitMeeting(_ added: TellMeeting) throws {
        let meeting = honoringLocks(added, lockedIDs: refreshLockRegistry() ?? [:])
        if let idx = meetings.firstIndex(where: { $0.id == meeting.id }) {
            meetings[idx] = meeting
        } else {
            meetings.insert(meeting, at: 0)
        }
        meetings.sort { $0.start > $1.start }
        try persistMeetingsThrowing()
        if !isSnapshotFixture { agents.completed(meeting) }
    }

    /// Records a running meeting's `Lokal` lock in the durable registry before the UI shows it
    /// (Build 21 P0 #2). Throws when the registry could not be written.
    func recordLocalLock(meetingID: String, label: String) throws {
        guard !isSnapshotFixture else { return }
        try meetingStore.recordManualLock(meetingID: meetingID, label: label)
        refreshLockRegistry()
    }

    /// The `Lokal` label the durable registry holds for `meetingID`, if any.
    func localLockLabel(meetingID: String) -> String? {
        refreshLockRegistry()?[meetingID]
    }

    /// Strictness is one-way (`Standard` → `Lokal`): once locked to `Lokal`, a meeting never leaves the iPhone.
    /// Returns `false`, with the meeting and its lock exactly as before, when the lock could not be saved.
    @discardableResult
    func lockMeeting(id: String, label: String?) -> Bool {
        guard let idx = meetings.firstIndex(where: { $0.id == id }) else { return false }
        let cleaned = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = (cleaned?.isEmpty == false) ? cleaned! : "Lokal"
        // Durable first (readable on locked launches, independent of any audio folder), origin `.manual` and label
        // together: set by the person, never releasable as a crash-recovery lock. Only then does the UI show it.
        if !isSnapshotFixture {
            do {
                try meetingStore.recordManualLock(meetingID: id, label: finalLabel)
            } catch {
                return false
            }
        }
        meetings[idx].isLocalOnly = true
        meetings[idx].localLabel = finalLabel
        // The recording carries the lock too when present.
        if let folder = audioFolder(of: meetings[idx]), var manifest = TellAudioSpool.readManifest(in: folder) {
            manifest.isLocalOnly = true
            manifest.localLabel = finalLabel
            try? TellAudioSpool.writeManifest(manifest, in: folder)
        }
        persistMeetings()
        return true
    }

    private func audioFolder(of meeting: TellMeeting) -> URL? {
        meeting.audioDirectoryName.flatMap(audioFolder(named:))
    }

    private func audioFolder(named name: String) -> URL? {
        guard !name.isEmpty, name == (name as NSString).lastPathComponent, !["/", ".", ".."].contains(name) else { return nil }
        return meetingStore.audioRoot.appendingPathComponent(name, isDirectory: true)
    }

    /// Reads the lock registry and `meetings-removed-ids.json` anew. Once both and `meetings-standard.json` are readable
    /// again, the `Standard` meetings left out meanwhile come back.
    @discardableResult
    private func refreshLockRegistry() -> [String: String]? {
        guard !isSnapshotFixture else { return [:] }
        lockedIDs = try? meetingStore.loadLockedIDs()
        let removedIsReadable = refreshRemovedOnMacIDs()
        if let lockedIDs, removedIsReadable, standardMeetings != .loaded, let stored = loadStandardMeetings() {
            // A removed meeting kept here for its audio carries a lock and stays, as `Lokal`.
            let left = stored.filter { !deletedMeetingIDs.contains($0.id) && (!removedOnMacIDs.contains($0.id) || lockedIDs[$0.id] != nil) }
            meetings = TellMeetingStore.resolvingDuplicates(
                (meetings + left).map { honoringLocks($0, lockedIDs: lockedIDs) }
            )
        }
        return lockedIDs
    }

    /// Reads `meetings-removed-ids.json` anew; `false` while it is unreadable (then no meeting is synced either way).
    @discardableResult
    private func refreshRemovedOnMacIDs() -> Bool {
        guard !isSnapshotFixture else { return true }
        guard let removed = try? meetingStore.loadRemovedIDs() else {
            removedOnMacIDsReadable = false
            return false
        }
        removedOnMacIDs.formUnion(removed)
        removedOnMacIDsReadable = true
        return true
    }

    /// Reads `meetings-standard.json`; `nil` (with the file kept as it is) unless it is missing or readable.
    private func loadStandardMeetings() -> [TellMeeting]? {
        do {
            let stored = try meetingStore.loadRawStandardThrowing()
            standardMeetings = .loaded
            return stored
        } catch {
            standardMeetings = error is DecodingError ? .damaged : .locked
            return nil
        }
    }

    /// Crash recovery locked a meeting on its own (fail closed, „Wiederhergestellt“). Only such a lock can later be
    /// released with „Für Abgleich freigeben“.
    func recordRecoveredLock(meetingID: String, label: String = TellAudioSpool.recoveredLocalFallbackLabel) throws {
        guard !isSnapshotFixture else { return }
        try meetingStore.recordRecoveredLock(meetingID: meetingID, label: label)
        refreshLockRegistry()
    }

    private func honoringLocks(_ meeting: TellMeeting, lockedIDs: [String: String]) -> TellMeeting {
        guard !meeting.isLocalOnly else { return meeting }
        if let label = lockedIDs[meeting.id] {
            var locked = meeting
            locked.isLocalOnly = true
            locked.localLabel = label.isEmpty ? "Lokal" : label
            return locked
        }
        guard let folder = audioFolder(of: meeting), let manifest = TellAudioSpool.readManifest(in: folder),
              manifest.isLocalOnly else { return meeting }
        var locked = meeting
        locked.isLocalOnly = true
        locked.localLabel = manifest.localLabel ?? "Lokal"
        return locked
    }

    enum SummaryOutcome: Equatable, Sendable {
        case saved
        /// The transcript holds nothing a summary could be made of.
        case tooShort
        /// Summarizing or saving failed; the message says what, in plain German.
        case failed(String)
    }

    static let summaryFailedMessage = "Die Zusammenfassung ist gerade nicht gelungen. Versuche es gleich noch einmal."
    static let summarySaveFailedMessage = "Die Zusammenfassung ließ sich nicht sichern. Bitte freien Speicher prüfen."

    /// Writes structured notes for a meeting on this iPhone. Returns `false` when nothing was saved.
    @discardableResult
    func summarizeMeeting(id: String) async -> Bool {
        await summarize(id: id) == .saved
    }

    /// Like `summarizeMeeting`, telling a transcript that is too short apart from a real failure.
    func summarize(id: String) async -> SummaryOutcome {
        guard let meeting = meetings.first(where: { $0.id == id }), !meeting.transcript.isEmpty else { return .tooShort }
        guard summarizingMeetingIDs.insert(id).inserted else { return .failed(Self.summaryFailedMessage) }
        defer { summarizingMeetingIDs.remove(id) }
        summaryErrors[id] = nil

        let summary: TellMeetingSummary
        do {
            summary = try await makeSummarizer().summarize(meeting)
        } catch {
            summaryErrors[id] = Self.summaryFailedMessage
            return .failed(Self.summaryFailedMessage)
        }
        guard !summary.isEmpty else { return .tooShort }
        // The transcript changed meanwhile: this summary belongs to another text.
        guard let idx = meetings.firstIndex(where: { $0.id == id }),
              meetings[idx].transcript == meeting.transcript else {
            summaryErrors[id] = Self.summaryFailedMessage
            return .failed(Self.summaryFailedMessage)
        }
        let previous = meetings[idx]
        if meetings[idx].generatedTitle == nil, let folder = audioFolder(of: meetings[idx]),
           let manifest = TellAudioSpool.readManifest(in: folder), manifest.meetingID == id,
           manifest.title == nil, manifest.calendarEventID == nil {
            meetings[idx].generatedTitle = TellMeetingRecorder.defaultMeetingTitle(
                at: manifest.startedAt, isLocalOnly: manifest.isLocalOnly, localLabel: manifest.localLabel)
        }
        meetings[idx].applySuggestedTitle(from: summary)
        meetings[idx].summary = summary
        meetings[idx].openItems = summary.todos.count
        do {
            try persistMeetingsThrowing()
        } catch {
            if let current = meetings.firstIndex(where: { $0.id == id }) { meetings[current] = previous }
            summaryErrors[id] = Self.summarySaveFailedMessage
            return .failed(Self.summarySaveFailedMessage)
        }
        return .saved
    }

    // MARK: - Crash-Recovered Lock („Wiederhergestellt“)

    /// Whether `meeting`'s only lock is the one crash recovery set on its own: its origin in the registry is
    /// `.recovered` (a label someone typed, even „Wiederhergestellt“, never counts), and the meeting, the registry and
    /// its recording all still say `Wiederhergestellt`. A recording manifest that exists but can't be read refuses.
    func canReleaseRecoveredLock(_ meeting: TellMeeting) -> Bool {
        let fallback = TellAudioSpool.recoveredLocalFallbackLabel
        guard meeting.isLocalOnly, TellMeeting.plainLocalLabel(meeting.localLabel) == fallback else { return false }
        guard let registry = refreshLockRegistry(),
              (try? meetingStore.loadLockOrigins())?[meeting.id] == .recovered else { return false }
        if let label = registry[meeting.id], TellMeeting.plainLocalLabel(label) != fallback { return false }
        if let folder = audioFolder(of: meeting) {
            let data: Data?
            do {
                data = try TellMeetingStore.readIfPresent(folder.appendingPathComponent(TellAudioSpool.manifestFilename))
            } catch {
                return false
            }
            if let data {
                guard let manifest = try? JSONDecoder.tell.decode(TellAudioSpool.Manifest.self, from: data) else { return false }
                if manifest.isLocalOnly, TellMeeting.plainLocalLabel(manifest.localLabel) != fallback { return false }
            }
        }
        return true
    }

    /// „Für Abgleich freigeben“: makes a crash-recovered `Wiederhergestellt` meeting `Standard` again, on
    /// the person's explicit word. Refuses any other lock. Returns `false`, with the lock in place, when a
    /// step could not be saved.
    @discardableResult
    func releaseRecoveredLock(id: String) -> Bool {
        guard !isSnapshotFixture,
              let idx = meetings.firstIndex(where: { $0.id == id }),
              canReleaseRecoveredLock(meetings[idx]),
              localMeetings == .loaded, pendingLocalMeetings == .loaded else { return false }
        let previous = meetings
        let folder = audioFolder(of: meetings[idx])
        let previousManifest = folder.flatMap { TellAudioSpool.readManifest(in: $0) }
        let label = meetings[idx].localLabel ?? TellAudioSpool.recoveredLocalFallbackLabel
        func restoreLock() {
            if let folder, let previousManifest { try? TellAudioSpool.writeManifest(previousManifest, in: folder) }
            // Restore the original kind of lock if a later archive write failed.
            try? meetingStore.recordRecoveredLock(meetingID: id, label: label)
            meetings = previous
            try? persistMeetingsThrowing()
        }
        do {
            try meetingStore.stageConfirmedRelease(meetings[idx])
            if let folder, var manifest = previousManifest, manifest.isLocalOnly {
                manifest.isLocalOnly = false
                manifest.localLabel = nil
                try TellAudioSpool.writeManifest(manifest, in: folder)
            }
            try meetingStore.removeLockedID(id)
            refreshLockRegistry()
            guard let current = meetings.firstIndex(where: { $0.id == id }) else { throw TellMeetingStoreError.localStorageUnavailable }
            meetings[current].isLocalOnly = false
            meetings[current].localLabel = nil
            try persistMeetingsThrowing()
        } catch {
            restoreLock()
            return false
        }
        return true
    }

    /// Brings back `Lokal` meetings that were still encrypted when Tell launched on a locked iPhone.
    func restoreLockedMeetingsIfPossible() {
        refreshLockRegistry()
        var restored: [TellMeeting] = []
        if localMeetings != .loaded, let stored = loadLocalMeetings() {
            restored.append(contentsOf: stored)
        }
        if pendingLocalMeetings != .loaded, let pending = loadPendingLocalMeetings() {
            restored.append(contentsOf: pending)
        }
        guard !restored.isEmpty || (localMeetings == .loaded && pendingLocalMeetings == .loaded) else { return }
        // The stored meeting wins over an entry that launch recovery rebuilt from its audio alone.
        meetings = TellMeetingStore.resolvingDuplicates(restored.filter { !deletedMeetingIDs.contains($0.id) } + meetings)
        persistMeetings()
    }

    /// Reads `meetings-local.json` once; `nil` keeps the file protected from being replaced.
    private func loadLocalMeetings() -> [TellMeeting]? {
        do {
            let stored = try meetingStore.loadLocal()
            localMeetings = .loaded
            return stored
        } catch {
            localMeetings = error is DecodingError ? .damaged : .locked
            return nil
        }
    }

    /// Reads `meetings-local-pending.json` explicitly; `nil` keeps an unreadable/damaged file intact.
    private func loadPendingLocalMeetings() -> [TellMeeting]? {
        do {
            let stored = try meetingStore.loadPendingLocal()
            pendingLocalMeetings = .loaded
            return stored
        } catch {
            pendingLocalMeetings = error is DecodingError ? .damaged : .locked
            return nil
        }
    }

    /// Deletes the meeting and its recording. Returns `false`, and keeps both, whenever persistence or recording
    /// removal fails so a meeting can never silently reappear on the next launch.
    @discardableResult
    func deleteMeeting(id: String) -> Bool {
        // `meetings-standard.json` keeps what it holds until the lock registry is readable.
        guard refreshLockRegistry() != nil else { return false }
        guard let idx = meetings.firstIndex(where: { $0.id == id }) else { return true }
        let removed = meetings[idx]
        if !isSnapshotFixture && removed.isLocalOnly && (localMeetings != .loaded || pendingLocalMeetings != .loaded) {
            return false
        }
        let previousMeetings = meetings
        meetings.remove(at: idx)
        if !isSnapshotFixture {
            do {
                try persistMeetingsThrowing()
            } catch {
                meetings = previousMeetings
                try? persistMeetingsThrowing()
                return false
            }
            if let folder = audioFolder(of: removed), FileManager.default.fileExists(atPath: folder.path) {
                do {
                    try FileManager.default.removeItem(at: folder)
                } catch {
                    meetings = previousMeetings
                    try? persistMeetingsThrowing()
                    return false
                }
            }
        }
        deletedMeetingIDs.insert(id)
        return true
    }

    /// Merges per-chunk turns into the transcript (Build 21 P1 #6/#7): a turn is replaced only by a
    /// turn from the same chunk (same `chunkID` or ID), so a chunk that failed on retry keeps its
    /// earlier text and a pre-roll and chunk 1 that both show `00:00` never replace each other.
    /// Only a turn from before Build 21 (no chunk, an ID not made from this meeting's chunks) is
    /// replaced by its timestamp. `completed` clears `needsTranscription` only together with a
    /// successful save; returns whether the transcript is on disk.
    @discardableResult
    func mergeMeetingTranscript(id: String, chunkTurns: [TellTranscriptTurn], completed: Bool) -> Bool {
        guard let idx = meetings.firstIndex(where: { $0.id == id }) else { return false }
        let ids = Set(chunkTurns.map(\.id))
        let chunkIDs = Set(chunkTurns.compactMap(\.chunkID))
        let timestamps = Set(chunkTurns.map(\.timestamp))
        let kept = meetings[idx].transcript.filter { turn in
            if ids.contains(turn.id) { return false }
            if let chunkID = turn.chunkID { return !chunkIDs.contains(chunkID) }
            let isLegacy = !turn.id.hasPrefix("\(id)-")
            return !(isLegacy && timestamps.contains(turn.timestamp))
        }
        let merged = (kept + chunkTurns).enumerated().sorted { lhs, rhs in
            let l = TellMeetingMarker.seconds(fromTimestamp: lhs.element.timestamp)
            let r = TellMeetingMarker.seconds(fromTimestamp: rhs.element.timestamp)
            if l != r { return l < r }
            let lo = lhs.element.chunkOrder, ro = rhs.element.chunkOrder
            return lo != ro ? lo < ro : lhs.offset < rhs.offset
        }.map(\.element)
        if !merged.isEmpty || completed {
            replaceTranscript(at: idx, with: merged)
        }
        let wasPending = meetings[idx].needsTranscription
        let previousMeta = meetings[idx].syncMeta
        if completed {
            meetings[idx].needsTranscription = false
            // Only local transcription changes completion metadata. Preserve imported Mac records byte for byte.
            if wasPending, let m = meetings[idx].agentMeeting {
                meetings[idx].syncMeta = MeetingDatabase.record(m).meta
            }
        }
        do {
            try persistMeetingsThrowing()
            if completed, !isSnapshotFixture { agents.completed(meetings[idx]) }
            return true
        } catch {
            // Not on disk: the meeting still needs its transcription, also in memory.
            if completed, let current = meetings.firstIndex(where: { $0.id == id }) {
                meetings[current].needsTranscription = wasPending
                meetings[current].syncMeta = previousMeta
            }
            return false
        }
    }

    func updateMeetingTranscript(id: String, transcript: [TellTranscriptTurn], completed: Bool = true) {
        guard let idx = meetings.firstIndex(where: { $0.id == id }) else { return }
        if !transcript.isEmpty || completed {
            replaceTranscript(at: idx, with: transcript)
        }
        if completed {
            meetings[idx].needsTranscription = false
        }
        persistMeetingsSoon()
    }

    // MARK: - Sync Merge (Never touches Lokal meetings!)

    /// What may leave this iPhone. `nil` while the lock registry is unreadable: no sync then, as an empty list would
    /// delete the meetings on the other devices.
    func meetingsForSync() -> [TellMeeting]? {
        guard let lockedIDs = refreshLockRegistry(), standardMeetings == .loaded, refreshRemovedOnMacIDs() else { return nil }
        return meetings.filter { !$0.isLocalOnly && lockedIDs[$0.id] == nil && !removedOnMacIDs.contains($0.id) }
    }

    /// Applies a merged sync round. Throws, with memory and disk as they were, when anything could not be saved:
    /// the round's replica is then not saved either, so nothing is booked as applied that isn't on disk.
    /// `baseline` is the syncable state this round staged. With it, a meeting edited here during the round is left
    /// as it is (it goes out next round), and a meeting the round no longer holds (deleted or made `Lokal` on another
    /// device) leaves this iPhone too. `Lokal` meetings are never read, changed or removed here.
    func applySyncedData(
        glossary syncedGlossary: LocalGlossaryData,
        snippets syncedSnippets: [SyncSnippet],
        meetings syncedMeetings: [SyncMeeting] = [],
        meetingNotes: [SyncMeetingNote],
        baseline: [TellMeeting]? = nil
    ) throws {
        guard !isSnapshotFixture else { return }
        // Merge ONLY Standard meetings & notes; local meetings are never overwritten or synced, also not while only the
        // lock registry knows them (`meetings-local.json` is still encrypted).
        guard let lockedIDs = refreshLockRegistry(), standardMeetings == .loaded, refreshRemovedOnMacIDs() else {
            throw TellMeetingStoreError.localStorageUnavailable
        }
        guard wordsReadyForSync() else { throw TellMeetingStoreError.localStorageUnavailable }

        let previousGlossary = glossary
        let previousSnippets = snippets
        let previousMeetings = meetings
        isApplyingSync = true
        defer { isApplyingSync = false }

        var mergedGlossary = glossary
        mergedGlossary.replace(with: syncedGlossary, syncedAt: Date())

        var updatedBook = TellSnippetBook()
        for item in syncedSnippets {
            let uuid = UUID(uuidString: item.id) ?? UUID()
            updatedBook.snippets.append(
                TellSnippet(
                    id: uuid,
                    trigger: item.trigger,
                    text: item.text,
                    updatedAt: Date(timeIntervalSince1970: item.updated)
                )
            )
        }
        updatedBook.snippets.sort {
            $0.trigger.localizedCaseInsensitiveCompare($1.trigger) == .orderedAscending
        }

        let applied = applySyncedMeetings(
            syncedMeetings,
            notes: meetingNotes,
            baseline: baseline,
            lockedIDs: lockedIDs
        )
        let changedMeetings = meetings != previousMeetings

        do {
            // Before `meetings-standard.json` changes: locks and Mac-removed IDs are committed together in one atomic
            // write-ahead file and reconciled into both registries, so a crash in between never restores a removed meeting.
            if !applied.locks.isEmpty || !applied.removedIDs.isEmpty {
                try meetingStore.recordSyncTombstones(locks: applied.locks, removedIDs: applied.removedIDs)
                removedOnMacIDs.formUnion(applied.removedIDs)
            }
            if !applied.removedFolders.isEmpty {
                var pending = try meetingStore.loadPendingFolderDeletions()
                for (id, folder) in applied.removedFolders { pending[id] = folder.lastPathComponent }
                try meetingStore.savePendingFolderDeletions(pending)
            }
            if mergedGlossary != previousGlossary {
                try glossaryStore.save(mergedGlossary)
                glossary = mergedGlossary
            }
            if updatedBook != previousSnippets {
                try snippetStore.save(updatedBook)
                snippets = updatedBook
            }
            if changedMeetings {
                meetings.sort { $0.start > $1.start }
                try persistMeetingsThrowing()
            }
        } catch {
            if glossary != previousGlossary {
                try? glossaryStore.save(previousGlossary)
                glossary = previousGlossary
            }
            if snippets != previousSnippets {
                try? snippetStore.save(previousSnippets)
                snippets = previousSnippets
            }
            meetings = previousMeetings
            throw error
        }
        // The recording carries the lock too (best effort: the registry already holds it).
        for id in applied.locks.keys {
            guard let meeting = meetings.first(where: { $0.id == id }), let folder = audioFolder(of: meeting),
                  var manifest = TellAudioSpool.readManifest(in: folder) else { continue }
            manifest.isLocalOnly = true
            manifest.localLabel = Self.removedOnMacLabel
            try? TellAudioSpool.writeManifest(manifest, in: folder)
        }
        // Recordings of meetings the round removed go once the meeting list without them is on disk; a folder that
        // can't be removed now stays booked and goes on the next launch or round.
        retryPendingFolderDeletions()
    }

    /// Called on launch/foreground while capture is idle. Only completed, checkpointed recordings
    /// can expire. A locked phone, unresolved write or missing file leaves recovery untouched.
    func expireTranscribedAudio(now: Date, excluding: Set<String> = []) {
        guard !isSnapshotFixture, standardMeetings == .loaded, localMeetings == .loaded, pendingLocalMeetings == .loaded else { return }
        let fm = FileManager.default
        var changed = false
        for i in meetings.indices {
            let m = meetings[i]
            guard !excluding.contains(m.id), !m.needsTranscription, !m.transcript.isEmpty,
                  let folder = audioFolder(of: m),
                  let manifest = TellAudioSpool.readManifest(in: folder), manifest.meetingID == m.id,
                  manifest.state == .completed, !manifest.needsTranscription,
                  // A phone call pauses capture. A stalled microphone or overflow still needs review.
                  manifest.gaps?.allSatisfy({ $0.reason == .interruption }) != false,
                  let start = manifest.audioRetentionStart, now.timeIntervalSince(start) >= m.privacyProfile.capabilities.audioRetention,
                  let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
                  let checkpoints = try? TellTranscriptCheckpoints.load(in: folder) else { continue }
            let wavs = files.filter { $0.pathExtension == "wav" }
            guard wavs.count == m.audioChunkCount, wavs.count == checkpoints.chunks.count,
                  checkpoints.chunks.values.contains(where: { !$0.text.isEmpty }),
                  files.count == wavs.count + 2, // manifest and checkpoints only, no partials or new files
                  wavs.allSatisfy({ url in
                      guard let entry = checkpoints.chunks[url.lastPathComponent],
                            TellAudioSpool.verifiedWavSampleCount(at: url) == entry.sampleCount else { return false }
                      let id = url.deletingPathExtension().lastPathComponent
                      return entry.text.isEmpty || m.transcript.contains { $0.chunkID == id && $0.text == entry.text }
                  }) else { continue }
            do { try fm.removeItem(at: folder) } catch { continue }
            meetings[i].audioDirectoryName = nil
            meetings[i].audioChunkCount = 0
            changed = true
        }
        if changed { persistMeetings() }
    }

    /// Deletes recording folders booked after a sync round removed their meeting. A meeting that is on this iPhone
    /// (again) keeps its folder; nothing runs while a meetings file is unread.
    func retryPendingFolderDeletions() {
        guard !isSnapshotFixture, standardMeetings == .loaded, localMeetings == .loaded, pendingLocalMeetings == .loaded,
              let pending = try? meetingStore.loadPendingFolderDeletions(), !pending.isEmpty else { return }
        var left = pending
        for (id, name) in pending {
            guard !meetings.contains(where: { $0.id == id }), let folder = audioFolder(named: name) else {
                left[id] = nil
                continue
            }
            do {
                try FileManager.default.removeItem(at: folder)
                left[id] = nil
            } catch CocoaError.fileNoSuchFile {
                left[id] = nil
            } catch {
                // Stays booked.
            }
        }
        if left != pending { try? meetingStore.savePendingFolderDeletions(left) }
    }

    /// Recording folders a sync round removed whose deletion is still pending: never recovered at launch. `nil` while
    /// the booking can't be read (launch recovery then waits).
    func foldersPendingDeletion() -> [URL]? {
        guard !isSnapshotFixture else { return [] }
        guard let pending = try? meetingStore.loadPendingFolderDeletions() else { return nil }
        return pending.values.compactMap(audioFolder(named:))
    }

    /// Upserts and removes Standard meetings in memory. Returns every ID the merged state dropped (also one already gone
    /// here or kept for its audio), the recording folders of removed meetings and the `Lokal` locks for meetings kept
    /// because their audio still waits for transcription.
    private func applySyncedMeetings(
        _ syncedMeetings: [SyncMeeting],
        notes meetingNotes: [SyncMeetingNote],
        baseline: [TellMeeting]?,
        lockedIDs: [String: String]
    ) -> (removedIDs: Set<String>, removedFolders: [(id: String, folder: URL)], locks: [String: String]) {
        func accepts(_ id: String) -> Bool {
            !deletedMeetingIDs.contains(id) && !removedOnMacIDs.contains(id) && lockedIDs[id] == nil
        }
        let base = baseline.map { TellMeetingStore.byID($0) }
        /// What changed here since the round staged: re-applied on top of what the round brings.
        func localEdit(_ id: String) -> (staged: TellMeeting, local: TellMeeting)? {
            guard let staged = base?[id], let local = meetings.first(where: { $0.id == id }), local != staged else { return nil }
            return (staged, local)
        }
        /// Created here during the round (not staged): left as it is for the next round.
        func createdDuringRound(_ id: String) -> Bool {
            guard let base else { return false }
            return base[id] == nil && meetings.contains { $0.id == id }
        }
        func reapplyLocalEdit(_ edit: (staged: TellMeeting, local: TellMeeting)?, at idx: Int) {
            guard let edit else { return }
            meetings[idx] = TellMeetingSync.reapplyingLocalEdits(from: edit.staged, to: edit.local, onto: meetings[idx])
        }
        let incoming = Dictionary(
            syncedMeetings.filter { SyncReplica.isSyncable($0.profile) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let notesByMeeting = Dictionary(
            grouping: meetingNotes.filter { SyncReplica.isSyncable($0.profile) },
            by: \.meetingID
        )

        for (id, sm) in incoming.sorted(by: { $0.key < $1.key }) where accepts(id) && !createdDuringRound(id) {
            let segments = TellMeetingSync.syncSegments(sm.segments)
            let turns = TellMeetingSync.turns(from: segments, meetingID: sm.id)
            let incomingNotes = TellMeetingSync.incomingNotes(notesByMeeting[id] ?? [], meetingID: id)
            if let idx = meetings.firstIndex(where: { $0.id == id }) {
                guard !meetings[idx].isLocalOnly else { continue }
                let edit = localEdit(id)
                meetings[idx].title = sm.title
                meetings[idx].start = Date(timeIntervalSince1970: sm.started)
                if !turns.isEmpty || meetings[idx].syncSegments != nil {
                    // Unchanged turns keep this iPhone's IDs, chunk IDs and summary.
                    if !TellMeetingSync.sameContent(meetings[idx].transcript, turns) {
                        replaceTranscript(at: idx, with: turns)
                    }
                    meetings[idx].syncSegments = segments
                }
                meetings[idx].syncMeta = sm.meta
                meetings[idx].syncProfile = sm.profile
                meetings[idx].syncStarted = sm.started
                meetings[idx].syncNotes = incomingNotes.synced
                meetings[idx].notes = incomingNotes.lines
                reapplyLocalEdit(edit, at: idx)
            } else {
                meetings.append(
                    TellMeeting(
                        id: sm.id,
                        title: sm.title,
                        start: Date(timeIntervalSince1970: sm.started),
                        duration: Self.duration(of: segments),
                        isLocalOnly: false,
                        notes: incomingNotes.lines,
                        transcript: turns,
                        syncMeta: sm.meta,
                        syncNotes: incomingNotes.synced,
                        syncSegments: segments,
                        syncProfile: sm.profile,
                        syncStarted: sm.started
                    )
                )
            }
        }

        // Notes without a meeting entry (note-only clients before D-019).
        for (id, notes) in notesByMeeting where incoming[id] == nil && accepts(id) && !createdDuringRound(id) {
            guard let first = notes.first else { continue }
            let incomingNotes = TellMeetingSync.incomingNotes(notes, meetingID: id)
            if let idx = meetings.firstIndex(where: { $0.id == id }) {
                guard !meetings[idx].isLocalOnly else { continue }
                let edit = localEdit(id)
                // A meeting the round still holds notes for is not deleted below.
                meetings[idx].title = first.title
                meetings[idx].syncNotes = incomingNotes.synced
                meetings[idx].notes = incomingNotes.lines
                reapplyLocalEdit(edit, at: idx)
            } else {
                meetings.append(
                    TellMeeting(
                        id: id,
                        title: first.title,
                        start: Date(),
                        duration: 1800,
                        isLocalOnly: false,
                        notes: incomingNotes.lines,
                        syncNotes: incomingNotes.synced
                    )
                )
            }
        }

        // Tombstones: staged this round, gone from the merged state (deleted, or made `POINT`/`Kunde`, elsewhere).
        // Handled before any local edit counts: an edit made here meanwhile never sends the meeting out again.
        guard let base else { return ([], [], [:]) }
        var removedIDs: Set<String> = []
        var removedFolders: [(id: String, folder: URL)] = []
        var locks: [String: String] = [:]
        for (id, staged) in base.sorted(by: { $0.key < $1.key }) where incoming[id] == nil && notesByMeeting[id] == nil {
            // Barred for good whatever happens to it here (already deleted, kept for its audio, locked meanwhile):
            // a late copy with this ID is never imported or exported again, also after a relaunch.
            removedIDs.insert(id)
            guard let idx = meetings.firstIndex(where: { $0.id == id }) else { continue }
            let meeting = meetings[idx]
            guard !meeting.isLocalOnly, lockedIDs[id] == nil else { continue }
            let transcriptArrivedMeanwhile = !TellMeetingSync.sameContent(meeting.transcript, staged.transcript)
            if staged.needsTranscription || meeting.needsTranscription || transcriptArrivedMeanwhile {
                // Its audio waited for (or just gave) a transcript: kept here, locked to this iPhone for good, never
                // exported again.
                meetings[idx].isLocalOnly = true
                meetings[idx].localLabel = Self.removedOnMacLabel
                locks[id] = Self.removedOnMacLabel
                continue
            }
            meetings.remove(at: idx)
            if let folder = audioFolder(of: meeting) { removedFolders.append((id, folder)) }
        }
        return (removedIDs, removedFolders, locks)
    }

    private static func duration(of segments: [TellSyncSegment]) -> TimeInterval? {
        guard let end = segments.map(\.end).max(), end > 0 else { return nil }
        return end
    }

    // MARK: - Snapshot Fixture Loading (In-Memory Only)

    func loadSnapshotFixture(
        history: [TellHistoryEntry],
        meetings: [TellMeeting],
        glossary: TellGlossary,
        snippets: TellSnippetBook,
        syncKey: SyncKey? = nil
    ) {
        isSnapshotFixture = true
        self.history = history
        self.meetings = meetings
        self.glossary = glossary
        self.snippets = snippets
        if let syncKey {
            sync.applySnapshotFixture(key: syncKey, syncedAt: Date().addingTimeInterval(-180))
        }
    }

    /// Saves `updated` and only then shows it. `false`, with memory and disk as they were, when it could not be written.
    @discardableResult
    private func persistGlossary(_ updated: TellGlossary) -> Bool {
        if !isSnapshotFixture {
            do {
                try glossaryStore.save(updated)
            } catch {
                glossaryProblem = .notSaved
                return false
            }
        }
        glossary = updated
        glossaryProblem = nil
        if !isSnapshotFixture { noteLocalChange() }
        return true
    }

    /// Like `persistGlossary`, for the snippets.
    @discardableResult
    private func persistSnippets(_ updated: TellSnippetBook) -> Bool {
        if !isSnapshotFixture {
            do {
                try snippetStore.save(updated)
            } catch {
                snippetsProblem = .notSaved
                return false
            }
        }
        snippets = updated
        snippetsProblem = nil
        if !isSnapshotFixture { noteLocalChange() }
        return true
    }

    private func noteLocalChange() {
        guard !isApplyingSync else { return }
        onLocalChange?()
    }

    /// A summary and its open items belong to one transcript and go when a time, a speaker or the text changes.
    private func replaceTranscript(at idx: Int, with turns: [TellTranscriptTurn]) {
        // Turn IDs are made up anew for every transcription.
        let isUnchanged = meetings[idx].transcript.elementsEqual(turns) {
            ($0.timestamp, $0.speaker, $0.text) == ($1.timestamp, $1.speaker, $1.text)
        }
        if !isUnchanged {
            meetings[idx].summary = nil
            meetings[idx].openItems = 0
        }
        meetings[idx].transcript = turns
    }

    private func persistMeetings() {
        try? persistMeetingsThrowing()
    }

    /// Non-blocking save for transcript edits/bursts: the meeting truth is already updated in
    /// memory; the serial background writer encodes and atomically replaces the archive.
    private func persistMeetingsSoon() {
        guard !isSnapshotFixture else { return }
        do {
            let flags = try prepareMeetingsForSave(refreshRegistry: false)
            meetingStore.saveAllCoalesced(
                meetings,
                keepingLocalFile: flags.keepingLocalFile,
                keepingPendingFile: flags.keepingPendingFile,
                keepingUnloadedStandard: flags.keepingUnloadedStandard
            )
            noteLocalChange()
        } catch {
            // Best effort like `persistMeetings()`: memory keeps the edit and the next save retries.
        }
    }

    private func prepareMeetingsForSave(refreshRegistry: Bool = true) throws -> (
        keepingLocalFile: Bool,
        keepingPendingFile: Bool,
        keepingUnloadedStandard: Bool
    ) {
        let registryIsReadable: Bool
        if refreshRegistry {
            registryIsReadable = refreshLockRegistry() != nil && removedOnMacIDsReadable
        } else {
            registryIsReadable = lockedIDs != nil && removedOnMacIDsReadable
        }
        // `meetings-standard.json` exists but couldn't be read: replacing it would lose what it holds.
        if registryIsReadable && standardMeetings != .loaded {
            throw TellMeetingStoreError.localStorageUnavailable
        }
        if localMeetings != .loaded || pendingLocalMeetings != .loaded {
            var restored: [TellMeeting] = []
            if localMeetings != .loaded, let stored = loadLocalMeetings() {
                restored.append(contentsOf: stored)
            }
            if pendingLocalMeetings != .loaded, let pending = loadPendingLocalMeetings() {
                restored.append(contentsOf: pending)
            }
            if !restored.isEmpty {
                meetings = TellMeetingStore.resolvingDuplicates(restored.filter { !deletedMeetingIDs.contains($0.id) } + meetings)
            }
        }
        return (localMeetings != .loaded, pendingLocalMeetings != .loaded, !registryIsReadable)
    }

    private func persistMeetingsThrowing() throws {
        guard !isSnapshotFixture else { return }
        let flags = try prepareMeetingsForSave()
        try meetingStore.saveAll(
            meetings,
            keepingLocalFile: flags.keepingLocalFile,
            keepingPendingFile: flags.keepingPendingFile,
            keepingUnloadedStandard: flags.keepingUnloadedStandard
        )
        noteLocalChange()
    }
}

/// Where a search hit should jump: a meeting and, when a transcript turn matched, that turn.
nonisolated struct TellSearchTarget: Equatable, Sendable {
    let meetingID: String
    let turnID: String?
}

nonisolated enum TellSearchNavigation {
    /// The direct-jump target for a hit. Meeting hits carry `(meetingID, turnID?)`; a transcript
    /// match names the exact turn to scroll to and mark, other meeting fields only the meeting.
    static func target(for hit: TellSearch.Hit) -> TellSearchTarget? {
        guard case .meeting(let meeting) = hit.item else { return nil }
        guard let target = hit.target, target.meetingID == meeting.id else {
            return TellSearchTarget(meetingID: meeting.id, turnID: nil)
        }
        return target
    }

    /// The turn to mark in `TellMeetingDetailView`, nil when the match was in title, notes,
    /// quotes or people rather than the transcript.
    static func focusTurnID(for hit: TellSearch.Hit) -> String? {
        target(for: hit)?.turnID
    }
}

nonisolated enum TellSearch {
    enum Scope: String, CaseIterable { case alle = "Alle", history = "Verlauf", meetings = "Meetings", words = "Wörter" }

    enum Item: Equatable, Sendable {
        case history(TellHistoryEntry), meeting(TellMeeting), word(TellWordEntry), snippet(TellSnippet)
    }

    struct Hit: Identifiable, Equatable, Sendable {
        let id: String
        let scope: Scope
        let item: Item
        let title: String
        let context: String
        let before: String
        let match: String
        let after: String
        let rank: Int
        let date: Date
        let target: TellSearchTarget?
    }

    struct Results {
        var hits: [Hit] = []
        var history: [TellHistoryEntry] { hits.compactMap { if case .history(let x) = $0.item { x } else { nil } } }
        var meetings: [TellMeeting] { hits.compactMap { if case .meeting(let x) = $0.item { x } else { nil } } }
        var words: [TellWordEntry] { hits.compactMap { if case .word(let x) = $0.item { x } else { nil } } }
        var snippets: [TellSnippet] { hits.compactMap { if case .snippet(let x) = $0.item { x } else { nil } } }
    }

    static func normalize(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "de_DE"))
            .replacingOccurrences(of: "ae", with: "a").replacingOccurrences(of: "oe", with: "o")
            .replacingOccurrences(of: "ue", with: "u").replacingOccurrences(of: "ß", with: "ss")
    }

    struct Field {
        let label: String
        let text: String
        let rank: Int
        /// For a meeting transcript turn, its stable `TellTranscriptTurn.id`.
        let turnID: String?
        init(_ label: String, _ text: String, _ rank: Int, turnID: String? = nil) {
            self.label = label
            self.text = text
            self.rank = rank
            self.turnID = turnID
        }
    }

    static func run(_ query: String, history: [TellHistoryEntry], meetings: [TellMeeting],
                    words: [TellWordEntry], snippets: [TellSnippet]) -> Results {
        let phrase = normalize(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let tokens = phrase.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return Results() }
        // Match in the original spelling so highlighted ranges always use the source string's indices.
        func pattern(_ token: String) -> String {
            var rest = token[...]
            var result = ""
            while let first = rest.first {
                if rest.hasPrefix("ss") { result += "(?:ss|ß)"; rest = rest.dropFirst(2); continue }
                switch first {
                case "a": result += "(?:ae|ä|a)"
                case "o": result += "(?:oe|ö|o)"
                case "u": result += "(?:ue|ü|u)"
                default: result += NSRegularExpression.escapedPattern(for: String(first))
                }
                rest = rest.dropFirst()
            }
            return result
        }
        let patterns = ([phrase] + tokens).map(pattern)
        var hits: [Hit] = []
        func add(
            _ id: String,
            _ scope: Scope,
            _ item: Item,
            _ title: String,
            _ date: Date,
            _ fields: [Field],
            meetingID: String? = nil
        ) {
            guard !Task.isCancelled else { return }
            let normalized = fields.map { normalize($0.text) }
            guard tokens.allSatisfy({ token in normalized.contains { $0.contains(token) } }) else { return }
            var best: (field: Field, rank: Int)?
            for (field, value) in zip(fields, normalized) where tokens.contains(where: value.contains) {
                let rank = field.rank == 2 && value == phrase ? 0 : field.rank == 2 && value.hasPrefix(phrase) ? 1 : field.rank
                if best == nil || rank < best!.rank { best = (field, rank) }
            }
            guard let best else { return }
            let source = best.field.text.precomposedStringWithCanonicalMapping
            let originalRange = source.range(of: query.trimmingCharacters(in: .whitespacesAndNewlines),
                                                options: [.diacriticInsensitive, .caseInsensitive])
            let range = originalRange ?? patterns.lazy.compactMap { source.range(of: $0, options: [.regularExpression, .caseInsensitive]) }.first
                ?? source.startIndex..<source.startIndex
            let left = String(source[..<range.lowerBound].suffix(75))
            let right = String(source[range.upperBound...].prefix(105))
            let boundary = #"(?:[.!?](?=\s|$)|\n)"#
            let before = left.range(of: boundary, options: [.regularExpression, .backwards])
                .map { left[$0.upperBound...] } ?? left[...]
            let after = right.range(of: boundary, options: .regularExpression)
                .map { right[..<$0.lowerBound] } ?? right[...]
            hits.append(Hit(id: id, scope: scope, item: item, title: title, context: best.field.label,
                            before: String(before).replacingOccurrences(of: "^\\s+", with: "", options: .regularExpression),
                            match: String(source[range]), after: String(after), rank: best.rank, date: date,
                            target: meetingID.map { TellSearchTarget(meetingID: $0, turnID: best.field.turnID) }))
        }
        for x in history {
            add("h"+x.id, .history, .history(x), "Diktat", x.createdAt, [Field("Im Diktat", x.text, 4), Field("Quelle", x.source.label, 5)])
        }
        for x in meetings {
            let fields = [Field("Titel", x.title, 2)] + x.notes.map { Field("In Notizen", $0, 3) }
                + x.quotes.map { Field("Im Zitat", $0.quote, 3) }
                + x.transcript.map { Field("Im Transkript", $0.text, 4, turnID: $0.id) }
            add("m"+x.id, .meetings, .meeting(x), x.title, x.start,
                fields + (x.people + [x.privacyDisplayLabel]).map { Field("Im Meeting", $0, 5) },
                meetingID: x.id)
        }
        for x in words {
            add("w"+x.id, .words, .word(x), x.written, .distantPast,
                [Field("Wort", x.written, 2)] + x.heard.map { Field("Gesprochen", $0, 3) })
        }
        for x in snippets {
            add("s"+x.id.uuidString, .words, .snippet(x), x.trigger, x.updatedAt,
                [Field("Kürzel", x.trigger, 2), Field("Im Snippet", x.text, 4)])
        }
        return Results(hits: hits.sorted { a,b in
            if a.rank != b.rank { return a.rank < b.rank }
            if a.date != b.date { return a.date > b.date }
            return a.id < b.id
        })
    }
}
