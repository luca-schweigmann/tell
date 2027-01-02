import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

@Suite("Absturz · Audio und Journal je Spur")
struct CrashTailTests {
    typealias Fixtures = WeakHardwareMeetingsTests
    typealias Recovery = MeetingAudioRecovery

    enum Scenario: CaseIterable, Sendable {
        case audioOnly, bothBehind, lateNote, lateMic, explicitGap, textOnly, complete, shortSystem, lateSystem, noSystemText
    }

    @Test(arguments: Scenario.allCases)
    func offerAfterReopening(_ scenario: Scenario) throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = InMemoryJournalKey()
        func archive() -> MeetingArchive { MeetingArchive(dir: root, keys: keys) }
        let audioRoot = root.appendingPathComponent("audio")
        let micEnd: Double = [.bothBehind, .lateNote, .lateSystem].contains(scenario) ? 1620 : 1799
        let systemEnd: Double = [.complete, .lateSystem].contains(scenario) ? 1799 : 1620
        var m = Fixtures.audioMeeting("crashtail01", segments: [Fixtures.seg("m", mic: true, 0, micEnd, "Eins")])
        m.endedAt = nil
        if scenario != .noSystemText { m.segments.append(Fixtures.seg("s", mic: false, 0, systemEnd, "Zwei")) }
        if scenario == .audioOnly { m.segments = [] }
        if scenario == .lateNote { m.notes = [MeetingNote(id: "n", text: "Ende", typedAtOffset: 1799)] }
        if scenario == .explicitGap { m.markers = [TimelineMarker(kind: .gap, t: 1620, detail: "Text fehlt")] }
        if scenario == .textOnly { m.consent = .memoryOnly }
        try #require(archive().save(m))
        let dir = Recovery.directory(m, audioRoot: audioRoot)
        if m.consent.mode.keepsAudio {
            for track in Recovery.tracks {
                let sink = try ConsentAudioSink(directory: dir.appendingPathComponent(track), consent: m.consent)
                let end: Double = track == "system" && scenario == .shortSystem ? 1620 : 1800
                sink.append(Fixtures.silence(4), t: end - 4)
                _ = try #require(sink.finalize())
            }
        } else {
            #expect(!FileManager.default.fileExists(atPath: dir.path))
        }
        let recovered = try #require(archive().recover().first)
        #expect(archive().recover().isEmpty)
        let saved = try #require(archive().meeting(m.id))
        #expect(saved.markers == recovered.markers)
        let audio = Recovery.summary(saved, audioRoot: audioRoot)
        #expect(audio.end == (scenario == .textOnly ? 0 : 1800))
        #expect(saved.endedAt?.timeIntervalSince(saved.startedAt) == (scenario == .textOnly ? 1799 : 1800))
        let lastTextOrNote: Double = scenario == .audioOnly ? 0 : (scenario == .bothBehind ? 1620 : 1799)
        #expect(saved.markers.last?.t == lastTextOrNote)
        let expected = ![.textOnly, .complete, .shortSystem].contains(scenario)
        #expect(Recovery.canRecover(saved, audio: audio) == expected)
    }
}

extension CrashTailTests {
    // At 16 kHz this writes the full 35 minutes per source, without a 35-minute wall-clock wait.
    // The optional fixture is a synthetic utterance, never microphone input.
    @Test(arguments: ["mic", "system"])
    func recoverSpokenTailOnce(_ delayed: String) async throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = InMemoryJournalKey()
        func archive() -> MeetingArchive { MeetingArchive(dir: root.appendingPathComponent("journal"), keys: keys) }
        let voice: [Int16]
        if let file = ProcessInfo.processInfo.environment["TELL_SYNTHETIC_TAIL_WAV"] {
            voice = try WavReader.read16kMono(file)
        } else {
            voice = Fixtures.tone(1.5, amp: 6_000)
        }
        try #require(!voice.isEmpty && voice.count <= 3 * 16_000)
        var m = Fixtures.audioMeeting("crashlong01")
        m.endedAt = nil
        try #require(archive().save(m))
        let dir = Recovery.directory(m, audioRoot: root)
        let silence = Fixtures.silence(30)
        for track in Recovery.tracks {
            let folder = dir.appendingPathComponent(track)
            let sink = try ConsentAudioSink(directory: folder, consent: m.consent)
            for block in 0..<70 {
                var samples = silence
                if block == 0 || (block == 69 && track == delayed) {
                    let offset = block == 0 ? 16_000 : 26 * 16_000
                    samples.replaceSubrange(offset..<(offset + voice.count), with: voice)
                }
                sink.append(samples, t: Double(block * 30))
                sink.spool.flushNow()
            }
            #expect(sink.spool.writtenSamples == 2100 * 16_000)
            #expect(RecordingStore.recoverOrphans(in: folder).isEmpty)
            sink.spool.simulateCrash()
            let files = RecordingStore.recoverOrphans(in: folder)
            try #require(files.count == 1)
            #expect(RecordingStore.recoverOrphans(in: folder).isEmpty)
            #expect(try TrackAudio(files: files).end == 2100)
            m.segments.append(Fixtures.seg(track, mic: track == "mic", 0, 1620, "Anfang"))
        }
        m.notes = [MeetingNote(id: "n", text: "Späte Notiz", typedAtOffset: 2099)]
        try #require(archive().save(m))
        let reopened = try #require(archive().recover().first)
        let audio = Recovery.summary(reopened, audioRoot: root)
        try #require(Recovery.canRecover(reopened, audio: audio))
        let result = try await Recovery.retranscribe(reopened, audioRoot: root, onDevice: true) { _ in "Testende" }
        let added = try #require(result.added.first)
        #expect(result.added.count == 1)
        #expect(added.role == (delayed == "mic" ? .me : .them))
        #expect(added.t0 >= 2096 && added.t1 <= 2099.01)
        #expect(result.failedChunks == 0 && !result.cancelled)
        let done = Recovery.apply(result, to: reopened)
        try #require(archive().save(done))
        for _ in 0..<2 {
            #expect(archive().recover().isEmpty)
            let saved = try #require(archive().meeting(m.id))
            #expect(saved.segments.count == 3 && saved.notes == m.notes)
            #expect(!Recovery.canRecover(saved, audio: audio))
            #expect(saved.markers.count == 1 && !Recovery.isOpenGap(saved.markers[0]))
        }
    }

    @Test func fullDiskKeepsWrittenPrefix() throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let m = Fixtures.audioMeeting("diskfull01")
        let dir = Recovery.directory(m, audioRoot: root)
        let sink = try ConsentAudioSink(directory: dir.appendingPathComponent("mic"), consent: m.consent)
        sink.spool.writeChunk = { handle, data in
            if try handle.offset() > 44 { throw POSIXError(.ENOSPC) }
            try handle.write(contentsOf: data)
        }
        sink.append(Fixtures.silence(4), t: 0)
        sink.spool.flushNow()
        sink.append(Fixtures.silence(3), t: 4)
        let result = sink.finish()
        let file = try #require(result.url)
        #expect(!result.complete && result.lostSamples == 48_000)
        #expect(try WavReader.read16kMono(file.path).count == 64_000)
        #expect(Recovery.summary(m, audioRoot: root).end == 4)
    }

    @Test func emptyWavsAreNotRecordings() async throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let m = Fixtures.audioMeeting("empty001")
        try Fixtures.writeTracks(root, m, mic: [], system: [])
        let system = Recovery.directory(m, audioRoot: root).appendingPathComponent("system")
        try Data().write(to: system.appendingPathComponent("empty.wav"))
        #expect(Recovery.summary(m, audioRoot: root) == .none)
        #expect(Recovery.locate(m, track: "system", at: 0, audioRoot: root) == nil)
        await #expect(throws: Recovery.Failure.noAudio) {
            try await Recovery.retranscribe(m, audioRoot: root, onDevice: true) { _ in "Leer" }
        }
        let valid = try WavWriter.write(samples: Fixtures.silence(1), to: system.appendingPathComponent("valid.wav"))
        #expect(Recovery.summary(m, audioRoot: root).end == 1)
        let located = try #require(Recovery.locate(m, track: "system", at: 0, audioRoot: root))
        #expect(located.url.resolvingSymlinksInPath().path == valid.resolvingSymlinksInPath().path)
        #expect(located.offset == 0)
    }
}

extension CrashTailTests {
    enum PausedCrash: CaseIterable, Sendable {
        case complete, missingBeforePause, missingAfterPause, failedAfterPause, resumeNotSaved
    }

    /// 10 s Ton, 60 s Pause, 10 s Ton, Absturz ohne gesicherten Text.
    @Test(arguments: PausedCrash.allCases, Recovery.tracks)
    func pauseIsNotMissingAudio(_ scenario: PausedCrash, track: String) async throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = MeetingArchive(dir: root, keys: InMemoryJournalKey())
        let audioRoot = root.appendingPathComponent("audio")
        var m = Fixtures.audioMeeting("pausecrash1")
        m.endedAt = nil
        try #require(m.pause(at: 10) == 10)
        if scenario != .resumeNotSaved { try #require(m.resume(at: 70) == 70) }
        try #require(archive.save(m))
        let sink = try ConsentAudioSink(directory: Recovery.directory(m, audioRoot: audioRoot).appendingPathComponent(track), consent: m.consent)
        sink.append(Fixtures.tone(scenario == .missingBeforePause ? 6 : 10, amp: 6_000), t: 0)
        let late: Double = scenario == .missingAfterPause ? 4 : 0
        sink.append(Fixtures.tone(10 - late, amp: 6_000), t: 70 + late)
        _ = try #require(sink.finalize())

        let crashed = try #require(archive.recover().first)
        let crash = try #require(crashed.markers.last)
        try #require(crash.detail == MeetingArchive.recoveredMarker && crash.t == 0)
        let calls = WHCounter()
        let result = try await Recovery.retranscribe(crashed, audioRoot: audioRoot, onDevice: true) { _ in
            calls.add()
            // Die ersten 10 s sind höchstens zwei Stücke, danach kommt der Ton nach der Pause.
            if scenario == .failedAfterPause, calls.value > 2 { throw CocoaError(.featureUnsupported) }
            if scenario == .resumeNotSaved, calls.value > 2 { withUnsafeCurrentTask { $0?.cancel() } }
            return "Gesagt."
        }
        #expect((result.failedChunks > 0) == (scenario == .failedAfterPause))
        #expect(result.resolved == (scenario == .complete ? [crash] : []))
        #expect(Recovery.transcriptReady(Recovery.apply(result, to: crashed)) == (scenario == .complete))
    }

    @Test func roomSegmentsCoverTheMicrophone() async throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var room = Fixtures.seg("room", mic: true, 0, 9, "Im Raum")
        room.source = .room
        room.attribution = Recovery.attribution(.room, owner: Fixtures.owner)
        let crash = TimelineMarker(kind: .gap, t: 9, detail: MeetingArchive.recoveredMarker)
        var m = Fixtures.audioMeeting("room0001", segments: [room], markers: [crash])
        try Fixtures.writeTracks(root, m, mic: Fixtures.tone(10, amp: 6_000), system: nil)
        let summary = Recovery.summary(m, audioRoot: root)
        #expect(!Recovery.canRecover(m, audio: summary))
        m.segments[0].t1 = 6
        #expect(Recovery.canRecover(m, audio: summary))
        let result = try await Recovery.retranscribe(m, audioRoot: root, onDevice: true) { _ in "Ende" }
        try #require(result.added.count == 1)
        let tail = result.added[0]
        #expect(tail.t0 >= 6 && tail.role == .room && tail.attribution.status == .unknown)
        #expect(!Recovery.canRecover(Recovery.apply(result, to: m), audio: summary))
    }

    @Test func textOnlyRejectsSpoolAndStaleFiles() async throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var m = Fixtures.audioMeeting("textonly01")
        let folder = Recovery.directory(m, audioRoot: root).appendingPathComponent("mic")
        #expect(throws: ConsentAudioSink.Failure.self) {
            _ = try ConsentAudioSink(directory: folder, consent: .memoryOnly)
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        try Fixtures.writeTracks(root, m, mic: Fixtures.tone(4, amp: 6_000), system: nil)
        let cached = Recovery.summary(m, audioRoot: root)
        try #require(cached.hasAudio)
        for consent in [ConsentRecord.memoryOnly, ConsentRecord(mode: .consentAudio)] {
            m.consent = consent
            #expect(Recovery.summary(m, audioRoot: root) == .none)
            #expect(!Recovery.canRecover(m, audio: cached))
            #expect(Recovery.locate(m, track: "mic", at: 1, audioRoot: root) == nil)
            await #expect(throws: Recovery.Failure.noAudio) {
                try await Recovery.retranscribe(m, audioRoot: root, onDevice: true) { _ in
                    Issue.record("Erkennung ohne Audioeinwilligung")
                    return ""
                }
            }
        }
    }
}

#if os(macOS) && compiler(>=6.3)
import CryptoKit
import Darwin

extension CrashTailTests {
    private static func processArchive(_ root: URL) -> MeetingArchive {
        // Only this synthetic journal, no Keychain. Both processes must read the same test key.
        MeetingArchive(dir: root, keys: InMemoryJournalKey(SymmetricKey(data: Data(repeating: 17, count: 32))))
    }

    @Test func abruptExitWithAudioAndTextOnly() async throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await #require(processExitsWith: .exitCode(73)) { [root = root as URL] in
            let archive = Self.processArchive(root)
            let audioRoot = root.appendingPathComponent("audio")
            var m = Fixtures.audioMeeting("abrupt001")
            m.endedAt = nil
            var text = Fixtures.audioMeeting("abrupt002")
            text.consent = .memoryOnly
            text.endedAt = nil
            guard archive.begin(m), archive.begin(text) else { Darwin._exit(71) }
            let sinks = try Recovery.tracks.map { track in
                try ConsentAudioSink(directory: Recovery.directory(m, audioRoot: audioRoot).appendingPathComponent(track),
                                     consent: m.consent)
            }
            let voice = try ProcessInfo.processInfo.environment["TELL_SYNTHETIC_TAIL_WAV"]
                .map { try WavReader.read16kMono($0) } ?? Fixtures.tone(1.5, amp: 6_000)
            guard !voice.isEmpty, voice.count <= 3 * 16_000 else { Darwin._exit(74) }
            let silence = Fixtures.silence(30)
            for block in 0..<70 {
                for (idx, sink) in sinks.enumerated() {
                    var pcm = silence
                    if block == 69 && idx == 1 { pcm.replaceSubrange(0..<voice.count, with: voice) }
                    sink.append(pcm, t: Double(block * 30))
                    sink.spool.flushNow()
                }
                if block == 53 {
                    text.segments = [Fixtures.seg("m", mic: true, 0, 1620, "Text")]
                    text.notes = [MeetingNote(id: "n", text: "Notiz", typedAtOffset: 1619)]
                    guard archive.save(text) else { Darwin._exit(72) }
                }
            }
            // No finalize, simulateCrash, close or cleanup in the writer.
            withExtendedLifetime(sinks) { Darwin._exit(73) }
        }
        let audioRoot = root.appendingPathComponent("audio")
        let m = try #require(Self.processArchive(root).meeting("abrupt001"))
        #expect(m.endedAt == nil && m.segments.isEmpty)
        for track in Recovery.tracks {
            let folder = Recovery.directory(m, audioRoot: audioRoot).appendingPathComponent(track)
            let healed = RecordingStore.recoverOrphans(in: folder)
            try #require(healed.count == 1)
            #expect(try TrackAudio(files: healed).end == 2100)
            #expect(RecordingStore.recoverOrphans(in: folder).isEmpty)
        }
        let recovered = Self.processArchive(root).recover()
        #expect(recovered.count == 2)
        let reopened = try #require(Self.processArchive(root).meeting(m.id))
        #expect(reopened.endedAt?.timeIntervalSince(m.startedAt) == 2100)
        #expect(reopened.markers.map(\.t) == [0])
        let result = try await Recovery.retranscribe(reopened, audioRoot: audioRoot, onDevice: true) { _ in "Ende" }
        try #require(result.added.count == 1)
        #expect(result.added[0].role == .them && result.added[0].t0 >= 2070)
        try #require(Self.processArchive(root).save(Recovery.apply(result, to: reopened)))
        for _ in 0..<2 {
            let archive = Self.processArchive(root)
            #expect(archive.recover().isEmpty)
            let saved = try #require(archive.meeting(m.id))
            #expect(saved.segments.count == 1 && saved.markers.count == 1)
            #expect(!Recovery.canRecover(saved, audio: Recovery.summary(saved, audioRoot: audioRoot)))
            let text = try #require(archive.meeting("abrupt002"))
            #expect(text.segments.map(\.text) == ["Text"] && text.notes.map(\.text) == ["Notiz"])
            #expect(text.endedAt?.timeIntervalSince(text.startedAt) == 1620)
            #expect(!FileManager.default.fileExists(atPath: Recovery.directory(text, audioRoot: audioRoot).path))
        }
    }
}
#endif
