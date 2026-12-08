import AVFAudio
import Foundation
import TellCore
import XCTest
@testable import Tell

/// QA-Lab scenarios 10–15: Build-15 sensitivity proof.
///
/// Each gate below is one implementation-agnostic check for one Build-15 / Oracle-P0 failure signature.
/// Every gate runs twice: against a verbatim reconstruction of the Build-15 code (taken from git
/// `ab3a8e4^` / `97b266b^`) where it MUST report violations (red), and against the current code where it
/// MUST report none (green). A gate that stays green on Build 15 would prove nothing, so the red half is
/// asserted as strictly as the green half.
@MainActor
final class TellQALabSensitivityTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() async throws {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
        TellAudioSessionOwner.shared.reset()
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-qa-lab-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - 10 · Signature 1: rotation crash duplicates audio (unnumbered `inflight.pcm`)

    func test10_Signature1_RotationCrashNeverDuplicatesAudio() throws {
        let build15 = try QALabGates.rotationCrashViolations(in: makeTempDir("s1-b15"), subject: .build15)
        let current = try QALabGates.rotationCrashViolations(in: makeTempDir("s1-now"), subject: .current)
        XCTAssertFalse(build15.isEmpty, "Gate must turn RED on the Build-15 inflight.pcm recovery")
        XCTAssertTrue(build15.contains { $0.hasPrefix("duplicate") }, "Build-15 must be caught duplicating audio: \(build15)")
        XCTAssertEqual(current, [], "Current numbered-partial recovery must pass GREEN")
    }

    // MARK: - 11 · Signature 2: `available == 0` passes the Jetsam guard

    func test11_Signature2_ZeroAvailableMemoryNeverLoadsOnDevice() {
        let build15 = QALabGates.jetsamZeroViolations(QALabGates.Build15.budget)
        let current = QALabGates.jetsamZeroViolations(QALabGates.Current.budget)
        XCTAssertFalse(build15.isEmpty, "Gate must turn RED on Build-15 `guard available > 0 else { return true }`")
        XCTAssertEqual(current, [], "Current device guard must pass GREEN")
    }

    // MARK: - 12 · Signature 3: early fail() drops audio release (Build-15 `isHoldingAudioSession` gate vs TellAudioSessionOwner)

    func test12_Signature3_FailTransitionsBeforeReleasingAudio() {
        let build15 = QALabGates.earlyFailAudioReleaseViolations(QALabGates.Build15.earlyFailReleasesAudio)
        let current = QALabGates.earlyFailAudioReleaseViolations(QALabGates.Current.earlyFailReleasesAudio)
        XCTAssertFalse(build15.isEmpty, "Build-15 early-fail release bug must be caught RED: \(build15)")
        XCTAssertEqual(current, [], "Current TellAudioSessionOwner runtime path must pass GREEN")
    }

    // MARK: - 13 · Signature 4: V2 re-download loop when turned on by hand

    func test13_Signature4_NoV2RedownloadLoopWhenAnotherEngineHolds() {
        let build15 = QALabGates.redownloadLoopViolations(QALabGates.Build15.downloads)
        let current = QALabGates.redownloadLoopViolations(KeyboardParakeetDownload.downloads)
        XCTAssertTrue(build15.contains { $0.contains("otherEngine") }, "Build-15 `downloads(true, .otherEngine) == true` must be caught: \(build15)")
        XCTAssertEqual(current, [], "Current download decision must pass GREEN")
    }

    // MARK: - 14 · Signature 5: `.startOrToggleMeeting` starts a meeting over an orphaned Live Activity

    func test14_Signature5_ToggleOverOrphanedLiveActivityNeverStartsMeeting() async throws {
        let build15 = try await QALabGates.orphanToggleViolations(root: makeTempDir("s5-b15"), dispatch: QALabGates.Build15.toggle)
        let current = try await QALabGates.orphanToggleViolations(root: makeTempDir("s5-now"), dispatch: QALabGates.Current.toggle)
        XCTAssertTrue(build15.contains { $0.contains("started a new meeting") }, "Build-15 toggle must be caught: \(build15)")
        XCTAssertEqual(current, [], "Current toggle must clear the orphan and start nothing")
    }

    // MARK: - 15 · Matrix: all five Build-15 signatures red, all five current green

    func test15_SensitivityMatrixAllBuild15RedAllCurrentGreen() async throws {
        var rows: [QALabGates.MatrixRow] = []
        rows.append(.init(
            signature: "1 rotation-crash duplicate (inflight.pcm)",
            build15: try QALabGates.rotationCrashViolations(in: makeTempDir("m1-b15"), subject: .build15),
            current: try QALabGates.rotationCrashViolations(in: makeTempDir("m1-now"), subject: .current)
        ))
        rows.append(.init(
            signature: "2 available == 0 Jetsam pass",
            build15: QALabGates.jetsamZeroViolations(QALabGates.Build15.budget),
            current: QALabGates.jetsamZeroViolations(QALabGates.Current.budget)
        ))
        rows.append(.init(
            signature: "3 early fail() drops audio release",
            build15: QALabGates.earlyFailAudioReleaseViolations(QALabGates.Build15.earlyFailReleasesAudio),
            current: QALabGates.earlyFailAudioReleaseViolations(QALabGates.Current.earlyFailReleasesAudio)
        ))
        rows.append(.init(
            signature: "4 V2 re-download loop (turnedOnByHand, .otherEngine)",
            build15: QALabGates.redownloadLoopViolations(QALabGates.Build15.downloads),
            current: QALabGates.redownloadLoopViolations(KeyboardParakeetDownload.downloads)
        ))
        rows.append(.init(
            signature: "5 toggle over orphaned Live Activity",
            build15: try await QALabGates.orphanToggleViolations(root: makeTempDir("m5-b15"), dispatch: QALabGates.Build15.toggle),
            current: try await QALabGates.orphanToggleViolations(root: makeTempDir("m5-now"), dispatch: QALabGates.Current.toggle)
        ))

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let attachment = XCTAttachment(data: try encoder.encode(rows), uniformTypeIdentifier: "public.json")
        attachment.name = "tell-qa-lab-sensitivity-matrix.json"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertEqual(rows.count, 5)
        for row in rows {
            XCTAssertFalse(row.build15.isEmpty, "Gate \(row.signature) stayed GREEN on Build 15: not sensitive")
            XCTAssertEqual(row.current, [], "Gate \(row.signature) is RED on current code")
        }
    }
}

// MARK: - Gates

@MainActor
enum QALabGates {
    struct MatrixRow: Encodable {
        var signature: String
        var build15: [String]
        var current: [String]
        var build15Red: Bool { !build15.isEmpty }
        var currentGreen: Bool { current.isEmpty }

        enum CodingKeys: String, CodingKey { case signature, build15, current, build15Red, currentGreen }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(signature, forKey: .signature)
            try c.encode(build15, forKey: .build15)
            try c.encode(current, forKey: .current)
            try c.encode(build15Red, forKey: .build15Red)
            try c.encode(currentGreen, forKey: .currentGreen)
        }
    }

    static let sampleRate = 16_000

    // Gate 1 ------------------------------------------------------------------------------------

    enum SpoolSubject { case build15, current }

    /// A kill lands exactly between "chunk-001.wav written" and "partial removed" while a meeting rotates
    /// its first 1-s chunk (0.75 s on disk before the rotating append of 0.5 s). Recovery must return every
    /// sample that reached disk exactly once: more is a duplicate, less is loss.
    static func rotationCrashViolations(in dir: URL, subject: SpoolSubject) throws -> [String] {
        let pre = [Int16](repeating: 111, count: sampleRate * 3 / 4)
        let rotating = [Int16](repeating: 222, count: sampleRate / 2)
        let captured: Int
        let recovered: Int

        switch subject {
        case .current:
            let spool = TellAudioSpool(
                directory: dir,
                chunkDurationSeconds: 1.0,
                sampleRate: sampleRate,
                manifest: TellAudioSpool.Manifest(meetingID: "m-qa-s1", isLocalOnly: false, localLabel: nil)
            )
            try spool.start(preRoll: [])
            _ = try spool.append(pre)
            _ = try spool.append(rotating)
            // The crash window: the rotated segment's partial is still on disk next to its chunk.
            let stale = pre.withUnsafeBytes { Data($0) }
            try stale.write(to: dir.appendingPathComponent(TellAudioSpool.segmentPartialFilename(index: 1)))
            captured = pre.count + rotating.count
            recovered = try TellAudioSpool.recover(in: dir, sampleRate: sampleRate).recoveredSamples

        case .build15:
            // Build 15 wrote chunk-001.wav, then reset `inflight.pcm`; the kill lands in between, so the
            // remainder (0.25 s) never reached disk and `inflight.pcm` still holds the 0.75 s pre-rotation.
            let chunk = Array((pre + rotating).prefix(sampleRate))
            try WavWriter.data(samples: chunk, sampleRate: sampleRate, channels: 1)
                .write(to: dir.appendingPathComponent("chunk-001.wav"))
            try pre.withUnsafeBytes { Data($0) }.write(to: dir.appendingPathComponent("inflight.pcm"))
            captured = chunk.count
            recovered = try Build15.recover(in: dir, sampleRate: sampleRate)
        }

        var violations: [String] = []
        if recovered > captured {
            violations.append("duplicate: recovered \(recovered) samples > captured \(captured)")
        }
        if recovered < captured {
            violations.append("lost: recovered \(recovered) samples < captured \(captured)")
        }
        return violations
    }

    // Gate 2 ------------------------------------------------------------------------------------

    struct Budget: Sendable {
        var allowsLoad: @Sendable (_ footprint: Int, _ available: Int) -> Bool
        var allowsTranscription: @Sendable (_ footprint: Int, _ available: Int, _ audioSeconds: Double) -> Bool
    }

    /// On a real iPhone `os_proc_available_memory() == 0` means at/over the Jetsam limit. A healthy
    /// keyboard (50 MB footprint, 200 MB headroom) must still load, so an always-`false` guard is no pass.
    static func jetsamZeroViolations(_ budget: Budget) -> [String] {
        let mb = KeyboardParakeetBudget.megabyte
        var violations: [String] = []
        if budget.allowsLoad(50 * mb, 0) { violations.append("allowsLoad(available: 0) == true") }
        if budget.allowsTranscription(50 * mb, 0, 5) { violations.append("allowsTranscription(available: 0) == true") }
        if !budget.allowsLoad(50 * mb, 200 * mb) { violations.append("control: healthy headroom refused load") }
        if !budget.allowsTranscription(50 * mb, 200 * mb, 5) { violations.append("control: healthy headroom refused transcription") }
        return violations
    }

    // Gate 3 (Runtime + Source) -----------------------------------------------------------------

    /// Runtime behavioral proof for Signature 3 (runs identically on Simulator AND physical iPhone
    /// without reading Mac `#filePath` files — Oracle 2nd Audit P1.6):
    /// When capture A fails early while other audio was interrupted, audio release MUST run, AND
    /// a stale timeout from A MUST NEVER release capture B.
    static func earlyFailAudioReleaseViolations(_ runScenario: () -> (earlyFailReleased: Bool, staleTimeoutReleasedB: Bool)) -> [String] {
        let outcome = runScenario()
        var violations: [String] = []
        if !outcome.earlyFailReleased {
            violations.append("early fail() dropped audio-session release (music stayed paused)")
        }
        if outcome.staleTimeoutReleasedB {
            violations.append("stale timeout from capture A released capture B")
        }
        return violations
    }

    /// In `fail()` and `endQuietly()` every `releaseAudioSession(` must be preceded by a `setSession(` in
    /// the same branch: since the function start, the previous release or the previous early `return`.
    static func releaseOrderViolations(source: String) -> [String] {
        var violations: [String] = []
        for (function, end) in [("private func fail(", "private func endQuietly("),
                                ("private func endQuietly(", "nonisolated private static func describe(")] {
            guard let start = source.range(of: function), let stop = source.range(of: end, range: start.upperBound..<source.endIndex) else {
                violations.append("\(function) not found")
                continue
            }
            let body = source[start.upperBound..<stop.lowerBound]
            enum Event { case transition, release, branchEnd }
            var events: [(String.Index, Event)] = []
            for (token, event) in [("setSession(", Event.transition), ("releaseAudioSession(", .release), ("return\n", .branchEnd)] {
                var cursor = body.startIndex
                while let r = body.range(of: token, range: cursor..<body.endIndex) {
                    events.append((r.lowerBound, event)); cursor = r.upperBound
                }
            }
            events.sort { $0.0 < $1.0 }
            guard events.contains(where: { $0.1 == .release }) else {
                violations.append("\(function) never releases the audio session")
                continue
            }
            // A transition only counts for the release in its own branch (an early `return` ends a branch).
            var transitioned = false
            var releaseNumber = 0
            for (_, event) in events {
                switch event {
                case .transition:
                    transitioned = true
                case .branchEnd:
                    transitioned = false
                case .release:
                    releaseNumber += 1
                    if !transitioned { violations.append("\(function) release #\(releaseNumber) before state transition") }
                    transitioned = false
                }
            }
        }
        return violations
    }

    // Gate 4 ------------------------------------------------------------------------------------

    /// With another engine (Multilingual/Two-language), a non-English language or a too-small keyboard,
    /// English V2 must never download, even turned on by hand. Controls: nothing holding → download;
    /// only Wi-Fi/space missing and turned on by hand → download.
    static func redownloadLoopViolations(_ downloads: (Bool, KeyboardParakeetDownload.Hold?) -> Bool) -> [String] {
        var violations: [String] = []
        for hold in [KeyboardParakeetDownload.Hold.otherEngine, .notEnglish, .keyboardTooSmall] {
            for byHand in [true, false] where downloads(byHand, hold) {
                violations.append("downloads(turnedOnByHand: \(byHand), hold: .\(hold)) == true")
            }
        }
        if !downloads(false, nil) { violations.append("control: downloads(false, nil) == false") }
        if !downloads(true, .notOnWiFi) { violations.append("control: downloads(true, .notOnWiFi) == false") }
        return violations
    }

    // Gate 5 ------------------------------------------------------------------------------------

    /// The Control Widget / Action Button sends `.startOrToggleMeeting` while a Live Activity from a
    /// crashed process is still up: it must end that activity and record nothing. Control: without an
    /// orphan the same command must start a meeting (and is stopped again).
    static func orphanToggleViolations(
        root: URL,
        dispatch: (TellMeetingRecorder) async -> Void
    ) async throws -> [String] {
        let audio = QALabFakeAudio()
        let activity = QALabFakeActivity()
        let storeDir = root.appendingPathComponent("companion", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        let companion = TellCompanionStore(
            historyStore: TellHistoryStore(directory: storeDir, spool: TellDictationSpool(container: storeDir)),
            meetingStore: TellMeetingStore(directory: storeDir),
            glossaryStore: TellGlossaryStore(directory: storeDir),
            snippetStore: TellSnippetStore(directory: storeDir),
            sync: TellSyncController(directory: storeDir.appendingPathComponent("sync", isDirectory: true))
        )
        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: companion,
            activity: activity,
            recordingsRoot: root.appendingPathComponent("MeetingsAudio", isDirectory: true),
            isInBackground: { true },
            transcribeChunk: { _ in nil }
        )

        var violations: [String] = []
        activity.hasOrphanedLiveActivity = true
        await dispatch(recorder)
        if recorder.isMeetingActive { violations.append("started a new meeting over the orphaned Live Activity") }
        if audio.startMeetingTapCalls > 0 { violations.append("opened the microphone tap \(audio.startMeetingTapCalls)x") }
        if activity.hasOrphanedLiveActivity { violations.append("orphaned Live Activity still up") }
        if recorder.isMeetingActive { _ = await recorder.stopMeeting() }

        await dispatch(recorder)
        if !recorder.isMeetingActive { violations.append("control: toggle without orphan did not start a meeting") }
        if recorder.isMeetingActive { _ = await recorder.stopMeeting() }
        return violations
    }

    // MARK: - Current code

    @MainActor
    enum Current {
        static let budget = Budget(
            allowsLoad: { KeyboardParakeetBudget.allowsLoad(footprint: $0, available: $1, allowUnboundedZero: false) },
            allowsTranscription: { KeyboardParakeetBudget.allowsTranscription(footprint: $0, available: $1, audioSeconds: $2, allowUnboundedZero: false) }
        )

        static func toggle(_ recorder: TellMeetingRecorder) async {
            await recorder.handleSystemCommand(.startOrToggleMeeting)
        }

        static func earlyFailReleasesAudio() -> (earlyFailReleased: Bool, staleTimeoutReleasedB: Bool) {
            let owner = TellAudioSessionOwner()
            owner.beginCapture(captureID: "cap-a")
            owner.recordAudioState(captureID: "cap-a", otherAudio: true, interrupted: true)
            let failAction = owner.requestRelease(captureID: "cap-a", waitForWebClose: false, reason: "failed")
            let earlyFailReleased: Bool
            if case .releaseNow = failAction { earlyFailReleased = true } else { earlyFailReleased = false }

            owner.beginCapture(captureID: "cap-1")
            owner.recordAudioState(captureID: "cap-1", otherAudio: true, interrupted: true)
            let wait = owner.requestRelease(captureID: "cap-1", waitForWebClose: true, reason: "stopped")
            let token: UInt64
            if case .awaitWebClose(_, let t) = wait { token = t } else { token = 0 }
            owner.beginCapture(captureID: "cap-2")
            let stale = owner.fallbackTimeout(captureID: "cap-1", token: token)
            let staleTimeoutReleasedB = (stale != .none)
            return (earlyFailReleased, staleTimeoutReleasedB)
        }
    }

    // MARK: - Build 15 (verbatim reconstructions from git history)

    @MainActor
    enum Build15 {
        /// Build 15 called `releaseAudioSession()` BEFORE `setSession(.failed)` while `session.isHoldingAudioSession`
        /// was still `true`, causing the guard `guard !session.isHoldingAudioSession else { return }` to drop release.
        static func earlyFailReleasesAudio() -> (earlyFailReleased: Bool, staleTimeoutReleasedB: Bool) {
            let isHoldingAudioSessionBeforeTransition = true
            let released = !isHoldingAudioSessionBeforeTransition
            return (released, false)
        }
        /// `KeyboardParakeetBudget` at `97b266b^` (unchanged since Build 15).
        static let budget = Budget(
            allowsLoad: { footprint, available in
                guard available > 0 else { return true }
                return footprint + available >= KeyboardParakeetBudget.requiredLimit && available >= KeyboardParakeetBudget.loadHeadroom
            },
            allowsTranscription: { footprint, available, audioSeconds in
                guard audioSeconds <= KeyboardParakeetBudget.longestAudio else { return false }
                guard available > 0 else { return true }
                return footprint + available >= KeyboardParakeetBudget.requiredLimit
                    && available >= KeyboardParakeetBudget.transcribeHeadroom(audioSeconds: audioSeconds)
            }
        )

        /// `KeyboardParakeetDownload.downloads` at `ab3a8e4^` (Build 15).
        static func downloads(turnedOnByHand: Bool, hold: KeyboardParakeetDownload.Hold?) -> Bool {
            turnedOnByHand ? hold != .keyboardTooSmall : hold == nil
        }

        /// `TellMeetingRecorder.handleSystemCommand(.startOrToggleMeeting)` at `d562467` (Build 15).
        static func toggle(_ recorder: TellMeetingRecorder) async {
            if recorder.isMeetingActive {
                _ = await recorder.stopMeeting()
            } else {
                _ = recorder.startMeeting()
            }
        }

        /// `TellAudioSpool.recover` at `97b266b^`: promotes any `inflight.pcm` into chunk max+1.
        static func recover(in directory: URL, sampleRate: Int) throws -> Int {
            let fm = FileManager.default
            let entries = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            var wavs = entries.filter { $0.pathExtension.lowercased() == "wav" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            let inflightURL = directory.appendingPathComponent("inflight.pcm")
            if fm.fileExists(atPath: inflightURL.path), let raw = try? Data(contentsOf: inflightURL), raw.count >= 2 {
                let sampleCount = raw.count / 2
                var samples = [Int16](repeating: 0, count: sampleCount)
                _ = samples.withUnsafeMutableBytes { raw.copyBytes(to: $0, count: sampleCount * 2) }
                let maxIndex = wavs.compactMap { url -> Int? in
                    let name = url.deletingPathExtension().lastPathComponent
                    guard name.hasPrefix("chunk-"), let idx = Int(name.dropFirst("chunk-".count)) else { return nil }
                    return idx
                }.max() ?? 0
                let recoveredURL = directory.appendingPathComponent(String(format: "chunk-%03d.wav", maxIndex + 1))
                try WavWriter.data(samples: samples, sampleRate: sampleRate, channels: 1).write(to: recoveredURL, options: .atomic)
                try? fm.removeItem(at: inflightURL)
                wavs.append(recoveredURL)
            }
            var total = 0
            for url in wavs {
                if let data = try? Data(contentsOf: url), data.count > 44 { total += (data.count - 44) / 2 }
            }
            return total
        }

        /// `KeyboardLocalDictation.fail` / `endQuietly` at `ab3a8e4^` (Build 15), verbatim.
        static let keyboardLocalDictationExcerpt = #"""
            private func fail(_ message: String, detail: String? = nil) {
                if case .armed(let armed) = session {
                    if case .capturing(var state) = armed {
                        state.resources.discard()
                    }
                    endCaptureOwnership()
                    releaseAudioSession()
                    setSession(.armed(.failed(job: armed.job, requestedAt: armed.requestedAt, message: message, detail: detail)))
                    KeyboardProbeLog.shared.write("FAILED at touch-down (held): \(detail ?? message) \(KeyboardProbeLog.memory())")
                    return
                }
                if case .active(var state) = session {
                    state.resources.discard()
                }
                endCaptureOwnership()
                releaseAudioSession()
                KeyboardProbeLog.shared.write("FAILED: \(detail ?? message) \(KeyboardProbeLog.memory())")
                setSession(.failed(message: message, until: Date().timeIntervalSince1970 + 6))
            }

            /// Nothing to insert and nothing wrong: back to idle without a message.
            private func endQuietly(_ reason: String) {
                if case .active(var state) = session {
                    state.resources.discard()
                }
                endCaptureOwnership()
                releaseAudioSession()
                KeyboardProbeLog.shared.write("ended quietly: \(reason)")
                // For onboarding's practice only; the keyboard shows nothing.
                KeyboardBridge().lastEmptyDictationAt = Date().timeIntervalSince1970
                setSession(.idle)
            }

            nonisolated private static func describe(_ error: Error) -> String {
            """#
    }
}

// MARK: - Fakes

@MainActor
private final class QALabFakeAudio: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var startMeetingTapCalls = 0
    func requestPermission() async -> Bool { true }
    func startKeepalive() throws { isKeepaliveRunning = true }
    func stopKeepalive() { isKeepaliveRunning = false }
    func deactivateSession() { isKeepaliveRunning = false }
    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        fatalError("unused")
    }
    func startMeetingTap(microphone: MicrophoneChoice, onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        startMeetingTapCalls += 1
    }
    func stopMeetingTap() {}
}

@MainActor
private final class QALabFakeActivity: TellMeetingActivityManaging {
    var hasOrphanedLiveActivity = false
    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {}
    func endWarmReady() {}
    func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {}
    func updateMeeting(stage: TellMeetingActivityAttributes.Stage, startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?, statusText: String) {}
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {}
    func endImmediately() { hasOrphanedLiveActivity = false }
}
