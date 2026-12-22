#if compiler(>=6.2)
import Foundation
import CryptoKit
import os
import TellCore
import TellMeetings
import TellMCP
import Testing
@testable import SuperWispr

private final class RefreshKeys: JournalKeyStore {
    let storage = InMemoryJournalKey()
    let reads = OSAllocatedUnfairLock(initialState: [Bool]())
    func key() -> SymmetricKey? {
        reads.withLock { $0.append(Thread.isMainThread) }
        return storage.key()
    }
}

struct MeetingDurabilityTests {
    // Eigener Prozess je Fall, damit SUPERWISPR_HOME und Webhooks nur im Test umgestellt werden.
    private enum Scenario {
        case deleteDuringStop, deleteAfterRetry, hungRecognizer, interruptedStop, finalWriteFailed, frozenTap, disk, sync, syncOnExit, noFrames, textOnly, startFailure, unavailableJournal, blockedJournal, ok
    }

    @Test func deleteDuringStop() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.deleteDuringStop) }
    }

    @Test func deleteAfterRetry() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.deleteAfterRetry) }
    }

    @Test func hungRecognizer() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.hungRecognizer) }
    }

    @Test func interruptedStop() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.interruptedStop) }
    }

    @Test func finalWriteFailed() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.finalWriteFailed) }
    }

    @Test func frozenTap() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.frozenTap) }
    }

    @MainActor @Test func calendarAndTabSwitchNeverStartCapture() throws {
        let suite = "tell.meeting.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let controller = MeetingsController(defaults: try #require(UserDefaults(suiteName: suite)))
        let base = Date(timeIntervalSince1970: 1234)
        controller.now = { base }
        controller.makeCapture = { _, _ in
            Issue.record("Erkennung darf keine Aufnahme öffnen")
            throw POSIXError(.EIO)
        }
        let chrome = "com.google.Chrome"
        func tab(_ title: String) {
            controller.observe(processes: [(chrome, true)], selfBundleID: nil, window: .init(bundleID: chrome, title: title))
        }
        tab("Mikrofontest")
        #expect(controller.suggestion == nil)
        controller.observe(events: [.init(id: "one", title: "Planung", start: base)])
        tab("YouTube")
        #expect(controller.suggestion?.headline == "Termin: Planung")
        tab("Meet - abc-defg-hij")
        #expect(controller.suggestion?.headline == "Planung in Google Meet")
        controller.dismissSuggestion()
        tab("Meet - abc-defg-hij")
        #expect(controller.suggestion == nil)
        tab("Zoom Meeting")
        #expect(controller.suggestion?.headline == "Call in Zoom")
        tab("Loom")
        #expect(controller.suggestion == nil && !controller.isRecording && controller.meeting == nil)
    }

    @MainActor @Test func preparedNotesSurviveLeavingTheMeeting() throws {
        let suite = "tell.meeting.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let c = MeetingsController(defaults: try #require(UserDefaults(suiteName: suite)))
        c.newMeetingOrDraft()
        _ = c.editorChanged([.init(id: nil, text: "Preise klären")])
        c.setTitle("Planung")
        c.showList()
        c.newMeetingOrDraft()
        #expect(c.notes.map(\.text) == ["Preise klären"] && c.meeting?.title == "Planung")
        // bewusst geleert: das nächste Meeting beginnt leer
        _ = c.editorChanged([])
        c.setTitle("")
        c.showList()
        c.newMeetingOrDraft()
        #expect(c.notes.isEmpty && c.meeting?.title == "")
    }

    @MainActor @Test func liveWritebackPreservesHumanNotesAndOpensEvidence() async throws {
        let suite = "tell.meeting.\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let c = MeetingsController(defaults: try #require(UserDefaults(suiteName: suite)))
        let keys = RefreshKeys()
        c.archiveStore = MeetingArchive(dir: root.appendingPathComponent("meetings"), keys: keys)
        c.meetingDatabase = MeetingDatabase(directory: root)
        c.agentShares = AgentShareStore(url: c.archiveStore.dir.appendingPathComponent("agent-shares.json"))
        var events: [WebhookEvent] = []
        c.emitMeeting = { _, event in events.append(event) }
        var m = SyntheticMeeting.make(profile: .privat)
        m.title = "Quarterly workshop"
        try #require(c.archiveStore.save(m))
        c.open(m)
        let ref = try #require(m.segments.first?.id)
        _ = try c.archiveStore.editStandard(m.id) { current in
            var next = try #require(current)
            next.agentNotes = [AgentNote(id: "brief", agentId: "Ben", templateId: nil, title: "Plan",
                                         markdown: "Summary", segmentRefs: [ref], updatedAt: Date())]
            return next
        }
        let reads = keys.reads
        reads.withLock { $0 = [] }
        for _ in 0..<10 { c.refreshWriteback() }
        for _ in 0..<100 where c.archive.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reads.withLock { $0 } == [false])
        let link = try #require(c.meeting?.agentNotes.first?.segmentRefs.first)
        c.reveal(link)
        #expect(c.drawer == .transcript && c.focusedSegment == ref)
        _ = try c.archiveStore.editStandard(m.id) { current in
            var next = try #require(current)
            next.title = "Agent"
            next.attendees = [Attendee(name: "Agent")]
            next.tags = ["Agent"]
            return next
        }
        c.setAttendees([Attendee(name: "Sam")])
        c.setTitle("User")
        c.setOrganization(folders: "Team, team", tags: "Q1, Q1")
        let saved = try #require(c.archiveStore.meeting(m.id))
        #expect(saved.title == "User" && saved.attendees.map(\.name) == [m.owner.name, "Sam"])
        #expect(saved.folders == ["Team"] && saved.tags == ["Q1"])
        #expect(saved.notes == m.notes && saved.segments == m.segments && saved.agentNotes.count == 1)
        #expect(events == [.meetingUpdated])
    }

    @Test func disk() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.disk) }
    }
    @Test func sync() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.sync) }
    }
    @Test func syncOnExit() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.syncOnExit) }
    }
    @Test func noFrames() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.noFrames) }
    }
    @Test func textOnly() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.textOnly) }
    }
    @Test func startFailure() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.startFailure) }
    }
    @Test func unavailableJournal() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.unavailableJournal) }
    }
    @Test func blockedJournal() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.blockedJournal) }
    }
    @Test func ok() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.exercise(.ok) }
    }

    @MainActor private static func exercise(_ scenario: Scenario) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-stop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(setenv("SUPERWISPR_HOME", root.path, 1) == 0)
        try #require(TellHome.url.path == root.path)
        WebhookService.shared = .preview(endpoints: [], delivery: [:])
        let suite = "tell.meeting.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let controller = MeetingsController(defaults: try #require(UserDefaults(suiteName: suite)))
        let keys = InMemoryJournalKey()
        if scenario == .unavailableJournal { keys.revoke() }
        controller.archiveStore = MeetingArchive(keys: keys)
        if scenario == .blockedJournal {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let blocked = root.appendingPathComponent("blocked")
            try Data().write(to: blocked)
            controller.archiveStore = MeetingArchive(dir: blocked, keys: keys)
        }
        controller.enricher = ExtractiveEnricher()
        controller.diskFree = { 50_000_000_000 }
        controller.ownerName = "Test"
        controller.transcribe = { _ in "Gesprochen" }
        controller.callAudioExpected = { false }
        controller.newMeeting()
        if scenario == .ok { controller.setProfile(.privat) }
        controller.mode = scenario == .textOnly ? .memoryOnlyTranscript : .consentAudio
        let id = try #require(controller.meeting?.id)
        var willStart = false
        controller.onWillStartCapture = { willStart = true }
        var fake: FakeMeetingCapture?
        controller.makeCapture = { mic, system in
            if scenario == .startFailure { throw POSIXError(.EIO) }
            let capture = FakeMeetingCapture(mic: mic, system: system)
            fake = capture
            return capture
        }
        let clock = MeetingsContracts.Clock(0)
        if scenario == .frozenTap {
            controller.monotonic = { clock.now }
            controller.now = { Date(timeIntervalSince1970: 1234 + clock.now) }
        }
        var events: [WebhookEvent] = []
        controller.emitMeeting = { _, event in events.append(event) }
        let started = controller.start(consentChannel: .chat)
        if scenario == .startFailure || scenario == .unavailableJournal || scenario == .blockedJournal {
            if started { await controller.stop(summarize: false) }
            try #require(!started)
            try #require(!controller.isRecording && controller.problem != nil)
            try #require(willStart == (scenario == .startFailure))
            try #require(fake == nil)
            try #require(!FileManager.default.fileExists(atPath: controller.archiveStore.url(id).path))
            let paths = FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? []
            try #require(!paths.contains { $0.contains(".wav") || $0.hasSuffix(".timeline.json") })
            return
        }
        try #require(started)
        let capture = try #require(fake)
        let initial = try #require(controller.archiveStore.meeting(id))
        try #require(initial.endedAt == nil && initial.consent.mode == controller.mode)
        let pcm = (0..<64_000).map { Int16($0 % 80 < 40 ? 6000 : -6000) }
        if scenario == .interruptedStop || scenario == .hungRecognizer || scenario == .deleteDuringStop || scenario == .deleteAfterRetry {
            let (started, signal) = AsyncStream<Void>.makeStream()
            let (blocked, release) = AsyncStream<Void>.makeStream()
            let (cancelled, observed) = AsyncStream<Bool>.makeStream()
            controller.transcribe = { _ in
                signal.yield(())
                for await _ in blocked {}
                observed.yield(Task.isCancelled)
                return "Zu spät"
            }
            controller.terminationLimit = 0.05
            if scenario == .hungRecognizer { controller.stopRecognitionLimit = 0.1 }
            capture.mic.append(pcm, t: 0)
            let stop = Task { await controller.stop(summarize: false) }
            defer { release.finish() }
            let entered = await ChunkedPolish.withDeadline(ms: 5_000) {
                for await _ in started { return true }
                return false
            }
            try #require(entered == true)
            if scenario == .deleteDuringStop || scenario == .deleteAfterRetry {
                try #require(!controller.delete(initial))
                let archive = controller.archiveStore
                if scenario == .deleteAfterRetry {
                    let blocked = root.appendingPathComponent("full")
                    try Data().write(to: blocked)
                    controller.archiveStore = MeetingArchive(dir: blocked, keys: keys)
                }
                release.finish()
                await stop.value
                if scenario == .deleteAfterRetry {
                    try #require(controller.saveFailed && archive.meeting(id)?.endedAt == nil)
                    controller.archiveStore = archive
                    try #require(controller.retrySave())
                    try #require(controller.problem == nil && !controller.retrySave())
                }
                try #require(controller.archiveStore.meeting(id) == nil && controller.meeting == nil)
                try #require(events == [.meetingCreated, .meetingStarted])
                return
            }
            if scenario == .hungRecognizer {
                let returned: Void? = await ChunkedPolish.withDeadline(ms: 5_000) { await stop.value }
                try #require(returned != nil)
                let didCancel = await ChunkedPolish.withDeadline(ms: 1000) {
                    for await value in cancelled { return value }
                    return false
                }
                try #require(didCancel == true)
            } else {
                try #require(await controller.prepareForTermination())
            }
            try #require(!controller.finishing && controller.isFinished)
            try #require(events == [.meetingCreated, .meetingStarted, .meetingCompleted, .meetingFailed])
            let saved = try #require(controller.archiveStore.meeting(id))
            try #require(saved.markers.contains(where: MeetingAudioRecovery.isOpenGap))
            release.finish()
            await stop.value
            let final = try #require(controller.archiveStore.meeting(id))
            try #require(final.endedAt == saved.endedAt && final.segments.isEmpty)
            try #require(events == [.meetingCreated, .meetingStarted, .meetingCompleted, .meetingFailed])
            return
        }
        if scenario == .finalWriteFailed {
            capture.mic.append(pcm, t: 0)
            let archive = controller.archiveStore
            let blocked = root.appendingPathComponent("full")
            try Data().write(to: blocked)
            controller.archiveStore = MeetingArchive(dir: blocked, keys: keys)
            await controller.stop(summarize: false)
            try #require(controller.saveFailed && archive.meeting(id)?.endedAt == nil)
            try #require(controller.problem == "Meeting nicht gesichert. Bitte erneut sichern.")
            try #require(controller.tab != .enhanced)
            try #require(events == [.meetingCreated, .meetingStarted])
            controller.archiveStore = archive
            try #require(controller.retrySave())
            try #require(controller.problem == nil && controller.tab == .enhanced)
            try #require(controller.archive.first(where: { $0.id == id })?.resultNotice?.phase == .ready)
            try #require(controller.retrySave())
            try #require(events == [.meetingCreated, .meetingStarted, .meetingCompleted, .transcriptReady])
            return
        }
        if scenario == .frozenTap {
            let frame = Array(pcm.prefix(4000))
            for tick in 0..<32 {
                capture.mic.append(frame, t: clock.now)
                if tick < 16 { capture.system.append(frame, t: clock.now) }
                clock.advance(0.25)
                controller.checkTracks()
            }
            try #require(controller.trackNotice?.urgent == true && controller.trackNotice?.role == .them)
            try #require(controller.micHealth == .ok && controller.isRecording)
            try #require(controller.commit())
            let open = try #require(controller.archiveStore.meeting(id))
            try #require(open.markers.filter { $0.kind == .gap }.map(\.t) == [4])
            await controller.stop(summarize: false)
            let saved = try #require(controller.archiveStore.meeting(id))
            try #require(saved.markers.filter { $0.kind == .gap }.map(\.t) == [4])
            try #require(controller.meta.warns && controller.meta.status?.hasPrefix("Systemton fehlt ab 00:04") == true)
            try #require(controller.audioSummary.end == 8)
            try #require(events == [.meetingCreated, .meetingStarted, .meetingCompleted, .meetingFailed])
            return
        }
        if scenario != .noFrames {
            if scenario == .disk || scenario == .sync || scenario == .syncOnExit {
                let level = try #require((capture.system as? MeteredSink)?.inner as? MeetingLevelTap)
                let sink = try #require((level.inner as? TeeSink)?.second as? ConsentAudioSink)
                if scenario == .disk {
                    sink.spool.writeChunk = { file, data in
                        if try file.offset() > 44 { throw POSIXError(.ENOSPC) }
                        try file.write(contentsOf: data)
                    }
                } else {
                    sink.spool.synchronizeFile = { _ in throw POSIXError(.EIO) }
                }
                capture.system.append(pcm, t: 0)
                sink.spool.flushNow()
                capture.system.append(pcm, t: 4)
            } else {
                capture.system.append(pcm, t: 0)
            }
            capture.mic.append(pcm, t: 0)
        }
        _ = controller.editorChanged([.init(id: nil, text: "Notiz")])
        controller.commitInBackground()
        controller.journalWriter.flush()
        let journal = try #require(controller.archiveStore.load().first)
        try #require(journal.notes.map(\.text) == ["Notiz"] && journal.endedAt == nil)
        if scenario == .syncOnExit {
            try #require(controller.saveBeforeExit())
            let recovered = try #require(controller.archiveStore.recover().first)
            try #require(recovered.markers.contains { $0.detail == "Systemton nicht sicher gespeichert" })
            try #require(recovered.notes == journal.notes && capture.stopped == 1)
            return
        }
        await controller.stop(summarize: false)
        try #require(capture.stopped == 1)
        let saved = try #require(controller.archiveStore.meeting(journal.id))
        try #require(saved.endedAt != nil && saved.notes == journal.notes)
        if scenario == .noFrames {
            try #require(saved.segments.isEmpty && !controller.hasAudio())
            try #require(!controller.profileWords.contains("Audio wird behalten"))
            try #require(controller.meta.warns && controller.meta.status?.contains("Keine Audiodaten") == true)
        } else {
            try #require(!saved.segments.isEmpty)
            if scenario == .disk || scenario == .sync {
                let gaps = saved.markers.filter { $0.kind == .gap && $0.detail.contains("Systemton") }
                try #require(gaps.count == 1)
                if scenario == .disk {
                    try #require(gaps[0].t == 4 && gaps[0].detail.contains("00:04"))
                    try #require(controller.audioSummary.end == 4)
                } else {
                    try #require(gaps[0].detail == "Systemton nicht sicher gespeichert")
                    try #require(MeetingsController.recoverAudioOrphans().count == 1)
                    try #require(MeetingAudioRecovery.summary(saved, audioRoot: MeetingsController.audioRoot).end == 8)
                }
                try #require(controller.meta.warns && controller.meta.status == gaps[0].detail)
                try #require(controller.hasAudio())
            } else {
                try #require(!controller.meta.warns)
                try #require(controller.hasAudio() == (scenario == .ok))
            }
        }
        if scenario == .ok {
            let folder = root.appendingPathComponent("exports")
            controller.exportFolder = { folder }
            await controller.refreshSummary()
            controller.export()
            guard case .done(let url) = controller.exportState else {
                Issue.record("Standard export failed")
                throw CocoaError(.fileWriteUnknown)
            }
            let files = try FileManager.default.contentsOfDirectory(atPath: url.path)
            try #require(Set(files).isSuperset(of: ["note.json", "metadata.md", "summary.md", "transcript.json", "transcript.md", "notes.md"]))
            let summary = try #require(controller.summary)
            try #require(try GranolaBundleExporter.export(saved, summary: summary, to: folder) == .unchanged(url))
            try #require(controller.canExportMeeting)
            keys.revoke()
            // Rendering reuses the cached decision. An actual export must recheck the journal.
            try #require(controller.canExportMeeting)
            controller.export()
            guard case .failed = controller.exportState else { throw CocoaError(.fileWriteUnknown) }
            try #require(!controller.canExportMeeting)
            controller.reloadArchive()
            try #require(!controller.canExportMeeting)
        }
        if scenario == .textOnly {
            try #require(!FileManager.default.fileExists(atPath: MeetingsController.audioRoot.path))
        }
    }
private final class RecordingTrackSink: TrackSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _appended: [(samples: [Int16], t: Double)] = []
    private var _routes = 0
    var appended: [(samples: [Int16], t: Double)] { lock.withLock { _appended } }
    var routes: Int { lock.withLock { _routes } }
    func routeChanged() { lock.withLock { _routes += 1 } }
    func append(_ samples: [Int16], t: Double) { lock.withLock { _appended.append((samples, t)) } }
}

@MainActor @Test func dictationGateReplacesExactSamplesWithSilenceAndKeepsTimeline() throws {
    let inner = RecordingTrackSink()
    let gate = MeetingDictationGate(inner)
    let before = (0..<1_600).map { Int16($0 % 100 + 1) }
    gate.append(before, t: 4.0)
    gate.routeChanged()

    gate.begin(1)
    gate.begin(2)
    gate.end(1)   // verspätetes Ende des alten Diktats darf das neue nicht hörbar machen
    #expect(gate.isMuted)
    let during = (0..<2_400).map { Int16($0 % 200 + 1) }
    gate.append(during, t: 4.1)
    gate.append([], t: 4.25)
    gate.end(2)
    #expect(!gate.isMuted)

    let after = [Int16](repeating: 321, count: 800)
    gate.append(after, t: 4.25)

    let calls = inner.appended
    #expect(calls.count == 4)
    #expect(calls[0].samples == before && calls[0].t == 4.0)
    #expect(calls[1].samples.count == during.count && calls[1].samples.allSatisfy { $0 == 0 } && calls[1].t == 4.1)
    #expect(calls[2].samples.isEmpty && calls[2].t == 4.25)
    #expect(calls[3].samples == after && calls[3].t == 4.25)
    #expect(inner.routes == 1)
}

@MainActor @Test func meetingMicIsSilentForExactlyTheDictationLength() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-dictation-gate-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "tell.meeting.gate.\(UUID().uuidString)"
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let controller = MeetingsController(defaults: try #require(UserDefaults(suiteName: suite)))
    controller.archiveStore = MeetingArchive(dir: root.appendingPathComponent("meetings", isDirectory: true), keys: InMemoryJournalKey())
    controller.meetingDatabase = MeetingDatabase(directory: root.appendingPathComponent("data", isDirectory: true))
    controller.exportFolder = { root.appendingPathComponent("export", isDirectory: true) }
    controller.enricher = ExtractiveEnricher()
    controller.diskFree = { 50_000_000_000 }
    controller.ownerName = "Test"
    controller.transcribe = { _ in "Gesprochen" }
    controller.recognitionReady = { true }
    var fake: FakeMeetingCapture?
    controller.makeCapture = { mic, system in
        let capture = FakeMeetingCapture(mic: mic, system: system)
        fake = capture
        return capture
    }
    controller.newMeeting()
    controller.mode = .memoryOnlyTranscript
    controller.setProfile(.privat)
    try #require(controller.start())
    let capture = try #require(fake)
    let buffer = try #require(MeetingsContracts.unwrap(capture.mic) as? MemoryOnlyAudioBuffer)

    controller.beginDictationExclusion(token: 7)
    let during = (0..<16_000).map { Int16(1_000 + $0 % 1_000) }
    capture.mic.append(during, t: 0)
    controller.endDictationExclusion(token: 7)
    let after = (0..<8_000).map { Int16(2_000 + $0 % 1_000) }
    capture.mic.append(after, t: 1)

    let block = try #require(buffer.takeBlock(force: true))
    #expect(block.samples.count == during.count + after.count)
    #expect(block.samples.prefix(during.count).allSatisfy { $0 == 0 })
    #expect(Array(block.samples.suffix(after.count)) == after)
    #expect(block.t == 0)
    await controller.stop(summarize: false)
}

}
#endif
