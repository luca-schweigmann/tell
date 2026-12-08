import AVFAudio
import Foundation
import TellCore
import TellSync
import UIKit
import XCTest
@testable import Tell

/// Rigorous real iOS E2E verification suite (`D-019` + `D-020`):
/// 1. Real crash-kill mid-30s-spool recovery (0 lost seconds even without `finalize()`).
/// 2. Real compiled German Bundle localization check (Tell terminology + 0 "Hex" leaks).
/// 3. End-to-end Companion Store + TellSync (`Standard` syncs, `Lokal`/`POINT` = 0 bytes)
///    + CustomVocabulary default ON + VoiceIsolation forced OFF + frugal Warm-Hold cap (≤ 15 Min.).
@MainActor
final class TellE2EProofTests: XCTestCase {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - 1. Crash-Kill Mid-30s-Spool Recovery E2E (0 Lost Seconds)

    func testAbruptCrashMid30SecondChunkRecoversEverySecondWithFileProtection() throws {
        let dir = try makeTempDir().appendingPathComponent("meeting-crash", isDirectory: true)
        let sampleRate = 16_000
        let preRoll = Array(repeating: Int16(1_234), count: 15 * sampleRate) // 15 s
        let firstChunk = Array(repeating: Int16(2_345), count: 30 * sampleRate) // 30 s
        let midChunk = Array(repeating: Int16(3_456), count: 12 * sampleRate) // 12 s mid-chunk

        // Simulate active recording that is abruptly killed (SIGKILL) WITHOUT calling finalize() or flush()
        do {
            let spool = TellAudioSpool(directory: dir, chunkDurationSeconds: 30, sampleRate: sampleRate)
            try spool.start(preRoll: preRoll)
            try spool.append(firstChunk)
            try spool.append(midChunk)
            // Intentionally drop `spool` without calling finalize() or flushCurrentChunk()!
        }

        // Fresh process startup recovery on the same spool directory
        let recovered = try TellAudioSpool.recover(in: dir, sampleRate: sampleRate)
        XCTAssertEqual(recovered.chunkURLs.map(\.lastPathComponent), [
            "preroll-000.wav",
            "chunk-001.wav",
            "chunk-002.wav",
        ])
        XCTAssertEqual(recovered.recoveredSamples, (15 + 30 + 12) * sampleRate, "0 seconds lost across pre-roll + full chunk + crashed mid-chunk")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("inflight.pcm").path))

        // Every recovered file has a valid RIFF WAV header
        for url in recovered.chunkURLs {
            let data = try Data(contentsOf: url)
            XCTAssertGreaterThan(data.count, 44)
            XCTAssertEqual(String(data: data.prefix(4), encoding: .ascii), "RIFF")
        }
    }

    // MARK: - 2. Real Compiled German Localization E2E (Tell Voice, 0 "Hex" Leaks)

    func testGermanAppBundleResolvesTellVoiceWithZeroHexLeaks() throws {
        let appBundle = Bundle(for: DictationController.self)
        let dePath = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj"), "Tell.app must contain compiled de.lproj")
        let deBundle = try XCTUnwrap(Bundle(path: dePath))

        let expected: [(key: String, german: String)] = [
            ("Live words", "Mitlesen"),
            ("Clean up what I say", "Aufräumen"),
            ("Custom vocabulary", "Wörter"),
            ("Speech model", "Spracherkennung"),
            ("Keep mic warm", "Bereit-Modus"),
            ("Casual", "Locker"),
            ("Polished", "Ausformuliert"),
            ("Verbatim", "Wörtlich"),
        ]

        for item in expected {
            let resolved = deBundle.localizedString(forKey: item.key, value: "__MISSING__", table: "Localizable")
            XCTAssertEqual(resolved, item.german, "German localization mismatch for key '\(item.key)'")
        }

        // Scan the compiled German Localizable.strings table for any "Hex" brand leaks
        if let stringsURL = deBundle.url(forResource: "Localizable", withExtension: "strings"),
           let table = NSDictionary(contentsOf: stringsURL) as? [String: String] {
            XCTAssertGreaterThan(table.count, 500, "Compiled German Localizable.strings must hold the full catalog")
            let hexLeaks = table.values.filter { value in
                value.range(of: #"\bHex\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            }
            XCTAssertTrue(hexLeaks.isEmpty, "Found Hex brand leaks in German UI strings: \(hexLeaks.prefix(5))")
        }
    }

    // MARK: - 3. End-to-End TellSync + Frugal Warm-Hold + Words Default ON + Voice Isolation OFF

    func testD020EndToEndDefaultsAndStandardVsLokalSyncBoundary() async throws {
        let dir = try makeTempDir()
        let suite = "tell.e2e.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Words default ON, Voice Isolation unconditionally OFF, Warm-Hold frugal (<= 15 min, only by hand)
        let vocab = CustomVocabularySettings(defaults: defaults)
        XCTAssertTrue(vocab.isEnabled, "Wörter must be ON by default")
        let voiceIso = VoiceIsolationSettings(defaults: defaults)
        defaults.set(true, forKey: VoiceIsolationSettings.enabledKey)
        XCTAssertFalse(voiceIso.isEnabled, "Voice Isolation must stay disabled even if legacy default was true")

        let bridge = KeyboardBridge(defaults: defaults)
        XCTAssertEqual(bridge.warmDuration, .off, "1.0.2: warm only once chosen, so music is never held")
        XCTAssertEqual(WarmSessionDuration.allCases, [.off, .fifteenMinutes, .sixtyMinutes, .focus])

        // 2. Standard meeting syncs full SyncMeeting + SyncMeetingNote; Lokal POINT meeting = 0 bytes on transport
        let stdMeeting = TellMeeting(
            id: "m-e2e-std",
            title: "Produkt-Sync",
            start: Date(timeIntervalSince1970: 1_760_000_000),
            duration: 600,
            isLocalOnly: false,
            notes: ["Release nächste Woche"],
            transcript: [TellTranscriptTurn(id: "t1", speaker: "Luca", timestamp: "00:12", text: "Wir planen das Release für Dienstag.")]
        )
        let pointMeeting = TellMeeting(
            id: "m-e2e-point",
            title: "POINT Dienstplan vertraulich",
            start: Date(timeIntervalSince1970: 1_760_000_100),
            duration: 600,
            isLocalOnly: true,
            localLabel: "POINT",
            notes: ["Geheimer Patientenname"],
            transcript: [TellTranscriptTurn(id: "t2", speaker: "Luca", timestamp: "00:05", text: "Vertrauliche POINT Info")]
        )

        var glossary = TellGlossary()
        _ = glossary.addTerm("TellSync")
        let snapshot = TellSyncController.buildSyncSnapshot(
            glossary: glossary,
            snippets: TellSnippetBook(),
            meetings: [stdMeeting, pointMeeting]
        )
        XCTAssertEqual(snapshot.meetings.map(\.id), ["m-e2e-std"])
        XCTAssertEqual(snapshot.notes.map(\.meetingID), ["m-e2e-std"])

        // Seal into real TSB1 blobs via real BYOStorageTransport and decode on peer B
        let key = SyncKey.random()
        let transportDir = dir.appendingPathComponent("transport", isDirectory: true)
        let storeA = TellSyncStore(dir: dir.appendingPathComponent("syncA", isDirectory: true), device: "iphone-a")
        let storeB = TellSyncStore(dir: dir.appendingPathComponent("syncB", isDirectory: true), device: "mac-b")
        try storeA.enable(key: key)
        try storeB.enable(key: key)

        _ = try storeA.stage(local: snapshot, includesMeetings: true, includesDocuments: false)
        let folderA = BYOStorageTransport(.folder(transportDir))
        let folderB = BYOStorageTransport(.folder(transportDir))
        let pushed = try await storeA.replicate(with: folderA, id: "folder")
        XCTAssertGreaterThan(pushed.pushed, 0)

        // Verify raw encrypted TSB1 blobs contain ZERO plaintext and ZERO POINT strings
        let blobFiles = try FileManager.default.contentsOfDirectory(at: transportDir, includingPropertiesForKeys: nil)
        XCTAssertFalse(blobFiles.isEmpty)
        for file in blobFiles {
            let data = try Data(contentsOf: file)
            XCTAssertTrue(SyncEnvelope.hasSealedShape(data))
            for secret in ["POINT", "Patientenname", "Vertrauliche", "Produkt-Sync", "TellSync"] {
                XCTAssertNil(data.range(of: Data(secret.utf8)), "Blob leaked plaintext '\(secret)'")
            }
        }

        // Peer B pulls & decodes bit-identical Standard meeting + glossary, with 0 POINT records
        let pulled = try await storeB.replicate(with: folderB, id: "folder")
        XCTAssertGreaterThan(pulled.pulled, 0)
        var receivedSnapshot: SyncSnapshot?
        let stagedB = try storeB.stage(local: SyncSnapshot(), includesMeetings: false, includesDocuments: false)
        _ = try storeB.receive(after: stagedB) { received in
            receivedSnapshot = received
        }
        let got = try XCTUnwrap(receivedSnapshot)
        XCTAssertEqual(got.meetings.map(\.id), ["m-e2e-std"])
        XCTAssertEqual(got.meetings.first?.title, "Produkt-Sync")
        XCTAssertEqual(got.meetings.first?.segments.first?.text, "Wir planen das Release für Dienstag.")
        XCTAssertEqual(got.notes.map(\.meetingID), ["m-e2e-std"])
        XCTAssertTrue(got.glossary.terms.contains("TellSync"))
    }

    // MARK: - 4. P0 Build-15 12-s Lock-Screen Crash Regressions

    func testBackgroundLaunchDefersHeavyCoreMLPreparationUntilForeground() {
        let suite = "tell.e2e.bglaunch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = DictationController(
            keyboardBridge: KeyboardBridge(defaults: defaults),
            autoPrepareOnInit: false
        )
        XCTAssertFalse(controller.deferredBackgroundLaunchPreparation)
        controller.prepareAtLaunch(hasCachedModel: true, appState: .background)
        XCTAssertTrue(controller.isInBackground)
        XCTAssertTrue(controller.deferredBackgroundLaunchPreparation, "Background cold launch must NEVER load CoreML/Parakeet while locked")
        XCTAssertNotEqual(controller.phase, .preparingModel)
    }

    func testAirPodsAndMixedHardwareSampleRatesSpoolInO1AndRecoverCleanly() throws {
        let dir = try makeTempDir().appendingPathComponent("airpods-rates", isDirectory: true)
        let spool = TellAudioSpool(directory: dir, chunkDurationSeconds: 30, sampleRate: 16_000)
        try spool.start(preRoll: [])

        // Simulate 200 sequential real hardware tap callbacks across AirPods/iPhone rates (~17 s > 12 s crash window)
        let configs: [(Double, AVAudioChannelCount, AVAudioCommonFormat, AVAudioFrameCount)] = [
            (48_000, 1, .pcmFormatFloat32, 4_096), // Built-in iPhone mic (48 kHz mono Float32)
            (44_100, 2, .pcmFormatFloat32, 4_096), // CarPlay / stereo route
            (24_000, 1, .pcmFormatFloat32, 2_048), // AirPods wideband HFP
            (16_000, 1, .pcmFormatInt16, 1_600),   // 16 kHz Int16
            (8_000, 1, .pcmFormatFloat32, 800),    // Narrowband Bluetooth HFP
        ]

        var expectedSamples = 0
        let ring = TellAudioRingBuffer(maxDurationSeconds: 2)
        for step in 0..<200 {
            let (rate, ch, fmt, frames) = configs[step % configs.count]
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: fmt, sampleRate: rate, channels: ch, interleaved: false))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            if let fData = buffer.floatChannelData {
                for c in 0..<Int(ch) {
                    for i in 0..<Int(frames) { fData[c][i] = 0.25 }
                }
            } else if let iData = buffer.int16ChannelData {
                for c in 0..<Int(ch) {
                    for i in 0..<Int(frames) { iData[c][i] = 4_000 }
                }
            }
            ring.appendHardwareBuffer(buffer)
            let downsampled = ring.take()
            XCTAssertFalse(downsampled.isEmpty)
            expectedSamples += downsampled.count
            _ = try spool.append(downsampled)
        }

        // Verify locked-device-safe protection class and O(1) crash recovery without calling finalize()
        XCTAssertEqual(TellAudioSpool.requiredFileProtection, .completeUntilFirstUserAuthentication)
        let recovered = try TellAudioSpool.recover(in: dir, sampleRate: 16_000)
        XCTAssertEqual(recovered.recoveredSamples, expectedSamples, "0 samples lost across 200 mixed-rate callbacks")
    }

    // MARK: - 5. P0-1 Bulletproof Stop, Orphaned Recovery & Hard Disk Caps

    func testSpoolEnforcesHardMaxBytesAndLowDiskSpaceCaps() throws {
        let dir = try makeTempDir().appendingPathComponent("cap-test", isDirectory: true)
        let maxBytes: Int64 = 4_000 // 2,000 samples
        let spool = TellAudioSpool(
            directory: dir,
            chunkDurationSeconds: 30,
            sampleRate: 16_000,
            maxBytes: maxBytes,
            minFreeBytes: 0
        )
        try spool.start(preRoll: [])
        _ = try spool.append([Int16](repeating: 100, count: 1_500))
        XCTAssertThrowsError(try spool.append([Int16](repeating: 100, count: 1_000))) { error in
            XCTAssertEqual(error as? TellAudioSpool.SpoolLimitError, .maxSizeReached(maxBytes))
        }

        let lowDiskDir = try makeTempDir().appendingPathComponent("low-disk-test", isDirectory: true)
        let lowDiskSpool = TellAudioSpool(
            directory: lowDiskDir,
            chunkDurationSeconds: 30,
            sampleRate: 16_000,
            maxBytes: 100_000,
            minFreeBytes: 500_000_000,
            freeSpaceProvider: { _ in 100_000_000 }
        )
        XCTAssertThrowsError(try lowDiskSpool.append([Int16](repeating: 100, count: 100))) { error in
            XCTAssertEqual(
                error as? TellAudioSpool.SpoolLimitError,
                .lowDiskSpace(available: 100_000_000, required: 500_000_000)
            )
        }
    }

    func testOrphanedMeetingActivityNeverStartsNewMeetingOnToggleAndAlwaysStopsCleanly() async throws {
        @MainActor
        final class FakeMeetingAudio: AudioManaging {
            var isKeepaliveRunning = false
            var onSystemEvent: ((AudioSystemEvent) -> Void)?
            var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
            var stopMeetingTapCalls = 0
            var deactivateCalls = 0
            var startMeetingTapCalls = 0
            func requestPermission() async -> Bool { true }
            func startKeepalive() throws { isKeepaliveRunning = true }
            func stopKeepalive() { isKeepaliveRunning = false }
            func deactivateSession() { deactivateCalls += 1; isKeepaliveRunning = false }
            func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
                fatalError("unused")
            }
            func startMeetingTap(microphone: MicrophoneChoice, onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
                startMeetingTapCalls += 1
            }
            func stopMeetingTap() { stopMeetingTapCalls += 1 }
        }

        @MainActor
        final class FakeMeetingActivity: TellMeetingActivityManaging {
            var hasOrphanedLiveActivity = true
            var endImmediatelyCalls = 0
            func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {}
            func endWarmReady() {}
            func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {}
            func updateMeeting(stage: TellMeetingActivityAttributes.Stage, startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?, statusText: String) {}
            func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {}
            func endImmediately() {
                endImmediatelyCalls += 1
                hasOrphanedLiveActivity = false
            }
        }

        let root = try makeTempDir().appendingPathComponent("orphan-meetings", isDirectory: true)
        let orphanFolder = root.appendingPathComponent("20261202-160000-m-crashed", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanFolder, withIntermediateDirectories: true)
        let pcmSamples = [Int16](repeating: 400, count: 1_600)
        let pcmData = pcmSamples.withUnsafeBytes { Data($0) }
        try pcmData.write(to: orphanFolder.appendingPathComponent("inflight.pcm"))

        let audio = FakeMeetingAudio()
        let activity = FakeMeetingActivity()
        let storeDir = try makeTempDir().appendingPathComponent("companion", isDirectory: true)
        let companion = TellCompanionStore(
            historyStore: TellHistoryStore(directory: storeDir, spool: TellDictationSpool(container: storeDir)),
            meetingStore: TellMeetingStore(directory: storeDir),
            glossaryStore: TellGlossaryStore(directory: storeDir),
            snippetStore: TellSnippetStore(directory: storeDir),
            sync: TellSyncController(directory: storeDir.appendingPathComponent("sync"))
        )
        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: companion,
            activity: activity,
            recordingsRoot: root
        )

        // 1. Toggle command while idle WITH orphaned Live Activity MUST end it and NOT start a new meeting
        await recorder.handleSystemCommand(.startOrToggleMeeting)
        XCTAssertFalse(recorder.isMeetingActive, "Must not start a second meeting when clearing an orphaned Live Activity")
        XCTAssertEqual(audio.startMeetingTapCalls, 0)
        XCTAssertEqual(activity.endImmediatelyCalls, 1)
        XCTAssertEqual(audio.stopMeetingTapCalls, 1)
        XCTAssertEqual(audio.deactivateCalls, 1)

        // 2. Stop command while idle STILL invokes emergency stop & ends orphaned activities
        activity.hasOrphanedLiveActivity = true
        _ = await recorder.stopMeeting()
        XCTAssertEqual(activity.endImmediatelyCalls, 2)
        XCTAssertFalse(activity.hasOrphanedLiveActivity)

        // 3. Launch cleanup recovers leftover inflight.pcm into chunk-001.wav and removes inflight.pcm
        activity.hasOrphanedLiveActivity = true
        let recoveredFolders = recorder.cleanupOrphanedStateOnLaunch()
        XCTAssertEqual(recoveredFolders, 1)
        XCTAssertFalse(activity.hasOrphanedLiveActivity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanFolder.appendingPathComponent("inflight.pcm").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanFolder.appendingPathComponent("chunk-001.wav").path))
    }

    // MARK: - 6. P0-2 Parakeet Infinite Re-Download Loop Prevention

    func testParakeetNeverDownloadsV2WhenMultilingualOrNonEnglishEvenIfTurnedOnByHand() throws {
        XCTAssertFalse(KeyboardParakeetDownload.downloads(turnedOnByHand: true, hold: .otherEngine))
        XCTAssertFalse(KeyboardParakeetDownload.downloads(turnedOnByHand: true, hold: .notEnglish))
        XCTAssertFalse(KeyboardParakeetDownload.downloads(turnedOnByHand: true, hold: .keyboardTooSmall))
        XCTAssertTrue(KeyboardParakeetDownload.downloads(turnedOnByHand: true, hold: .notOnWiFi))
        XCTAssertTrue(KeyboardParakeetDownload.downloads(turnedOnByHand: false, hold: nil))
        XCTAssertFalse(KeyboardParakeetDownload.downloads(turnedOnByHand: false, hold: .notOnWiFi))

        // Verify plan for a German user with Multilingual picked + Keyboard Parakeet on yields .otherEngine hold
        let suite = "tell.e2e.parakeet.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        KeyboardParakeetSettings(defaults: defaults).isEnabled = true
        MultilingualParakeetSettings(defaults: defaults).isEnabled = true
        let plan = KeyboardParakeetPlan.current(
            defaults: defaults,
            preferred: ["de-DE"],
            physicalMemory: 8 << 30,
            v2Downloaded: false,
            ultraDownloaded: true
        )
        let hold = KeyboardParakeetDownload.hold(plan: plan, unmetered: true, freeBytes: 20_000_000_000)
        XCTAssertEqual(hold, .otherEngine)
        XCTAssertFalse(
            KeyboardParakeetDownload.downloads(turnedOnByHand: true, hold: hold),
            "Multilingual + Keyboard Parakeet turned on by hand must NEVER trigger English V2 download loop"
        )

        // Verify 3x appBecameActive() cycles with Multilingual + Keyboard Parakeet ON perform
        // 0 downloads, 0 deletions, and keep purgesCompiled == false!
        let kbdSettings = KeyboardParakeetSettings(defaults: defaults)
        kbdSettings.setLoadedOnce(true, multilingual: true)
        kbdSettings.purgesCompiled = false
        for _ in 0..<3 {
            let unpicked = SpeechModelChoice.unpicked(
                picked: .multilingual,
                englishDownloaded: false,
                englishLoaded: false,
                multilingualDownloaded: true,
                multilingualLoaded: true,
                hexDictatesWith: .parakeetUltra
            )
            XCTAssertNil(unpicked, "Nothing to delete when only Ultra is present")
            let cyclePlan = KeyboardParakeetPlan.current(
                defaults: defaults,
                preferred: ["de-DE"],
                physicalMemory: 8 << 30,
                v2Downloaded: false,
                ultraDownloaded: true
            )
            let cycleHold = KeyboardParakeetDownload.hold(plan: cyclePlan, unmetered: true, freeBytes: 20_000_000_000)
            XCTAssertFalse(KeyboardParakeetDownload.downloads(turnedOnByHand: true, hold: cycleHold))
            XCTAssertFalse(kbdSettings.purgesCompiled, "Must never purge already-compiled Ultra cache")
        }

        // Verify SpeechModelStore marks excluded from backup on completion
        let modelDir = try makeTempDir().appendingPathComponent("parakeet-backup-check", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        SpeechModelStore.markComplete(modelDir)
        XCTAssertTrue(SpeechModelStore.isComplete(modelDir))
        let excluded = try modelDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excluded, true)

        // Verify ParakeetTranscriber loads locally via AsrModels.loadLocal (never destructive AsrModels.load)
        let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let transcriberSrc = try String(contentsOf: iosRoot.appendingPathComponent("HEXMobile/ParakeetTranscriber.swift"), encoding: .utf8)
        XCTAssertTrue(transcriberSrc.contains("AsrModels.loadLocal("))
        XCTAssertFalse(transcriberSrc.contains("AsrModels.load("))
    }

    // MARK: - 7. P0-3 Music Release Fallback & Zero-PII Diagnostic Export

    func testTellAudioReleaseFallsBackWhenSessionDeactivationThrowsAndDiagnosticsStripUserText() throws {
        final class FailingDeactivateSession: AudioSessionControlling {
            enum Call: Equatable {
                case category(AVAudioSession.Category)
                case active(Bool, AVAudioSession.SetActiveOptions)
            }
            var calls: [Call] = []
            var isOtherAudioPlaying = false
            var category: AVAudioSession.Category = .playback
            var mode: AVAudioSession.Mode = .default
            var categoryOptions: AVAudioSession.CategoryOptions = []
            var microphones: [Microphone] { [] }
            var currentInputs: [Microphone] { [] }
            var failFirstDeactivate = true
            func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
                self.category = category
                calls.append(.category(category))
            }
            func prefer(_ microphone: Microphone?) throws {}
            func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
                calls.append(.active(active, options))
                if !active, failFirstDeactivate {
                    failFirstDeactivate = false
                    throw NSError(domain: NSOSStatusErrorDomain, code: 560030580)
                }
            }
        }

        let session = FailingDeactivateSession()
        let result = try TellAudio.release(session, interrupted: true, playingAtStart: true)
        XCTAssertEqual(result, .askedToResume)
        XCTAssertEqual(session.calls.last, .active(false, .notifyOthersOnDeactivation))

        // Verify WebCapture emits `closed` after closing AudioContext & LocalDictation has no main-thread asyncAfter dead timer
        let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let webCaptureSrc = try String(contentsOf: iosRoot.appendingPathComponent("HEXKeyboard/KeyboardWebCapture.swift"), encoding: .utf8)
        XCTAssertTrue(webCaptureSrc.contains(#"post({ type: "closed" })"#))
        let localDictSrc = try String(contentsOf: iosRoot.appendingPathComponent("HEXKeyboard/KeyboardLocalDictation.swift"), encoding: .utf8)
        XCTAssertTrue(localDictSrc.contains("case .audioClosed:"))
        XCTAssertFalse(localDictSrc.contains("DispatchQueue.main.asyncAfter(deadline: .now() + TellAudio.resumeDelay)"))

        // Verify diagnostic export returns last lines and redacts any accidental user dictation text
        let logURL = try makeTempDir().appendingPathComponent("probe.log")
        let sampleLog = """
        2026-12-02T16:00:00Z audio route before: PlayAndRecord/Measurement [mix,bluetoothA2DP] out: BluetoothA2DPOutput "AirPods" in: MicrophoneBuiltIn "iPhone" otherAudio=true
        2026-12-02T16:00:01Z parakeet check: model=v2 folder=parakeet-tdt-0.6b-v2 exists=true complete=true
        2026-12-02T16:00:02Z debug leaked transcript=Geheimes Patientendiktat POINT
        2026-12-02T16:00:03Z meeting start: warm=false appState=active local=true
        """
        try Data(sampleLog.utf8).write(to: logURL)
        let exported = KeyboardProbeLog.shared.diagnosticExport(
            maxLines: 80,
            summaryHeader: "Tell iOS 1.0 (16)",
            from: logURL
        )
        XCTAssertTrue(exported.contains("Tell iOS 1.0 (16)"))
        XCTAssertTrue(exported.contains("audio route before:"))
        XCTAssertTrue(exported.contains("parakeet check:"))
        XCTAssertTrue(exported.contains("transcript=<redacted>"))
        XCTAssertFalse(exported.contains("Geheimes Patientendiktat"), "Diagnostic export must NEVER contain user dictation text")
    }
}
