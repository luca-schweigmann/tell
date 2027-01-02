import XCTest
@testable import Tell

@MainActor
final class KeyboardBridgeTests: XCTestCase {
    func testAtomicIPCWithIndependentDefaults() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nameA = "tell.test." + UUID().uuidString
        let nameB = "tell.test." + UUID().uuidString
        let defaultsA = UserDefaults(suiteName: nameA)!
        let defaultsB = UserDefaults(suiteName: nameB)!
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaultsA.removePersistentDomain(forName: nameA)
            defaultsB.removePersistentDomain(forName: nameB)
        }
        let a = KeyboardBridge(defaults: defaultsA, containerURL: directory)
        let b = KeyboardBridge(defaults: defaultsB, containerURL: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "reading settings must not create IPC directories")
        a.setModelInstalled(true)
        XCTAssertTrue(b.isModelInstalled)
        a.publish(snapshot(state: .ready, heartbeat: 1000, expiresAt: 1100))
        XCTAssertEqual(b.snapshot().state, .ready)
        b.send(.start, jobID: "job")
        XCTAssertEqual(a.latestCommand()?.jobID, "job")
        b.recordKeyboardShown(at: 1000)
        XCTAssertTrue(a.isKeyboardShown(now: 1001))
        b.recordKeyboardHidden(at: 1002)
        XCTAssertFalse(a.isKeyboardShown(now: 1003))
        b.recordKeyboardBuild(version: "1.0.0", build: "19")
        XCTAssertEqual(a.keyboardBuildInfo?.version, "1.0.0")
        XCTAssertEqual(a.keyboardBuildInfo?.build, "19")
        XCTAssertNil(KeyboardBridge(defaults: defaultsA).keyboardBuildInfo)
        defaultsA.set("fiveMinutes", forKey: "settings.warmDuration")
        XCTAssertEqual(a.warmDuration, .fifteenMinutes)
        XCTAssertEqual(try JSONDecoder().decode(WarmSessionDuration.self, from: Data("\"fiveMinutes\"".utf8)), .fifteenMinutes)
    }

    func testNewerDefaultsCommandAndSnapshotWinOverStaleIPCFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = "tell.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: name)
        }
        let bridge = KeyboardBridge(defaults: defaults, containerURL: directory)
        let defaultsOnly = KeyboardBridge(defaults: defaults)
        bridge.send(.start, jobID: "job", sentAt: 100)
        defaultsOnly.send(.stop, jobID: "job", sentAt: 101)
        XCTAssertEqual(bridge.latestCommand()?.kind, .stop)
        bridge.send(.start, jobID: "next", sentAt: 102)
        XCTAssertEqual(bridge.latestCommand()?.jobID, "next")

        bridge.publish(KeyboardSnapshot(state: .recording, heartbeat: 100, expiresAt: 500))
        let written = try XCTUnwrap(bridge.snapshot().writtenAt)
        let newer = KeyboardSnapshot(state: .offline, heartbeat: 0, expiresAt: 0, writtenAt: written + 1)
        defaults.set(try JSONEncoder().encode(newer), forKey: "keyboard.snapshot")
        XCTAssertEqual(bridge.snapshot(), newer)

        let doc = UUID()
        bridge.recordKeyboardShown(at: 100, document: doc)
        XCTAssertEqual(bridge.activeDocumentID, doc)
        defaultsOnly.recordKeyboardShown(at: 101, document: nil)
        XCTAssertNil(bridge.activeDocumentID, "a stale document must not win over a newer unknown field")
        XCTAssertTrue(bridge.isKeyboardShown(now: 102))
        bridge.recordKeyboardHidden(at: 103)
        defaultsOnly.recordKeyboardShown(at: 104, document: doc)
        XCTAssertTrue(bridge.isKeyboardShown(now: 105))
        defaultsOnly.recordKeyboardHidden(at: 106)
        XCTAssertFalse(bridge.isKeyboardShown(now: 107))
    }

    /// TestFlight build 56: dictate in the keyboard, dismiss it, dictate again (Hex opens and
    /// records), swipe back. Hex ended mid-job and its last snapshot still said recording, so
    /// every keyboard after showed a recording nothing would finish: Done and Cancel went to
    /// no one, and no text came until Hex was opened again.
    func testAJobHexStoppedHeartbeatingForNoLongerHoldsTheKeyboard() {
        let t0 = 10_000.0
        let recording = KeyboardSnapshot(
            state: .recording,
            heartbeat: t0,
            expiresAt: t0 + 900,
            recordingStartedAt: t0 - 3,
            audioLevel: 0.4,
            jobID: "handoff"
        )
        let model = KeyboardViewModel()
        func show(_ snapshot: KeyboardSnapshot, at now: TimeInterval, on model: KeyboardViewModel) {
            model.applyBridgeState(
                hasFullAccess: true,
                snapshot: snapshot,
                isModelInstalled: true,
                style: .polished,
                now: now,
                animated: false
            )
        }

        show(recording, at: t0, on: model)
        XCTAssertEqual(model.stagePhase, .recording)
        show(recording, at: t0 + 5, on: model)
        XCTAssertEqual(model.stagePhase, .recording, "a late heartbeat isn't a Hex that ended")

        // Done, sent to a Hex that will never read it.
        model.setPendingCommand(
            KeyboardViewModel.PendingCommand(kind: .stop, jobID: "handoff", sentAt: t0 + 6),
            now: t0 + 6,
            animated: false
        )
        XCTAssertEqual(model.stagePhase, .transcribing)
        show(recording, at: t0 + 7, on: model)
        XCTAssertEqual(model.stagePhase, .idle, "the job is over: the Hex key dictates again")
        XCTAssertNil(model.pendingCommand)
        XCTAssertNil(model.currentSnapshot.jobID)
        XCTAssertFalse(model.isWarmAvailable)

        // A keyboard opened later, in this process or a new one, reads the same snapshot the same way.
        let later = KeyboardViewModel()
        show(recording, at: t0 + 600, on: later)
        XCTAssertEqual(later.stagePhase, .idle)
        let transcribing = KeyboardSnapshot(state: .transcribing, heartbeat: t0, expiresAt: 0, jobID: "handoff")
        show(transcribing, at: t0 + 2, on: later)
        XCTAssertEqual(later.stagePhase, .transcribing)
        show(transcribing, at: t0 + 7, on: later)
        XCTAssertEqual(later.stagePhase, .idle)
        XCTAssertTrue(
            KeyboardSnapshot(state: .recording, heartbeat: 0, expiresAt: 0, jobID: "handoff").isOrphanedJob(at: t0),
            "never heartbeated"
        )

        // A result the snapshot carries still arrives, and a Hex heartbeating again is live again.
        let finished = KeyboardSnapshot(
            state: .transcribing,
            heartbeat: t0,
            expiresAt: 0,
            jobID: "handoff",
            resultID: "result",
            resultExpiresAt: t0 + 30,
            transcript: "Ship it."
        )
        XCTAssertTrue(finished.droppingOrphanedJob(at: t0 + 7).hasDeliverableResult(at: t0 + 7))
        let back = KeyboardSnapshot(state: .recording, heartbeat: t0 + 600, expiresAt: t0 + 900, jobID: "next")
        show(back, at: t0 + 600, on: later)
        XCTAssertEqual(later.stagePhase, .recording)
    }

    /// The same keyboard's own dictation: one still recording or transcribing when the keyboard
    /// was dismissed finishes without it, keeps its original timestamp and is ALWAYS offered as
    /// the manual one-tap "Insert last dictation" chip (never silently inserted, even if the
    /// keyboard returns to the same field or much later). A capture that went quiet or a
    /// transcription that never returns resets the keyboard.
    func testADictationTheKeyboardFinishedAfterItHidReachesTheNextKeyboard() throws {
        let suiteName = "hex.tests.heldDictation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let bridge = KeyboardBridge(defaults: defaults)
        let field = UUID()
        let held = KeyboardHeldDictation(
            id: "held",
            text: "Meet at ten.",
            heard: "meet at ten",
            document: field,
            finishedAt: 1_000
        )

        XCTAssertNil(bridge.heldDictation)
        bridge.heldDictation = held
        XCTAssertEqual(KeyboardBridge(defaults: defaults).heldDictation, held, "a new keyboard process finds it")
        XCTAssertEqual(held.delivery(in: field, at: 1_010), .offer, "never silently inserted into the same field")
        XCTAssertEqual(held.delivery(in: nil, at: 1_010), .offer, "a field UIKit hasn't named yet: Paste dictation, never typed by itself")
        XCTAssertEqual(held.delivery(in: UUID(), at: 1_010), .offer, "another field")
        XCTAssertEqual(held.delivery(in: field, at: 1_031), .offer, "always manual, never auto-inserted later")
        XCTAssertNil(bridge.takeHeldDictationToInsert(in: field, at: 1_010), "no silent auto-insert path")
        XCTAssertEqual(bridge.heldDictationToOffer(in: field, at: 1_010)?.id, "held")

        // A recovered/aborted draft tied to a recording keeps its original timestamp and stays
        // offered as a manual chip even long after the 120 s legacy freshness window.
        let original = 500.0
        let recovered = KeyboardHeldDictation(
            id: "recovered", text: "Ja", heard: "ja", document: field,
            finishedAt: original, recordingID: "recording-1"
        )
        bridge.heldDictation = recovered
        XCTAssertEqual(recovered.delivery(in: field, at: original + 86_400), .offer)
        XCTAssertEqual(bridge.heldDictationToOffer(in: field, at: original + 86_400)?.finishedAt, original)
        XCTAssertEqual(bridge.heldDictation?.finishedAt, original, "offer never refreshes the original timestamp")
        bridge.heldDictation = nil
        XCTAssertNil(bridge.takeHeldDictationToInsert(in: field, at: 1_010))
        XCTAssertNil(KeyboardBridge(defaults: defaults).heldDictation)

        XCTAssertFalse(KeyboardJobWatchdog.isStalled(.recording, lastProgress: 100, now: 105), "a capture still starting")
        XCTAssertTrue(KeyboardJobWatchdog.isStalled(.recording, lastProgress: 100, now: 107), "no audio for 7 s")
        XCTAssertFalse(KeyboardJobWatchdog.isStalled(.transcribing, lastProgress: 100, now: 160), "a long dictation")
        XCTAssertTrue(KeyboardJobWatchdog.isStalled(.transcribing, lastProgress: 100, now: 230))

        // A second pass gives up before the watchdog would drop the first text, however long
        // the first pass took.
        for elapsed: TimeInterval in [0, 5, 45, 89, 90, 119] {
            let end = elapsed + KeyboardJobWatchdog.secondPassLimit(elapsed: elapsed)
            XCTAssertFalse(KeyboardJobWatchdog.isStalled(.transcribing, lastProgress: 100, now: 100 + end), "after \(elapsed) s")
        }
        XCTAssertEqual(KeyboardJobWatchdog.secondPassLimit(elapsed: 90), 0, "no room left: none starts")
        XCTAssertGreaterThan(KeyboardJobWatchdog.secondPassLimit(elapsed: 45), 30)
    }

    /// The screen locked mid-dictation: the keyboard stops and keeps what was said, and leaves
    /// the recording for the next keyboard in case iOS ends this one (it freezes a keyboard
    /// seconds after the lock) before it has transcribed it. The text, once held, says for a
    /// few seconds beside Paste dictation where it stopped and why.
    func testARecordingTheKeyboardClosedDuringWaitsForTheNextKeyboard() throws {
        let suiteName = "hex.tests.interruptedRecording.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let field = UUID()
        let record = KeyboardInterruptedRecording(
            jobID: "a", fileName: "keyboard-\(UUID().uuidString).wav", document: field, seconds: 44.6, cutShort: true, at: 1_000
        )
        try Data([1, 2, 3]).write(to: record.url)

        XCTAssertNil(KeyboardInterruptedRecording.load(defaults: defaults))
        record.save(defaults: defaults)
        XCTAssertEqual(KeyboardInterruptedRecording.load(defaults: defaults), record, "a new keyboard process finds it")
        XCTAssertFalse(record.isAutoRetryPaused(at: 1_000 + 60 * 60), "an hour's drive later")
        XCTAssertTrue(record.isAutoRetryPaused(at: 1_000 + KeyboardInterruptedRecording.keptFor + 1))
        KeyboardInterruptedRecording.clear(jobID: "b", defaults: defaults)
        XCTAssertEqual(KeyboardInterruptedRecording.load(defaults: defaults), record, "another job's text leaves it")
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.url.path))
        KeyboardInterruptedRecording.clear(jobID: "a", defaults: defaults)
        XCTAssertNil(KeyboardInterruptedRecording.load(defaults: defaults))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.url.path), "its recording goes with it")

        XCTAssertEqual(KeyboardInterruptedRecording.note(stoppedAfter: 44.6).title, "Stopped at 0:44")
        XCTAssertEqual(KeyboardInterruptedRecording.note(stoppedAfter: 79.5).title, "Stopped at 1:19")

        let bridge = KeyboardBridge(defaults: defaults)
        bridge.heldDictation = KeyboardHeldDictation(
            id: "held", text: "Meet at ten.", heard: nil, document: field, finishedAt: 1_000, stoppedAfter: 44.6
        )
        XCTAssertEqual(bridge.heldDictation?.stoppedAfter, 44.6)
        defaults.set(Data(#"{"id":"old","text":"Hi.","finishedAt":1000}"#.utf8), forKey: "keyboard.heldDictation")
        XCTAssertEqual(bridge.heldDictation?.id, "old", "held by an earlier build")
        XCTAssertNil(bridge.heldDictation?.stoppedAfter)

        let model = KeyboardViewModel()
        model.configureFixture(snapshot: .offline, now: 1_000)
        model.offeredDictation = "Meet at ten."
        model.showStoppedNote(44.6)
        XCTAssertEqual(model.stoppedNote?.detail, "Recording saved")
        XCTAssertEqual(model.statusSlot, .message("Stopped at 0:44. Recording saved", isFailure: false))
        model.offeredDictation = nil
        XCTAssertNil(model.stoppedNote, "pasted: the note goes with it")
        model.offeredDictation = "Meet at ten."
        model.showStoppedNote(nil)
        XCTAssertEqual(model.statusSlot, .none, "a dictation that wasn't cut short says nothing")
    }

    /// A notification takes the audio session for a second or two: the page says its capture is
    /// interrupted, that wait isn't counted as quiet, and once the page says it's back the same
    /// dictation carries on, its quiet counted from then. Interrupted longer than
    /// `captureInterruption` (a call, an alarm), it finishes with what was said.
    func testAnInterruptedCaptureWaitsForItsPageAndTheSameDictationCarriesOn() {
        func page(_ context: String, muted: Bool = false, ended: Bool = false) -> KeyboardCapturePageState {
            KeyboardCapturePageState(cause: "test", context: context, muted: muted, ended: ended, at: 0)
        }
        XCTAssertFalse(page("running").isInterrupted)
        XCTAssertTrue(page("interrupted").isInterrupted)
        XCTAssertTrue(page("suspended").isInterrupted)
        XCTAssertTrue(page("running", muted: true).isInterrupted, "a muted track sends only silence")
        XCTAssertTrue(page("running", ended: true).isInterrupted)

        // Audio until 103, a notification from 103.2 to 108 with no audio at all, then audio
        // again: polled 30 times a second, the watchdog never ends it.
        var watch = KeyboardCaptureWatch(startedAt: 100)
        var stalledAt: [TimeInterval] = []
        for tick in 0...(30 * 20) {
            let now = 100 + Double(tick) / 30
            if now < 103 || now >= 108.5 { watch.heardAudio(at: now) }
            if abs(now - 103.2) < 0.5 / 30 { XCTAssertEqual(watch.page(page("interrupted", muted: true), at: now), .interrupted) }
            if abs(now - 108) < 0.5 / 30 {
                guard case .resumed(let after) = watch.page(page("running"), at: now) else { return XCTFail("not resumed") }
                XCTAssertEqual(after, 4.8, accuracy: 0.01)
            }
            if watch.isStalled(now: now) { stalledAt.append(now) }
        }
        XCTAssertEqual(stalledAt, [], "5 s without audio, but interrupted for all of it")
        XCTAssertEqual(watch.interruptedSince, nil)

        // Back at 108, the page sends nothing more: quiet counts from 108, not from 103.
        var quiet = KeyboardCaptureWatch(startedAt: 100)
        quiet.heardAudio(at: 103)
        _ = quiet.page(page("suspended"), at: 103.5)
        _ = quiet.page(page("running"), at: 108)
        XCTAssertFalse(quiet.isStalled(now: 113.9))
        XCTAssertTrue(quiet.isStalled(now: 114.1), "6 s after it came back")

        // Muted, the page still sends silence: the interruption's limit ends it all the same.
        var call = KeyboardCaptureWatch(startedAt: 100)
        XCTAssertEqual(call.page(page("running", muted: true), at: 101), .interrupted)
        XCTAssertNil(call.page(page("interrupted", muted: true), at: 102), "still the same interruption")
        call.heardAudio(at: 115)
        XCTAssertFalse(call.isStalled(now: 101 + KeyboardJobWatchdog.captureInterruption - 0.1))
        XCTAssertTrue(call.isStalled(now: 101 + KeyboardJobWatchdog.captureInterruption + 0.1), "finishes with what was said")
        XCTAssertTrue(KeyboardJobWatchdog.captureInterruption > KeyboardJobWatchdog.captureSilence)
    }

    /// Hex's text that came after its time to go in by itself (Done in Hex, then back late)
    /// is offered as Paste dictation for ten minutes rather than lost.
    func testAResultPastItsTimeToGoInIsOfferedForTenMinutes() {
        let snap = KeyboardSnapshot(
            state: .offline,
            heartbeat: 0,
            expiresAt: 0,
            resultID: "result",
            resultExpiresAt: 5_030,
            transcript: "Ship it."
        )
        XCTAssertTrue(snap.hasDeliverableResult(at: 5_029))
        XCTAssertFalse(snap.hasDeliverableResult(at: 5_031))
        XCTAssertTrue(snap.hasOfferableResult(at: 5_031))
        XCTAssertFalse(snap.hasOfferableResult(at: 5_030 + KeyboardSnapshot.resultOfferWindow))
        XCTAssertFalse(KeyboardSnapshot.offline.hasOfferableResult(at: 5_031))
    }

    func testKeyboardRecordingLaunchRoundTripsMetadataAndEnforcesTenSecondWindow() {
        let t0 = 2_000.0
        let request = KeyboardLaunchRequest.startRecording(
            jobID: "job-with-metadata",
            requestedAt: t0,
            style: .casual
        )

        let decoded = KeyboardLaunchRequest(url: request.url)
        XCTAssertEqual(decoded, request)
        let invalid = KeyboardLaunchRequest.startRecording(jobID: "job with spaces", requestedAt: t0, style: .casual)
        XCTAssertNil(KeyboardLaunchRequest(url: invalid.url), "invalid job IDs are rejected at the URL boundary")
        XCTAssertFalse(request.isHandoffExpired(at: t0 + 9.9))
        XCTAssertTrue(request.isHandoffExpired(at: t0 + 10.1))
    }

    func testDictationSpacingNeverDoublesOrSplitsAnOpeningMark() {
        XCTAssertEqual(TranscriptFormatter.insertionText(for: " world", beforeContext: "Hello ", afterContext: nil), "world")
        XCTAssertEqual(TranscriptFormatter.insertionText(for: " world", beforeContext: "Hello", afterContext: nil), " world")
        XCTAssertEqual(TranscriptFormatter.insertionText(for: "world", beforeContext: "Hello\t", afterContext: nil), "world")
        for opening in ["(", "[", "\"", "“", "‘", "«", "¿", "¡"] {
            XCTAssertEqual(
                TranscriptFormatter.insertionText(for: "Hola", beforeContext: "Dijo " + opening, afterContext: nil),
                "Hola",
                opening
            )
        }
        XCTAssertEqual(TranscriptFormatter.insertionText(for: ", right", beforeContext: "Okay", afterContext: nil), ", right")
    }

    /// TestFlight build 121 (zh): "a dictation inserted mid-sentence gets a space before and
    /// after; Chinese between Chinese needs none". Chinese, Japanese and full-width marks take
    /// no space on either side; Korean and Latin text are spaced as before.
    func testDictationIntoChineseTextTakesNoSpaces() {
        func insert(_ text: String, _ before: String?, _ after: String?) -> String {
            TranscriptFormatter.insertionText(for: text, beforeContext: before, afterContext: after, isWord: { _ in true })
        }
        // Between two Han characters.
        XCTAssertEqual(insert("天气", "今天", "很好"), "天气")
        XCTAssertEqual(insert("我们明天去公园", "我觉得", "你说呢"), "我们明天去公园")
        // After a full-width comma, before a full-width period.
        XCTAssertEqual(insert("然后回家做饭", "我想去超市，", "。"), "然后回家做饭")
        XCTAssertEqual(insert("买点水果", "我想去超市", "。"), "买点水果")
        XCTAssertEqual(insert("你好", "他说：「", "」"), "你好")
        // Han beside a Latin word or a number: none, as Apple's Chinese keyboard and dictation write it.
        XCTAssertEqual(insert("iPhone", "我用", "拍照"), "iPhone")
        XCTAssertEqual(insert("拍照", "我用iPhone", "了"), "拍照")
        XCTAssertEqual(insert("三点", "会议改到 3", "开"), "三点")
        // At the start and the end of the field.
        XCTAssertEqual(insert("你好。", nil, nil), "你好。")
        XCTAssertEqual(insert("你好。", "", "我是小王"), "你好。")
        XCTAssertEqual(insert("我是小王。", "你好。", nil), "我是小王。")
        // A selection replaced: the text on either side of it.
        XCTAssertEqual(insert("后天", "我们", "见"), "后天")
        // Japanese.
        XCTAssertEqual(insert("ありがとう", "本当に", "ございます"), "ありがとう")
        // A sentence that goes on after the cursor never gets the dictation's "。" inside it.
        XCTAssertEqual(insert("如果天气好。", "我想", "去超市"), "如果天气好")
        XCTAssertEqual(insert("买点水果。", "我想去超市", "，然后回家"), "买点水果")
        XCTAssertEqual(insert("买点水果。", "我想去超市", "。"), "买点水果")
        XCTAssertEqual(insert("等一下。", "我到了。", "你在哪里"), "等一下。", "a sentence between two keeps its 。")
        XCTAssertEqual(insert("等一下。", "我到了。", nil), "等一下。")
        XCTAssertEqual(insert("等一下？", "我想", "去超市"), "等一下？", "a question keeps its mark")
        XCTAssertEqual(insert("black.", "the quick", "fox"), " black. ", "Latin text as before")
        // Korean spaces its words; Latin text is spaced as before.
        XCTAssertEqual(insert("감사합니다", "정말", "여러분"), " 감사합니다 ")
        XCTAssertEqual(insert("brown", "the quick", "fox"), " brown ")
        XCTAssertEqual(insert("Café", "Vamos al", "ahora"), " café ")
    }

    /// A keyboard's optional launch work (language lists, the capture page) runs only after
    /// its first frame, and never once memory is short (TestFlight build 56's blank panel).
    func testOptionalLaunchWorkWaitsForTheFirstFrameAndForMemory() {
        let budget = KeyboardLaunchWork.optionalHeadroomNeeded
        XCTAssertGreaterThan(KeyboardLaunchWork.afterFirstFrame, 0, "never in the turn that draws the keys")
        XCTAssertEqual(KeyboardLaunchWork.optionalWorkDelay, 0.05)
        XCTAssertFalse(KeyboardLaunchWork.allowsOptionalWork(headroom: 0, memoryWarned: false, allowUnboundedZero: false))
        XCTAssertTrue(KeyboardLaunchWork.allowsOptionalWork(headroom: 0, memoryWarned: false, allowUnboundedZero: true))
        XCTAssertFalse(KeyboardLaunchWork.hasRoom(headroom: 0, needed: 24 << 20, allowUnboundedZero: false))
        XCTAssertFalse(KeyboardLaunchWork.hasRoom(headroom: (24 << 20) - 1, needed: 24 << 20))
        XCTAssertTrue(KeyboardLaunchWork.hasRoom(headroom: 24 << 20, needed: 24 << 20))
        XCTAssertTrue(KeyboardLaunchWork.allowsOptionalWork(headroom: budget, memoryWarned: false))
        XCTAssertTrue(KeyboardLaunchWork.allowsOptionalWork(headroom: 200 * 1_048_576, memoryWarned: false))
        XCTAssertFalse(KeyboardLaunchWork.allowsOptionalWork(headroom: budget - 1, memoryWarned: false))
        XCTAssertFalse(KeyboardLaunchWork.allowsOptionalWork(headroom: 8 * 1_048_576, memoryWarned: false))
        XCTAssertFalse(KeyboardLaunchWork.allowsOptionalWork(headroom: 0, memoryWarned: true), "after a memory warning")
        XCTAssertFalse(KeyboardLaunchWork.allowsOptionalWork(headroom: 200 * 1_048_576, memoryWarned: true))
    }

    /// The strip draws one content at a time: a stopped notice never shares the bar with the
    /// words behind it, and when it goes the words return.
    @MainActor
    func testAStoppedNoticeHidesEverySuggestionAndTheyReturnWhenItGoes() {
        let strip = KeyboardStripView()
        strip.frame = CGRect(x: 0, y: 0, width: 402, height: 44)
        let words = [
            KeyboardSuggestion(displayText: "über", replacement: "über", kind: .keepLiteral),
            KeyboardSuggestion(displayText: "überhaupt", replacement: "überhaupt", kind: .secondary),
            KeyboardSuggestion(displayText: "überall", replacement: "überall", kind: .nextWord),
        ]
        let stopped = KeyboardStripNotice(
            title: "Stopped at 0:01", detail: "Recording saved", button: "Paste", dismissible: true
        )
        strip.update(suggestions: words, showsUndo: false, statusText: nil, notice: stopped)
        XCTAssertEqual(strip.content, .notice(stopped))
        var shown = strip.debugStripVisibility
        XCTAssertTrue(shown.notice)
        XCTAssertFalse(shown.status)
        XCTAssertFalse(shown.undo)
        XCTAssertEqual(shown.slotWords, [], "no suggestion may draw behind a notice")
        XCTAssertFalse(shown.slots.contains(true), "the slot views are hidden")
        XCTAssertFalse(shown.dividers.contains(true))

        strip.update(suggestions: words, showsUndo: false, statusText: nil, notice: nil)
        XCTAssertEqual(strip.content, .suggestions(words, showsUndo: false))
        shown = strip.debugStripVisibility
        XCTAssertFalse(shown.notice)
        XCTAssertEqual(shown.slotWords, words.map(\.displayText))
        XCTAssertTrue(shown.slots.contains(true))
    }

    /// The stopped notice always has its ✕, its ✕ clears the note, and typing another letter
    /// clears it too; the recording itself is never taken back.
    @MainActor
    func testTheStoppedNoticeIsDismissibleAndTypingClearsIt() throws {
        let model = KeyboardViewModel()
        model.configureFixture(snapshot: .offline, now: 1_000)
        model.offeredDictation = "Meet at ten."
        model.showStoppedNote(1)
        let field = FixtureTextTarget(text: "")
        let view = FullKeyboardView(model: model, target: field)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: 262)
        view.layoutIfNeeded()
        view.refreshStrip()

        XCTAssertEqual(view.activeNoticeSource, .stopped)
        XCTAssertEqual(view.activeStripNotice?.dismissible, true, "the stopped notice always offers its ✕")
        XCTAssertEqual(view.activeStripNotice?.button, String(localized: "Paste"))
        XCTAssertTrue(view.stripView.debugStripVisibility.notice)
        XCTAssertEqual(view.stripView.debugStripVisibility.slotWords, [])

        view.stripView.onDismissNotice?()
        XCTAssertNil(model.stoppedNote)
        XCTAssertNil(view.activeNoticeSource)
        XCTAssertFalse(view.stripView.debugStripVisibility.notice)

        // A second one goes by typing a letter, without its ✕.
        model.showStoppedNote(44.6)
        view.refreshStrip()
        XCTAssertEqual(view.activeNoticeSource, .stopped)
        let key = try XCTUnwrap(view.engine.layout.key(.character("a"))).frame
        view.engine.touchBegan(id: 1, at: CGPoint(x: key.midX, y: key.midY))
        view.engine.touchEnded(id: 1, at: CGPoint(x: key.midX, y: key.midY))
        XCTAssertNil(model.stoppedNote)
        XCTAssertNil(view.activeNoticeSource)
    }

    /// Every source the strip can show has exactly one notice and its own ✕: the same switch
    /// that draws it puts it away, so no case can hang without a way out.
    @MainActor
    func testEveryStripNoticeSourceHasItsOwnDismissal() throws {
        XCTAssertEqual(StripNoticeSource.priority, StripNoticeSource.allCases, "no source is left out")
        let group = try XCTUnwrap(UserDefaults(suiteName: KeyboardBridge.appGroup))
        let savedDismissed = group.object(forKey: KeyboardParakeetNotice.dismissedKey)
        defer {
            if let savedDismissed {
                group.set(savedDismissed, forKey: KeyboardParakeetNotice.dismissedKey)
            } else {
                group.removeObject(forKey: KeyboardParakeetNotice.dismissedKey)
            }
        }
        for source in StripNoticeSource.allCases {
            let model = KeyboardViewModel()
            model.configureFixture(snapshot: .offline, now: 1_000)
            let view = FullKeyboardView(model: model, target: FixtureTextTarget(text: ""))
            view.frame = CGRect(x: 0, y: 0, width: 402, height: 262)
            view.layoutIfNeeded()
            model.onEndMicHold = { [weak model] reason in
                XCTAssertEqual(reason, "closed with ✕")
                model?.setMicHoldSecondsLeft(nil)
            }
            model.onDismissTranslationNote = { [weak model] in model?.translationNote = nil }
            model.onDismissOfferedDictation = { [weak model] in model?.dismissOfferedDictation() }
            switch source {
            case .dictationBlock:
                model.showDictationBlock(.memory)
            case .micHold:
                model.setMicHoldSecondsLeft(9)
            case .allowPaste:
                view.showAllowPasteHint()
            case .vocabulary:
                view.vocabularyOffer = "kubectl"
            case .stopped:
                model.offeredDictation = "Meet at ten."
                model.showStoppedNote(1)
            case .translation:
                model.translationNote = TranslationFailure(
                    .failed,
                    source: Locale.Language(identifier: "de"),
                    target: Locale.Language(identifier: "en")
                )
            case .model:
                view.showsModelNotice = true
            case .lastDictation:
                model.setOfferedDictation("Meet at ten.", isHeld: true)
            }
            view.refreshStrip()
            XCTAssertEqual(view.activeNoticeSource, source, "\(source) is the one notice")
            if source == .lastDictation {
                XCTAssertEqual(view.stripView.content, .heldDictation, "the held dictation chip has its own content case")
            } else {
                XCTAssertEqual(view.activeStripNotice?.dismissible, true, "\(source) offers its ✕")
            }
            XCTAssertEqual(view.notice(for: source)?.dismissible, true, "\(source) describes its own ✕")
            view.dismissStripNotice()
            XCTAssertNotEqual(view.activeNoticeSource, source, "\(source) is put away by the switch that drew it")
        }
    }

    /// A stale vocabulary offer never steals another notice's tap: with the microphone open its
    /// action is the dictation's Undo, and any active notice keeps the bar from starting a hold.
    @MainActor
    func testOpenMicrophoneNoticeOwnsTheActionAndBlocksBarHoldEvenWithStaleVocabularyOffer() {
        let model = KeyboardViewModel()
        model.configureFixture(snapshot: .offline, now: 1_000)
        let target = FixtureTextTarget(text: "Dictated.")
        let view = FullKeyboardView(model: model, target: target)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: 262)
        view.layoutIfNeeded()
        view.didInsertDictation("Dictated.")
        let barPoint = CGPoint(x: 10, y: 10)
        XCTAssertTrue(view.takesBarHold(at: barPoint))

        view.vocabularyOffer = "kubectl"
        model.setMicHoldSecondsLeft(9)
        view.refreshStrip()
        XCTAssertEqual(view.activeNoticeSource, .micHold)
        XCTAssertEqual(view.activeStripNotice?.button, String(localized: "Undo"))
        XCTAssertFalse(view.takesBarHold(at: barPoint), "a notice blocks holding the bar")

        var undone = false
        view.onUndoDictation = { undone = true }
        view.stripView.onOpenNotice?()
        XCTAssertTrue(undone, "the open microphone's action is Undo")
        XCTAssertEqual(target.text, "", "Undo removed the dictated text")
        XCTAssertEqual(view.vocabularyOffer, "kubectl", "the stale vocabulary offer was not applied")
    }

    private func snapshot(
        state: KeyboardDictationState,
        heartbeat: TimeInterval,
        expiresAt: TimeInterval
    ) -> KeyboardSnapshot {
        KeyboardSnapshot(
            state: state,
            heartbeat: heartbeat,
            expiresAt: expiresAt,
            recordingStartedAt: heartbeat - 2,
            audioLevel: 0.5,
            jobID: "job",
            resultID: "result",
            resultExpiresAt: heartbeat + 30,
            transcript: "hello",
            message: nil
        )
    }

    /// The notice says to open Tell and never shows in a password or one-time-code field.
    @MainActor
    func testTheModelNoticeSaysToOpenTellAndNeverShowsInAPasswordField() throws {
        let group = try XCTUnwrap(UserDefaults(suiteName: KeyboardBridge.appGroup))
        let keys = [KeyboardParakeetNotice.shownKey, KeyboardParakeetNotice.dayKey, KeyboardParakeetNotice.dismissedKey]
        keys.forEach { group.removeObject(forKey: $0) }
        defer { keys.forEach { group.removeObject(forKey: $0) } }
        let model = KeyboardViewModel()
        model.configureFixture(snapshot: .offline, now: 10_000)
        func keyboard(_ target: FixtureTextTarget) -> FullKeyboardView {
            let view = FullKeyboardView(model: model, target: target)
            view.frame = CGRect(x: 0, y: 0, width: 402, height: 262)
            view.layoutIfNeeded()
            view.offerModelNotice(awaitsDownload: true)
            return view
        }
        let password = FixtureTextTarget(text: "")
        password.isSecureTextEntry = true
        XCTAssertNil(keyboard(password).modelNotice)
        let code = FixtureTextTarget(text: "")
        code.textContentType = .oneTimeCode
        XCTAssertNil(keyboard(code).modelNotice)
        XCTAssertEqual(group.integer(forKey: KeyboardParakeetNotice.shownKey), 0, "not counted where it didn't show")

        let view = keyboard(FixtureTextTarget(text: ""))
        XCTAssertEqual(view.modelNotice, KeyboardStripNotice(title: "New speech model", detail: "Open Tell on Wi-Fi to download it", dismissible: true))
    }

    /// Reopening the keyboard checks for a left recording at once instead of waiting out the
    /// idle poll's 5 s cadence; the running idle poll stays throttled to 5 s afterwards.
    func testReopeningTheKeyboardChecksLeftRecordingsImmediatelyDespiteTheFiveSecondCadence() {
        var check = KeyboardLeftRecordingCheck()
        XCTAssertTrue(check.shouldCheck(now: 1_000))
        XCTAssertFalse(check.shouldCheck(now: 1_001))
        XCTAssertFalse(check.shouldCheck(now: 1_004.9))
        XCTAssertTrue(check.shouldCheck(now: 1_005), "the idle poll waits 5 s between checks")
        XCTAssertFalse(check.shouldCheck(now: 1_006))

        check.reopen()
        XCTAssertTrue(check.shouldCheck(now: 1_006.1), "viewWillAppear ignores the 5 s wait")
        XCTAssertFalse(check.shouldCheck(now: 1_007), "the idle poll is throttled again after reopening")
        XCTAssertEqual(KeyboardLeftRecordingCheck.interval, 5)
    }

    /// A held/recovered dictation is ALWAYS offered as a manual one-tap chip (never silently
    /// auto-inserted, even in the same field), keeps its original timestamp, and stays until
    /// the person inserts or dismisses it.
    func testHeldDictationIsAlwaysAManualChipAndClearsAfterDelivery() throws {
        let suiteName = "hex.tests.heldChip.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let bridge = KeyboardBridge(defaults: defaults)
        let fieldA = UUID()
        let fieldB = UUID()
        let now = 10_000.0
        func held(at finishedAt: TimeInterval = now) -> KeyboardHeldDictation {
            KeyboardHeldDictation(
                id: "held", text: "Meet at ten.", heard: "meet at ten",
                document: fieldA, finishedAt: finishedAt
            )
        }

        // Same field: still a manual chip, never a silent auto-insert.
        bridge.heldDictation = held()
        XCTAssertNil(bridge.takeHeldDictationToInsert(in: fieldA, at: now + 1), "no silent auto-insert")
        XCTAssertNil(bridge.takeHeldDictationToInsert(in: fieldB, at: now + 1), "no silent auto-insert in another field")
        let sameFieldOffer = try XCTUnwrap(bridge.heldDictationToOffer(in: fieldA, at: now + 1))
        XCTAssertEqual(sameFieldOffer.id, "held")
        XCTAssertEqual(sameFieldOffer.finishedAt, now, "original timestamp")
        XCTAssertEqual(bridge.heldDictation?.id, "held", "offered, not silently eaten")

        // Another field: offers the same manual chip with ✕.
        let offer = try XCTUnwrap(bridge.heldDictationToOffer(in: fieldB, at: now + 1))
        XCTAssertEqual(offer.id, "held")
        XCTAssertEqual(offer.text, "Meet at ten.")
        let model = KeyboardViewModel()
        model.configureFixture(snapshot: .offline, now: now)
        model.setOfferedDictation(offer.text, isHeld: true)
        XCTAssertEqual(model.offeredDictation, "Meet at ten.")
        XCTAssertTrue(model.offeredDictationIsHeld)

        // Inserting the chip clears the held entry only after delivery.
        bridge.heldDictation = held()
        XCTAssertFalse(bridge.clearHeldDictationIfMatches("other"))
        XCTAssertEqual(bridge.heldDictation?.id, "held", "draft stays until delivery completes")
        XCTAssertTrue(bridge.clearHeldDictationIfMatches("held"))
        XCTAssertNil(bridge.heldDictation, "cleared after inserting once")
        XCTAssertFalse(bridge.clearHeldDictationIfMatches("held"), "never cleared twice")

        // ✕ dismisses the hint and clears the held entry.
        bridge.heldDictation = held()
        bridge.dismissHeldDictation()
        model.dismissOfferedDictation()
        XCTAssertNil(bridge.heldDictation)
        XCTAssertNil(model.offeredDictation)
        XCTAssertFalse(model.offeredDictationIsHeld)

        // Legacy entries without an open recording still expire after 120 s instead of swallowing.
        bridge.heldDictation = held()
        XCTAssertEqual(bridge.heldDictationToOffer(in: fieldB, at: now + 119.9)?.id, "held")
        XCTAssertNil(bridge.heldDictationToOffer(in: fieldB, at: now + KeyboardHeldDictation.offerWindow))
        XCTAssertNil(bridge.heldDictation, "an expired offer is cleared, not left to come back")
        XCTAssertEqual(KeyboardHeldDictation.offerWindow, 120)

        // Dismissing a chip doesn't bring it back.
        bridge.heldDictation = held()
        XCTAssertNil(bridge.heldDictationToOffer(in: fieldB, at: now + 2, dismissedID: "held"))
        XCTAssertNil(bridge.heldDictation)
    }

    /// A held/in-progress draft is cleared or dismissed only by an offer carrying both its
    /// exact ID and its exact text: a newer draft B must survive a stale offer A.
    func testHeldDictationBindingRequiresBothIDAndText() throws {
        let bridge = KeyboardBridge()
        let now = Date().timeIntervalSince1970
        let held = KeyboardHeldDictation(
            id: "draft", text: "Erster Text.", heard: "erster text", document: nil, finishedAt: now
        )
        bridge.heldDictation = held
        XCTAssertFalse(bridge.clearHeldDictationIfMatches("draft", text: "Neuer Text."))
        XCTAssertEqual(bridge.heldDictation?.text, "Erster Text.")
        bridge.dismissHeldDictation(matchingID: "draft", text: "Neuer Text.")
        XCTAssertNotNil(bridge.heldDictation, "a stale offer never dismisses a newer draft")
        XCTAssertFalse(bridge.clearHeldDictationIfMatches("other", text: "Erster Text."))

        XCTAssertTrue(bridge.clearHeldDictationIfMatches("draft", text: "Erster Text."))
        XCTAssertNil(bridge.heldDictation)
        bridge.heldDictation = held
        bridge.dismissHeldDictation(matchingID: "draft", text: "Erster Text.")
        XCTAssertNil(bridge.heldDictation)
    }

    func testKeyboardCommandsCarryTheTouchTimestampForTapLag() throws {
        let suite = "tell.pressed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let bridge = KeyboardBridge(defaults: defaults)
        bridge.send(.start, jobID: "job", sentAt: 100, provisional: true, pressedAt: 99.4)
        let command = try XCTUnwrap(bridge.latestCommand())
        XCTAssertEqual(command.sentAt, 100)
        let pressedAt = try XCTUnwrap(command.pressedAt)
        XCTAssertEqual(pressedAt, 99.4, accuracy: 1e-9)

        // Older keyboards wrote no `pressedAt`: the command still decodes.
        let legacy = Data(#"{"id":"x","kind":"start","jobID":"j","style":"polished","sentAt":1}"#.utf8)
        let old = try JSONDecoder().decode(KeyboardCommand.self, from: legacy)
        XCTAssertNil(old.pressedAt)
        XCTAssertEqual(old.sentAt, 1)
    }

    @MainActor
    func testSwitchingDocumentWithinTheUndoWindowDiscardsUndoAndCorrections() throws {
        let field = FixtureTextTarget(text: "")
        let first = UUID()
        field.documentIdentifier = first
        let view = FullKeyboardView(model: KeyboardViewModel(), target: field)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: 262)
        view.layoutIfNeeded()

        field.insertText("Studio")
        view.didInsertDictation("Studio", before: "", after: "")
        XCTAssertNotNil(view.stripView.shownUndoTitle)
        field.documentIdentifier = UUID()
        view.textDidChange()
        XCTAssertNil(view.stripView.shownUndoTitle, "another field: Undo is discarded")
        view.stripView.onUndoDictation?()
        XCTAssertEqual(field.text, "Studio", "stale Undo never deletes in the new field")

        field.insertText(" Zweiter")
        view.didInsertDictation(" Zweiter", before: "Studio", after: "")
        XCTAssertNotNil(view.stripView.shownUndoTitle)
        field.documentIdentifier = UUID()
        view.prepareForField()
        XCTAssertNil(view.stripView.shownUndoTitle, "reopening for another document discards Undo")
    }

    func testLeftoverRecordingShowsTranscribingStatusUntilItFinishes() {
        let model = KeyboardViewModel()
        model.configureFixture(snapshot: .offline, now: 1_000)
        XCTAssertNil(model.recoveryStatusText)
        model.setRecoveringLeftRecording(true)
        XCTAssertEqual(model.recoveryStatusText, "Transcribing…")
        model.setRecoveringLeftRecording(false)
        XCTAssertNil(model.recoveryStatusText)
    }

    // MARK: Recent dictations (long press on the Tell key)

    func testRecentDictationsMergeDedupeNewestFirstAndCapAtThree() {
        let base = Date(timeIntervalSince1970: 1_000)
        func entry(_ id: String, _ minutes: Int, _ text: String) -> TellHistoryEntry {
            TellHistoryEntry(id: id, text: text, createdAt: base.addingTimeInterval(Double(minutes) * 60), source: .keyboard)
        }
        let merged = KeyboardRecentDictations.merged(
            published: [entry("b", 2, "Zwei"), entry("a", 1, "Eins"), entry("empty", 9, "   ")],
            spooled: [entry("d", 4, "Vier"), entry("c", 3, "Drei"), entry("b", 2, "Zwei, anders")],
            limit: 3
        )
        XCTAssertEqual(merged.map(\.id), ["d", "c", "b"])
        XCTAssertEqual(merged.first { $0.id == "b" }?.text, "Zwei", "the app-published copy wins for the same ID")
        XCTAssertEqual(KeyboardRecentDictations.insertionText(for: entry("trim", 0, "  Hallo Welt \n")), "Hallo Welt")
        XCTAssertNil(KeyboardRecentDictations.insertionText(for: entry("blank", 0, "  \n ")))
    }

    func testRecentDictationsLoadMergesAppPublishedHistoryWithKeyboardSpool() throws {
        let suite = "tell.recent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let spool = TellDictationSpool(container: directory)
        let base = Date(timeIntervalSince1970: 2_000)
        let old = TellHistoryEntry(id: "old", text: "Älter", createdAt: base, source: .keyboard)
        let newer = TellHistoryEntry(id: "newer", text: "Neuer", createdAt: base.addingTimeInterval(60), source: .app)
        let pending = TellHistoryEntry(id: "pending", text: "Noch nicht übernommen", createdAt: base.addingTimeInterval(120), source: .keyboard)
        KeyboardRecentDictations.publish([old, newer], defaults: defaults)
        XCTAssertTrue(spool.enqueue(pending))
        let loaded = KeyboardRecentDictations.load(defaults: defaults, spool: spool)
        XCTAssertEqual(loaded.map(\.id), ["pending", "newer", "old"])
        XCTAssertEqual(spool.pendingCount(), 1, "reading for the keyboard overlay never acknowledges the spool")
    }

    func testSelectingARecentDictationClosesTheListAndHandsItToInsertion() {
        let model = KeyboardViewModel()
        let first = TellHistoryEntry(id: "r1", text: "Erster Text", createdAt: Date(timeIntervalSince1970: 10), source: .keyboard)
        let second = TellHistoryEntry(id: "r2", text: "Zweiter Text", createdAt: Date(timeIntervalSince1970: 20), source: .app)
        var selected: TellHistoryEntry?
        model.onRecentDictationSelected = { selected = $0 }
        model.presentRecentDictations([second, first])
        XCTAssertTrue(model.showsRecentDictations)
        XCTAssertEqual(model.recentDictations.map(\.id), ["r2", "r1"])
        XCTAssertNil(model.selectRecentDictation(id: "missing"))
        XCTAssertTrue(model.showsRecentDictations)
        XCTAssertEqual(model.selectRecentDictation(id: "r1"), first)
        XCTAssertFalse(model.showsRecentDictations)
        XCTAssertEqual(selected, first)
        XCTAssertEqual(KeyboardRecentDictations.insertionText(for: first), "Erster Text")
    }
}

/// The keyboard's quick dictation-language switch.
final class KeyboardInstanceTests: XCTestCase {
    @MainActor
    func testOlderKeyboardInstanceCannotHideNewerInstanceAfterTextDidChange() {
        let suite = "tell.presence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }
        let bridge = KeyboardBridge(defaults: defaults, containerURL: tempDir)
        let docA = UUID()
        let docB = UUID()

        // Sequence: A appears -> B appears -> B reports textDidChange -> A disappears late.
        bridge.recordKeyboardShown(at: 1_000, document: docA, instanceID: "inst-A")
        bridge.recordKeyboardShown(at: 1_001, document: docB, instanceID: "inst-B")
        bridge.recordKeyboardShown(at: 1_002, document: docB, instanceID: "inst-B")
        bridge.recordKeyboardHidden(at: 1_003, instanceID: "inst-A")

        XCTAssertTrue(bridge.isKeyboardShown(now: 1_004), "instance A disappearing must not hide active instance B")
        XCTAssertEqual(bridge.activeDocumentID, docB)

        // When instance B itself disappears, keyboard becomes hidden.
        bridge.recordKeyboardHidden(at: 1_005, instanceID: "inst-B")
        XCTAssertFalse(bridge.isKeyboardShown(now: 1_006))
    }

    /// iOS can drop the keyboard from its list at an update and leaves Full Access on.
    func testKeyboardCountsAsAddedOnlyWhileIOSListsIt() {
        let listed = ["de_DE@sw=QWERTZ-German;hw=Automatic", KeyboardSetupMonitor.keyboardBundleID]
        for fullAccess in [false, true] {
            XCTAssertEqual(KeyboardSetupMonitor.isAdded(keyboards: listed, fullAccessOn: fullAccess), true)
            XCTAssertEqual(KeyboardSetupMonitor.isAdded(keyboards: [listed[0]], fullAccessOn: fullAccess), false)
        }
        XCTAssertNil(KeyboardSetupMonitor.isAdded(keyboards: nil, fullAccessOn: false))
        XCTAssertEqual(KeyboardSetupMonitor.isAdded(keyboards: nil, fullAccessOn: true), true)
    }
}
