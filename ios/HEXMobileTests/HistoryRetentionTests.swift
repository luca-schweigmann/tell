import Foundation
import SwiftUI
import UIKit
import TellShared
import XCTest
@testable import Tell

@MainActor
final class HistoryRetentionTests: DeviceStoreTestCase {
    func testHistoryHoldsFiveThousandAndRemoveFailsTruthfully() throws {
        let dir = try makeTempDir()
        let store = TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir))
        XCTAssertEqual(TellHistoryStore.maxEntries, 5_000)
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        let entries = (0..<5_100).map { TellHistoryEntry(id: "e\($0)", text: "Diktat \($0)", createdAt: base.addingTimeInterval(Double($0)), source: .app) }
        try store.save(Array(entries.prefix(600)))
        XCTAssertEqual(store.load().count, 600, "more than the old 500")
        try store.save(entries)
        XCTAssertEqual(store.load().count, 5_000)
        XCTAssertEqual(store.load().first?.id, "e5099", "newest kept")

        XCTAssertEqual(try store.remove(id: "e5099").count, 4_999)

        // Read-only folder: remove throws and history.json stays as it was.
        let companion = try makeCompanion(in: dir)
        companion.reloadAll()
        let entry = try XCTUnwrap(companion.history.first)
        let before = try Data(contentsOf: store.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        XCTAssertThrowsError(try store.remove(id: entry.id))
        XCTAssertFalse(companion.deleteHistory(entry))
        XCTAssertTrue(companion.history.contains { $0.id == entry.id }, "still shown, never reported deleted")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        XCTAssertEqual(try Data(contentsOf: store.url), before)
        XCTAssertTrue(companion.deleteHistory(entry))
        XCTAssertFalse(store.load().contains { $0.id == entry.id })
    }

    func testDeletingVerlaufEntryDeletesItsPartialRecordingAndTTLSparesPending() throws {
        let dir = try makeTempDir()
        let recordings = DictationRecordings(directory: dir.appendingPathComponent("Recordings", isDirectory: true),
                                             incompleteDirectory: dir.appendingPathComponent("IncompleteDictations", isDirectory: true))
        let incomplete = try recordings.resolvedIncompleteDirectory()
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        func wav(_ name: String) throws -> URL {
            let url = incomplete.appendingPathComponent(name)
            try Data(repeating: 1, count: 64).write(to: url)
            return url
        }
        // A kept partial whose text is the Verlauf entry `kb-job-1`.
        let kept = try wav("hex-dictation-1-A.wav")
        try recordings.begin(kept, startedAt: 0, keyboardJobID: "job-1")
        let entryID = KeyboardInterruptedRecording.historyEntryID(jobID: "job-1")
        try recordings.release(kept, historyEntryID: entryID)
        // One still waiting for recovery (has its note), and an older kept one without a sidecar.
        let pending = try wav("hex-dictation-2-B.wav")
        try recordings.begin(pending, startedAt: 0, keyboardJobID: nil)
        let legacy = try wav("hex-dictation-3-C.wav")

        let companion = try makeCompanion(in: dir)
        XCTAssertTrue(companion.recordDictation(id: entryID, text: "Teilweise", source: .keyboard))
        let entry = try XCTUnwrap(companion.history.first { $0.id == entryID })
        XCTAssertTrue(companion.deleteHistory(entry, recordings: recordings))
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path), "its partial recording goes with the entry")
        XCTAssertFalse(FileManager.default.fileExists(atPath: DictationRecordings.entryURL(for: kept).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))

        // The app-made entry ID still finds a kept partial without a sidecar.
        XCTAssertTrue(companion.recordDictation(id: "app-hex-dictation-3-C", text: "Alt", source: .app))
        // TTL: 14 days for kept partials; pending recordings are never touched.
        let old = Date().addingTimeInterval(-15 * 24 * 60 * 60)
        for url in [legacy, pending] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        let fresh = try wav("hex-dictation-4-D.wav")
        recordings.pruneKeptPartials()
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path), "never an unrecovered recording")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        try recordings.removeKeptPartial(historyEntryID: "app-hex-dictation-4-D")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testVerlaufEntryStaysWhenItsAudioCannotBeDeleted() throws {
        let dir = try makeTempDir()
        let recordings = DictationRecordings(directory: dir.appendingPathComponent("Recordings", isDirectory: true),
                                             incompleteDirectory: dir.appendingPathComponent("IncompleteDictations", isDirectory: true))
        let incomplete = try recordings.resolvedIncompleteDirectory()
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        let wav = incomplete.appendingPathComponent("hex-dictation-9-Z.wav")
        try Data(repeating: 1, count: 64).write(to: wav)
        try recordings.begin(wav, startedAt: 0, keyboardJobID: "job-9")
        let entryID = KeyboardInterruptedRecording.historyEntryID(jobID: "job-9")
        try recordings.release(wav, historyEntryID: entryID)
        let companion = try makeCompanion(in: dir)
        XCTAssertTrue(companion.recordDictation(id: entryID, text: "Teil", source: .keyboard))
        let entry = try XCTUnwrap(companion.history.first { $0.id == entryID })

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: incomplete.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: incomplete.path) }
        XCTAssertThrowsError(try recordings.removeKeptPartial(historyEntryID: entryID))
        XCTAssertFalse(companion.deleteHistory(entry, recordings: recordings), "never reported deleted while its audio is there")
        XCTAssertTrue(companion.history.contains { $0.id == entryID })
        XCTAssertTrue(companion.historyStore.load().contains { $0.id == entryID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: wav.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: DictationRecordings.entryURL(for: wav).path), "its link stays for the retry")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: incomplete.path)
        XCTAssertTrue(companion.deleteHistory(entry, recordings: recordings))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wav.path))
        XCTAssertFalse(companion.history.contains { $0.id == entryID })
        // Audio already gone (ENOENT) counts as deleted.
        XCTAssertNoThrow(try DictationRecordings.removeIfPresent(wav))
    }

    func testUnreadableEntryLinkKeepsVerlaufEntryAndAFailedLinkKeepsTheNote() throws {
        let dir = try makeTempDir()
        let recordings = DictationRecordings(directory: dir.appendingPathComponent("Recordings", isDirectory: true),
                                             incompleteDirectory: dir.appendingPathComponent("IncompleteDictations", isDirectory: true))
        let incomplete = try recordings.resolvedIncompleteDirectory()
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        let wav = incomplete.appendingPathComponent("hex-dictation-7-X.wav")
        try Data(repeating: 1, count: 64).write(to: wav)
        try recordings.begin(wav, startedAt: 0, keyboardJobID: "job-7")
        let entryID = KeyboardInterruptedRecording.historyEntryID(jobID: "job-7")
        try recordings.release(wav, historyEntryID: entryID)
        let companion = try makeCompanion(in: dir)
        XCTAssertTrue(companion.recordDictation(id: entryID, text: "Teil", source: .keyboard))
        let entry = try XCTUnwrap(companion.history.first { $0.id == entryID })

        // The link exists but can't be read: whose audio this is stays open, so the entry stays.
        let link = DictationRecordings.entryURL(for: wav)
        let linkData = try Data(contentsOf: link)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
        XCTAssertThrowsError(try recordings.removeKeptPartial(historyEntryID: "app-hex-dictation-7-X"), "never the app-… fallback")
        XCTAssertFalse(companion.deleteHistory(entry, recordings: recordings))
        XCTAssertTrue(companion.history.contains { $0.id == entryID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: wav.path))

        // Readable again: entry and audio go together.
        try FileManager.default.removeItem(at: link)
        try linkData.write(to: link)
        XCTAssertTrue(companion.deleteHistory(entry, recordings: recordings))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wav.path))

        // A link that can't be saved keeps the note: the recording stays pending and is never an unlinked kept partial.
        let second = incomplete.appendingPathComponent("hex-dictation-8-Y.wav")
        try Data(repeating: 1, count: 64).write(to: second)
        try recordings.begin(second, startedAt: 1, keyboardJobID: "job-8")
        let blocked = DictationRecordings.entryURL(for: second)
        try FileManager.default.createDirectory(at: blocked.appendingPathComponent("occupied"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try recordings.release(second, historyEntryID: KeyboardInterruptedRecording.historyEntryID(jobID: "job-8")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: DictationRecordings.noteURL(for: second).path), "the note stays")
        XCTAssertEqual(recordings.reconcile(excluding: []).map(\.historyEntryID),
                       [KeyboardInterruptedRecording.historyEntryID(jobID: "job-8")], "recovery saves into the same entry")
    }

    func testEntryLinkWithMalformedIDKeepsTheVerlaufEntry() throws {
        let dir = try makeTempDir()
        let recordings = DictationRecordings(directory: dir.appendingPathComponent("Recordings", isDirectory: true),
                                             incompleteDirectory: dir.appendingPathComponent("IncompleteDictations", isDirectory: true))
        let incomplete = try recordings.resolvedIncompleteDirectory()
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        let jobID = UUID().uuidString
        let wav = incomplete.appendingPathComponent("hex-dictation-5-\(UUID().uuidString).wav")
        try Data(repeating: 1, count: 64).write(to: wav)
        try recordings.begin(wav, startedAt: 0, keyboardJobID: jobID)
        let entryID = DictationRecordings.historyEntryID(for: wav, keyboardJobID: jobID)
        try recordings.release(wav, historyEntryID: entryID)
        let companion = try makeCompanion(in: dir)
        XCTAssertTrue(companion.recordDictation(id: entryID, text: "Teil", source: .keyboard))
        let entry = try XCTUnwrap(companion.history.first { $0.id == entryID })
        let link = DictationRecordings.entryURL(for: wav)
        let linkData = try Data(contentsOf: link)

        let malformed = ["kb-", "app-", "beliebiger Text", "kb-job 9", entryID + "\n", " " + entryID, "kb--", "kb-\u{FFFD}",
                         "app-hex-dictation-", "app-hex-dictation-x-A", "app-hex-dictation-5-", "app-hex-dictation-01-x",
                         "app-hex-dictation-01-\(UUID().uuidString)", "app-hex-dictation-5-x",
                         "app-hex-dictation-5-\(UUID().uuidString.lowercased())", "app-keyboard-", "app-other-1",
                         "KB-" + jobID, "kb-" + String(repeating: "a", count: 129)]
        let corrupt = [linkData + Data([0xFF]), Data(), Data("  \n".utf8)]
        for bytes in malformed.map({ Data($0.utf8) }) + corrupt {
            let bad = String(decoding: bytes, as: UTF8.self)
            try bytes.write(to: link)
            XCTAssertThrowsError(try recordings.removeKeptPartial(historyEntryID: entryID), bad) {
                XCTAssertEqual($0 as? DictationRecordings.StorageError, .unreadableEntryLink, bad)
            }
            XCTAssertFalse(companion.deleteHistory(entry, recordings: recordings), bad)
            XCTAssertTrue(companion.history.contains { $0.id == entryID }, bad)
            XCTAssertTrue(FileManager.default.fileExists(atPath: wav.path), bad)
        }

        // Every form a writer makes is accepted.
        let made = try recordings.makeURL(generation: 42)
        for valid in [entryID, DictationRecordings.historyEntryID(for: made, keyboardJobID: nil),
                      DictationRecordings.historyEntryID(for: URL(fileURLWithPath: "/x/keyboard-\(jobID)-\(UUID().uuidString).wav"), keyboardJobID: nil),
                      KeyboardInterruptedRecording.historyEntryID(jobID: "job-9")] {
            XCTAssertTrue(DictationRecordings.isValidEntryID(valid), valid)
        }
        // A handoff URL can only carry such a job ID.
        XCTAssertNotNil(KeyboardLaunchRequest(url: URL(string: "tell-dictation://keyboard/record?job=\(jobID)")!))
        XCTAssertNil(KeyboardLaunchRequest(url: URL(string: "tell-dictation://keyboard/record?job=a%20b")!))

        try linkData.write(to: link)
        XCTAssertTrue(companion.deleteHistory(entry, recordings: recordings))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wav.path))
        XCTAssertFalse(companion.history.contains { $0.id == entryID })
    }
}

/// Coming back to Tell and saving a dictation: work only for what changed, the same result as sorting everything.
@MainActor
final class HistoryReturnTests: DeviceStoreTestCase {
    private let base = Date(timeIntervalSince1970: 1_780_000_000)

    private func entry(_ id: String, _ seconds: Double, _ text: String? = nil) -> TellHistoryEntry {
        TellHistoryEntry(id: id, text: text ?? "Diktat \(id)", createdAt: base.addingTimeInterval(seconds), source: .keyboard)
    }

    /// The order the store promises, spelled out: newest first, ties as they came in.
    private func ordered(_ entries: [TellHistoryEntry]) -> [TellHistoryEntry] {
        entries.enumerated().sorted {
            ($0.element.createdAt, $1.offset) > ($1.element.createdAt, $0.offset)
        }.map(\.element)
    }

    private func recent(_ entries: [TellHistoryEntry]) -> [TellHistoryEntry] {
        Array(ordered(entries.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }).prefix(3))
    }

    /// Stands in for the App Group: what the keyboard would read, and how often Tell wrote it.
    private final class Keyboard {
        var isAvailable = true
        var tries = 0
        var defaults: UserDefaults?
        var shown: [TellHistoryEntry]? {
            defaults?.data(forKey: KeyboardRecentDictations.defaultsKey)
                .flatMap { try? JSONDecoder.tell.decode([TellHistoryEntry].self, from: $0) }
        }
    }

    private func makeCompanion(in dir: URL, keyboard: Keyboard, defaults: UserDefaults) throws -> TellCompanionStore {
        TellCompanionStore(
            historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
            meetingStore: TellMeetingStore(directory: dir),
            glossaryStore: TellGlossaryStore(directory: dir),
            snippetStore: TellSnippetStore(directory: dir),
            sync: try makeSync(in: dir),
            keyboardDefaults: {
                keyboard.tries += 1
                guard keyboard.isAvailable else { return nil }
                keyboard.defaults = defaults
                return defaults
            }
        )
    }

    /// Another process replaces `history.json`.
    private func rewrite(_ entries: [TellHistoryEntry], _ url: URL) throws {
        try JSONEncoder.tell.encode(entries).write(to: url, options: .atomic)
    }

    func testPublishPicksTheSameThreeAsSortingEverything() throws {
        let defaults = try makeDefaults()
        for index in 0..<300 {
            var random = XorShift64(seed: XorShift64.seed(base: 0x3E57, index: index))
            var entries = (0..<Int(random.next() % 12)).map { number in
                entry("\(number)", Double(random.next() % 5), random.chance(30) ? " \n" : nil)
            }
            if random.chance(40) { entries = ordered(entries) }
            XCTAssertTrue(KeyboardRecentDictations.publish(entries, defaults: defaults))
            let data = try XCTUnwrap(defaults.data(forKey: KeyboardRecentDictations.defaultsKey))
            XCTAssertEqual(try JSONDecoder.tell.decode([TellHistoryEntry].self, from: data), recent(entries), "Seed index \(index)")
        }
        XCTAssertFalse(KeyboardRecentDictations.publish([entry("a", 0)], defaults: nil))
    }

    func testSaveOrdersAnyInputAndKeepsTies() throws {
        let dir = try makeTempDir()
        let store = TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir))
        let mixed = [entry("old", 1), entry("tie-1", 5), entry("new", 9), entry("tie-2", 5), entry("tie-3", 5)]
        let expected = ["new", "tie-1", "tie-2", "tie-3", "old"]
        func onDisk() throws -> [String] {
            try JSONDecoder.tell.decode([TellHistoryEntry].self, from: Data(contentsOf: store.url)).map(\.id)
        }
        try store.save(mixed)
        XCTAssertEqual(try onDisk(), expected, "the file itself is in order")
        XCTAssertEqual(store.load().map(\.id), expected)
        store.saveCoalesced(mixed.reversed())
        XCTAssertEqual(store.load().map(\.id), ["new", "tie-3", "tie-2", "tie-1", "old"])
        XCTAssertEqual(try onDisk(), ["new", "tie-3", "tie-2", "tie-1", "old"])
    }

    func testMergeKeepsStoredEntriesAndNeverDropsTheArrivingOneAtTheLimit() {
        let stored = [entry("a", 5, "gespeichert"), entry("b", 5), entry("c", 1)]
        let merged = TellHistoryStore.merge(existing: stored, incoming: [entry("n", 5), entry("a", 9, "Kopie"), entry("m", 0), entry("n", 7)])
        XCTAssertEqual(merged.map(\.id), ["n", "a", "b", "c", "m"])
        XCTAssertEqual(merged[1].text, "gespeichert")
        XCTAssertEqual(TellHistoryStore.merge(existing: [entry("x", 1), entry("y", 3), entry("x", 2, "zuletzt")], incoming: []),
                       [entry("y", 3), entry("x", 2, "zuletzt")], "unsorted, with a repeated ID")

        let full = (0..<TellHistoryStore.maxEntries).map { entry("e\($0)", 0) }
        let next = TellHistoryStore.merge(existing: full, incoming: [entry("now", 0)])
        XCTAssertEqual(next.first?.id, "now")
        XCTAssertEqual(next.count, TellHistoryStore.maxEntries)
        XCTAssertEqual(next.last?.id, "e\(TellHistoryStore.maxEntries - 2)")
    }

    func testReturnWorksOnlyWhenSomethingChanged() throws {
        let dir = try makeTempDir()
        let keyboard = Keyboard()
        let companion = try makeCompanion(in: dir, keyboard: keyboard, defaults: try makeDefaults())
        let url = companion.historyStore.url
        companion.now = { self.base }
        try companion.historyStore.save([entry("b", 0), entry("a", -5)])
        companion.drainKeyboardSpool()
        let revision = companion.searchRevision
        XCTAssertEqual(keyboard.tries, 1)

        nonisolated(unsafe) var redraws = 0
        withObservationTracking { _ = (companion.history, companion.historyGroups, companion.searchRevision) } onChange: { redraws += 1 }
        for _ in 0..<3 { companion.drainKeyboardSpool() }
        XCTAssertEqual(redraws, 0, "nothing on screen is made again")
        XCTAssertEqual(companion.searchRevision, revision)
        XCTAssertEqual(keyboard.tries, 1)

        // Another process changes a text: same count, same IDs, same length.
        try rewrite([entry("b", 0, "Diktat B"), entry("a", -5)], url)
        companion.drainKeyboardSpool()
        XCTAssertEqual(companion.history.first?.text, "Diktat B")
        XCTAssertEqual(companion.historyGroups.first?.items.first?.text, "Diktat B")
        XCTAssertEqual(companion.searchRevision, revision + 1)
        XCTAssertEqual(keyboard.shown?.first?.text, "Diktat B")

        // Pull to refresh and onboarding take over what the keyboard left.
        XCTAssertTrue(companion.historyStore.spool.enqueue(entry("c", 5)))
        companion.drainKeyboardSpool()
        XCTAssertEqual(companion.history.map(\.id), ["c", "b", "a"])
        XCTAssertEqual(companion.historyStore.spool.pendingCount(), 0)
    }

    func testUnchangedHistoryStillFollowsTheDay() throws {
        let dir = try makeTempDir()
        let companion = try makeCompanion(in: dir, keyboard: Keyboard(), defaults: try makeDefaults())
        try companion.historyStore.save([entry("a", 0)])
        companion.now = { self.base }
        companion.drainKeyboardSpool()
        XCTAssertEqual(companion.historyGroups.map(\.title), ["Heute"])
        companion.now = { self.base.addingTimeInterval(86_400) }
        companion.drainKeyboardSpool()
        XCTAssertEqual(companion.historyGroups.map(\.title), ["Gestern"])
    }

    func testUnchangedHistoryIsPublishedOnceTheAppGroupIsThere() throws {
        let dir = try makeTempDir()
        let keyboard = Keyboard()
        keyboard.isAvailable = false
        let companion = try makeCompanion(in: dir, keyboard: keyboard, defaults: try makeDefaults())
        try companion.historyStore.save([entry("a", 0)])
        companion.drainKeyboardSpool()
        companion.drainKeyboardSpool()
        XCTAssertNil(keyboard.shown)
        XCTAssertEqual(keyboard.tries, 2, "each return tries again")
        keyboard.isAvailable = true
        companion.drainKeyboardSpool()
        XCTAssertEqual(keyboard.shown?.map(\.id), ["a"])
        companion.drainKeyboardSpool()
        XCTAssertEqual(keyboard.tries, 3, "and stops once it worked")
    }

    func testHistoryComesBackAfterTheDeviceIsUnlocked() throws {
        let dir = try makeTempDir()
        let keyboard = Keyboard()
        let defaults = try makeDefaults()
        let companion = try makeCompanion(in: dir, keyboard: keyboard, defaults: defaults)
        let store = companion.historyStore
        try store.save([entry("a", 0)])
        companion.drainKeyboardSpool()
        XCTAssertTrue(store.spool.enqueue(entry("b", 5)))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.url.path)
        companion.drainKeyboardSpool()
        companion.reloadAll()
        XCTAssertEqual(companion.history.map(\.id), ["a"])
        XCTAssertEqual(keyboard.shown?.map(\.id), ["a"])
        XCTAssertEqual(keyboard.tries, 1)
        let cold = try makeCompanion(in: dir, keyboard: keyboard, defaults: defaults)
        cold.reloadAll()
        XCTAssertEqual(keyboard.tries, 1, "a locked launch must not replace the previous keyboard history")
        XCTAssertEqual(store.spool.pendingCount(), 1, "unreadable history: the dictation waits in the spool")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.url.path)
        companion.drainKeyboardSpool()
        XCTAssertEqual(companion.history.map(\.id), ["b", "a"])
        XCTAssertEqual(keyboard.shown?.map(\.id), ["b", "a"])
        XCTAssertEqual(store.spool.pendingCount(), 0)
    }

    /// Random sequences of everything that touches the history, checked against a plain model after each step.
    func testAnySequenceOfStepsMatchesTheModel() throws {
        for index in 0..<40 {
            let seed = XorShift64.seed(base: 0x7E11, index: index)
            var random = XorShift64(seed: seed)
            var trace = MBTTrace(suite: "HistoryReturn", seed: seed)
            let dir = try makeTempDir()
            let keyboard = Keyboard()
            let companion = try makeCompanion(in: dir, keyboard: keyboard, defaults: try makeDefaults())
            let store = companion.historyStore
            var today = base
            companion.now = { today }
            var stored: [TellHistoryEntry] = []         // history.json
            var waiting: [TellHistoryEntry] = []        // the keyboard's spool
            var published: [TellHistoryEntry]?

            for step in 0..<30 {
                let before = (history: companion.history, revision: companion.searchRevision, tries: keyboard.tries)
                let time = Double(random.next() % 4) * 40_000      // few times: many ties, more than one day
                var drained = false
                switch random.next() % 9 {
                case 0:
                    trace.record("record at \(time)")
                    let new = entry("r\(step)", time)
                    XCTAssertTrue(companion.recordDictation(id: new.id, text: new.text, source: new.source, createdAt: new.createdAt))
                    stored = ordered([new] + stored)
                case 1:
                    trace.record("keyboard at \(time)")
                    // One waiting entry per time: the spool folder has no order of its own.
                    guard !waiting.contains(where: { $0.createdAt == base.addingTimeInterval(time) }) else { break }
                    waiting.append(entry("k\(step)", time))
                    XCTAssertTrue(store.spool.enqueue(waiting[waiting.count - 1]))
                case 2 where !stored.isEmpty && companion.history == stored:
                    trace.record("delete")
                    let gone = random.pick(stored)
                    XCTAssertTrue(companion.deleteHistory(gone, recordings: .forTest()))
                    stored.removeAll { $0.id == gone.id }
                case 3 where !stored.isEmpty:
                    trace.record("another process edits, unsorted")
                    let changed = Int(random.next() % UInt64(stored.count))
                    stored[changed].text = "Extern \(step)"
                    stored.shuffle(using: &random)
                    try rewrite(stored, store.url)
                    stored = ordered(stored)
                case 4:
                    trace.record("next day")
                    today.addTimeInterval(86_400)
                case 5:
                    trace.record("App Group toggles")
                    keyboard.isAvailable.toggle()
                case 6 where !stored.isEmpty:
                    trace.record("replay an already stored ID")
                    let replay = random.pick(stored)
                    XCTAssertTrue(store.spool.enqueue(entry(replay.id, time, "Stale copy")))
                    companion.drainKeyboardSpool()
                    stored = ordered(waiting + stored)
                    waiting = []
                    drained = true
                    XCTAssertEqual(companion.history, stored, trace.failure("replay keeps the saved text"))
                    XCTAssertEqual(store.spool.pendingCount(), 0)
                default:
                    trace.record("return")
                    companion.drainKeyboardSpool()
                    stored = ordered(waiting + stored)
                    waiting = []
                    drained = true
                    XCTAssertEqual(companion.history, stored, trace.failure("a return shows what is stored"))
                    XCTAssertEqual(store.spool.pendingCount(), 0, trace.failure("the spool is empty"))
                    if before.history == stored {
                        XCTAssertEqual(companion.searchRevision, before.revision, trace.failure("unchanged: no new search"))
                    }
                    let groups = TellDayGroup.make(stored, date: \.createdAt, now: today)
                    XCTAssertEqual(companion.historyGroups.map(\.title), groups.map(\.title), trace.failure("day titles"))
                    XCTAssertEqual(companion.historyGroups.map(\.items), groups.map(\.items), trace.failure("day groups"))
                }
                if companion.searchRevision != before.revision || drained, keyboard.isAvailable { published = recent(companion.history) }
                XCTAssertEqual(keyboard.shown, published, trace.failure("the keyboard has the newest three"))
                XCTAssertLessThanOrEqual(keyboard.tries, before.tries + 1, trace.failure("one publish per step"))
                if !stored.isEmpty {
                    let disk = try JSONDecoder.tell.decode([TellHistoryEntry].self, from: Data(contentsOf: store.url))
                    XCTAssertEqual(ordered(disk), stored, trace.failure("nothing is lost on disk"))
                }
            }
        }
    }
}

// MARK: - 3-Step Onboarding State Machine & Copy-Gate Tests

@MainActor
final class OnboardingFlowTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        suite = "tell.onboarding.tests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    func testCompletedAndLegacyUsersMigrateCleanly() {
        // 3 progress segments for the 3 steps; no style page, no "incomplete" page.
        XCTAssertEqual(OnboardingStep.progressSegmentCount, 3)
        XCTAssertEqual(OnboardingStep.allCases, [.speak, .keyboard, .practice])
        XCTAssertEqual(OnboardingStep.speak.progressIndex, 0)
        XCTAssertEqual(OnboardingStep.keyboard.progressIndex, 1)
        XCTAssertEqual(OnboardingStep.practice.progressIndex, 2)

        // Fresh install starts at Screen 1 (.speak).
        XCTAssertEqual(OnboardingProgress.decideLaunchStep(defaults: defaults, alreadySetUp: false), .speak)

        // Already completed users NEVER re-enter onboarding.
        OnboardingProgress.complete(defaults: defaults)
        XCTAssertNil(OnboardingProgress.decideLaunchStep(defaults: defaults, alreadySetUp: false))

        // Users whose keyboard + mic already work never see onboarding and get marked completed.
        defaults.removeObject(forKey: OnboardingProgress.completedKey)
        XCTAssertNil(OnboardingProgress.decideLaunchStep(defaults: defaults, alreadySetUp: true))
        XCTAssertTrue(defaults.bool(forKey: OnboardingProgress.completedKey))

        // Current & legacy saved pages map deterministically into the 3-step state machine;
        // the retired style and "incomplete" pages resume at the keyboard step.
        let legacyMap: [(String, OnboardingStep)] = [
            ("setup", .speak),
            ("welcome", .speak),
            ("demo", .speak),
            ("permissions", .keyboard),
            ("allow", .keyboard),
            ("word", .keyboard),
            ("waiting", .keyboard),
            ("preferences", .keyboard),
            ("try", .practice),
            ("ready", .keyboard),
            ("speak", .speak),
            ("keyboard", .keyboard),
            ("practice", .practice),
            ("incomplete", .keyboard),
        ]
        for (raw, expected) in legacyMap {
            defaults.set(false, forKey: OnboardingProgress.completedKey)
            defaults.set(raw, forKey: OnboardingProgress.pageKey)
            XCTAssertEqual(
                OnboardingProgress.decideLaunchStep(defaults: defaults, alreadySetUp: false),
                expected,
                "saved page '\(raw)' should map to \(expected)"
            )
        }
    }

    func testThreeStepHappyPathSequence() {
        let machine = OnboardingStateMachine(initialStep: .speak, microphoneGranted: false, microphoneDenied: false, defaults: defaults)
        XCTAssertEqual(machine.step, .speak)
        XCTAssertEqual(machine.firstSpeak, .needsMic)

        machine.microphonePromptFinished(granted: true)
        XCTAssertEqual(machine.firstSpeak, .listening)

        machine.beginTranscribing()
        XCTAssertEqual(machine.firstSpeak, .transcribing)

        machine.completeFirstSpeak(transcript: "  ")
        XCTAssertEqual(machine.firstSpeak, .silent)

        machine.retryFirstSpeak(microphoneGranted: true, microphoneDenied: false)
        XCTAssertEqual(machine.firstSpeak, .listening)

        machine.completeFirstSpeak(transcript: "Bin in fünf Minuten da.")
        XCTAssertEqual(machine.firstSpeak, .result("Bin in fünf Minuten da."))

        machine.advanceFromSpeak(microphoneGranted: true)
        XCTAssertEqual(machine.step, .keyboard, "no style page in between")
        XCTAssertEqual(machine.firstSentence, "Bin in fünf Minuten da.")
        XCTAssertEqual(machine.sentence, "Bin in fünf Minuten da.")

        // Returning from Settings without adding the keyboard opens fallback help.
        machine.markOpenedSettingsFromKeyboard()
        machine.returnedFromSettingsOnKeyboard(keyboardAdded: false)
        XCTAssertTrue(machine.keyboardReturnedWithoutAdding)

        machine.returnedFromSettingsOnKeyboard(keyboardAdded: true)
        XCTAssertFalse(machine.keyboardReturnedWithoutAdding)
        machine.advanceFromKeyboardConfirmed()
        XCTAssertEqual(machine.step, .practice)
        XCTAssertEqual(machine.practiceText, "Bin in fünf Minuten da.", "the practice continues the user's own message")
    }

    func testSpeakGoesStraightToKeyboardEvenWhenAccessOff() {
        let machine = OnboardingStateMachine(microphoneGranted: true, fullAccess: .off, defaults: defaults)
        machine.advanceFromSpeak(microphoneGranted: true, keyboardReady: false)
        XCTAssertEqual(machine.step, .keyboard)
        XCTAssertNotEqual(machine.step, .practice)
    }

    func testReadyKeyboardSkipsSetupAndLaterEndsOnboarding() {
        let machine = OnboardingStateMachine(microphoneGranted: true, fullAccess: .on, defaults: defaults)
        machine.advanceFromSpeak(microphoneGranted: true, keyboardReady: true)
        XCTAssertEqual(machine.step, .practice)
        XCTAssertFalse(machine.leftForLater)
        machine.later()
        XCTAssertTrue(machine.leftForLater, "„Später“ goes straight to History")
        XCTAssertEqual(machine.step, .practice, "no extra page after „Später“")
    }

    /// The style switcher only ever shows the user's own sentence, never a canned example, and
    /// says so honestly when another style writes it the same.
    func testStyleVersionsKeepTheUsersOwnSentence() {
        let raw = "ich komme gleich. wir starten um neun."
        let versions = OnboardingStyleChoice.allCases.map { $0.version(of: raw, language: "de-DE") }
        XCTAssertEqual(Set(versions).count, 3)
        for choice in OnboardingStyleChoice.allCases {
            XCTAssertEqual(choice.version(of: raw, language: "de-DE"), TranscriptFormatter.format(raw, style: choice.dictationStyle, language: "de-DE"))
            XCTAssertFalse(choice.soundsLikeAnother(raw, language: "de-DE"))
        }
        for text in ["123", "OK"] {
            let all = OnboardingStyleChoice.allCases.map { $0.version(of: text, language: "en-US") }
            for choice in OnboardingStyleChoice.allCases {
                let version = choice.version(of: text, language: "en-US")
                let formatted = TranscriptFormatter.format(text, style: choice.dictationStyle, language: "en-US")
                XCTAssertEqual(version, formatted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : formatted)
                XCTAssertFalse(version.isEmpty)
                XCTAssertEqual(choice.soundsLikeAnother(text, language: "en-US"), all.filter { $0 == version }.count > 1)
            }
        }
    }

    func testGuideHonorsKeyboardListBeforeStaleAccess() {
        XCTAssertEqual(KeyboardGuide.resolve(added: false, access: .on), .add)
        XCTAssertEqual(KeyboardGuide.resolve(added: nil, access: .unconfirmed).completed, 0)
        XCTAssertEqual(KeyboardGuide.resolve(added: true, access: .unconfirmed), .verify)
        XCTAssertEqual(KeyboardGuide.resolve(added: true, access: .off), .allow)
        XCTAssertEqual(KeyboardGuide.allow.completed, 2)
        XCTAssertEqual(KeyboardGuide.resolve(added: true, access: .on).completed, 3)
    }

    /// The drawn access row and the main action never disagree, and the row never claims a state
    /// iOS hasn't reported: before the keyboard opened once, it says the check happens when trying.
    func testAccessRowAndMainActionNeverDisagree() {
        for added in [nil, false, true] as [Bool?] {
            for access in [KeyboardFullAccess.unconfirmed, .off, .on] {
                let guide = KeyboardGuide.resolve(added: added, access: access)
                switch guide.accessRow {
                case .off: XCTAssertTrue(guide.opensSettings, "\(guide): a switch shown off sends to Settings")
                case .on, .checkedWhenTrying: XCTAssertFalse(guide.opensSettings, "\(guide): nothing left in Settings")
                }
                if access == .unconfirmed, added == true {
                    XCTAssertEqual(guide.accessRow, .checkedWhenTrying, "Unknown access is never drawn as off")
                }
                if access == .on, added == true { XCTAssertEqual(guide.accessRow, .on) }
            }
        }
    }

    func testSetupOnlyOffersTheNextUsefulAction() {
        XCTAssertEqual(SetupNextStep.resolve(added: false, access: .on, microphone: true, model: true), .keyboard)
        XCTAssertEqual(SetupNextStep.resolve(added: true, access: .off, microphone: false, model: false), .access)
        XCTAssertEqual(SetupNextStep.resolve(added: true, access: .unconfirmed, microphone: false, model: false), .verify)
        XCTAssertEqual(SetupNextStep.resolve(added: true, access: .on, microphone: false, model: false), .microphone)
        XCTAssertEqual(SetupNextStep.resolve(added: true, access: .on, microphone: true, model: false), .model)
        XCTAssertEqual(SetupNextStep.resolve(added: true, access: .on, microphone: true, model: true), .ready)
    }

    func testPracticeCheckRestartsAfterOpeningSettings() {
        let machine = OnboardingStateMachine(initialStep: .practice, defaults: defaults)
        machine.notePracticeFullAccessTimedOut(tellKeyboardShown: true)
        XCTAssertEqual(machine.practiceGuidance, .enableFullAccess)
        machine.beginPracticeCheck()
        XCTAssertEqual(machine.practiceGuidance, .switchWithGlobe)
        machine.updatePracticeEnvironment(fullAccess: .off, keyboardShown: true)
        XCTAssertEqual(machine.practiceGuidance, .enableFullAccess)
        machine.updatePracticeEnvironment(fullAccess: .on, keyboardShown: true)
        XCTAssertEqual(machine.practiceGuidance, .tapTellKey)
    }

    func testEmptyFieldNeverCountsEvenAfterInsertionSignal() {
        let machine = OnboardingStateMachine(initialStep: .practice, fullAccess: .on, defaults: defaults)
        machine.notePracticeDictationInserted(resultID: "r-empty")
        machine.practiceText = "   "
        XCTAssertEqual(machine.practiceGuidance, .switchWithGlobe)
        machine.practiceText = "Hallo"
        XCTAssertEqual(machine.practiceGuidance, .hit("Hallo"))
    }

    func testPreferencesChoicesPersistToLanguageSettingsAndKeyboardBridge() {
        let languages = LanguageSettings(defaults: defaults)
        let bridge = KeyboardBridge(defaults: defaults)

        // Fresh defaults map to Automatic + Clean & clear (.polished).
        XCTAssertEqual(OnboardingLanguageChoice(dictationLanguage: languages.dictationLanguage), .automatic)
        XCTAssertEqual(OnboardingStyleChoice(style: bridge.style), .polished)

        // Language chips write straight into LanguageSettings.
        OnboardingLanguageChoice.german.apply(to: languages)
        XCTAssertEqual(languages.dictationLanguage, "de-DE")
        XCTAssertEqual(OnboardingLanguageChoice(dictationLanguage: languages.dictationLanguage), .german)
        XCTAssertEqual(OnboardingLanguageChoice(dictationLanguage: "de-AT"), .german)

        OnboardingLanguageChoice.english.apply(to: languages)
        XCTAssertEqual(languages.dictationLanguage, "en-US")
        XCTAssertEqual(OnboardingLanguageChoice(dictationLanguage: languages.dictationLanguage), .english)
        XCTAssertEqual(OnboardingLanguageChoice(dictationLanguage: "en-GB"), .english)

        OnboardingLanguageChoice.automatic.apply(to: languages)
        XCTAssertNil(languages.dictationLanguage)
        XCTAssertEqual(OnboardingLanguageChoice(dictationLanguage: languages.dictationLanguage), .automatic)

        // Style cards write straight into KeyboardBridge.style.
        OnboardingStyleChoice.casual.apply(to: bridge)
        XCTAssertEqual(bridge.style, .casual)
        XCTAssertEqual(OnboardingStyleChoice(style: bridge.style), .casual)

        OnboardingStyleChoice.notes.apply(to: bridge)
        XCTAssertEqual(bridge.style, .notes)
        XCTAssertEqual(OnboardingStyleChoice(style: bridge.style), .notes)

        OnboardingStyleChoice.polished.apply(to: bridge)
        XCTAssertEqual(bridge.style, .polished)
        XCTAssertNil(OnboardingStyleChoice(style: .verbatim))
    }

    // fängt: Screen 2 bleibt nach der Rückkehr aus den Einstellungen auf grauer ③ stehen (Build ≤ 46)
    func testKeyboardAutoAdvanceOnConfirmedFullAccessOrReturnFromSettings() {
        let machine = OnboardingStateMachine(initialStep: .keyboard, microphoneGranted: true, fullAccess: .off, defaults: defaults)

        // Already-added keyboard without Full Access: never auto-advance on entry.
        XCTAssertFalse(machine.canAutoAdvanceFromKeyboard(keyboardAdded: true, fullAccess: .unconfirmed))
        // Full Access confirmed on is enough on its own.
        XCTAssertTrue(machine.canAutoAdvanceFromKeyboard(keyboardAdded: true, fullAccess: .on))
        XCTAssertFalse(machine.canAutoAdvanceFromKeyboard(keyboardAdded: false, fullAccess: .on))

        // Opening Settings still waits for the actual return to the app.
        machine.markOpenedSettingsFromKeyboard()
        XCTAssertFalse(machine.canAutoAdvanceFromKeyboard(keyboardAdded: true, fullAccess: .unconfirmed))

        // Back from Settings with Tell listed: iOS can't confirm Full Access before the keyboard
        // opened in a real field (step 3), so the step moves on by itself instead of waiting on ③.
        machine.returnedFromSettingsOnKeyboard(keyboardAdded: true)
        XCTAssertTrue(machine.canAutoAdvanceFromKeyboard(keyboardAdded: true, fullAccess: .off))
        XCTAssertTrue(machine.canAutoAdvanceFromKeyboard(keyboardAdded: true, fullAccess: .unconfirmed))
        XCTAssertTrue(machine.canAutoAdvanceFromKeyboard(keyboardAdded: true, fullAccess: .on))
        XCTAssertFalse(machine.canAutoAdvanceFromKeyboard(keyboardAdded: false, fullAccess: .unconfirmed))
        XCTAssertFalse(machine.keyboardReturnedWithoutAdding)
    }

    func testKeyboardStepOffersContinueToTryOnceKeyboardIsAddedEvenWithUnconfirmedFullAccess() {
        let machine = OnboardingStateMachine(
            initialStep: .keyboard,
            microphoneGranted: true,
            fullAccess: .unconfirmed,
            defaults: defaults
        )
        XCTAssertEqual(KeyboardGuide.resolve(added: false, access: .unconfirmed), .add)
        XCTAssertEqual(KeyboardGuide.resolve(added: true, access: .unconfirmed), .verify)
        XCTAssertFalse(
            machine.canAutoAdvanceFromKeyboard(keyboardAdded: true, fullAccess: .unconfirmed),
            "without a return from Settings auto-advance still waits, but the continue button is available"
        )
        XCTAssertEqual(OnboardingCopy.continueToTryKey, "Continue to try")
    }

    func testKeyboardStepOpenedSettingsSurvivesBackgroundKillAndReturnWithKeyboardAdded() {
        let first = OnboardingStateMachine(
            initialStep: .keyboard,
            microphoneGranted: true,
            fullAccess: .unconfirmed,
            defaults: defaults
        )
        XCTAssertFalse(first.openedSettingsOnKeyboardScreen)
        first.markOpenedSettingsFromKeyboard()
        XCTAssertTrue(OnboardingProgress.openedSettingsOnKeyboard(defaults: defaults))

        // iOS killed Tell while the user was in Settings: a fresh state machine reads the flag.
        let relaunched = OnboardingStateMachine(
            initialStep: .keyboard,
            microphoneGranted: true,
            fullAccess: .unconfirmed,
            defaults: defaults
        )
        XCTAssertTrue(relaunched.openedSettingsOnKeyboardScreen)
        XCTAssertEqual(KeyboardGuide.resolve(added: true, access: .unconfirmed), .verify)

        // User added the Tell keyboard and came back, Full Access still unconfirmed: the step
        // moves on by itself, step 3 checks Full Access in a real field.
        relaunched.returnedFromSettingsOnKeyboard(keyboardAdded: true)
        XCTAssertTrue(relaunched.canAutoAdvanceFromKeyboard(keyboardAdded: true, fullAccess: .unconfirmed))
        XCTAssertFalse(relaunched.keyboardReturnedWithoutAdding)
        relaunched.advanceFromKeyboardConfirmed()
        XCTAssertEqual(relaunched.step, .practice)
        XCTAssertFalse(
            OnboardingProgress.openedSettingsOnKeyboard(defaults: defaults),
            "leaving the keyboard step clears the short-lived Settings flag"
        )
    }

    func testMicDeniedStillReachesKeyboardAndLaterHasNoDeadEnd() {
        let machine = OnboardingStateMachine(initialStep: .speak, microphoneGranted: false, microphoneDenied: false, defaults: defaults)
        machine.microphonePromptFinished(granted: false)
        XCTAssertEqual(machine.firstSpeak, .micDenied)

        machine.advanceFromSpeak(microphoneGranted: false)
        XCTAssertEqual(machine.step, .keyboard)
        XCTAssertTrue(machine.skippedMicrophone)

        machine.markOpenedSettingsFromKeyboard()
        machine.later()
        XCTAssertTrue(machine.leftForLater)
        XCTAssertTrue(machine.skippedKeyboard)
        XCTAssertFalse(OnboardingProgress.openedSettingsOnKeyboard(defaults: defaults), "„Später“ leaves nothing half-open")
    }

    func testPracticeGuidanceIsSingleDeterministicState() {
        XCTAssertEqual(OnboardingStateMachine.fullAccessGrace, .milliseconds(1500))

        // Unconfirmed Full Access before timeout -> switchWithGlobe.
        XCTAssertEqual(
            PracticeGuidance.resolve(
                text: "",
                dictated: false,
                typedWithTell: 0,
                fullAccess: .unconfirmed,
                keyboardShown: false,
                fullAccessTimedOut: false
            ),
            .switchWithGlobe
        )

        // Unconfirmed Full Access after 1.5s grace timeout -> enableFullAccess.
        XCTAssertEqual(
            PracticeGuidance.resolve(
                text: "",
                dictated: false,
                typedWithTell: 0,
                fullAccess: .unconfirmed,
                keyboardShown: false,
                fullAccessTimedOut: true
            ),
            .enableFullAccess
        )

        // Explicitly off Full Access -> enableFullAccess immediately.
        XCTAssertEqual(
            PracticeGuidance.resolve(
                text: "",
                dictated: false,
                typedWithTell: 0,
                fullAccess: .off,
                keyboardShown: false,
                fullAccessTimedOut: false
            ),
            .enableFullAccess
        )

        // Full Access ON, keyboard hidden -> switchWithGlobe; keyboard shown -> tapTellKey.
        XCTAssertEqual(
            PracticeGuidance.resolve(
                text: "",
                dictated: false,
                typedWithTell: 0,
                fullAccess: .on,
                keyboardShown: false,
                fullAccessTimedOut: false
            ),
            .switchWithGlobe
        )
        XCTAssertEqual(
            PracticeGuidance.resolve(
                text: "",
                dictated: false,
                typedWithTell: 0,
                fullAccess: .on,
                keyboardShown: true,
                fullAccessTimedOut: false
            ),
            .tapTellKey
        )

        // Inserted dictation that changed the field -> hit.
        let machine = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true, fullAccess: .on, practiceKeyboardShown: true, defaults: defaults)
        XCTAssertEqual(machine.practiceGuidance, .tapTellKey)
        machine.practiceText = "Bin in fünf Minuten da"
        machine.notePracticeDictationInserted(resultID: "r1")
        XCTAssertEqual(machine.practiceGuidance, .hit("Bin in fünf Minuten da"))

        // Typing 3 words with another keyboard does nothing; typing them with Tell only says the
        // keyboard is set up. Neither is „Treffer.“
        let typingMachine = OnboardingStateMachine(initialStep: .practice, microphoneGranted: true, fullAccess: .on, practiceKeyboardShown: false, defaults: defaults)
        typingMachine.handlePracticeTextChange(from: "", to: "eins zwei drei", tellKeyboardShown: false)
        typingMachine.practiceText = "eins zwei drei"
        XCTAssertEqual(typingMachine.practiceGuidance, .switchWithGlobe)

        typingMachine.updatePracticeEnvironment(fullAccess: .on, keyboardShown: true)
        typingMachine.handlePracticeTextChange(from: "", to: "eins zwei drei", tellKeyboardShown: true)
        XCTAssertEqual(typingMachine.practiceGuidance, .keyboardSetUp)
    }

    func testOnboardingCopyGateEnforcesCraftAndBilingualKeys() throws {
        let appBundle = Bundle(for: DictationController.self)
        let deBundle = try XCTUnwrap(
            appBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)),
            "German lproj bundle must exist"
        )
        let enBundle = try XCTUnwrap(
            appBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)),
            "English lproj bundle must exist"
        )

        // Suggested sentence: no "ähm" and no English filler "um".
        let deSuggestion = try XCTUnwrap(OnboardingCopy.expectedGermanCopy[OnboardingCopy.suggestionSentenceKey])
        XCTAssertFalse(deSuggestion.localizedCaseInsensitiveContains("ähm"))
        XCTAssertFalse(deSuggestion.localizedCaseInsensitiveContains("aehm"))
        XCTAssertFalse(OnboardingCopy.suggestionSentenceKey.lowercased().contains(" um "))
        XCTAssertFalse(OnboardingCopy.suggestionSentenceKey.lowercased().contains("um,"))

        // Pre-permission CTA must never say "Allow" or "Erlauben" (App Review 5.1.1(iv)).
        XCTAssertNotEqual(OnboardingCopy.continueKey.lowercased(), "allow")
        XCTAssertNotEqual(OnboardingCopy.expectedGermanCopy[OnboardingCopy.continueKey]?.lowercased(), "erlauben")

        XCTAssertEqual(Set(OnboardingCopy.allLocalizationKeys), Set(OnboardingCopy.expectedGermanCopy.keys))
        for key in OnboardingCopy.allLocalizationKeys {
            let de = deBundle.localizedString(forKey: key, value: "__MISSING__", table: nil)
            let en = enBundle.localizedString(forKey: key, value: "__MISSING__", table: nil)
            XCTAssertNotEqual(de, "__MISSING__", "Missing German localization for key: \(key)")
            XCTAssertNotEqual(en, "__MISSING__", "Missing English localization for key: \(key)")
            XCTAssertFalse(de.isEmpty, "Empty German localization for key: \(key)")
            XCTAssertFalse(en.isEmpty, "Empty English localization for key: \(key)")

            if let expected = OnboardingCopy.expectedGermanCopy[key] {
                XCTAssertEqual(de, expected, "German localization mismatch for key: \(key)")
            }

            // Craft gates on German UI copy: no em/en dashes, no "ähm", no technical jargon.
            XCTAssertFalse(en.contains("—") || en.contains("–"), key)
            XCTAssertFalse(de.contains("—"), "Em-dash forbidden in German UI copy: \(de)")
            XCTAssertFalse(de.contains("–"), "En-dash forbidden in German UI copy: \(de)")
            XCTAssertFalse(de.localizedCaseInsensitiveContains("ähm"), "Filler 'ähm' forbidden in onboarding copy: \(de)")
            XCTAssertFalse(de.localizedCaseInsensitiveContains("aehm"), "Filler 'aehm' forbidden in onboarding copy: \(de)")
            for term in OnboardingCopy.forbiddenTechnicalTerms {
                XCTAssertFalse(de.localizedCaseInsensitiveContains(term), "Technical term '\(term)' forbidden in DE onboarding copy: \(de)")
                XCTAssertFalse(en.localizedCaseInsensitiveContains(term), "Technical term '\(term)' forbidden in EN onboarding copy: \(en)")
            }
        }
    }
}

// MARK: - TellSearchView Snippet & Highlight Tests

final class TellSearchPreviewTests: XCTestCase {
    func testLongTextCentersSnippetAroundMiddleMatchAndHighlights() throws {
        let longText = "Heute Morgen haben wir das gesamte Quartal ausführlich besprochen und alle offenen Aufgaben aus dem Kundenfeedback sortiert. Danach habe ich kurz gefragt ob wir in fünf Minuten noch einen Kaffee holen können bevor das nächste Treffen im großen Konferenzraum beginnt und alle Unterlagen fertig verteilt sind."
        let snippet = TellSearchPreview.snippet(in: longText, query: "Kaffee", maxLength: 110, leadingContext: 35)

        XCTAssertTrue(snippet.hasLeadingEllipsis, "Long prefix before match should be trimmed with leading ellipsis")
        XCTAssertTrue(snippet.hasTrailingEllipsis, "Long suffix after match should be trimmed with trailing ellipsis")
        XCTAssertTrue(snippet.text.hasPrefix("…"))
        XCTAssertTrue(snippet.text.hasSuffix("…"))
        XCTAssertEqual(snippet.matchedText, "Kaffee")
        XCTAssertLessThanOrEqual(snippet.text.count, 130)

        let attributed = TellSearchPreview.attributedSnippet(in: longText, query: "Kaffee", prefix: "Im Diktat", maxLength: 110, leadingContext: 35)
        let emphasizedRuns = attributed.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        XCTAssertEqual(emphasizedRuns.count, 1)
        let highlightedRun = try XCTUnwrap(emphasizedRuns.first)
        XCTAssertEqual(String(attributed[highlightedRun.range].characters), "Kaffee")
        XCTAssertNotNil(highlightedRun.foregroundColor)
        XCTAssertNotNil(highlightedRun.backgroundColor)
    }

    func testEmptyQueryReturnsCleanSnippetWithoutHighlights() {
        let shortText = "Kurze Notiz ohne Treffer."
        let shortSnippet = TellSearchPreview.snippet(in: shortText, query: "   ", maxLength: 120)
        XCTAssertEqual(shortSnippet.text, shortText)
        XCTAssertNil(shortSnippet.matchRange)
        XCTAssertFalse(shortSnippet.hasLeadingEllipsis)
        XCTAssertFalse(shortSnippet.hasTrailingEllipsis)

        let longText = String(repeating: "Langer Beispieltext ohne Suchbegriff ", count: 8)
        let longSnippet = TellSearchPreview.snippet(in: longText, query: "", maxLength: 80)
        XCTAssertNil(longSnippet.matchRange)
        XCTAssertFalse(longSnippet.hasLeadingEllipsis)
        XCTAssertTrue(longSnippet.hasTrailingEllipsis)
        XCTAssertTrue(longSnippet.text.hasSuffix("…"))

        let attributed = TellSearchPreview.attributedSnippet(in: longText, query: "")
        XCTAssertTrue(attributed.runs.allSatisfy { $0.inlinePresentationIntent == nil })
    }

    func testCaseInsensitiveAndGermanUmlautHighlighting() throws {
        let text = "Bin in fünf Minuten da, bringst du noch einen Kaffee mit?"
        let upper = TellSearchPreview.attributedSnippet(in: text, query: "KAFFEE")
        let upperHits = upper.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        XCTAssertEqual(upperHits.count, 1)
        XCTAssertEqual(String(upper[try XCTUnwrap(upperHits.first).range].characters), "Kaffee")

        let umlaut = TellSearchPreview.attributedSnippet(in: text, query: "fuenf")
        let umlautHits = umlaut.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        XCTAssertEqual(umlautHits.count, 1)
        XCTAssertEqual(String(umlaut[try XCTUnwrap(umlautHits.first).range].characters), "fünf")

        let title = TellSearchPreview.attributedTitle("Produkt-Check · Wochenstart", query: "wochenstart")
        let titleHits = title.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        XCTAssertEqual(titleHits.count, 1)
        XCTAssertEqual(String(title[try XCTUnwrap(titleHits.first).range].characters), "Wochenstart")
    }
}


/// Build 37: tapping a meeting search hit routes to the exact transcript turn
/// (`meetingID`, `turnID`) so the detail view opens the transcript and highlights it.
@MainActor
final class TellSearchRoutingTests: XCTestCase {
    private func meeting() -> TellMeeting {
        TellMeeting(
            id: "m1",
            title: "Wochenplanung",
            start: Date(timeIntervalSince1970: 1_000),
            notes: ["Kaffee ist alle"],
            transcript: [
                TellTranscriptTurn(id: "turn-1", speaker: "Luca", timestamp: "00:00", text: "Guten Morgen zusammen"),
                TellTranscriptTurn(id: "turn-2", speaker: "Mara", timestamp: "00:12", text: "Die Rechnung kommt am Freitag"),
            ]
        )
    }

    func testMeetingTranscriptHitCarriesMeetingAndTurnIDs() throws {
        let meeting = meeting()
        let results = TellSearch.run("Freitag", history: [], meetings: [meeting], words: [], snippets: [])
        let hit = try XCTUnwrap(results.hits.first { $0.scope == .meetings })
        XCTAssertEqual(hit.context, "Im Transkript")
        XCTAssertEqual(hit.target, TellSearchTarget(meetingID: "m1", turnID: "turn-2"))
        XCTAssertEqual(TellSearchNavigation.target(for: hit), TellSearchTarget(meetingID: "m1", turnID: "turn-2"))
        XCTAssertEqual(TellSearchNavigation.focusTurnID(for: hit), "turn-2")
    }

    func testMeetingTitleOrNoteHitRoutesToMeetingWithoutATurn() throws {
        let meeting = meeting()
        let title = TellSearch.run("Wochenplanung", history: [], meetings: [meeting], words: [], snippets: [])
        let titleHit = try XCTUnwrap(title.hits.first { $0.scope == .meetings })
        XCTAssertEqual(titleHit.target, TellSearchTarget(meetingID: "m1", turnID: nil))
        XCTAssertNil(TellSearchNavigation.focusTurnID(for: titleHit))

        let note = TellSearch.run("Kaffee", history: [], meetings: [meeting], words: [], snippets: [])
        let noteHit = try XCTUnwrap(note.hits.first { $0.scope == .meetings })
        XCTAssertEqual(noteHit.target, TellSearchTarget(meetingID: "m1", turnID: nil))

        let historyHit = TellSearch.run("Freitag", history: [
            TellHistoryEntry(id: "h1", text: "Am Freitag", createdAt: Date(), source: .app)
        ], meetings: [], words: [], snippets: []).hits.first
        XCTAssertNil(historyHit?.target)
        XCTAssertNil(TellSearchNavigation.target(for: try XCTUnwrap(historyHit)))
    }

    func testDetailOpensTranscriptTabForAFocusedTurn() {
        XCTAssertEqual(TellMeetingDetailView.initialTab(focusTurnID: "turn-2"), .transcript)
        XCTAssertEqual(TellMeetingDetailView.initialTab(focusTurnID: nil), .notes)
    }
}
