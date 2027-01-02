import Foundation
import TellShared
import UIKit
import XCTest
@testable import Tell

@MainActor
final class WaveE4IOSSpeedTests: XCTestCase {
    // MARK: - Shared App Group defaults

    func testSharedGroupDefaultsIsOneHandleForPolls() {
        let shared = TellAppGroup.sharedGroupDefaults
        XCTAssertNotNil(shared)
        if let shared {
            XCTAssertTrue(TellAppGroup.defaults === shared)
        }
    }

    // MARK: - KeyboardBridge warm heartbeat & decode cache

    private func keyboardSignature(_ snapshot: KeyboardSnapshot) -> KeyboardSnapshot {
        var copy = snapshot
        copy.heartbeat = 0
        copy.writtenAt = nil
        return copy
    }

    func testWarmHeartbeatIsTinyAndKeepsSnapshotAvailableWithoutRewritingJSON() throws {
        let dir = try makeTempDir()
        let defaults = try makeDefaults()
        let bridge = KeyboardBridge(defaults: defaults, containerURL: dir)
        let ipc = dir.appendingPathComponent("BridgeIPC", isDirectory: true)
        let snapshotURL = ipc.appendingPathComponent("keyboard.snapshot")
        let heartbeatURL = dir.appendingPathComponent("warm-heartbeat")

        let t0 = Date().timeIntervalSince1970
        let ready = KeyboardSnapshot(state: .ready, heartbeat: t0, expiresAt: t0 + 900)
        bridge.publish(ready)
        let full = try Data(contentsOf: snapshotURL)
        XCTAssertGreaterThan(full.count, 8)
        XCTAssertEqual(try Data(contentsOf: heartbeatURL).count, 8, "heartbeat file stays 8 bytes")

        // Same content, newer heartbeat: only the 8-byte file changes, availability stays fresh.
        let later = KeyboardSnapshot(state: .ready, heartbeat: t0 + 50, expiresAt: t0 + 900)
        bridge.publish(later)
        XCTAssertEqual(try Data(contentsOf: snapshotURL), full, "warm idle never rewrites the full snapshot")
        XCTAssertEqual(try Data(contentsOf: heartbeatURL).count, 8)

        let seen = bridge.snapshot()
        XCTAssertEqual(seen.heartbeat, t0 + 50)
        XCTAssertEqual(seen.state, .ready)
        XCTAssertTrue(seen.isAvailable(at: t0 + 51))
        XCTAssertFalse(seen.isAvailable(at: t0 + 54), "heartbeat still expires after 3 s")

        // A fresh bridge/process (keyboard) sees the same heartbeat from the tiny file.
        let other = KeyboardBridge(defaults: defaults, containerURL: dir)
        XCTAssertEqual(other.snapshot().heartbeat, t0 + 50)
        XCTAssertEqual(other.snapshot().state, .ready)

        // State changes still write the full snapshot immediately.
        let recording = KeyboardSnapshot(state: .recording, heartbeat: t0 + 51, expiresAt: t0 + 900, jobID: "job")
        bridge.publish(recording)
        let rewritten = try Data(contentsOf: snapshotURL)
        XCTAssertNotEqual(rewritten, full)
        XCTAssertEqual(bridge.snapshot().state, .recording)
        XCTAssertEqual(bridge.snapshot().jobID, "job")
        XCTAssertNotEqual(keyboardSignature(bridge.snapshot()), keyboardSignature(seen))
    }

    func testKeyboardBridgeReadsSameFlaggedSnapshotFromDefaultsWithoutContainer() throws {
        let defaults = try makeDefaults()
        let bridge = KeyboardBridge(defaults: defaults)
        let snapshot = KeyboardSnapshot(state: .ready, heartbeat: 100, expiresAt: 200)
        bridge.publish(snapshot)
        let read = bridge.snapshot()
        XCTAssertEqual(read.state, .ready)
        XCTAssertEqual(read.heartbeat, 100)
        XCTAssertEqual(read.expiresAt, 200)
        XCTAssertNotNil(read.writtenAt)
        bridge.publish(KeyboardSnapshot(state: .offline, heartbeat: 0, expiresAt: 0))
        XCTAssertEqual(bridge.snapshot().state, .offline)
    }

    // MARK: - Postprocessor & TranscriptFormatter prechecks

    func testPostprocessorPrechecksKeepOutputsAndLivePreviewRepair() {
        XCTAssertEqual(
            TellPostprocessor.preFormat(
                "ä Wieso können wir nicht aber 15.8undzwanzig machen?",
                language: "de-DE",
                livePreview: "Wieso können wir nicht aber 15.824 machen?"
            ),
            "Wieso können wir nicht aber 15.824 machen?"
        )
        XCTAssertEqual(
            TellPostprocessor.preFormat("Hallo Komma wir brauchen zwei Komma fünf Prozent", language: "de-DE"),
            "Hallo, wir brauchen 2,5 %"
        )
        XCTAssertEqual(
            TellPostprocessor.preFormat("Das ist gut Punkt", language: "de-DE", lineBreaks: false, punctuation: false),
            "Das ist gut Punkt"
        )
        XCTAssertEqual(
            TellPostprocessor.preFormat("Hallo Komma wie geht es dir Fragezeichen", language: "de-DE"),
            "Hallo, wie geht es dir?"
        )
    }

    func testFormatterStaticRegexesKeepKnownOutputs() {
        XCTAssertEqual(TranscriptFormatter.format("john@gmail.com is mine. call me", style: .polished), "john@gmail.com is mine. Call me.")
        XCTAssertEqual(TranscriptFormatter.format("Mail john@gmail.com", style: .casual), "mail john@gmail.com")
        XCTAssertEqual(
            TranscriptFormatter.format("bullet john@gmail.com bullet call Ravi", style: .notes),
            "- john@gmail.com\n- Call Ravi"
        )
        XCTAssertEqual(TranscriptFormatter.format("Hello. world! ok? yes", style: .polished), "Hello. World! Ok? Yes.")
        XCTAssertEqual(TranscriptFormatter.format("ich komme um 10 Uhr", style: .polished, language: "de-DE"), "Ich komme um 10 Uhr.")
        XCTAssertEqual(
            TranscriptFormatter.format("hallo    welt", style: .polished, language: "de-DE"),
            "Hallo welt."
        )
        XCTAssertEqual(TranscriptFormatter.format("I'm gonna call you later.", style: .polished, language: "en-US"), "I'm going to call you later.")
    }

    // MARK: - Swipe keys cache

    func testSwipeKeysAreCachedAndInvalidatedWithLayout() throws {
        let target = FixtureTextTarget(text: "")
        let engine = FullKeyboardEngine(target: target)
        engine.width = 402
        let portrait = engine.swipeKeys
        XCTAssertEqual(engine.cachedSwipeKeys, portrait, "built once and cached")
        XCTAssertEqual(engine.swipeKeys, portrait)

        engine.letterLayout = .qwertz
        let qwertz = engine.swipeKeys
        XCTAssertNotEqual(qwertz, portrait, "layout change invalidates the cache")
        XCTAssertEqual(engine.cachedSwipeKeys, qwertz)
    }

    // MARK: - Background writer durability

    func testBackgroundWriterCoalescesAndFlushesBeforeReads() throws {
        let dir = try makeTempDir()
        let url = dir.appendingPathComponent("coalesced.json")
        let writer = TellBackgroundWriter.shared
        for index in 0..<40 {
            writer.submit(key: "wave-e4:\(url.path)") {
                try Data("\(index)".utf8).write(to: url, options: .atomic)
            }
        }
        writer.flush()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "39", "newest coalesced write wins")

        let spool = TellDictationSpool(container: dir)
        let history = TellHistoryStore(directory: dir.appendingPathComponent("History", isDirectory: true), spool: spool)
        var entries: [TellHistoryEntry] = []
        for index in 0..<30 {
            entries.append(TellHistoryEntry(
                id: "h\(index)", text: "Diktat \(index)", createdAt: Date(timeIntervalSince1970: Double(index)), source: .app
            ))
            history.saveCoalesced(entries)
        }
        XCTAssertEqual(history.load().map(\.id), entries.reversed().map(\.id), "load flushes pending coalesced writes")
    }

    func testMeetingTranscriptUpdatesPersistThroughBackgroundWriterAndFlushOnRead() throws {
        let dir = try makeTempDir()
        let companion = TellCompanionStore(
            historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
            meetingStore: TellMeetingStore(directory: dir),
            glossaryStore: TellGlossaryStore(directory: dir),
            snippetStore: TellSnippetStore(directory: dir),
            sync: TellSyncController(directory: dir.appendingPathComponent("sync", isDirectory: true))
        )
        let meeting = TellMeeting(id: "m-bg", title: "Hintergrund", start: Date(timeIntervalSince1970: 1_780_000_000), duration: 60)
        XCTAssertTrue(companion.addMeeting(meeting))
        XCTAssertEqual(companion.meeting(id: "m-bg")?.id, "m-bg")

        for index in 1...25 {
            companion.updateMeetingTranscript(id: "m-bg", transcript: [
                TellTranscriptTurn(id: "t\(index)", speaker: "Luca", timestamp: "00:01", text: "Turn \(index)"),
            ])
        }
        XCTAssertEqual(companion.meeting(id: "m-bg")?.transcript.first?.text, "Turn 25", "in-memory truth updates at once")
        let onDisk = TellMeetingStore(directory: dir).loadAll().first { $0.id == "m-bg" }
        XCTAssertEqual(onDisk?.transcript.first?.text, "Turn 25", "a read flushes the coalesced background write")
    }

    // MARK: - Sync key rotation pulls before rotating

    func testSyncKeyRotationAbortsOnPullFailureAndKeepsOldKey() async throws {
        let dir = try makeTempDir()
        let sync = TellSyncController(directory: dir.appendingPathComponent("sync", isDirectory: true), defaults: try makeDefaults())
        sync.bonjourEnabled = false
        sync.setupNewVault()
        sync.relayURLString = "https://relay.test"
        let oldKey = try XCTUnwrap(sync.store.key())
        let oldWords = sync.words

        await sync.rotateKey(httpClient: FailingHTTPClient(), discoverSeconds: 0)
        XCTAssertEqual(sync.words, oldWords, "pull failure aborts rotation")
        XCTAssertEqual(sync.store.key()?.rootData, oldKey.rootData)
        XCTAssertTrue(sync.errorMessage?.contains("abgebrochen") == true, sync.errorMessage ?? "")
        XCTAssertNil(sync.statusMessage)
        XCTAssertTrue(sync.pendingVaultWipes.isEmpty)
        XCTAssertFalse(sync.hasUnwipedOldVault)
    }

    func testSyncKeyRotationPullsRemoteChangesAndWipesTheOldVault() async throws {
        let dir = try makeTempDir()
        let relay = RecordingRelay()
        let relayURL = URL(string: "https://relay.test")!
        let oldKey = SyncKey.random()

        // A remote device uploads a snippet under the old key.
        let remote = TellSyncStore(dir: dir.appendingPathComponent("remote", isDirectory: true), device: "mac")
        try remote.enable(key: oldKey)
        let remoteTransport = TellRelayTransport(baseURL: relayURL, key: oldKey, client: relay)
        let snippet = SyncSnippet(id: "s-remote", trigger: "mfg", text: "Vom Mac", updated: 10)
        _ = try await remote.sync(
            local: SyncSnapshot(snippets: [snippet]),
            remotes: [("relay", remoteTransport)],
            apply: { @Sendable _ in }
        )
        XCTAssertGreaterThan(relay.allBlobs().count, 0)

        let phone = TellSyncController(directory: dir.appendingPathComponent("phone", isDirectory: true), defaults: try makeDefaults())
        phone.bonjourEnabled = false
        XCTAssertTrue(phone.preparePairing(from: oldKey.words.joined(separator: " ")))
        XCTAssertTrue(phone.confirmPairing(expected: try XCTUnwrap(phone.pendingPairing)))
        phone.relayURLString = relayURL.absoluteString

        await phone.rotateKey(httpClient: relay, discoverSeconds: 0)
        XCTAssertNil(phone.errorMessage, phone.errorMessage ?? "")
        let newKey = try XCTUnwrap(phone.store.key())
        XCTAssertNotEqual(newKey.rootData, oldKey.rootData)
        XCTAssertEqual(phone.words, newKey.words)

        let snapshot = SyncExport.snapshot(of: phone.store.loadReplica(key: newKey).replica)
        XCTAssertEqual(snapshot.snippets.map(\.id), ["s-remote"], "remote changes were pulled into the new vault")
        XCTAssertTrue(relay.allBlobs().isEmpty, "old vault wiped from the relay")
        XCTAssertFalse(phone.hasUnwipedOldVault)
    }

    // MARK: - Learn how I type writes off the main thread

    private func makeJournal() throws -> (TypingJournal, URL, TypingJournalSettings) {
        let dir = try makeTempDir()
        let settings = TypingJournalSettings(defaults: try makeDefaults())
        settings.isEnabled = true
        return (TypingJournal(directory: dir, settings: settings), dir, settings)
    }

    private func tapKey(_ letter: String, in journal: TypingJournal, times: Int) throws {
        let key = try XCTUnwrap(KeyboardLayout(width: 390, language: .english).key(.character(letter)))
        for _ in 0..<times { journal.recordTap(on: key, at: CGPoint(x: key.frame.midX + 3, y: key.frame.midY)) }
    }

    func testQueuedJournalWritesAllReachTheDisk() throws {
        let (journal, dir, settings) = try makeJournal()
        let url = dir.appendingPathComponent(TypingJournal.fileName)
        for round in 0..<25 {
            try tapKey("a", in: journal, times: 41)
            journal.record(.picked, typed: "typed\(round)", final: "final\(round)")
        }
        try tapKey("b", in: journal, times: 7)
        XCTAssertEqual(journal.current.tapCount, 1_032, "memory never waits for the disk")
        XCTAssertEqual(journal.current.corrections.count, 25)

        TypingJournal.waitForWrites()
        XCTAssertEqual(TypingJournal.load(from: url).tapCount, 1_025, "all but the taps since the last write")
        journal.save()
        TypingJournal.waitForWrites()
        let stored = try JSONDecoder().decode(TypingJournalSnapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(stored, journal.current, "save writes the rest")
        XCTAssertEqual(stored.corrections.map(\.typed), (0..<25).map { "typed\($0)" }, "in order")
        XCTAssertEqual(TypingJournal(directory: dir, settings: settings).current, stored)
    }

    /// Two journals on one file, as the keyboard and the app's preview are: each writes while
    /// the other's writes are still queued, and neither takes the other's back.
    func testTwoJournalsWritingAtOnceLoseNothing() throws {
        let (keyboard, dir, settings) = try makeJournal()
        let app = TypingJournal(directory: dir, settings: settings)
        for round in 0..<20 {
            try tapKey("a", in: keyboard, times: 40)
            app.record(.picked, typed: "app\(round)", final: "x\(round)")
            try tapKey("b", in: app, times: 40)
            keyboard.record(.picked, typed: "keyboard\(round)", final: "y\(round)")
        }
        keyboard.save()
        app.save()
        TypingJournal.waitForWrites()
        let stored = TypingJournal.load(from: dir.appendingPathComponent(TypingJournal.fileName))
        XCTAssertEqual(stored.keys["a"]?.count, 800)
        XCTAssertEqual(stored.keys["b"]?.count, 800)
        XCTAssertEqual(stored.corrections.count, 40)
        _ = keyboard.typingLearning
        XCTAssertEqual(keyboard.current, stored, "and each picks up the other's")
    }

    func testDeletingWhatTellLearnedDropsQueuedWrites() async throws {
        let (journal, dir, settings) = try makeJournal()
        let url = dir.appendingPathComponent(TypingJournal.fileName)
        for round in 0..<20 { journal.record(.picked, typed: "old\(round)", final: "x\(round)") }
        _ = await TypingJournal.delete(in: dir, settings: settings)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "no queued write brings the file back")
        journal.record(.picked, typed: "new", final: "word")
        journal.save()
        TypingJournal.waitForWrites()
        XCTAssertEqual(TypingJournal.load(from: url).corrections.map(\.typed), ["new"])
    }
}
