import CoreGraphics
import Foundation
import UIKit

/// Learn how I type (on by default): a private, on-device record of how you type and dictate,
/// kept in the App Group so the app can show it and the keyboard can personalize itself.
///
/// It is deliberately not a keystroke log or a copy of what you write. Taps are folded into
/// per-key averages (where your finger lands relative to each key), so no sequence of letters
/// is ever stored, and corrections are word-level pairs: a word you erased and retyped,
/// autocorrect fixes, fixes you undid, suggestions you picked, and words you fixed in a
/// dictation, with at most a word of context on each side. Nothing leaves the iPhone.
struct TypingJournalSettings {
    private enum Key {
        static let incognito = "keyboard.incognito"
        static let enabled = "experiments.typingJournal"
        static let disabledDictationFixes = "typingJournal.disabledDictationFixes"
        static let erasedAt = "typingJournal.erasedAt"
    }

    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = FullKeyboardSettings.sharedGroupDefaults) {
        self.defaults = defaults
    }

    /// Learn how I type: on until you turn it off. Only a switch you turned off is saved as
    /// off, so an iPhone that never touched it learns.
    var isEnabled: Bool {
        get { defaults.map { $0.object(forKey: Key.enabled) as? Bool ?? true } ?? false }
        nonmutating set { defaults?.set(newValue, forKey: Key.enabled) }
    }

    var incognito: Bool {
        get { defaults?.bool(forKey: Key.incognito) == true }
        nonmutating set { defaults?.set(newValue, forKey: Key.incognito) }
    }

    var allowsLearning: Bool { isEnabled && !incognito }

    /// Learned dictation fixes you switched off in Typing insights (their ids).
    var disabledDictationFixes: Set<String> {
        get { Set(defaults?.stringArray(forKey: Key.disabledDictationFixes) ?? []) }
        nonmutating set { defaults?.set(newValue.sorted(), forKey: Key.disabledDictationFixes) }
    }

    /// The words autocorrect learned to leave alone (`LearnedWordsStore`), the shared list
    /// and any language's own an earlier build kept.
    func eraseLearnedWords() {
        guard let defaults else { return }
        defaults.removeObject(forKey: LearnedWordsStore.defaultsKey)
        for key in defaults.dictionaryRepresentation().keys where LearnedWordsStore.isScopedKey(key) {
            defaults.removeObject(forKey: key)
        }
    }

    /// When Delete what Hex learned last ran, so another process drops what it still holds.
    var erasedAt: TimeInterval {
        get { defaults?.double(forKey: Key.erasedAt) ?? 0 }
        nonmutating set { defaults?.set(newValue, forKey: Key.erasedAt) }
    }
}

nonisolated struct TypingJournalKeyStats: Codable, Equatable, Sendable {
    var count = 0
    /// Sums of the tap's offset from the keycap centre, in keycap widths and heights.
    var dx = 0.0
    var dy = 0.0

    var meanOffset: CGVector { count == 0 ? .zero : CGVector(dx: dx / Double(count), dy: dy / Double(count)) }
}

nonisolated struct TypingJournalCorrection: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// You erased a word and typed another.
        case retyped
        /// Autocorrect replaced it on space.
        case autocorrected
        /// You undid autocorrect with one backspace.
        case undone
        /// You tapped a suggestion.
        case picked
        /// You tapped what you typed instead of the autocorrection space would apply.
        case keptTyped
    }

    var kind: Kind
    var typed: String
    var final: String
    var at: TimeInterval
    /// The keyboard language it was typed in (`KeyboardLanguage.rawValue`); nil for a
    /// journal written before corrections carried one.
    var language: String? = nil
    /// When you entered `final` yourself in Typing insights; nil for what the keys saw.
    var chosenAt: TimeInterval? = nil
}

nonisolated struct TypingJournalSnapshot: Codable, Equatable, Sendable {
    static let correctionLimit = 2000
    static let dictationFixLimit = 1000
    static let dictationOutcomeLimit = 500

    var keys: [String: TypingJournalKeyStats] = [:]
    var corrections: [TypingJournalCorrection] = []
    /// Word-level (heard → meant) pairs from dictations, with counts.
    var dictationFixes: [TypingJournalDictationFix] = []
    /// What happened to each dictation (kept, edited, …), without its text.
    var dictationOutcomes: [TypingJournalDictationOutcome] = []

    var tapCount: Int { keys.values.reduce(0) { $0 + $1.count } }

    var isEmpty: Bool {
        tapCount == 0 && corrections.isEmpty && dictationFixes.isEmpty && dictationOutcomes.isEmpty
    }

    /// Past the limit the oldest goes, but never a word you entered yourself.
    mutating func append(_ correction: TypingJournalCorrection) {
        corrections.append(correction)
        while corrections.count > Self.correctionLimit {
            corrections.remove(at: corrections.firstIndex { $0.chosenAt == nil } ?? 0)
        }
    }
}

extension TypingJournalSnapshot {
    private enum CodingKeys: String, CodingKey {
        case keys, corrections, dictationFixes, dictationOutcomes
    }

    /// Journals written before dictation learning have only keys and corrections.
    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keys = try container.decodeIfPresent([String: TypingJournalKeyStats].self, forKey: .keys) ?? [:]
        corrections = try container.decodeIfPresent([TypingJournalCorrection].self, forKey: .corrections) ?? []
        dictationFixes = try container.decodeIfPresent([TypingJournalDictationFix].self, forKey: .dictationFixes) ?? []
        dictationOutcomes = try container.decodeIfPresent([TypingJournalDictationOutcome].self, forKey: .dictationOutcomes) ?? []
    }
}

/// The journal's file. Every change is applied, encoded and written in the order it was made
/// on one serial queue, off the main thread, onto what the file holds by then, with the file
/// coordinated from reading to writing: a write never takes back what another process or
/// journal wrote meanwhile. Until `queued` is back to zero
/// the queue alone touches the state below, after that only the main thread does.
private nonisolated final class TypingJournalFile: @unchecked Sendable {
    private static let writer = DispatchQueue(label: "app.usetell.typing-journal.writer", qos: .utility)

    private let url: URL
    private let settings: TypingJournalSettings
    private var snapshot: TypingJournalSnapshot
    private var date: Date?
    private var loadedAt: TimeInterval
    /// The queue found another writer's changes, which the journal in memory still lacks.
    private var hasForeignChanges = false
    private let lock = NSLock()
    private var queued = 0

    init(url: URL, snapshot: TypingJournalSnapshot, date: Date?, loadedAt: TimeInterval, settings: TypingJournalSettings) {
        self.url = url
        self.snapshot = snapshot
        self.date = date
        self.loadedAt = loadedAt
        self.settings = settings
    }

    static func waitForWrites() {
        writer.sync {}
    }

    /// Runs `change` after every write queued so far, with the file coordinated; nil when the
    /// file can't be had.
    static func coordinate<Result: Sendable>(
        _ url: URL, _ change: @escaping @Sendable (URL) -> Result
    ) async -> Result? {
        await withCheckedContinuation { continuation in
            writer.async(qos: .userInitiated) {
                continuation.resume(returning: coordinated(url, change))
            }
        }
    }

    private static func coordinated<Result>(_ url: URL, _ change: (URL) -> Result) -> Result? {
        var result: Result?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: nil) { result = change($0) }
        return result
    }

    /// Writes `change`, unless Delete what Hex learned ran since `madeAt`, the last time the
    /// journal that made it was loaded or erased.
    func write(madeAt: TimeInterval, _ change: @escaping @Sendable (inout TypingJournalSnapshot) -> Void) {
        lock.withLock { queued += 1 }
        Self.writer.async { [self] in
            defer { lock.withLock { queued -= 1 } }
            _ = Self.coordinated(url) { url in
                forgetIfErased()
                guard madeAt >= loadedAt else { return }
                let reload = reloadIfChanged()
                if reload == .reloaded { hasForeignChanges = true }
                // A write that fails keeps the change here for the next one.
                change(&snapshot)
                guard reload != .unreadable, Self.write(snapshot, to: url) else { return }
                date = Self.modificationDate(url)
            }
        }
    }

    /// What the file holds when another process or journal wrote it, else nil; also nil while
    /// writes are queued, which pick that up themselves.
    func foreignChanges() -> TypingJournalSnapshot? {
        guard lock.withLock({ queued == 0 }) else { return nil }
        forgetIfErased()
        let changed = reloadIfChanged() == .reloaded || hasForeignChanges
        hasForeignChanges = false
        return changed ? snapshot : nil
    }

    private enum Reload {
        case unchanged, reloaded, unreadable
    }

    private func reloadIfChanged() -> Reload {
        let now = Self.modificationDate(url)
        guard now != date else { return .unchanged }
        guard let current = Self.read(url) else { return .unreadable }
        snapshot = current
        date = now
        return .reloaded
    }

    private func forgetIfErased() {
        let erasedAt = settings.erasedAt
        guard erasedAt > loadedAt else { return }
        snapshot = TypingJournalSnapshot()
        date = nil
        loadedAt = erasedAt
    }

    /// Empty without a file, nil for one that can't be read: that one is never overwritten.
    static func read(_ url: URL) -> TypingJournalSnapshot? {
        do {
            return try JSONDecoder().decode(TypingJournalSnapshot.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return TypingJournalSnapshot()
        } catch {
            return nil
        }
    }

    static func write(_ snapshot: TypingJournalSnapshot, to url: URL) -> Bool {
        (try? JSONEncoder().encode(snapshot).write(to: url, options: .atomic)) != nil
    }

    /// Whether nothing is left at `url`.
    static func remove(_ url: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return (error as? CocoaError)?.code == .fileNoSuchFile
        }
    }

    static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}

@MainActor
final class TypingJournal {
    static let fileName = "typing-journal.json"
    static var defaultDirectory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: KeyboardBridge.appGroup)
    }
    private static var shared: TypingJournal?

    /// The one journal this process writes while Learn how I type is on, shared by the
    /// keys and dictation so they never overwrite each other; nil while it is off.
    static func sharedIfEnabled(settings: TypingJournalSettings = TypingJournalSettings()) -> TypingJournal? {
        guard settings.allowsLearning else {
            shared?.save()
            shared = nil
            return nil
        }
        if let shared { return shared }
        let journal = TypingJournal(settings: settings)
        shared = journal
        return journal
    }

    private let file: TypingJournalFile?
    private let settings: TypingJournalSettings
    private var snapshot: TypingJournalSnapshot
    /// Taps not yet written, added to whatever is on disk when saving.
    private var pendingKeys: [String: TypingJournalKeyStats] = [:]
    private var unsavedTaps = 0
    private var erasedWord: String?
    private var loadedAt: TimeInterval
    private var learning: (revision: Int, disabled: Set<String>, value: TypingLearning)?
    /// Bumped whenever corrections or dictation fixes change.
    private(set) var revision = 0

    init(
        directory: URL? = defaultDirectory,
        settings: TypingJournalSettings = TypingJournalSettings()
    ) {
        let url = directory?.appendingPathComponent(Self.fileName)
        self.settings = settings
        // The date first: a write in between is then read once more, never missed.
        let date = url.flatMap(TypingJournalFile.modificationDate)
        let loaded = Self.read(from: url)
        let now = Date().timeIntervalSince1970
        snapshot = loaded ?? TypingJournalSnapshot()
        loadedAt = now
        file = url.map {
            TypingJournalFile(
                url: $0, snapshot: loaded ?? TypingJournalSnapshot(), date: loaded == nil ? nil : date, loadedAt: now, settings: settings
            )
        }
    }

    /// What is on disk now, without waiting for writes under way; nil when it can't be read.
    static func read(from url: URL? = defaultDirectory?.appendingPathComponent(fileName)) -> TypingJournalSnapshot? {
        url.flatMap(TypingJournalFile.read)
    }

    /// `read(from:)`, empty for a file that can't be read.
    static func load(from url: URL?) -> TypingJournalSnapshot {
        read(from: url) ?? TypingJournalSnapshot()
    }

    /// Returns once every write queued so far is on disk.
    static func waitForWrites() {
        TypingJournalFile.waitForWrites()
    }

    /// Erases everything Learn how I type gathered: the file, the switched-off fixes, the words
    /// autocorrect learned to keep, and (through `erasedAt`) whatever another process still
    /// holds in memory. False when a file is still there.
    static func delete(
        in directory: URL? = defaultDirectory,
        settings: TypingJournalSettings = TypingJournalSettings()
    ) async -> Bool {
        settings.erasedAt = Date().timeIntervalSince1970
        settings.disabledDictationFixes = []
        settings.eraseLearnedWords()
        guard let directory else { return false }
        // Tap averages an earlier build's Adaptive touch experiment may have left here.
        let tapAverages = directory.appendingPathComponent("adaptive-touch-v2.bin")
        // A write under way finishes first, so it can't bring the file back.
        let removed = await TypingJournalFile.coordinate(directory.appendingPathComponent(fileName)) {
            let journal = TypingJournalFile.remove($0), averages = TypingJournalFile.remove(tapAverages)
            return journal && averages
        }
        shared?.refreshFromDisk()
        return removed ?? false
    }

    /// Makes `target` the word for the typo in `fix`, or deletes the fix (nil).
    static func change(
        _ fix: TypingLearnedFix, to target: String?, in directory: URL? = defaultDirectory
    ) async -> TypingFixChange {
        guard let url = directory?.appendingPathComponent(fileName) else { return .failed }
        return await TypingJournalFile.coordinate(url) { url -> TypingFixChange in
            guard var snapshot = TypingJournalFile.read(url) else { return .failed }
            guard snapshot.change(fix.id, to: target, at: Date().timeIntervalSince1970) else { return .missing }
            return TypingJournalFile.write(snapshot, to: url) ? .saved : .failed
        } ?? .failed
    }

    /// The learned dictation fixes on disk, for the app's dictation; empty while off.
    static func storedDictationCorrections(
        settings: TypingJournalSettings = TypingJournalSettings(),
        directory: URL? = defaultDirectory
    ) -> [DictationCorrection] {
        guard settings.allowsLearning else { return [] }
        return load(from: directory?.appendingPathComponent(fileName)).dictationCorrections(
            disabled: settings.disabledDictationFixes
        )
    }

    /// Fields a journal may learn from: plain text or web search that allows autocorrect,
    /// never addresses, codes, or anything credential-shaped.
    static func allows(field: KeyboardFieldKind, target: KeyboardTextTarget) -> Bool {
        guard field.takesWords, target.autocorrectionType != .no, target.isSecureTextEntry != true else { return false }
        let blocked: Set<UITextContentType> = [
            .password, .newPassword, .oneTimeCode, .username, .emailAddress, .URL,
            .creditCardNumber, .telephoneNumber,
        ]
        if let type = target.textContentType, blocked.contains(type) { return false }
        return true
    }

    var current: TypingJournalSnapshot {
        var merged = snapshot
        Self.add(pendingKeys, to: &merged)
        return merged
    }

    /// Typo fixes, rejected autocorrections, and single-word dictation spellings for the keys,
    /// derived once per change.
    var typingLearning: TypingLearning {
        refreshFromDisk()
        let disabled = settings.disabledDictationFixes
        if let learning, learning.revision == revision, learning.disabled == disabled { return learning.value }
        var value = TypingLearning.derive(from: snapshot.corrections)
        value.dictationWords = TypingLearning.singleWords(from: snapshot.dictationCorrections(disabled: disabled))
        learning = (revision, disabled, value)
        return value
    }

    /// The learned dictation fixes, minus the ones switched off in Typing insights.
    func dictationCorrections() -> [DictationCorrection] {
        refreshFromDisk()
        return snapshot.dictationCorrections(disabled: settings.disabledDictationFixes)
    }

    var allowsLearning: Bool { settings.allowsLearning }

    func recordTap(on key: KeyboardKey, at point: CGPoint) {
        guard allowsLearning, let character = key.character?.lowercased(), character.count == 1,
              key.frame.width > 0, key.frame.height > 0 else { return }
        dropPendingIfErased()
        var stats = pendingKeys[character] ?? TypingJournalKeyStats()
        stats.count += 1
        stats.dx += Double((point.x - key.frame.midX) / key.frame.width)
        stats.dy += Double((point.y - key.frame.midY) / key.frame.height)
        pendingKeys[character] = stats
        unsavedTaps += 1
        if unsavedTaps >= 40 { write() }
    }

    /// Called before a backspace removes part of the word being typed.
    func willErase(word: String?) {
        guard allowsLearning, erasedWord == nil, let word, !word.isEmpty else { return }
        erasedWord = word
    }

    /// Called when a word is finished; a retyped word the erased one was a slip of is a fix
    /// (`TypingLearning.isSlip`), never a change of mind.
    func didFinish(word: String?, language: String? = nil) {
        defer { erasedWord = nil }
        guard let erased = erasedWord, let word, !word.isEmpty,
              erased.lowercased() != word.lowercased(),
              TypingLearning.isSlip(typed: erased, final: word, language: language)
        else { return }
        record(.retyped, typed: erased, final: word, language: language)
    }

    func record(_ kind: TypingJournalCorrection.Kind, typed: String, final: String, language: String? = nil) {
        guard allowsLearning, !typed.isEmpty, !final.isEmpty, typed != final else { return }
        if kind != .retyped { erasedWord = nil }
        refreshFromDisk()
        let correction = TypingJournalCorrection(
            kind: kind, typed: typed, final: final, at: Date().timeIntervalSince1970, language: language
        )
        write { $0.append(correction) }
        revision += 1
    }

    /// Adds what happened to one dictation: its outcome, and its word pairs with counts,
    /// kept under the language it was dictated in (`LanguageLearning.dictationCode`).
    func recordDictation(_ result: DictationEditResult, language: String? = nil) {
        guard allowsLearning else { return }
        refreshFromDisk()
        let now = Date().timeIntervalSince1970
        let outcome = TypingJournalDictationOutcome(
            outcome: result.outcome,
            words: result.wordCount,
            changedWords: result.changedWordCount,
            at: now
        )
        let code = LanguageLearning.dictationCode(language)
        write { snapshot in
            snapshot.dictationOutcomes.append(outcome)
            if snapshot.dictationOutcomes.count > TypingJournalSnapshot.dictationOutcomeLimit {
                snapshot.dictationOutcomes.removeFirst(
                    snapshot.dictationOutcomes.count - TypingJournalSnapshot.dictationOutcomeLimit
                )
            }
            snapshot.dictationFixes = TypingJournalDictationFix.merging(
                result, into: snapshot.dictationFixes, at: now, language: code
            )
        }
        revision += 1
    }

    /// Writes the taps not yet written, for when the keyboard goes away. It never waits: iOS
    /// is asked to let the writes under way finish instead.
    func save() {
        if unsavedTaps > 0 { write() }
        ProcessInfo.processInfo.performExpiringActivity(withReason: "typing-journal") { expired in
            if !expired { TypingJournalFile.waitForWrites() }
        }
    }

    /// Makes `change`, and adds the taps not yet written, in memory now and on disk soon.
    private func write(_ change: @escaping @Sendable (inout TypingJournalSnapshot) -> Void = { _ in }) {
        refreshFromDisk()
        let taps = pendingKeys
        pendingKeys = [:]
        unsavedTaps = 0
        let whole: @Sendable (inout TypingJournalSnapshot) -> Void = {
            change(&$0)
            Self.add(taps, to: &$0)
        }
        whole(&snapshot)
        file?.write(madeAt: loadedAt, whole)
    }

    /// Picks up what another process (the keyboard, or the app's keyboard preview) wrote,
    /// and forgets everything when Delete what Hex learned ran since this journal loaded.
    private func refreshFromDisk() {
        dropPendingIfErased()
        guard let changed = file?.foreignChanges() else { return }
        snapshot = changed
        revision += 1
    }

    private func dropPendingIfErased() {
        let erasedAt = settings.erasedAt
        guard erasedAt > loadedAt else { return }
        snapshot = TypingJournalSnapshot()
        pendingKeys = [:]
        unsavedTaps = 0
        erasedWord = nil
        loadedAt = erasedAt
        revision += 1
    }

    private nonisolated static func add(_ pending: [String: TypingJournalKeyStats], to snapshot: inout TypingJournalSnapshot) {
        for (key, stats) in pending {
            var merged = snapshot.keys[key] ?? TypingJournalKeyStats()
            merged.count += stats.count
            merged.dx += stats.dx
            merged.dy += stats.dy
            snapshot.keys[key] = merged
        }
    }
}
