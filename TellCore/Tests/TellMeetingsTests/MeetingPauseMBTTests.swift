import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

/// Zufällige Abläufe eines Meetings mit Pausen gegen ein einfaches Modell. Zustand, Senken, RAM-Puffer, Audiodateien,
/// Journal und Zusammenfassung sind die echten Bausteine, nur Mikrofon und Erkenner sind ersetzt.
@Suite("Meeting-Pause · zufällige Abläufe")
struct MeetingPauseMBTTests {
    struct Setup: Sendable, CustomTestStringConvertible {
        let profile: MeetingPrivacyProfile
        let mode: RecordingMode
        let seeds: Range<UInt64>
        var testDescription: String { "\(profile.rawValue), \(mode.rawValue), Seeds \(seeds)" }
    }

    /// 6 Kombinationen mit je 40 Seeds, zusammen 240 Abläufe
    static let setups: [Setup] = [MeetingPrivacyProfile.privat, .point, .kunde]
        .flatMap { profile in [RecordingMode.memoryOnlyTranscript, .consentAudio].map { (profile, $0) } }
        .enumerated().map { i, c in Setup(profile: c.0, mode: c.1, seeds: UInt64(i * 40)..<UInt64(i * 40 + 40)) }

    @Test("Kein Satz geht verloren, in der Pause kommt nichts dazu, das Meeting bleibt eines", arguments: setups)
    func randomSequences(_ setup: Setup) async throws {
        var covered: [PauseRig.Step: Int] = [:]
        for seed in setup.seeds {
            var random = Random(seed: seed)
            let rig = PauseRig(profile: setup.profile, mode: setup.mode)
            defer { try? FileManager.default.removeItem(at: rig.root) }
            var trace: [PauseRig.Step] = []
            do {
                for i in 0..<45 {
                    let step = i == 0 ? .start : random.element(of: rig.enabledSteps)
                    trace.append(step)
                    covered[step, default: 0] += 1
                    rig.clock += random.element(of: [0, 1.5, 7, 40])
                    try await rig.run(step, random: &random)
                    try rig.check()
                }
                trace.append(.stop)
                try await rig.run(.stop, random: &random)
                try rig.check()
                try rig.checkArchive()
            } catch {
                Issue.record("\(error)\nSeed \(seed), Schritt \(trace.count), Ablauf: \(trace.map(\.rawValue).joined(separator: " → "))")
                return
            }
        }
        let missing = PauseRig.Step.allCases.filter { covered[$0] == nil }
        #expect(missing.isEmpty, "Nie gelaufen: \(missing)")
    }

    // MARK: Zeitmodell

    private func meeting(_ markers: [TimelineMarker] = [], segments: [TranscriptSegment] = []) -> Meeting {
        WeakHardwareMeetingsTests.audioMeeting("pausezeit1", segments: segments, markers: markers)
    }

    @Test func recordedTimeLeavesPausesOut() throws {
        var m = meeting()
        #expect(m.pause(at: 60) == 60)
        #expect(m.pause(at: 61) == nil, "Doppelklick")
        #expect(m.pauses.isOpen)
        #expect(m.pauses.recorded(until: 300) == 60, "Die Uhr steht in der Pause")
        #expect(m.resume(at: 660) == 660)
        #expect(m.resume(at: 661) == nil, "Doppelklick")
        #expect(m.pauses.recorded(until: 700) == 100)
        m.endedAt = m.startedAt.addingTimeInterval(700)
        #expect(m.recordedDuration == 100)
        let reloaded = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(m))
        #expect(reloaded.pauses == m.pauses, "Die Pause übersteht das Journal")
    }

    @Test("Zurückgestellte Uhr: neuer Text liegt nie vor altem")
    func clockSetBackDuringPause() throws {
        var m = meeting(segments: [WeakHardwareMeetingsTests.seg("a", mic: true, 50, 62, "Vor der Pause")])
        #expect(m.pause(at: 60) == 62, "Der letzte Satz endet nach dem Klick")
        let resumed = m.resume(at: 10)
        let start = try #require(resumed)
        #expect(start > 62)
        #expect(start < 62.001)
    }

    @Test("Zurückgestellte Uhr: Die Dauer deckt alles Aufgenommene und wird nie negativ")
    func durationWithClockSetBack() {
        var m = meeting(segments: [WeakHardwareMeetingsTests.seg("a", mic: true, 0, 60, "Vor der Pause")])
        #expect(m.recordedDuration == 60, "Noch offen")
        m.pause(at: 60)
        #expect(m.recorded(until: 10) == 60 && m.recordedDuration == 60)
        let start = m.resume(at: 10) ?? 0
        #expect(abs(m.recorded(until: 15) - 60) < 0.001, "Die Uhr im Kopf springt beim Fortsetzen nicht zurück")
        m.segments.append(WeakHardwareMeetingsTests.seg("b", mic: true, start, start + 30, "Nach der Pause"))
        for end in [40.0, 0, -100] {
            m.endedAt = m.startedAt.addingTimeInterval(end)
            #expect(abs(m.recordedDuration - 90) < 0.001, "Ende bei \(end)")
        }
        #expect(m.pauses.recorded(until: -100) == 0)
        var empty = meeting()
        empty.endedAt = empty.startedAt.addingTimeInterval(-100)
        #expect(empty.recordedDuration == 0)
    }

    @Test("Geschlossene Senke: Nichts kommt mehr an, das Ende bleibt gleich")
    func closedSinkStaysClosed() {
        let buffer = MemoryOnlyAudioBuffer(), meter = TrackMeter(startedAt: 0)
        let sink = MeteredSink(buffer, meter: meter, start: 10, clock: { 0 })
        sink.append([Int16](repeating: 1_000, count: 16_000), t: 0)
        #expect(sink.close() == 11)
        sink.append([Int16](repeating: 1_000, count: 16_000), t: 1)
        #expect(sink.close() == 11 && meter.frames == 16_000 && buffer.bufferedSeconds == 1)
    }

    @Test("Ein fehlendes Gerät fehlt nicht über die Pause hinaus")
    func openRouteGapEndsWithPause() {
        var m = meeting([TimelineMarker(kind: .gap, t: 20, detail: "Mikrofon fehlt ab 00:20")])
        m.pause(at: 60)
        _ = m.resume(at: 600)
        #expect(!m.markers.contains { $0.detail.contains("fehlt ab") })
        #expect(m.markers.contains { $0.kind == .gap && $0.t == 20 })
    }
}

// MARK: - Zufall

private struct Random {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func below(_ n: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1
        return Int((state >> 33) % UInt64(n))
    }
    mutating func element<T>(of values: [T]) -> T { values[below(values.count)] }
}

// MARK: - Prüfstand

private struct Violation: Error, CustomStringConvertible {
    let description: String
}

private func require(_ condition: Bool, _ invariant: String) throws {
    if !condition { throw Violation(description: "Invariante verletzt: \(invariant)") }
}

private final class PauseRig {
    enum Step: String, CaseIterable {
        case start, startWithoutConsent
        case appendSpeech, addNote, addMarker
        case pause, doublePause
        case attemptAudioWhilePaused, editNoteWhilePaused
        case resume, doubleResume
        case crashWhileRecording, crashWhilePaused
        case stopWhileRecording, stopWhilePaused, stop
    }

    /// Was laut Modell gesagt und getippt wurde
    struct Expected {
        var said: [(id: Int, mic: Bool, t: Double)] = []
        var notes: [MeetingNote] = []
        var highlights: [Double] = []
        var recorded = 0.0
        /// Absturz mitten in der Aufnahme: Der letzte Satz je Spur war noch im RAM und liegt höchstens als Audio vor.
        var lostTail = false
    }

    /// Eine Aufnahme zwischen zwei Pausen
    struct Round {
        let start: Double
        let mic, system: MeteredSink
        let micBuffer, systemBuffer: MemoryOnlyAudioBuffer
        let spools: [ConsentAudioSink]
        var buffered: Double { micBuffer.bufferedSeconds + systemBuffer.bufferedSeconds }
    }

    let profile: MeetingPrivacyProfile
    let mode: RecordingMode
    let root = WeakHardwareMeetingsTests.tempRoot()
    var clock = 0.0

    private let keys = InMemoryJournalKey()
    /// jedes Mal neu geöffnet, wie nach einem Neustart
    private var archive: MeetingArchive { MeetingArchive(dir: root, keys: keys) }
    private var audioRoot: URL { root.appendingPathComponent("audio", isDirectory: true) }

    private var session = MeetingSessionState()
    private var meeting: Meeting?
    private var round: Round?
    private var noteIDs: [String] = []
    private var stamps: [String: NoteParagraphs.Stamp] = [:]
    private var transcribeCalls = 0

    private var phase = MeetingSessionState.Phase.idle
    private var expected = Expected()
    private var confirmed: [Int] = []
    private var archived: [(meeting: Meeting, expected: Expected)] = []
    private var atPause: (calls: Int, segments: Int, audio: Int)?
    private var startedAt = Date(timeIntervalSince1970: 1_800_000_000)
    private var utterances = 0

    init(profile: MeetingPrivacyProfile, mode: RecordingMode) {
        self.profile = profile
        self.mode = mode
    }

    /// Verbotene Klicks sind immer dabei: Start im laufenden Meeting, Fortsetzen ohne Pause, Pause ohne Aufnahme.
    var enabledSteps: [Step] {
        let always: [Step] = [.start, .startWithoutConsent, .pause, .resume]
        if session.isRecording {
            return always + [.appendSpeech, .appendSpeech, .appendSpeech, .appendSpeech, .addNote, .addMarker, .pause, .doublePause,
                             .crashWhileRecording, .stopWhileRecording]
        }
        if session.isPaused {
            return always + [.attemptAudioWhilePaused, .attemptAudioWhilePaused, .addNote, .editNoteWhilePaused, .editNoteWhilePaused,
                             .resume, .resume, .doubleResume, .crashWhilePaused, .stopWhilePaused]
        }
        return always + [.start, .start, .stop]
    }

    func run(_ step: Step, random: inout Random) async throws {
        switch step {
        case .start: try start(consent: ConsentRecord(mode: mode, givenAt: startedAt, by: .chat))
        case .startWithoutConsent: try start(consent: ConsentRecord(mode: .consentAudio))
        case .appendSpeech, .attemptAudioWhilePaused: try speak(random: &random)
        case .addNote: try type(random.below(4) == 0 ? "todo Unterlage \(noteIDs.count) prüfen" : "Notiz \(noteIDs.count)", into: nil)
        case .editNoteWhilePaused:
            if noteIDs.isEmpty { try type("Notiz in der Pause", into: nil) }
            else { try type("Nachgetragen \(Int(clock))", into: random.below(noteIDs.count)) }
        case .addMarker:
            meeting?.markers.append(TimelineMarker(kind: .highlight, t: clock, detail: ""))
            expected.highlights.append(clock)
            try journal()
        case .pause: try pause()
        case .doublePause: try pause(); try pause()
        case .resume: try resume()
        case .doubleResume: try resume(); try resume()
        case .crashWhileRecording, .crashWhilePaused: try crash()
        case .stop, .stopWhileRecording, .stopWhilePaused: try await stop()
        }
    }

    // MARK: Abläufe

    private func start(consent: ConsentRecord) throws {
        let wasActive = session.isActive, before = session
        do {
            try session.userStarted(consent: consent)
        } catch {
            try require(wasActive || !consent.isValid, "(4) Ein erlaubter Start wurde abgelehnt")
            try require(session == before, "(4) Ein abgelehnter Start ändert den Zustand")
            return
        }
        try require(!wasActive, "(4) Ein zweites Meeting startet, während eines läuft oder pausiert ist")
        try require(consent.isValid, "(4) Aufnahme ohne Einwilligung")
        phase = .recording(mode: consent.mode)
        startedAt += 86_400
        clock = 0
        expected = Expected()
        confirmed = []
        noteIDs = []; stamps = [:]
        let owner = WeakHardwareMeetingsTests.owner
        let m = Meeting(id: "pause\(archived.count)", title: "Pause", startedAt: startedAt, profile: profile, consent: consent,
                        owner: owner, attendees: [owner])
        try require(archive.begin(m), "Das Journal lässt sich nicht anlegen")
        meeting = m
        round = try openRound(at: 0)
    }

    private func openRound(at start: Double) throws -> Round {
        guard let meeting else { throw Violation(description: "Aufnahme ohne Meeting") }
        let mic = MemoryOnlyAudioBuffer(blockSeconds: 12), system = MemoryOnlyAudioBuffer(blockSeconds: 12)
        var spools: [ConsentAudioSink] = []
        if meeting.consent.mode.keepsAudio {
            spools = try MeetingAudioRecovery.tracks.map { try ConsentAudioSink(directory: trackFolder(meeting, $0), consent: meeting.consent) }
        }
        func sink(_ buffer: MemoryOnlyAudioBuffer, _ i: Int) -> MeteredSink {
            MeteredSink(spools.isEmpty ? buffer : TeeSink(buffer, spools[i]), meter: TrackMeter(startedAt: 0), start: start, clock: { 0 })
        }
        return Round(start: start, mic: sink(mic, 0), system: sink(system, 1), micBuffer: mic, systemBuffer: system, spools: spools)
    }

    /// Ein Satz als Ton: Jedes Sample trägt die Nummer des Satzes. So lässt sich jedes Stück Audio und Text zuordnen.
    private func speak(random: inout Random) throws {
        guard let round else { return }
        utterances += 1
        let mic = random.below(2) == 0, seconds = [0.5, 1, 2][random.below(3)]
        let t = max(clock, round.start)
        (mic ? round.mic : round.system).append([Int16](repeating: Int16(1_000 + utterances), count: Int(seconds * 16_000)), t: t - round.start)
        clock = t + seconds
        guard case .recording = phase else { return }
        expected.said.append((utterances, mic, t))
        transcribe(rest: false)
        try journal()
    }

    private static func text(_ id: Int) -> String {
        id.isMultiple(of: 5) ? "Ich schicke dir Unterlage \(id)." : "Wir reden über Punkt \(id)."
    }
    private static func id(in text: String) -> Int? { Int(text.filter(\.isNumber)) }

    /// Fertige Sätze erkennen. Der letzte je Spur bleibt im RAM, bis der nächste beginnt oder `rest` ihn abholt.
    private func transcribe(rest: Bool) {
        guard let round else { return }
        for (buffer, isMic) in [(round.micBuffer, true), (round.systemBuffer, false)] {
            while let chunk = rest ? buffer.takeBlock(force: true) : buffer.takeChunk(cut: Self.beforeLastSentence) {
                transcribeCalls += 1
                var from = 0
                while from < chunk.samples.count {
                    let value = chunk.samples[from]
                    let to = chunk.samples[from...].firstIndex { $0 != value } ?? chunk.samples.count
                    let id = Int(value) - 1_000
                    meeting?.segments.append(WeakHardwareMeetingsTests.seg("s\(id)", mic: isMic, chunk.t + Double(from) / 16_000,
                                                                           chunk.t + Double(to) / 16_000, Self.text(id)))
                    from = to
                }
            }
        }
        meeting?.segments.sort { $0.t0 < $1.t0 }
    }

    private static func beforeLastSentence(_ samples: [Int16]) -> Int? {
        samples.lastIndex { $0 != samples.last }.map { $0 + 1 }
    }

    private func type(_ text: String, into index: Int?) throws {
        var lines = noteIDs.map { NoteParagraphs.Paragraph(id: $0, text: stamps[$0]?.text ?? "") }
        if let index {
            lines[index].text = text
            if expected.notes[index].text != text {
                expected.notes[index].text = text
                expected.notes[index].editedAtOffset = clock
            }
        } else {
            lines.append(.init(id: nil, text: text))
            expected.notes.append(MeetingNote(id: "n\(lines.count)", text: text, typedAtOffset: clock))
        }
        let result = NoteParagraphs.reconcile(lines, stamps: stamps, now: clock) { "n\(lines.count)" }
        noteIDs = result.ids
        stamps.merge(result.stamps) { $1 }
        try journal()
    }

    private func journal() throws {
        meeting?.notes = NoteParagraphs.notes(ids: noteIDs, stamps: stamps)
        guard let meeting else { return }
        try require(archive.save(meeting), "Das Journal ließ sich nicht sichern")
    }

    private func pause() throws {
        let allowed = session.isRecording, before = session
        let paused = session.userPaused()
        try require(paused == allowed, "(4) Pausieren geht genau während einer Aufnahme")
        guard paused, let round else { return try require(session == before, "(4) Eine abgelehnte Pause ändert den Zustand") }
        if case .recording(let mode) = phase { phase = .paused(mode: mode) }
        let heard = max(round.mic.close(), round.system.close())
        clock = max(clock, heard)
        meeting?.pause(at: clock)
        expected.recorded += clock - round.start
        transcribe(rest: true)
        round.micBuffer.purge(); round.systemBuffer.purge()
        round.spools.forEach { $0.finalize() }
        try journal()
        atPause = (transcribeCalls, meeting?.segments.count ?? 0, audioBytes)
    }

    private func resume() throws {
        let allowed = session.isPaused, before = session
        let resumed = session.userResumed()
        try require(resumed == allowed, "(4) Fortsetzen geht genau aus der Pause")
        guard resumed else { return try require(session == before, "(4) Ein abgelehntes Fortsetzen ändert den Zustand") }
        if case .paused(let mode) = phase { phase = .recording(mode: mode) }
        guard let start = meeting?.resume(at: clock) else { throw Violation(description: "(3) Das pausierte Meeting lässt sich nicht fortsetzen") }
        atPause = nil
        clock = max(clock, start)
        round = try openRound(at: start)
        try journal()
    }

    private func stop() async throws {
        let wasRecording = session.isRecording, wasActive = session.isActive
        session.userStopped()
        guard wasActive else { return }
        phase = .finished
        if wasRecording, let round {
            clock = max(clock, round.mic.close(), round.system.close())
            expected.recorded += clock - round.start
            transcribe(rest: true)
            round.micBuffer.purge(); round.systemBuffer.purge()
            round.spools.forEach { $0.finalize() }
        }
        atPause = nil
        meeting?.endedAt = startedAt.addingTimeInterval(clock)
        try journal()
        guard let meeting else { return }
        try require(abs(meeting.recordedDuration - expected.recorded) < 0.01, "(3) Dauer \(meeting.recordedDuration) statt \(expected.recorded)")
        archived.append((meeting, expected))
        try await checkSummary(meeting)
    }

    /// Prozessende ohne jede Vorwarnung: RAM weg, Audiodateien unversiegelt, danach ein neuer Start.
    private func crash() throws {
        guard let meeting, let round else { return }
        for spool in round.spools {
            let sidecarDeadline = Date().addingTimeInterval(2)
            while !spool.currentTimeline.sections.isEmpty, AudioTimeline.read(for: spool.spool.partURL) != spool.currentTimeline,
                  Date() < sidecarDeadline { usleep(500) }
            spool.spool.simulateCrash()
        }
        expected.lostTail = session.isRecording
        self.round = nil
        self.meeting = nil
        atPause = nil
        session = MeetingSessionState()
        phase = .idle
        for track in MeetingAudioRecovery.tracks { _ = RecordingStore.recoverOrphans(in: trackFolder(meeting, track)) }
        let recovered = archive.recover()
        try require(recovered.map(\.id) == [meeting.id], "(1) Der Neustart rettet genau das offene Meeting")
        archived.append((recovered[0], expected))
        // Wie beim Klick auf das gerettete Meeting: Es ist beendet, nicht mehr fortsetzbar.
        try checkContent(of: recovered[0], expected, phase: .finished)
    }

    private func trackFolder(_ m: Meeting, _ track: String) -> URL {
        MeetingAudioRecovery.directory(m, audioRoot: audioRoot).appendingPathComponent(track, isDirectory: true)
    }

    // MARK: Invarianten

    func check() throws {
        try require(session.phase == phase, "(4) Zustand \(session.phase), erwartet \(phase)")
        try checkTransitions()
        guard let meeting else { return }
        guard let disk = archive.meeting(meeting.id) else { throw Violation(description: "(1) Das Meeting fehlt auf der Platte") }
        try require(disk.id == meeting.id && disk.startedAt == startedAt, "(3) Dasselbe Meeting mit demselben Beginn")
        if case .recording(let mode) = phase {
            try require(disk.consent.isValid && disk.consent.mode == mode, "(4) Aufnahme im Modus der Einwilligung")
        }
        try checkContent(of: disk, expected, phase: phase)
        if let atPause, let round {
            try require(round.buffered == 0, "(2) In der Pause liegt Audio im RAM")
            try require(transcribeCalls == atPause.calls, "(2) In der Pause läuft die Erkennung")
            try require(disk.segments.count == atPause.segments, "(2) In der Pause kommt Text dazu")
            try require(audioBytes == atPause.audio, "(2) In der Pause wächst eine Audiodatei")
        }
    }

    /// Jeder Übergang einmal auf einer Kopie, auch der gerade verbotene
    private func checkTransitions() throws {
        var pausing = session, resuming = session, stopping = session, starting = session
        try require(pausing.userPaused() == session.isRecording, "(4) Pausieren geht genau während einer Aufnahme")
        try require(resuming.userResumed() == session.isPaused, "(4) Fortsetzen geht genau aus der Pause")
        stopping.userStopped()
        try require(!stopping.isActive, "(4) Stoppen beendet Aufnahme und Pause")
        try require((try? starting.userStarted(consent: ConsentRecord(mode: .consentAudio))) == nil, "(4) Start ohne Einwilligung")
        try require(((try? starting.userStarted(consent: .memoryOnly)) == nil) == session.isActive, "(4) Start geht genau ohne offenes Meeting")
    }

    private func checkContent(of disk: Meeting, _ expected: Expected, phase: MeetingSessionState.Phase) throws {
        let written = disk.segments.compactMap { Self.id(in: $0.text) }
        try require(confirmed.allSatisfy(written.contains), "(1) Ein gesicherter Satz fehlt: \(Set(confirmed).subtracting(written).sorted())")
        try require(Set(written).count == written.count, "(1) Ein Satz steht doppelt im Transkript")
        confirmed = written
        let open = expected.said.filter { !written.contains($0.id) }
        try require(Set(written).isSubset(of: expected.said.map(\.id)), "(2) Text aus Ton, der in der Pause kam")
        if !expected.lostTail {
            if case .recording = phase, let round {
                try require(open.count <= 2 && (open.isEmpty == (round.buffered == 0)), "(1) Ein Satz ist weder gesichert noch im Puffer")
            } else {
                try require(open.isEmpty, "(1) Sätze vor der Pause fehlen: \(open.map(\.id))")
            }
        }
        for s in expected.said {
            guard let segment = disk.segments.first(where: { Self.id(in: $0.text) == s.id }) else { continue }
            try require(segment.text == Self.text(s.id) && (segment.source == .microphone) == s.mic, "(1) Satz \(s.id) ist verfälscht")
            try require(abs(segment.t0 - s.t) < 0.001, "(3) Satz \(s.id) steht bei \(segment.t0) statt \(s.t)")
        }
        try require(zip(disk.segments, disk.segments.dropFirst()).allSatisfy { $0.t0 < $0.t1 && $0.t1 <= $1.t0 + 0.001 },
                    "(3) Die Zeiten im Transkript laufen nicht vorwärts")

        let marks = disk.markers.filter { $0.isPause || $0.isResume }
        try require(marks.enumerated().allSatisfy { $1.isPause == $0.isMultiple(of: 2) }, "(3) Pause und Fortsetzung wechseln sich ab")
        try require(zip(marks, marks.dropFirst()).allSatisfy { $0.t < $1.t }, "(3) Die Pausenmarken laufen nicht vorwärts")
        for pause in disk.pauses.intervals {
            try require(disk.segments.allSatisfy { $0.t1 <= pause.start + 0.001 || $0.t0 >= (pause.end ?? .infinity) - 0.001 }, "(2) Text aus der Pause")
        }
        if case .paused = phase { try require(disk.pauses.isOpen, "(3) Die laufende Pause steht nicht im Journal") }
        if case .recording = phase { try require(!disk.pauses.isOpen, "(3) Die Aufnahme läuft, das Journal sagt pausiert") }
        if phase == .finished, !expected.lostTail {
            // Das Journal speichert das Ende in ganzen Sekunden.
            try require(abs(disk.recordedDuration - expected.recorded) < 1.01, "(3) Dauer \(disk.recordedDuration) statt \(expected.recorded)")
        }
        try require(disk.notes == expected.notes, "(3) Die Notizen stimmen nicht")
        try require(disk.markers.filter { $0.kind == .highlight }.map(\.t) == expected.highlights, "(3) Ein wichtiger Moment fehlt")
        if disk.endedAt != nil, disk.consent.mode.keepsAudio { try checkAudio(of: disk, expected) }
        try checkPrivacy(of: disk)
    }

    /// Jeder gesagte Satz liegt auch als Ton an seiner Stelle, vor und nach jeder Pause und nach einem Absturz.
    private func checkAudio(of m: Meeting, _ expected: Expected) throws {
        var files: [URL: [Int16]] = [:]
        for s in expected.said {
            guard let place = MeetingAudioRecovery.locate(m, track: s.mic ? "mic" : "system", at: s.t + 0.1, audioRoot: audioRoot) else {
                throw Violation(description: "(1) Kein Audio zu Satz \(s.id)")
            }
            let samples = try files[place.url] ?? WavReader.read16kMono(place.url.path)
            files[place.url] = samples
            let i = Int(place.offset * 16_000)
            try require(samples.indices.contains(i) && Int(samples[i]) == 1_000 + s.id, "(3) Das Audio zu Satz \(s.id) liegt an der falschen Stelle")
        }
    }

    private func checkPrivacy(of m: Meeting) throws {
        try require(m.profile == profile, "(5) Das Profil hat sich geändert")
        let shared = archive.exportableMeeting(m.id) != nil || !MeetingAgentJSON.full(m, summary: nil, includeProtected: true).isEmpty
        let online = profile.cloudPermit(for: URL(string: "https://api.openai.com/v1")!, userClicked: true) != nil
        if profile == .privat {
            try require(shared, "(5) Standard bleibt für Agenten freigebbar")
        } else {
            try require(!shared, "(5) \(profile.rawValue) ist für Agenten lesbar")
            try require(!online && profile.capabilities.networkAllowlist.isEmpty, "(5) \(profile.rawValue) darf ins Netz")
        }
    }

    /// Eine Zusammenfassung über alle Teile: jede Notiz, jede Zusage, jedes `todo`
    private func checkSummary(_ m: Meeting) async throws {
        let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
        try require(summary.bullets.map(\.original) == m.notes.map(\.text), "(3) Notizen fehlen in der Zusammenfassung")
        let used = (summary.todos + summary.unsure.map(\.claim)).flatMap(\.evidence).map(\.quote).joined(separator: " ")
        let promised = expected.said.filter { $0.id.isMultiple(of: 5) }.map(\.id)
        try require(promised.allSatisfy { used.contains("Unterlage \($0).") }, "(3) Zusagen fehlen in der Zusammenfassung")
        let own = summary.todos.filter { if case .userNote = $0.origin { true } else { false } }
        try require(own.count == m.notes.count { $0.text.hasPrefix("todo") }, "(3) Aufgaben aus Notizen fehlen in der Zusammenfassung")
    }

    /// Am Ende liegt jedes begonnene Meeting genau einmal im Archiv, unverändert durch die späteren.
    func checkArchive() throws {
        let all = archive.loadAll()
        try require(all.unreadable.isEmpty && all.meetings.map(\.id).sorted() == archived.map(\.meeting.id).sorted(), "(3) Genau ein Archiveintrag je Meeting")
        for (meeting, expected) in archived {
            guard let disk = archive.meeting(meeting.id) else { throw Violation(description: "(1) \(meeting.id) fehlt im Archiv") }
            confirmed = meeting.segments.compactMap { Self.id(in: $0.text) }
            try checkContent(of: disk, expected, phase: .finished)
        }
    }

    private var audioBytes: Int {
        guard let meeting else { return 0 }
        return MeetingAudioRecovery.tracks.flatMap { track in
            (try? FileManager.default.contentsOfDirectory(at: trackFolder(meeting, track), includingPropertiesForKeys: nil)) ?? []
        }.filter { $0.lastPathComponent.contains(".wav") }.reduce(0) {
            $0 + (((try? FileManager.default.attributesOfItem(atPath: $1.path))?[.size] as? Int) ?? 0)
        }
    }
}
