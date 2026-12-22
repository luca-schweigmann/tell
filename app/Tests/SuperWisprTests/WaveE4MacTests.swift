import AVFoundation
import Foundation
import os
import XCTest
@testable import SuperWispr
import TellCore
import TellSync

private final class WakeupSession: URLSession, @unchecked Sendable {
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    override func webSocketTask(with request: URLRequest) -> URLSessionWebSocketTask {
        attempts.withLock { $0 += 1 }
        return URLSession.shared.webSocketTask(with: URLRequest(url: URL(fileURLWithPath: "/dev/null")))
    }
}

private struct OfflineRelay: SyncHTTPClient {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.notConnectedToInternet)
    }
}

private struct UnreadableWipeStore: PendingVaultWipeStore {
    struct Failure: Error {}
    func read() throws -> Data? { throw Failure() }
    func write(_ data: Data?) throws { throw Failure() }
}

private struct MeterFrame: Sendable {
    let level: Float
    let peak: Int16
}

@MainActor
final class WaveE4MacTests: XCTestCase {
    func testWakeupsReconnectAndStopInIncognito() async throws {
        let root = tempRoot("wakeup")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "wake-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let session = WakeupSession()
        let sync = DeviceSync(home: root, folder: .some(nil), relay: .some(URL(string: "https://relay.invalid")),
                              relayClient: OfflineRelay(), device: "test", defaults: defaults,
                              settings: settings, wakeupSession: session)
        try sync.store.enable(key: .random())
        sync.start()
        defer { sync.disable() }
        XCTAssertEqual(session.attempts.withLock { $0 }, 1)
        try await Task.sleep(for: .milliseconds(1250))
        XCTAssertEqual(session.attempts.withLock { $0 }, 2)
        sync.syncAfterWake()
        XCTAssertEqual(session.attempts.withLock { $0 }, 3)
        settings.incognitoMode = true
        XCTAssertTrue(sync.wakeups.isEmpty)
        sync.syncAfterWake()
        try await Task.sleep(for: .milliseconds(1250))
        XCTAssertEqual(session.attempts.withLock { $0 }, 3)
        settings.incognitoMode = false
        XCTAssertEqual(session.attempts.withLock { $0 }, 4)
    }

    // MARK: Hilfen

    private func tempRoot(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("wave-e4-\(name)-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeDevice(root: URL, name: String = "mac", folder: URL?, relay: URL? = nil,
                            relayClient: any SyncHTTPClient = OfflineRelay(),
                            wipeJobs: (any PendingVaultWipeStore)? = nil) -> DeviceSync {
        let home = root.appendingPathComponent(name, isDirectory: true)
        let suite = "wave-e4-sync-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        return DeviceSync(home: home, folder: .some(folder), relay: .some(relay), relayClient: relayClient,
                          device: "\(name)-\(UUID().uuidString.prefix(6))", defaults: defaults,
                          glossary: LocalGlossaryStore(url: home.appendingPathComponent("data/glossary.json")),
                          snippets: SnippetStore(url: home.appendingPathComponent("snippets/snippets.json"), device: name),
                          wipeJobs: wipeJobs)
    }

    // MARK: 1. Sync-Schlüsselwechsel: Pull-Abbruch, persistenter PendingVaultWipe, Retry

    func testOldVaultWipePersistsAcrossRelaunchAndClearsAfterRetry() async throws {
        let root = tempRoot("wipe")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("sync-folder", isDirectory: true)
        let device = makeDevice(root: root, folder: folder)
        let created = await device.createKey()
        let phrase = try XCTUnwrap(created)
        device.glossary.addTerm("Altbestand")
        let synced = await device.syncNow()
        XCTAssertNotNil(synced)

        let oldKey = try XCTUnwrap(device.store.key())
        let oldFolder = DeviceSync.folderTransportURL(folder, key: oldKey)
        let oldFiles = try FileManager.default.contentsOfDirectory(atPath: oldFolder.path).filter { $0.hasSuffix(".tsb") }
        XCTAssertFalse(oldFiles.isEmpty)

        // Fehlende Schreibrechte im alten Ordner: Rotation klappt, aber der alte Tresor bleibt liegen.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: oldFolder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: oldFolder.path) }

        let rotated = await device.rotateKey()
        let newPhrase = try XCTUnwrap(rotated)
        XCTAssertNotEqual(newPhrase, phrase)
        XCTAssertTrue(device.store.key()?.vaultID != oldKey.vaultID)
        XCTAssertTrue(device.hasUnwipedOldVault)
        XCTAssertEqual(device.pendingVaultWipes.count, 1)
        XCTAssertNotNil(device.vaultWipeFailure)
        let notice = try XCTUnwrap(device.oldVaultWipeNotice)
        XCTAssertFalse(notice.isEmpty)
        XCTAssertFalse(notice.contains("–"))
        XCTAssertFalse(notice.contains("—"))
        XCTAssertEqual(DeviceSync.retryOldVaultWipeTitle, "Jetzt erneut versuchen")

        let job = try XCTUnwrap(device.pendingVaultWipes.first)
        XCTAssertEqual(job.oldKeyRoot, oldKey.rootData)
        XCTAssertEqual(job.vaultPrefix, String(oldKey.vaultID.prefix(8)))
        XCTAssertTrue(job.remotes.contains {
            $0.kind == .folder && URL(fileURLWithPath: $0.location, isDirectory: true).standardizedFileURL == oldFolder.standardizedFileURL
        })
        let remaining = try FileManager.default.contentsOfDirectory(atPath: oldFolder.path).filter { $0.hasSuffix(".tsb") }
        XCTAssertFalse(remaining.isEmpty, "alter Tresor liegt noch im Ordner")

        let jobFile = device.store.dir.appendingPathComponent(DeviceSync.pendingWipeFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: jobFile.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: jobFile.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let persisted = try Data(contentsOf: jobFile)
        XCTAssertNil(persisted.range(of: Data(phrase.utf8)), "alte 12 Wörter stehen nicht im Klartext in der Auftragsdatei")

        // Neustart: ein neuer DeviceSync mit demselben Home liest den Auftrag wieder ein.
        let relaunched = makeDevice(root: root, folder: folder)
        XCTAssertTrue(relaunched.hasUnwipedOldVault)
        XCTAssertEqual(relaunched.pendingVaultWipes.count, 1)
        XCTAssertNotNil(relaunched.oldVaultWipeNotice)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: oldFolder.path)
        let retryRound = await relaunched.syncNow()
        XCTAssertNotNil(retryRound, "nächster Sync wiederholt den offenen Auftrag automatisch")
        XCTAssertFalse(relaunched.hasUnwipedOldVault)
        XCTAssertTrue(relaunched.pendingVaultWipes.isEmpty)
        XCTAssertNil(relaunched.oldVaultWipeNotice)
        XCTAssertFalse(FileManager.default.fileExists(atPath: jobFile.path))
        let left = try FileManager.default.contentsOfDirectory(atPath: oldFolder.path)
        XCTAssertTrue(left.isEmpty, "alter Tresor im Ordner restlos geleert")
    }

    func testRotationAbortsWhenRemotePullFailsAndKeepsOldKey() async throws {
        let root = tempRoot("pull")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("sync-folder", isDirectory: true)
        let relay = try XCTUnwrap(URL(string: "https://relay.invalid"))
        let device = makeDevice(root: root, folder: folder, relay: relay, relayClient: OfflineRelay())
        let created = await device.createKey()
        let phrase = try XCTUnwrap(created)
        device.glossary.addTerm("Bleibt")
        _ = await device.syncNow()

        let oldKey = try XCTUnwrap(device.store.key())
        let oldFolder = DeviceSync.folderTransportURL(folder, key: oldKey)
        let before = try FileManager.default.contentsOfDirectory(atPath: oldFolder.path).sorted()
        XCTAssertFalse(before.isEmpty)

        let result = await device.rotateKey()
        XCTAssertNil(result, "Pull-Fehler bricht die Rotation ab")
        XCTAssertTrue(device.store.key()?.vaultID == oldKey.vaultID)
        XCTAssertTrue(device.store.key()?.phrase == phrase)
        XCTAssertTrue(device.pendingVaultWipes.isEmpty)
        XCTAssertFalse(device.hasUnwipedOldVault)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: device.store.dir.appendingPathComponent(DeviceSync.pendingWipeFileName).path))
        guard case .rotationFailed(let message) = device.phase else {
            return XCTFail("erwartete deutsche Fehlermeldung, war \(device.phase)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertTrue(message.contains("Schlüsselwechsel"))
        XCTAssertTrue(message.contains("bisherigen 12 Wörter"))
        XCTAssertFalse(message.contains("–"))
        XCTAssertFalse(message.contains("—"))

        let after = try FileManager.default.contentsOfDirectory(atPath: oldFolder.path).sorted()
        XCTAssertEqual(after, before, "alter Tresor bleibt unverändert")
        // Kein neuer Tresor-Ordner: im Sync-Ordner liegt ausschließlich der alte Tresor.
        let vaults = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("tell-") }
        XCTAssertEqual(vaults, [oldFolder.lastPathComponent], "abgebrochene Rotation legt keinen neuen Tresor an")
    }

    func testUnreadableWipeJobsAreVisibleAndBlockRotation() async throws {
        let root = tempRoot("unreadable")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("sync-folder", isDirectory: true)
        let device = makeDevice(root: root, folder: folder, wipeJobs: UnreadableWipeStore())
        XCTAssertTrue(device.vaultWipesUnreadable)
        XCTAssertTrue(device.hasUnwipedOldVault)
        XCTAssertEqual(device.oldVaultWipeNotice ?? "", DeviceSync.oldVaultWipeUnreadableHint)

        let created = await device.createKey()
        let phrase = try XCTUnwrap(created)
        let oldKey = try XCTUnwrap(device.store.key())
        let result = await device.rotateKey()
        XCTAssertNil(result)
        XCTAssertTrue(device.store.key()?.vaultID == oldKey.vaultID)
        XCTAssertTrue(device.store.key()?.phrase == phrase)
        XCTAssertTrue(device.vaultWipesUnreadable)
        XCTAssertTrue(device.hasUnwipedOldVault)
        guard case .rotationFailed(let message) = device.phase else {
            return XCTFail("erwartete deutschen Fehler, war \(device.phase)")
        }
        XCTAssertEqual(message, DeviceSync.rotationStorageFailureMessage)
    }

    // MARK: 2. Geräteschutz-Pfadauflösung und markDone

    func testResolvedProtectedRecordingPathMarksMovedFileDone() async throws {
        let rig = PipelineContracts.Rig()
        let protected = DeviceHistory.directory.appendingPathComponent("rec-wave-e4-\(UUID().uuidString).wav")
        let done = protected.deletingPathExtension().appendingPathExtension("done.wav")
        try FileManager.default.createDirectory(at: DeviceHistory.directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: protected)
            try? FileManager.default.removeItem(at: done)
        }

        var pipeline = rig.pipeline(local: PipelineContracts.text("Hallo"))
        pipeline.recordingResolvedURL = { source in
            if FileManager.default.fileExists(atPath: source.path) {
                try? FileManager.default.moveItem(at: source, to: protected)
            }
            return protected
        }
        let outcome = await pipeline.run(samples: [Int16](repeating: 0, count: 16_000), rig.req(raw: true))
        XCTAssertEqual(outcome.kind, .pasted(.pasted))
        XCTAssertTrue(outcome.recordingKept)

        let resolvedURL = await AppController.resolvedRecording(rig.recording, pipeline: pipeline)
        let resolved = try XCTUnwrap(resolvedURL)
        XCTAssertTrue(DeviceHistory.protected(resolved))
        XCTAssertEqual(resolved.standardizedFileURL, protected.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: protected.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.recording.path))

        let marked = RecordingStore.markDone(resolved)
        XCTAssertEqual(marked.standardizedFileURL, done.standardizedFileURL)
        XCTAssertTrue(marked.lastPathComponent.hasSuffix(".done.wav"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: protected.path))
        XCTAssertTrue(RecordingStore.list(in: DeviceHistory.directory).contains {
            $0.url.standardizedFileURL == done.standardizedFileURL && $0.done
        })
    }

    // MARK: 3. Audio-Pegel auf 30 Hz bündeln

    func testAudioLevelBatchingRetainsPeakAndCapsAt30Hz() throws {
        var batch = AudioCapture.LevelBatch()
        let first = try XCTUnwrap(batch.record(level: 0.2, peak: 100, now: 0))
        XCTAssertEqual(first.level, 0.2, accuracy: 0.0001)
        XCTAssertEqual(first.peak, 100)
        XCTAssertNil(batch.record(level: 0.3, peak: 4_000, now: 0.01))
        XCTAssertNil(batch.record(level: 0.8, peak: 200, now: 0.02))
        XCTAssertNil(batch.record(level: 0.9, peak: 50, now: 0.03))
        let next = try XCTUnwrap(batch.record(level: 0.1, peak: 10, now: 0.04))
        XCTAssertEqual(next.level, 0.1, accuracy: 0.0001, "neuester Pegel gewinnt")
        XCTAssertEqual(next.peak, 4_000, "Maximum seit dem letzten Update bleibt erhalten")

        var updates = 0
        var second = AudioCapture.LevelBatch()
        for i in 0..<100 {
            if second.record(level: Float(i) / 100, peak: Int16(i), now: Double(i) * 0.01) != nil {
                updates += 1
            }
        }
        XCTAssertLessThanOrEqual(updates, 30, "höchstens 30 MainActor-Updates pro Sekunde")
        XCTAssertGreaterThanOrEqual(updates, 24)
    }

    func testAudioCaptureMeterCallbackBatchesBuffersAt30Hz() throws {
        let clock = OSAllocatedUnfairLock(initialState: 0.0)
        let cap = AudioCapture(observeDevices: false, now: { clock.withLock { $0 } })
        let frames = OSAllocatedUnfairLock(initialState: [MeterFrame]())
        cap.onMeter = { level, peak in
            frames.withLock { $0.append(MeterFrame(level: level, peak: peak)) }
        }
        _ = try cap.begin(spool: nil, usePreRoll: false, startEngine: false)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                                  channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        buffer.frameLength = 160
        for i in 0..<100 {
            clock.withLock { $0 = Double(i) * 0.01 }
            let amplitude: Float = (i >= 3 && i <= 8) ? 0.9 : 0.05
            let samples = buffer.floatChannelData![0]
            for j in 0..<160 { samples[j] = amplitude * Float(sin(Double(j) * 0.2)) }
            cap.ingest(buffer)
        }
        let got = frames.withLock { $0 }
        XCTAssertLessThanOrEqual(got.count, 30)
        XCTAssertGreaterThan(got.count, 15)
        let maxPeak = got.map { $0.peak }.max() ?? 0
        XCTAssertGreaterThan(maxPeak, 20_000, "Ausschlag aus einem 10-ms-Puffer überlebt das 30-Hz-Bündel")
        _ = cap.cancel()
        cap.onMeter = nil
    }
}
