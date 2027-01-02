#if compiler(>=6.3)
import AVFoundation
import CoreVideo
import CryptoKit
import Darwin
import Foundation
import TellCore
import TellMeetings
import Testing
@testable import SuperWispr

/// Pausieren und Fortsetzen am echten `MeetingsController`. Ersetzt sind nur Mikrofon, Systemton, Erkenner und Uhr.
/// Eigener Prozess je Fall, damit `SUPERWISPR_HOME` und Webhooks nur im Test umgestellt werden.
struct MeetingPauseTests {
    @Test("Aufnehmen, pausieren, notieren, fortsetzen, stoppen: ein Transkript, eine Zusammenfassung")
    func pauseAndResume() async throws {
        _ = try await #require(processExitsWith: .success) {
            for (profile, mode) in Desk.combinations { try await Self.pauseAndResume(profile, mode) }
        }
    }

    @Test("Stoppen direkt aus der Pause")
    func stopFromPause() async throws {
        _ = try await #require(processExitsWith: .success) {
            for (profile, mode) in Desk.combinations { try await Self.stopFromPause(profile, mode) }
        }
    }

    @Test("Absturz in der Pause: Der nächste Start hat jeden Satz und jede Notiz")
    func killedWhilePaused() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tell-pause-kill-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await #require(processExitsWith: .signal(SIGKILL)) { [root = root as URL] in
            try await Self.pauseUntilKilled(root)
        }
        _ = try await #require(processExitsWith: .success) { [root = root as URL] in
            try await Self.reopen(root)
        }
    }

    @Test("Hängender Erkenner: Stoppen übernimmt die laufende Pause")
    func stopWhilePausing() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.stopWhilePausing() }
    }

    @Test("⌘Q in der Pause schließt das Meeting ab")
    func quitWhilePaused() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.quitWhilePaused() }
    }

    @Test("Fortsetzen scheitert: Es bleibt pausiert, der nächste Versuch geht")
    func resumeFails() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.resumeFails() }
    }

    @Test("Strengeres Profil in der Pause: Das Audio zieht um, der Agent kommt nicht mehr heran")
    func stricterProfileWhilePaused() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.stricterProfileWhilePaused() }
    }

    @Test("Gerätewechsel nach der Pause steht auf der Meeting-Uhr")
    func routeChangeAfterResume() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.routeChangeAfterResume() }
    }

    @Test("Ton, der beim Abschalten der Geräte noch eintrifft, kommt nirgends an", arguments: Ending.allCases)
    func audioDuringShutdown(_ ending: Ending) async throws {
        _ = try await #require(processExitsWith: .success) { [ending] in
            for mode in [RecordingMode.consentAudio, .memoryOnlyTranscript] { try await Self.audioDuringShutdown(ending, mode) }
        }
    }

    @Test("Absichtlich beendeter Ton zählt nie als Geräteausfall")
    func pausedTracksAreNoDropout() async throws {
        _ = try await #require(processExitsWith: .success) {
            for stopWhilePausing in [true, false] { try await Self.pausedTracksAreNoDropout(stopWhilePausing: stopWhilePausing) }
            for stopWhilePausing in [true, false] { try await Self.instantPause(stopWhilePausing: stopWhilePausing) }
        }
    }

    @Test("Ein echter Ausfall vor der Pause bleibt sichtbar")
    func dropoutBeforePause() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.dropoutBeforePause() }
    }

    @Test("Langsamer Erkenner: Der Text vor der Pause wartet auf einen freien Decoder")
    func pauseWaitsForBusyDecoder() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.pauseWaitsForBusyDecoder() }
    }

    @Test("Eine ungesicherte Zeitachse von vor der Pause bleibt nach dem Fortsetzen markiert")
    func timelineFailureSurvivesResume() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.timelineFailureSurvivesResume() }
    }

    @Test("Systemton fehlt erst nach dem Fortsetzen: Das Audio von davor bleibt")
    func systemAudioMissingAfterResume() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.systemAudioMissingAfterResume() }
    }

    @Test("Nach einer Pause mit Video sagt Tell beides: Systemton fehlt, das Video ist zu Ende")
    func videoBeforePauseKeepsSystemWarning() async throws {
        _ = try await #require(processExitsWith: .success) {
            for systemMissing in [false, true] { try await Self.videoBeforePauseKeepsSystemWarning(systemMissing: systemMissing) }
        }
    }

    @Test("Ruhezustand in der Pause sichert die letzte Notiz sofort")
    func sleepWhilePaused() async throws {
        _ = try await #require(processExitsWith: .success) { try await Self.sleepWhilePaused() }
    }

    @Test("Verzögerter Videostart: Nach Pausieren und Stoppen entsteht kein Bild mehr", arguments: [false, true])
    func slowVideoStart(hangs: Bool) async throws {
        _ = try await #require(processExitsWith: .success) { [hangs] in
            for stage in VideoStage.allCases {
                for ending in [Ending.pause, .stop] { try await Self.slowVideoStart(stage, hangs: hangs, ending) }
            }
        }
    }

    @Test("Laufendes Video: Kein Bild aus der Pause und kein später Abbruch des alten Fensters")
    func runningVideoFreezesOnPauseAndIgnoresLateOldInterruption() async throws {
        _ = try await #require(processExitsWith: .success) {
            try await Self.runningVideoFreezesDuringSlowStop(slowAudioStop: false)
            try await Self.runningVideoFreezesDuringSlowStop(slowAudioStop: true)
            try await Self.lateInterruptionFromOldWindowDoesNotKillNewVideo()
            try await Self.interruptionDuringVideoStartEndsCurrentVideo()
        }
    }

    @Test("Transkript: Eine Pause trennt Absätze, auch bei kurzen Antworten und gleichem Sprecher")
    @MainActor func transcriptBreaksAtPause() {
        func segment(_ id: String, _ source: AudioSource, _ t0: Double, _ text: String) -> TranscriptSegment {
            TranscriptSegment(id: id, source: source, attribution: SpeakerAttribution(speakerId: id, label: "", status: .unknown, evidence: ""), t0: t0, t1: t0 + 2, text: text)
        }
        func rows(_ m: Meeting) -> [String] {
            MeetingTranscriptView.items(MeetingTranscriptGroups.make(m.segments, markers: m.markers), markers: m.markers).map {
                switch $0 {
                case .group(let g): g.ids.joined(separator: "+")
                case .marker(let mark, _): mark.detail
                }
            }
        }
        for (source, text) in [(AudioSource.system(process: nil), "Ja, genau."), (.microphone, "Dann schicke ich dir das Angebot.")] {
            var m = Meeting(id: "gruppen", title: "", startedAt: Date(timeIntervalSince1970: 0), profile: .point,
                            consent: ConsentRecord(mode: .memoryOnlyTranscript, noticeText: ""), owner: Attendee(name: "Test"),
                            segments: [segment("a", .microphone, 0, "Wir treffen uns morgen früh."), segment("b", source, 3, text)])
            #expect(rows(m) == ["a+b"], "Ohne Pause bleibt es ein Absatz")
            m.segments.removeLast()
            m.pause(at: 2)
            #expect(m.resume(at: 3) == 3)
            m.segments += [segment("b", source, 3, text), segment("c", source, 5.5, text)]
            #expect(rows(m) == ["a", "Pausiert", "Fortgesetzt", "b+c"])
        }
    }

    enum Ending: String, Codable, CaseIterable { case pause, stop, exit }
    enum VideoStage: CaseIterable { case windowList, windowStart }

    @Test("60 zufällige Abläufe am Controller")
    func seededSequences() async throws {
        _ = try await #require(processExitsWith: .success) {
            for seed in 1...60 { try await Self.sequence(seed: UInt64(seed)) }
        }
    }
}

// MARK: - Prüfstand

@MainActor private final class Desk {
    nonisolated static let combinations: [(MeetingPrivacyProfile, RecordingMode)] = [
        (.privat, .memoryOnlyTranscript), (.privat, .consentAudio), (.point, .memoryOnlyTranscript),
        (.point, .consentAudio), (.kunde, .memoryOnlyTranscript), (.kunde, .consentAudio),
    ]
    nonisolated static var keys: InMemoryJournalKey { InMemoryJournalKey(SymmetricKey(data: Data(repeating: 7, count: 32))) }

    let c: MeetingsController
    let clock = MeetingsContracts.Clock(0)
    let root: URL
    private let suite = "tell.pause.\(UUID().uuidString)"
    private(set) var captures: [FakeMeetingCapture] = []
    private(set) var said: [Int] = []
    private var roundStart = 0.0

    var source: FakeMeetingCapture { captures[captures.count - 1] }
    var saved: Meeting? { c.meeting.flatMap { MeetingArchive(keys: Self.keys).meeting($0.id) } }

    init(root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("tell-pause-\(UUID().uuidString)")) throws {
        self.root = root
        try #require(setenv("SUPERWISPR_HOME", root.path, 1) == 0)
        try #require(TellHome.url.path == root.path)
        WebhookService.shared = .preview(endpoints: [], delivery: [:])
        c = MeetingsController(defaults: try #require(UserDefaults(suiteName: suite)))
        c.archiveStore = MeetingArchive(keys: Self.keys)
        c.monotonic = { [clock] in clock.now }
        c.now = { [clock] in Date(timeIntervalSince1970: 1_800_000_000 + clock.now) }
        c.diskFree = { 50_000_000_000 }
        c.ownerName = "Test"
        c.enricher = ExtractiveEnricher()
        c.recognitionReady = { true }
        c.callAudioExpected = { true }
        c.transcribe = { Self.recognize($0) }
        c.makeCapture = { [unowned self] mic, system in
            let capture = FakeMeetingCapture(mic: mic, system: system)
            captures.append(capture)
            return capture
        }
    }

    func cleanUp() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    func start(_ profile: MeetingPrivacyProfile, _ mode: RecordingMode) throws {
        c.newMeeting()
        c.mode = mode
        c.setProfile(profile)
        try #require(c.start(consentChannel: .chat))
        roundStart = clock.now
    }

    func resume() throws {
        try #require(c.resume())
        roundStart = clock.now
    }

    /// Jedes Sample trägt die Nummer des Satzes, der Erkenner liest sie wieder aus.
    static func pcm(_ id: Int, _ seconds: Double = 2) -> [Int16] { [Int16](repeating: Int16(3_000 + id), count: Int(seconds * 16_000)) }
    nonisolated static func recognize(_ samples: [Int16]) -> String {
        var ids: [Int] = []
        for s in samples where s != 0 && ids.last != Int(s) - 3_000 { ids.append(Int(s) - 3_000) }
        return ids.map { "Ich schicke dir Unterlage \($0)." }.joined(separator: " ")
    }
    static func ids(_ m: Meeting, _ source: AudioSource? = nil) -> [Int] {
        var out: [Int] = []
        for id in m.segments.filter({ source == nil || $0.source == source }).flatMap({ $0.text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) } }) where !out.contains(id) { out.append(id) }
        return out
    }

    /// Ein Satz auf einer Spur, die andere liefert Stille wie ein echtes Gerät.
    func say(mic: Bool = true, seconds: Double = 2) {
        said.append(said.count + 1)
        let speech = Self.pcm(said.count, seconds), silence = MeetingsContracts.zeros(seconds)
        deliver(mic: mic ? speech : silence, system: mic ? silence : speech, seconds: seconds)
    }

    /// Niemand spricht, die Geräte liefern weiter Stille.
    func quiet(_ seconds: Double) {
        let silence = MeetingsContracts.zeros(seconds)
        deliver(mic: silence, system: silence, seconds: seconds)
    }

    private func deliver(mic: [Int16], system: [Int16], seconds: Double) {
        let t = clock.now - roundStart
        clock.advance(seconds)
        source.mic.append(mic, t: t)
        source.system.append(system, t: t)
    }

    func note(_ text: String) {
        _ = c.editorChanged(c.notes.map { .init(id: $0.id, text: $0.text) } + [.init(id: nil, text: text)])
    }

    /// Ton aus einem verspäteten Callback, der Wächter und die Erkennung laufen trotzdem weiter.
    func attemptAudioWhilePaused() async throws {
        let calls = c.transcribeCalls, segments = c.meeting?.segments
        source.mic.append(Self.pcm(900), t: clock.now - roundStart)
        source.system.append(Self.pcm(901), t: clock.now - roundStart)
        await c.drain(force: true)
        c.checkTracks()
        try #require(c.transcribeCalls == calls && c.meeting?.segments == segments, "In der Pause wird erkannt")
        try #require(c.trackNotice == nil && !c.callSilent, "Falscher Alarm in der Pause")
        try #require(!c.liveSignal && c.backlog == 0)
    }

    func waitForJournal(_ condition: (Meeting) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while saved.map(condition) != true {
            try #require(Date() < deadline, "Das Journal kommt nicht nach")
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func requirePrivacy() throws {
        let m = try #require(saved), open = m.profile == .privat
        try #require(c.canShareWithAgent == open && c.canExportMeeting == (open && c.isFinished))
        try #require((c.archiveStore.exportableMeeting(m.id) != nil) == open)
        try #require(MeetingAgentJSON.full(m, summary: nil, includeProtected: true).isEmpty == !open)
    }

    /// Gesprochenes auf der Platte je Spur, in der Reihenfolge der Sätze
    func audio(_ m: Meeting, _ track: String) throws -> [Int16] {
        let files = MeetingAudioRecovery.files(audioDirectory: MeetingAudioRecovery.directory(m, audioRoot: MeetingsController.audioRoot))
        return try (files[track] ?? []).map { try WavReader.read16kMono($0.path).filter { $0 != 0 } }.sorted { ($0.first ?? 0) < ($1.first ?? 0) }.flatMap { $0 }
    }
}

/// Hält an, bis der Test öffnet. Ein Abbruch ändert daran nichts, wie bei ScreenCaptureKit und einem hängenden Modell.
@MainActor private final class Gate {
    private(set) var reached = false
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        reached = true
        if !isOpen { await withCheckedContinuation { waiting.append($0) } }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// Ein Fenster liefert sofort Bilder, sein Start kehrt erst mit dem Tor zurück. Geschrieben wird mit dem echten Encoder.
@MainActor private final class FakeWindow: MeetingVideoFrameSource {
    private let gate: Gate?
    private let stopDelayMs: UInt64
    private let pushWhiteOnStop: Bool
    private var session: MeetingVideoSession?
    private var onStopCallback: (@Sendable (String) -> Void)?
    private(set) var stopped = 0
    var frames: Int { session?.framesWritten ?? 0 }

    init(gate: Gate? = nil, stopDelayMs: UInt64 = 0, pushWhiteOnStop: Bool = false) {
        self.gate = gate
        self.stopDelayMs = stopDelayMs
        self.pushWhiteOnStop = pushWhiteOnStop
    }

    static func solidFrame(brightness: UInt8) throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
        let pb = try #require(image)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        if let base = CVPixelBufferGetBaseAddress(pb) {
            memset(base, Int32(brightness), CVPixelBufferGetBytesPerRow(pb) * CVPixelBufferGetHeight(pb))
        }
        return pb
    }

    func start(session: MeetingVideoSession, onStop: @escaping @Sendable (String) -> Void) async throws {
        self.session = session
        self.onStopCallback = onStop
        session.screen(try Self.solidFrame(brightness: 0))
        session.start()
        await gate?.pass()
    }

    func pushWhiteFrame() {
        if let session, let white = try? Self.solidFrame(brightness: 255) {
            session.screen(white)
        }
    }

    func triggerLateInterruption(_ reason: String) {
        onStopCallback?(reason)
    }

    func stop() async {
        stopped += 1
        if pushWhiteOnStop, let session, let white = try? Self.solidFrame(brightness: 255) {
            session.screen(white)
        }
        if stopDelayMs > 0 {
            try? await Task.sleep(for: .milliseconds(stopDelayMs))
        }
    }
}

@MainActor private func wait(_ what: String, until condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(10)
    while !condition() {
        try #require(Date() < deadline, "Bleibt aus: \(what)")
        try await Task.sleep(for: .milliseconds(5))
    }
}

// MARK: - Abläufe

extension MeetingPauseTests {
    @MainActor private static func audioDuringShutdown(_ ending: Ending, _ mode: RecordingMode) async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c
        try desk.start(.point, mode)
        desk.say()
        desk.say(mic: false)
        let mic = desk.source.mic, system = desk.source.system
        desk.source.onStop = {
            mic.append(Desk.pcm(900, 0.1), t: 4)
            system.append(Desk.pcm(901, 0.1), t: 4)
        }
        switch ending {
        case .pause: await c.pause()
        case .stop: await c.stop(summarize: false)
        case .exit:
            try #require(c.saveBeforeExit())
            await c.drain(force: true)
            try #require(c.commit())
        }
        try #require(desk.source.stopped == 1)
        let saved = try #require(desk.saved)
        try #require(Desk.ids(saved) == [1, 2], "Ton vom Abschalten steht im Transkript: \(Desk.ids(saved))")
        try #require(try desk.audio(saved, "mic") == (mode.keepsAudio ? Desk.pcm(1) : []), "Ton vom Abschalten steht in der Mikrofon-Datei")
        try #require(try desk.audio(saved, "system") == (mode.keepsAudio ? Desk.pcm(2) : []), "Ton vom Abschalten steht in der Systemton-Datei")
        if ending == .pause { try #require(saved.pauses.intervals.map(\.start) == [4]) }
    }

    /// Das Gerät braucht 3 s zum Abschalten, die Erkennung 5 s: beides länger als die Ausfallgrenze von 2 s.
    @MainActor private static func pausedTracksAreNoDropout(stopWhilePausing: Bool) async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c, recognizer = Gate()
        try desk.start(.point, .consentAudio)
        desk.say()
        c.transcribe = { await recognizer.pass(); return Desk.recognize($0) }
        desk.source.onStop = { [clock = desk.clock] in clock.advance(3) }
        let pause = Task { await c.pause() }
        try await wait("Erkennung vor der Pause") { recognizer.reached }
        desk.clock.advance(5)
        if stopWhilePausing {
            let stop = Task { await c.stop(summarize: false) }
            try await wait("Stoppen während der Pause") { c.finishing }
            recognizer.open()
            await stop.value
            await pause.value
        } else {
            recognizer.open()
            await pause.value
            desk.clock.advance(60)
            await c.stop(summarize: false)
        }
        try requireComplete(desk, said: [1], recorded: 2)
        try #require(try desk.audio(try #require(desk.saved), "mic") == Desk.pcm(1))
    }

    /// Sofort wieder pausiert, noch bevor das erste Sample da ist. Das Video hält die Pause danach 5 s auf.
    @MainActor private static func instantPause(stopWhilePausing: Bool) async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c, list = Gate()
        c.listVideoWindows = { await list.pass(); return [] }
        try desk.start(.privat, .consentVideo)
        try await wait("Fenstersuche") { list.reached }
        desk.clock.advance(0.5)
        let pause = Task { await c.pause() }
        try await wait("Pause") { c.pausing }
        desk.clock.advance(5)
        let stop = stopWhilePausing ? Task { await c.stop(summarize: false) } : nil
        if stop != nil { try await wait("Stoppen während der Pause") { c.finishing } }
        list.open()
        await pause.value
        await stop?.value
        await c.stop(summarize: false)
        try requireComplete(desk, said: [], recorded: 0.5)
    }

    @MainActor private static func requireComplete(_ desk: Desk, said: [Int], recorded: Double) throws {
        let saved = try #require(desk.saved)
        let gaps = saved.markers.filter { $0.kind == .gap }.map(\.detail)
        try #require(gaps.isEmpty, "Falscher Ausfall: \(gaps)")
        try #require(saved.resultNotice?.phase != .partialRecovery && !desk.c.meta.warns)
        try #require(desk.c.isFinished && Desk.ids(saved) == said && saved.recordedDuration == recorded)
    }

    @MainActor private static func dropoutBeforePause() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        try desk.start(.point, .consentAudio)
        desk.say()
        desk.clock.advance(5)
        await desk.c.pause()
        desk.clock.advance(60)
        await desk.c.stop(summarize: false)
        let saved = try #require(desk.saved), gaps = saved.markers.filter { $0.kind == .gap }.map(\.detail).sorted()
        try #require(gaps == ["Mikrofon fehlt von 00:02 bis 00:07 (keine Audiodaten)", "Systemton fehlt von 00:02 bis 00:07 (keine Audiodaten)"])
        try #require(desk.c.meta.warns)
    }

    /// Beide Versuche für den ersten Satz laufen ab und belegen danach noch beide Decoder.
    @MainActor private static func pauseWaitsForBusyDecoder() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c
        c.chunkLimitMS = 150
        c.transcribe = { samples in
            let text = Desk.recognize(samples)
            if text.contains("1") { await Task.detached { try? await Task.sleep(for: .milliseconds(700)) }.value }
            return text
        }
        try desk.start(.point, .memoryOnlyTranscript)
        desk.say()
        desk.say(mic: false)
        await c.pause()
        let saved = try #require(desk.saved)
        try #require(c.isPaused && !c.pausing && Desk.ids(saved) == [2], "Der zweite Satz fehlt: \(saved.markers.map(\.detail))")
        try #require(saved.markers.filter(MeetingAudioRecovery.isOpenGap).count == 1)
        await c.stop(summarize: false)
    }

    @MainActor private static func timelineFailureSurvivesResume() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c, failure = MeetingAudioRecovery.timelineFailure(.microphone)
        try desk.start(.point, .consentAudio)
        let mic = MeetingsController.audioDirectory(profile: .point, meetingID: try #require(c.meeting?.id)).appendingPathComponent("mic")
        let wav = try #require(try FileManager.default.contentsOfDirectory(at: mic, includingPropertiesForKeys: nil).first)
        // Ein Ordner an ihrer Stelle lässt nur die Zeitachse scheitern.
        try FileManager.default.createDirectory(at: AudioTimeline.url(for: wav), withIntermediateDirectories: true)
        desk.say()
        await c.pause()
        try #require(desk.saved?.markers.contains(failure) == true)
        desk.clock.advance(30)
        try desk.resume()
        desk.say()
        c.checkTracks()
        try #require(c.meeting?.markers.filter { $0 == failure }.count == 1, "Die neue Aufnahme löscht die Marke der alten")
        await c.stop(summarize: false)
        let saved = try #require(desk.saved)
        try #require(saved.markers.filter { $0 == failure }.count == 1 && Desk.ids(saved) == [1, 2] && c.meta.warns)
        try #require(MeetingAudioRecovery.locate(saved, track: "mic", at: 33, audioRoot: MeetingsController.audioRoot) == nil)
    }

    @MainActor private static func systemAudioMissingAfterResume() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c, open = c.makeCapture
        try desk.start(.point, .consentAudio)
        desk.say()
        desk.say(mic: false)
        await c.pause()
        c.makeCapture = { mic, system in
            let capture = try open(mic, system)
            (capture as? FakeMeetingCapture)?.systemUnavailableReason = "Keine Freigabe"
            return capture
        }
        try desk.resume()
        try #require(c.problem != nil)
        desk.say()
        desk.say()
        c.checkTracks()
        try #require(!c.systemLevelWarning && desk.source.restarted.isEmpty)
        await c.stop(summarize: false)
        let saved = try #require(desk.saved)
        try #require(Desk.ids(saved) == [1, 2, 3, 4] && saved.markers.allSatisfy { $0.kind != .gap })
        try #require(try desk.audio(saved, "mic") == Desk.pcm(1) + Desk.pcm(3) + Desk.pcm(4))
        try #require(try desk.audio(saved, "system") == Desk.pcm(2))
    }

    @MainActor private static func videoBeforePauseKeepsSystemWarning(systemMissing: Bool) async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c, open = c.makeCapture, window = FakeWindow()
        c.listVideoWindows = {
            [CallWindowCandidate(windowID: 1, bundleID: "us.zoom.xos", appName: "Zoom", title: "Zoom Meeting", width: 640, height: 360)]
        }
        c.makeVideoRecorder = { try MeetingVideoRecorder(directory: $0, window: $1, tapMic: $2, tapSystem: $3, source: window) }
        try desk.start(.privat, .consentVideo)
        desk.say()
        try await wait("Video schreibt erste Bilder") { c.videoState.isRecording && window.frames >= 4 }
        await c.pause()
        try #require(c.meeting?.hasVideo == true && c.problem == nil)

        c.makeCapture = { mic, system in
            let capture = try open(mic, system)
            if systemMissing { (capture as? FakeMeetingCapture)?.systemUnavailableReason = "Keine Freigabe" }
            return capture
        }
        try desk.resume()
        desk.say()
        c.checkTracks()
        let notice = try #require(c.problem)
        try #require(notice.contains(MeetingsController.describeSystemUnavailable("Keine Freigabe")) == systemMissing, "Meldung: \(notice)")
        try #require(notice.contains("Das Video endet mit der Pause."), "Meldung: \(notice)")
        try #require(c.trackNotice == nil && c.videoState == .off)
        await c.stop(summarize: false)
        let saved = try #require(desk.saved)
        try #require(saved.hasVideo && Desk.ids(saved) == [1, 2])
    }

    @MainActor private static func sleepWhilePaused() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        try desk.start(.kunde, .consentAudio)
        desk.say()
        await desk.c.pause()
        desk.note("Kurz vor dem Zuklappen")
        desk.c.checkpointBeforeSleep()
        let saved = try #require(desk.saved)
        try #require(saved.notes.map(\.text) == ["Kurz vor dem Zuklappen"] && desk.c.isPaused)
        try #require(saved.markers.allSatisfy { $0.kind != .gap })
        await desk.c.stop(summarize: false)
    }

    /// `hangs`: Der Start kehrt erst zurück, wenn schon das nächste Video läuft oder das Meeting beendet ist.
    @MainActor private static func slowVideoStart(_ stage: VideoStage, hangs: Bool, _ ending: Ending) async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c, gate = Gate(), slow = FakeWindow(gate: gate), next = FakeWindow()
        var windows = stage == .windowStart ? [slow, next] : [next]
        c.listVideoWindows = {
            if stage == .windowList { await gate.pass() }
            return [CallWindowCandidate(windowID: 1, bundleID: "us.zoom.xos", appName: "Zoom", title: "Zoom Meeting", width: 640, height: 360)]
        }
        c.makeVideoRecorder = { try MeetingVideoRecorder(directory: $0, window: $1, tapMic: $2, tapSystem: $3, source: windows.removeFirst()) }
        try desk.start(.privat, .consentVideo)
        desk.say()
        try await wait("verzögerter Videostart") { gate.reached && (stage == .windowList || slow.frames > 0) }

        let end = Task { if ending == .pause { await c.pause() } else { await c.stop(summarize: false) } }
        try await wait("Ende der Aufnahme") { !c.isRecording }
        if !hangs {
            try await Task.sleep(for: .milliseconds(200))
            gate.open()
        }
        await end.value
        try #require(ending == .pause ? c.isPaused && !c.pausing : c.isFinished && !c.finishing)
        try #require(c.videoState == .off && Desk.ids(try #require(desk.saved)) == [1])
        let frames = slow.frames
        if !hangs && stage == .windowStart { try #require(slow.stopped == 1, "Das Fenster wird weiter aufgenommen") }
        try await Task.sleep(for: .milliseconds(300))
        try #require(slow.frames == frames && next.frames == 0, "Nach dem Ende entstehen \(slow.frames - frames + next.frames) Bilder")

        if ending == .pause {
            try desk.resume()
            if stage == .windowStart || !hangs {
                try await wait("Video nach dem Fortsetzen") { c.videoState.isRecording && next.frames > 0 }
            }
        }
        gate.open()
        if stage == .windowStart { try await wait("Abbruch des alten Starts") { slow.stopped == 1 } }
        if ending == .pause {
            try await wait("Video nach dem Fortsetzen") { c.videoState.isRecording && next.frames > 0 }
            desk.say()
            try await Task.sleep(for: .milliseconds(600))
            await c.stop(summarize: false)
        }
        let saved = try #require(desk.saved), folder = MeetingsController.audioDirectory(profile: .privat, meetingID: saved.id)
        let videos = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("video") }
        try #require(saved.hasVideo == (ending == .pause) && videos == (ending == .pause ? [MeetingVideo.fileName] : []), "Dateien: \(videos)")
        if ending == .pause {
            let loudness = await MeetingVideoE2EProbe.audioRMS(folder.appendingPathComponent(MeetingVideo.fileName))
            try #require(loudness > 0.001, "Das Video nach dem Fortsetzen ist stumm")
        }
        try #require(saved.markers.allSatisfy { $0.kind != .gap })
    }

    /// Laufendes Video mit verzögertem `source.stop()` ODER verzögertem `cap.stop()` (550 ms) und weißem Bild beim Abschalten:
    /// Ab dem Pausieren darf kein weiteres Bild entstehen und kein weißes Bild in `video.mp4` landen.
    @MainActor private static func runningVideoFreezesDuringSlowStop(slowAudioStop: Bool) async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c
        let window = FakeWindow(stopDelayMs: slowAudioStop ? 0 : 550, pushWhiteOnStop: !slowAudioStop)
        c.listVideoWindows = {
            [CallWindowCandidate(windowID: 1, bundleID: "us.zoom.xos", appName: "Zoom", title: "Zoom Meeting", width: 640, height: 360)]
        }
        c.makeVideoRecorder = { try MeetingVideoRecorder(directory: $0, window: $1, tapMic: $2, tapSystem: $3, source: window) }
        try desk.start(.privat, .consentVideo)
        desk.say()
        try await wait("Video schreibt erste Bilder") { c.videoState.isRecording && window.frames >= 4 }
        if slowAudioStop {
            desk.source.onStop = {
                window.pushWhiteFrame()
                Thread.sleep(forTimeInterval: 0.55)
            }
        }

        let pause = Task { await c.pause() }
        try await wait("Pause sperrt Aufnahme") { c.pausing }
        let frozenFrames = window.frames
        await pause.value
        try #require(c.isPaused && !c.pausing && window.stopped == 1)
        try #require(window.frames == frozenFrames, "Beim Abschalten entstanden \(window.frames - frozenFrames) zusätzliche Bilder (slowAudioStop=\(slowAudioStop))")

        let saved = try #require(desk.saved)
        let videoURL = MeetingsController.audioDirectory(profile: .privat, meetingID: saved.id).appendingPathComponent(MeetingVideo.fileName)
        let asset = AVURLAsset(url: videoURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let duration = try await asset.load(.duration)
        let endTime = CMTime(seconds: max(0, duration.seconds - 0.02), preferredTimescale: 600)
        let cg = try await generator.image(at: endTime).image
        let data = try #require(cg.dataProvider?.data as Data?)
        let mid = data.count / 2
        let slice = data[mid..<min(data.count, mid + 64)]
        let sample = slice.map(Int.init).reduce(0, +) / max(1, slice.count)
        try #require(sample < 200, "Weißes Testbild aus der Pause landete in video.mp4 (Helligkeit \(sample), slowAudioStop=\(slowAudioStop))")
        await c.stop(summarize: false)
    }

    /// Bricht das aktuelle Fenster schon während `rec.start()` ab, darf der Abbruch nicht verloren gehen.
    @MainActor private static func interruptionDuringVideoStartEndsCurrentVideo() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c, gate = Gate(), window = FakeWindow(gate: gate)
        c.listVideoWindows = {
            [CallWindowCandidate(windowID: 1, bundleID: "us.zoom.xos", appName: "Zoom", title: "Zoom Meeting", width: 640, height: 360)]
        }
        c.makeVideoRecorder = { try MeetingVideoRecorder(directory: $0, window: $1, tapMic: $2, tapSystem: $3, source: window) }
        try desk.start(.privat, .consentVideo)
        desk.say()
        try await wait("Start liefert erste Bilder") { gate.reached && window.frames >= 4 }

        window.triggerLateInterruption("Fenster geschlossen")
        try await Task.sleep(for: .milliseconds(80))
        let frozenFrames = window.frames
        try await Task.sleep(for: .milliseconds(250))
        try #require(window.frames == frozenFrames, "Nach Fenster-Abbruch im Start entstanden \(window.frames - frozenFrames) weitere Bilder")

        gate.open()
        try await wait("Video nach Abbruch im Start beendet") { c.videoState == .off && window.stopped == 1 }
        try #require(c.problem?.contains("Fenster geschlossen") == true)
        await c.stop(summarize: false)
    }

    /// Nach dem 2-s-Timeout kann das alte Fenster verspätet `onStop` feuern. Das neue Video nach „Fortsetzen“ darf dadurch nicht enden.
    @MainActor private static func lateInterruptionFromOldWindowDoesNotKillNewVideo() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c, gate = Gate(), oldWindow = FakeWindow(gate: gate), newWindow = FakeWindow()
        var windows = [oldWindow, newWindow]
        c.listVideoWindows = {
            [CallWindowCandidate(windowID: 1, bundleID: "us.zoom.xos", appName: "Zoom", title: "Zoom Meeting", width: 640, height: 360)]
        }
        c.makeVideoRecorder = { try MeetingVideoRecorder(directory: $0, window: $1, tapMic: $2, tapSystem: $3, source: windows.removeFirst()) }
        try desk.start(.privat, .consentVideo)
        desk.say()
        try await wait("alter Videostart hängt") { gate.reached }

        await c.pause()
        try #require(c.isPaused && c.videoState == .off)

        try desk.resume()
        try await wait("neues Video läuft") { c.videoState.isRecording && newWindow.frames >= 4 }

        oldWindow.triggerLateInterruption("Altes Fenster geschlossen")
        try await Task.sleep(for: .milliseconds(200))
        try #require(c.videoState.isRecording, "Verspäteter Callback des alten Fensters hat das neue Video beendet")
        let framesBefore = newWindow.frames
        try await Task.sleep(for: .milliseconds(250))
        try #require(newWindow.frames > framesBefore, "Neues Video zeichnet nach altem Callback nicht weiter auf")

        gate.open()
        await c.stop(summarize: false)
        let saved = try #require(desk.saved)
        try #require(saved.hasVideo && c.problem == nil)
    }

    @MainActor private static func pauseAndResume(_ profile: MeetingPrivacyProfile, _ mode: RecordingMode) async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c
        try desk.start(profile, mode)
        let first = desk.source, id = try #require(c.meeting?.id), begin = c.meeting?.startedAt
        desk.say()
        desk.say(mic: false)
        desk.note("Vor der Pause")

        await c.pause()
        try #require(c.isPaused && c.isActive && !c.isRecording && !c.pausing && first.stopped == 1)
        var saved = try #require(desk.saved)
        try #require(Desk.ids(saved) == [1, 2] && saved.pauses.isOpen && saved.endedAt == nil, "Der Text vor der Pause ist nicht gesichert")
        await c.pause()
        try #require(c.meeting?.pauses.intervals.count == 1 && first.stopped == 1, "Doppelklick auf Pausieren")

        desk.clock.advance(600)
        try await desk.attemptAudioWhilePaused()
        try #require(c.recorded == 4 && c.elapsed == 604, "Die Uhr im Kopf steht in der Pause")
        desk.note("In der Pause")
        try await desk.waitForJournal { $0.notes.map(\.text) == ["Vor der Pause", "In der Pause"] }
        try desk.requirePrivacy()
        try #require(c.hasTerminationWork && c.markMoment() == nil)
        try #require(!c.start(consentChannel: .chat) && c.problem == MeetingsController.pausedNotice)
        c.newMeeting()
        c.showList()
        c.startFromSuggestion()
        try #require(c.isPaused && c.meeting?.id == id && desk.captures.count == 1, "Ein zweites Meeting startet in der Pause")

        try desk.resume()
        try #require(!c.resume(), "Doppelklick auf Fortsetzen")
        try #require(c.isRecording && c.meeting?.id == id && c.meeting?.startedAt == begin)
        try #require(desk.captures.count == 2 && desk.source.started == 1)
        first.mic.append(Desk.pcm(902), t: 700)
        desk.say(seconds: 1.5)
        c.checkTracks()
        try #require(!c.liveSignal, "Das Signet wartet auf beide Spuren")
        desk.say(mic: false, seconds: 1.5)
        c.checkTracks()
        try #require(c.liveSignal && c.trackNotice == nil && c.markMoment() != nil)
        desk.quiet(1)
        desk.note("Nach der Pause")
        await c.stop()

        try #require(c.isFinished && !c.finishing && desk.source.stopped == 1 && first.stopped == 1)
        saved = try #require(desk.saved)
        try #require(saved.id == id && saved.endedAt != nil && c.archiveStore.load().count == 1)
        try #require(Desk.ids(saved) == [1, 2, 3, 4], "Ein durchgehendes Transkript")
        try #require(saved.segments.map(\.t0) == saved.segments.map(\.t0).sorted())
        try #require(saved.segments.filter { $0.t1 <= 4.01 }.count == 2 && saved.segments.filter { $0.t0 >= 604 }.count == 2)
        try #require(saved.markers.filter { $0.kind == .gap }.isEmpty && saved.resultNotice?.phase == .ready)
        try #require(saved.recordedDuration == 8 && c.meta.duration == MeetingFormat.duration(8))
        let summary = try #require(c.summary)
        try #require(summary.bullets.map(\.original) == ["Vor der Pause", "In der Pause", "Nach der Pause"])
        try #require(Set(summary.todos.flatMap(\.evidence).map(\.segmentId)).count == 4, "Zusagen vor und nach der Pause")
        try desk.requirePrivacy()
        let kept = mode.keepsAudio
        try #require(try desk.audio(saved, "mic") == (kept ? Desk.pcm(1) + Desk.pcm(3, 1.5) : []))
        try #require(try desk.audio(saved, "system") == (kept ? Desk.pcm(2) + Desk.pcm(4, 1.5) : []))
    }

    @MainActor private static func stopFromPause(_ profile: MeetingPrivacyProfile, _ mode: RecordingMode) async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c
        try desk.start(profile, mode)
        desk.say()
        await c.pause()
        desk.clock.advance(60)
        desk.note("In der Pause")
        await c.stop()
        let saved = try #require(desk.saved)
        try #require(c.isFinished && Desk.ids(saved) == [1] && saved.notes.map(\.text) == ["In der Pause"])
        try #require(saved.endedAt == saved.startedAt.addingTimeInterval(62) && saved.recordedDuration == 2)
        try #require(saved.resultNotice?.phase == .ready && c.summary?.bullets.count == 1)
        try #require(c.archiveStore.load().count == 1 && desk.source.stopped == 1)
        try #require(!c.resume() && c.archiveStore.recover().isEmpty)
        try desk.requirePrivacy()
    }

    @MainActor private static func pauseUntilKilled(_ root: URL) async throws {
        let desk = try Desk(root: root)
        try desk.start(.point, .consentAudio)
        desk.say()
        await desk.c.pause()
        desk.clock.advance(30)
        try desk.resume()
        desk.say()
        await desk.c.pause()
        desk.clock.advance(30)
        desk.note("Kurz vor dem Absturz")
        try await desk.waitForJournal { $0.notes.count == 1 }
        kill(getpid(), SIGKILL)
    }

    @MainActor private static func reopen(_ root: URL) async throws {
        let desk = try Desk(root: root)
        _ = MeetingsController.recoverAudioOrphans()
        let recovered = try #require(desk.c.recoverAfterLaunch().first)
        try #require(desk.c.archive.count == 1 && Desk.ids(recovered) == [1, 2] && recovered.notes.count == 1)
        try #require(recovered.profile == .point && recovered.pauses.intervals.count == 2)
        try #require(abs(recovered.recordedDuration - 4) <= 1, "Die Pausen zählen nicht zur Dauer")
        try #require(try desk.audio(recovered, "mic") == Desk.pcm(1) + Desk.pcm(2))
        desk.c.open(recovered)
        try #require(desk.c.isFinished && !desk.c.resume(), "Nach dem Absturz geht es nur mit einem neuen Start weiter")
        try #require(!desk.c.canShareWithAgent)
    }

    @MainActor private static func stopWhilePausing() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c
        try desk.start(.kunde, .consentAudio)
        desk.say()
        await c.drain(force: true)
        let (blocked, release) = AsyncStream<Void>.makeStream()
        c.transcribe = { _ in
            for await _ in blocked {}
            return "Zu spät"
        }
        desk.say()
        let pause = Task { await c.pause() }
        for _ in 0..<400 where c.transcribeCalls < 2 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(c.transcribeCalls == 2, "Der Text vor der Pause wird nicht mehr erkannt")
        try #require(c.isPaused && c.pausing && desk.source.stopped == 1)
        try #require(!c.resume() && desk.captures.count == 1, "Fortsetzen erst, wenn der Text davor gesichert ist")
        await c.stop(summarize: false, drainLimit: 0.2)
        await pause.value
        try #require(c.isFinished && !c.pausing && !c.finishing)
        let saved = try #require(desk.saved)
        try #require(Desk.ids(saved) == [1] && saved.endedAt != nil)
        try #require(saved.markers.filter(MeetingAudioRecovery.isOpenGap).count == 1, "Der fehlende Text bleibt als Lücke sichtbar")
        release.finish()
        try await Task.sleep(for: .milliseconds(50))
        try #require(desk.saved?.segments == saved.segments && c.meeting?.segments == saved.segments)
        try #require(try desk.audio(saved, "mic") == Desk.pcm(1) + Desk.pcm(2), "Das Audio dazu ist da")
    }

    @MainActor private static func quitWhilePaused() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        try desk.start(.privat, .memoryOnlyTranscript)
        desk.say()
        await desk.c.pause()
        desk.note("Ungesichert")
        try #require(desk.c.hasTerminationWork)
        try #require(desk.c.saveBeforeExit() && desk.saved?.notes.map(\.text) == ["Ungesichert"] && desk.saved?.pauses.isOpen == true)
        try #require(await desk.c.prepareForTermination())
        let saved = try #require(desk.saved)
        try #require(saved.endedAt != nil && Desk.ids(saved) == [1] && saved.markers.allSatisfy { $0.kind != .gap })
        try #require(desk.c.archiveStore.recover().isEmpty && !desk.c.hasTerminationWork)
    }

    @MainActor private static func resumeFails() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c
        try desk.start(.point, .consentAudio)
        desk.say()
        await c.pause()
        desk.clock.advance(10)
        let open = c.makeCapture
        c.makeCapture = { _, _ in throw POSIXError(.EIO) }
        try #require(!c.resume() && c.isPaused && c.problem != nil && c.meeting?.pauses.isOpen == true)
        c.recognitionReady = { false }
        try #require(!c.resume() && c.isPaused)
        c.recognitionReady = { true }
        c.makeCapture = open
        try desk.resume()
        try #require(c.problem == nil)
        desk.say()
        await c.stop(summarize: false)
        let saved = try #require(desk.saved)
        try #require(Desk.ids(saved) == [1, 2] && saved.pauses.intervals.count == 1)
        try #require(try desk.audio(saved, "mic") == Desk.pcm(1) + Desk.pcm(2), "Der gescheiterte Versuch hinterlässt keine Datei")
    }

    @MainActor private static func stricterProfileWhilePaused() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c
        try desk.start(.privat, .consentAudio)
        desk.say()
        await c.pause()
        let before = try #require(desk.saved)
        c.setProfile(.point)
        try #require(!FileManager.default.fileExists(atPath: MeetingAudioRecovery.directory(before, audioRoot: MeetingsController.audioRoot).path))
        try desk.requirePrivacy()
        c.setProfile(.privat)
        try #require(c.profile == .point, "In der Pause wird der Datenschutz nur strenger")
        try desk.resume()
        desk.say()
        await c.stop()
        let saved = try #require(desk.saved)
        try #require(saved.profile == .point && Desk.ids(saved) == [1, 2])
        try #require(try desk.audio(saved, "mic") == Desk.pcm(1) + Desk.pcm(2))
        try desk.requirePrivacy()
    }

    @MainActor private static func routeChangeAfterResume() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c
        try desk.start(.point, .memoryOnlyTranscript)
        desk.say()
        let old = desk.source
        await c.pause()
        desk.clock.advance(100)
        try desk.resume()
        desk.say()
        old.onRouteEvent?(.init(track: .system, phase: .lost, t: 1))
        desk.source.onRouteEvent?(.init(track: .microphone, phase: .lost, t: 2))
        for _ in 0..<200 where c.reconnecting.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try #require(c.reconnecting == [.microphone], "Die Meldung von vor der Pause gilt nicht mehr")
        let gap = try #require(c.meeting?.markers.first { $0.kind == .gap })
        try #require(gap.t == 104 && gap.detail.contains(MeetingTime.label(104)))
        await c.stop(summarize: false)
    }

    // MARK: Zufall

    @MainActor private static func sequence(seed: UInt64) async throws {
        enum Step: String { case say, sayRemote, note, pause, resume, lateAudio, wait, tighten }
        var rng = seed
        func random(_ n: Int) -> Int {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1
            return Int((rng >> 33) % UInt64(n))
        }
        let desk = try Desk()
        defer { desk.cleanUp() }
        let c = desk.c
        let (profile, mode) = Desk.combinations[Int(seed) % Desk.combinations.count]
        try desk.start(profile, mode)
        let id = try #require(c.meeting?.id)
        var notes: [String] = [], trace: [Step] = [], recorded = 0.0
        func check(_ condition: Bool, _ invariant: String) throws {
            try #require(condition, "\(invariant). Seed \(seed), Ablauf: \(trace.map(\.rawValue).joined(separator: " → "))")
        }
        func checkTranscript(_ m: Meeting) throws {
            try check(Desk.ids(m).sorted() == desk.said, "Gesagtes fehlt im Journal, dort stehen \(Desk.ids(m))")
            for source in [AudioSource.microphone, .system(process: nil)] {
                try check(Desk.ids(m, source) == Desk.ids(m, source).sorted(), "Sätze einer Spur stehen in falscher Reihenfolge")
            }
            let overlapping = m.segments.filter { s in m.pauses.intervals.contains { s.t0 + 0.001 < ($0.end ?? .infinity) && s.t1 - 0.001 > $0.start } }
            try check(overlapping.isEmpty, "Text liegt in einer Pause: \(overlapping)")
        }
        for _ in 0..<25 {
            let active: [Step] = [.say, .say, .sayRemote, .note, .pause, .resume, .wait]
            let step = (c.isPaused ? [.lateAudio, .note, .resume, .resume, .pause, .wait, .tighten] : active)[random(7)]
            trace.append(step)
            let wasPaused = c.isPaused, before = desk.clock.now
            switch step {
            case .say, .sayRemote: desk.say(mic: step == .say)
            case .note:
                notes.append("Notiz \(notes.count)")
                desk.note(notes[notes.count - 1])
            case .pause:
                await c.pause()
                try check(c.isPaused, "„Pausieren“ wirkt nicht")
                try checkTranscript(try #require(desk.saved))
            case .resume:
                if wasPaused { try desk.resume() } else { try check(!c.resume(), "Fortsetzen ohne Pause") }
            case .lateAudio: try await desk.attemptAudioWhilePaused()
            case .wait:
                // Die Datei schreibt nur jede echte Sekunde: Mit Ton höchstens 3 s je Schritt, sonst läuft ihr RAM voll.
                if wasPaused { desk.clock.advance([0, 0.3, 5, 90][random(4)]) } else { desk.quiet([0, 0.3, 1, 3][random(4)]) }
            case .tighten: c.setProfile(.point)
            }
            if !wasPaused { recorded += desk.clock.now - before }
            await c.drain(force: false)
            try check(c.commit(), "Nicht gesichert")
            let saved = try #require(desk.saved)
            try check(saved.id == id && saved.endedAt == nil && c.archiveStore.load().count == 1, "Nicht mehr dasselbe Meeting")
            try check(saved.notes.map(\.text) == notes, "Notizen fehlen")
            try check(c.isPaused == saved.pauses.isOpen && desk.captures.filter { $0.stopped == 0 }.count == (c.isPaused ? 0 : 1), "Mikrofon und Zustand passen nicht zusammen")
            try desk.requirePrivacy()
        }
        await c.stop(summarize: false)
        let saved = try #require(desk.saved)
        try checkTranscript(saved)
        try check(saved.markers.allSatisfy { $0.kind != .gap }, "Lücke ohne Ausfall: \(saved.markers)")
        try check(abs(saved.recordedDuration - recorded) <= 1, "Dauer \(saved.recordedDuration) statt \(recorded)")
        if mode.keepsAudio {
            let heard = Set(try desk.audio(saved, "mic") + desk.audio(saved, "system")).map { Int($0) - 3_000 }.sorted()
            try check(heard == desk.said, "Audio fehlt oder stammt aus der Pause: \(heard)")
        }
    }
}
#endif
