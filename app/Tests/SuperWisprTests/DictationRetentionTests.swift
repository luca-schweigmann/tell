import ApplicationServices
import TellCore
import XCTest
@testable import SuperWispr

@MainActor
final class DictationRetentionTests: XCTestCase {
    func testTextWriteFailureWithoutHistoryRescuesBeforePaste() async throws {
        let rig = PipelineContracts.Rig()
        var pipeline = rig.pipeline()
        pipeline.store = DictationStore(url: rig.recording.appendingPathComponent("impossible.jsonl"))
        pipeline.history = nil
        let buffer = RescueBuffer()
        pipeline.rescue = { buffer.keep($0, isPrivate: $1, reason: $2) }
        let result = await pipeline.run(samples: [], rig.req(raw: true), recognized: ("Morgen um neun", 0))
        XCTAssertEqual(result.kind, .rescued(.saveFailed))
        XCTAssertTrue(rig.pasted.isEmpty, "Kein Einfügen ohne Textsicherung")
        XCTAssertEqual(buffer.current()?.text, result.text)
        XCTAssertTrue(rig.audioKept)
    }

    func testWriteFailureLeavesWAVPendingEvenWhenSQLiteSucceeds() async throws {
        for writable in [false, true] {
            let rig = PipelineContracts.Rig()
            var pipeline = rig.pipeline()
            if !writable { pipeline.store = DictationStore(url: rig.recording.appendingPathComponent("impossible.jsonl")) }
            let result = await pipeline.run(samples: [], rig.req(raw: true), recognized: ("Morgen um neun", 0))
            XCTAssertNotNil(result.id)
            XCTAssertEqual(rig.pasted, [result.text])
            XCTAssertEqual(result.textSaved, writable)
            result.finishRecording(rig.recording)
            XCTAssertEqual(RecordingStore.list(in: rig.dir).first?.done, writable)
        }
    }

    func testSQLiteFallbackRechecksFieldBeforePaste() async {
        let rig = PipelineContracts.Rig()
        var pipeline = rig.pipeline()
        pipeline.store = DictationStore(url: rig.recording.appendingPathComponent("impossible.jsonl"))
        var checks = 0
        pipeline.fieldSafetyNow = {
            checks += 1
            return checks == 1 ? .safe : .unreadable
        }
        let result = await pipeline.run(samples: [], rig.req(raw: true), recognized: ("Morgen um neun", 0))
        XCTAssertNotNil(result.id)
        XCTAssertEqual(result.kind, .rescued(.fieldUnreadable))
        XCTAssertTrue(rig.pasted.isEmpty && rig.audioKept)
    }

    func testUnreadableFieldKeepsAudioAndTextWithoutDelivery() async throws {
        var error = AXError.cannotComplete
        let timeout = try XCTUnwrap(AXValueCreate(.axError, &error))
        let role = "AXTextField" as NSString
        let attributes = ContextCapture.decodeField([role, timeout, NSNull()])
        let failed = ContextCapture.fieldSafety(unreadable: attributes == nil, sensitive: false)
        XCTAssertEqual(failed, .unreadable)
        for initial in [true, false] {
            let rig = PipelineContracts.Rig()
            var pipeline = rig.pipeline()
            var req = rig.req(raw: true, enter: true)
            if initial { req.ctx.fieldSafety = failed.combined(with: .safe) }
            pipeline.fieldSafetyNow = { failed }
            let buffer = RescueBuffer()
            pipeline.rescue = { buffer.keep($0, isPrivate: $1, reason: $2) }
            let result = await pipeline.run(samples: [], req, recognized: ("Morgen um neun", 0))
            result.finishRecording(rig.recording)
            XCTAssertEqual(result.kind, .rescued(.fieldUnreadable))
            XCTAssertNil(result.privacy)
            let audio = try XCTUnwrap(RecordingStore.list(in: rig.dir).first)
            XCTAssertTrue(result.recordingKept && audio.done)
            XCTAssertEqual(try WavReader.read16kMono(audio.url.path).count, 16_000)
            XCTAssertEqual(DictationStore(url: rig.store.url).last()?.text, result.text)
            XCTAssertEqual(buffer.current()?.text, result.text)
            XCTAssertTrue(rig.pasted.isEmpty && rig.enters == 0)
        }
    }

    func testFocusingRetriesOnlyTimeouts() {
        for first in [AXError.success, .cannotComplete, .noValue] {
            var waits: [Float] = []
            let status = ContextCapture.readFocusedElement { wait in
                waits.append(wait)
                return waits.count == 1 ? first : .success
            }
            XCTAssertEqual(waits, first == .cannotComplete ? [0.05, 0.15] : [0.05])
            XCTAssertEqual(status, first == .cannotComplete ? .success : first)
        }
        XCTAssertEqual(ContextCapture.readFocusedElement { _ in .cannotComplete }, .cannotComplete)
    }

    func testContextTimeoutDropsStaleTextAndRechecksField() {
        for current in [FieldSafety.safe, .sensitive, .unreadable] {
            var context = DictationContext(bundleID: "fixture")
            context.before = "alt"
            context.contextTimedOut(current: current)
            XCTAssertFalse(context.hasContext)
            XCTAssertEqual(context.bundleID, "fixture")
            XCTAssertEqual(context.fieldSafety, current)
        }
        var password = DictationContext()
        password.secure = true
        password.contextTimedOut(current: .safe)
        XCTAssertTrue(password.secure)
    }

    func testAppShotIgnoresAnUnreadableForeignFocusButHonorsPasswords() async {
        for safety in [FieldSafety.unreadable, .sensitive] {
            let rig = PipelineContracts.Rig()
            var pipeline = rig.pipeline()
            pipeline.fieldSafetyNow = { safety }
            AppShotDelivery.wire(&pipeline, keepInClipboard: false) { text, _ in
                rig.pasted.append(text)
                return .pasted
            }
            let result = await pipeline.run(samples: [], rig.req(raw: true), recognized: ("Morgen um neun", 0))
            XCTAssertEqual(result.kind, safety == .sensitive ? .rescued(.secureField) : .pasted(.pasted))
            XCTAssertEqual(rig.pasted.count, safety == .sensitive ? 0 : 1)
        }
    }

    func testClearingOneOfTwoIdenticalRescuesDoesNotChangeRetention() async throws {
        let buffer = RescueBuffer()
        let saved = PipelineContracts.Rig()
        let unsaved = PipelineContracts.Rig()
        for rig in [saved, unsaved] {
            var pipeline = rig.pipeline()
            pipeline.fieldSafetyNow = { .unreadable }
            pipeline.rescue = { buffer.keep($0, isPrivate: $1, reason: $2) }
            if rig === unsaved { pipeline.store = DictationStore(url: rig.recording.appendingPathComponent("impossible.jsonl")) }
            let result = await pipeline.run(samples: [], rig.req(raw: true), recognized: ("Morgen um neun", 0))
            result.finishRecording(rig.recording)
        }
        let second = try XCTUnwrap(buffer.current())
        XCTAssertTrue(try XCTUnwrap(RecordingStore.list(in: saved.dir).first).done)
        XCTAssertTrue(unsaved.audioKept)
        XCTAssertEqual(buffer.take(id: second.id)?.text, second.text)
        XCTAssertNil(buffer.item(id: second.id))
        XCTAssertTrue(try XCTUnwrap(RecordingStore.list(in: saved.dir).first).done)
        XCTAssertTrue(unsaved.audioKept)
    }

    func testEveryRescueReasonExpiresOnlyAfterConfirmedBackup() throws {
        for reason in RescueReason.allCases {
            for saved in [false, true] {
                let rig = PipelineContracts.Rig()
                var result = DictationOutcome(kind: .rescued(reason))
                result.textSaved = saved
                result.finishRecording(rig.recording)
                let recent = RecordingStore.prune(in: rig.dir, now: Date() + 6 * 86_400)
                let audio = try XCTUnwrap(recent.first)
                XCTAssertEqual(audio.done, saved, reason.rawValue)
                XCTAssertEqual(try WavReader.read16kMono(audio.url.path).count, 16_000)
                let old = RecordingStore.prune(in: rig.dir, now: Date() + 8 * 86_400)
                XCTAssertEqual(old.isEmpty, saved, reason.rawValue)
            }
        }
    }

    func testLateSafeFieldAllowsPasteAfterStartTimeout() async {
        let rig = PipelineContracts.Rig()
        var req = rig.req(raw: true)
        req.ctx.fieldSafety = .unreadable
        let result = await rig.pipeline().run(samples: [], req, recognized: ("Morgen um neun", 0))
        XCTAssertEqual(result.kind, .pasted(.pasted))
        XCTAssertEqual(rig.pasted, [result.text])
    }

    func testUnconfirmedPastesExpireOnlyWithConfirmedBackup() async throws {
        for writable in [true, false] {
            let rig = PipelineContracts.Rig()
            rig.pasteResult = .sentUnconfirmed
            var pipeline = rig.pipeline()
            if !writable { pipeline.store = DictationStore(url: rig.recording.appendingPathComponent("impossible.jsonl")) }
            let result = await pipeline.run(samples: [], rig.req(raw: true), recognized: ("Morgen um neun", 0))
            XCTAssertEqual(result.kind, .pasted(.sentUnconfirmed))
            result.finishRecording(rig.recording)
            let recent = RecordingStore.prune(in: rig.dir, now: Date() + 6 * 86_400)
            XCTAssertEqual(try XCTUnwrap(recent.first).done, writable)
            let old = RecordingStore.prune(in: rig.dir, now: Date() + 8 * 86_400)
            XCTAssertEqual(old.isEmpty, writable)
        }
    }

    func testRecoveryOffersTheRightActionAndAnnouncesTheReasonOnce() {
        for reason in [RescueReason.fieldUnreadable, .saveFailed] {
            let pill = PillSpeech.of(.rescued(reason))
            XCTAssertEqual(pill.label, reason.message(privateUntil: nil))
            XCTAssertEqual(reason.actionTitle, reason == .fieldUnreadable ? "Einfügen" : "Kopieren")
        }
    }

    func testPasswordEvidenceWinsEvenWithPartialTimeout() throws {
        var error = AXError.cannotComplete
        let timeout = try XCTUnwrap(AXValueCreate(.axError, &error))
        let password = "AXSecureTextField" as NSString
        XCTAssertEqual(ContextCapture.decodeField([password, timeout, timeout])?.secure, true)
        XCTAssertEqual(ContextCapture.decodeField([timeout, timeout, NSNumber(value: true)])?.secure, true)
        XCTAssertEqual(ContextCapture.fieldSafety(unreadable: true, sensitive: true), .sensitive)
        XCTAssertEqual(FieldSafety.unreadable.combined(with: .sensitive), .sensitive)
        XCTAssertEqual(FieldSafety.sensitive.combined(with: .unreadable), .sensitive)
    }
}
