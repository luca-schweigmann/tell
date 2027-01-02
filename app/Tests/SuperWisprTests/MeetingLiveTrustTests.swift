import Foundation
import Testing
import TellCore
import TellMeetings
@testable import SuperWispr

@MainActor
@Suite(.serialized)
struct MeetingLiveTrustTests {
    private func run(_ body: (MeetingsController) async throws -> Void) async throws {
        let suite = "meeting-trust-\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let c = MeetingsController(defaults: try #require(UserDefaults(suiteName: suite)))
        c.archiveStore = MeetingArchive(dir: root.appendingPathComponent("journal"), keys: InMemoryJournalKey())
        c.meetingDatabase = MeetingDatabase(directory: root)
        c.agentShares = AgentShareStore(url: root.appendingPathComponent("shares.json"))
        c.emitMeeting = { _, _ in }
        c.ownerName = "Du"
        c.enricher = ExtractiveEnricher()
        c.diskFree = { 30_000_000_000 }
        try await body(c)
    }

    private func start(_ c: MeetingsController, microphoneOnly: Bool = false) throws -> FakeMeetingCapture {
        var tap: FakeMeetingCapture?
        c.makeCapture = { mic, system in
            let fake = FakeMeetingCapture(mic: mic, system: system)
            if microphoneOnly { fake.systemUnavailableReason = "Kein Zugriff" }
            tap = fake
            return fake
        }
        c.newMeeting()
        c.mode = .memoryOnlyTranscript
        c.setProfile(.point)
        try #require(c.start())
        return try #require(tap)
    }

    @Test func reopenAndEdit() async throws {
        try await run { c in
            var m = SyntheticMeeting.make(profile: .point)
            m.notes = [.init(id: "n3", text: "Budget", typedAtOffset: 5)]
            m.cachedSummary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
            try #require(c.archiveStore.save(m))
            c.open(try #require(c.archiveStore.meeting(m.id)))
            #expect(!c.summarizing && c.summary?.bullets.first?.original == "Budget")
            let ids = c.editorChanged([.init(id: "n3", text: "Budget"), .init(id: nil, text: "Neue Notiz")])
            #expect(Set(ids).count == 2)
            #expect(c.notes.first?.typedAtOffset == 5)
            #expect(c.summary == nil && c.archiveStore.meeting(m.id)?.cachedSummary == nil)
            await c.refreshSummary()
            #expect(c.archiveStore.meeting(m.id)?.cachedSummary?.bullets.map(\.original) == ["Budget", "Neue Notiz"])
        }
    }

    @Test func downloadDoesNotStartCapture() async throws {
        try await run { c in
            let state = AppState()
            state.sttLoading = true
            state.modelDownloadProgress = 0.1
            c.recognitionReady = { false }
            c.recognitionLoading = { state.preparingLocalSpeechModel }
            var opened = false
            c.makeCapture = { mic, system in
                opened = true
                return FakeMeetingCapture(mic: mic, system: system)
            }
            c.newMeeting()
            c.mode = .memoryOnlyTranscript
            #expect(!c.start())
            #expect(!opened)
            if c.isRecording { await c.stop(drainLimit: 0.01) }
        }
    }

    @Test func loadingRecordsEvictionsAndMergesOnlyAdjacentIntervals() async throws {
        try await run { c in
            c.recognitionReady = { false }
            c.recognitionLoading = { true }
            let capture = try start(c)
            capture.mic.append(MeetingsContracts.zeros(1), t: 0)
            capture.mic.append(MeetingsContracts.zeros(120), t: 3)
            for i in 0..<20 {
                capture.mic.append(MeetingsContracts.zeros(0.1), t: 123 + Double(i) / 10)
                capture.system.append(MeetingsContracts.zeros(i == 0 ? 120.1 : 0.1), t: i == 0 ? 0 : 120 + Double(i) / 10)
                if i == 9 { await c.drain(force: false) }
            }
            await c.drain(force: false)
            let id = try #require(c.meeting?.id)
            try #require(c.commit())
            @MainActor func gaps() -> [String] {
                c.archiveStore.meeting(id)?.markers.filter { $0.detail.hasPrefix("Text fehlt") }.map(\.detail).sorted() ?? []
            }
            #expect(gaps().count == 3)
            c.recognitionReady = { true }
            await c.stop()
            #expect(gaps() == [
                "Text fehlt von 00:00 bis 00:01 · Mikrofon",
                "Text fehlt von 00:00 bis 00:02 · Systemton",
                "Text fehlt von 00:03 bis 00:05 · Mikrofon"
            ])
        }
    }

    @Test func stopWaitsForLocalPreparationBeyondTenSeconds() async throws {
        try await run { c in
            c.recognitionLoading = { true }
            c.recognitionReady = { false }
            let capture = try start(c)
            capture.mic.append(MeetingsContracts.speech(1), t: 0)
            let ready = ContinuousClock.now + .milliseconds(10_500)
            c.recognitionReady = { .now >= ready }
            c.transcribe = { _ in
                guard .now >= ready else { throw MeetingsError.noTranscript }
                return "Erste Zeile."
            }
            await c.stop(drainLimit: 15)
            #expect(c.meeting?.segments.map(\.text) == ["Erste Zeile."])
        }
    }

    @Test func stopWaitsForDecoderAfterTwoTimeouts() async throws {
        try await run { c in
            actor Decoder {
                var calls = 0
                func decode() async -> String {
                    calls += 1
                    if calls <= 2 {
                        await Task.detached { try? await Task.sleep(for: .milliseconds(700)) }.value
                        return "Zu spät"
                    }
                    return "Zweiter Abschnitt."
                }
            }
            let decoder = Decoder()
            c.chunkLimitMS = 150
            c.transcribe = { _ in await decoder.decode() }
            let capture = try start(c)
            capture.mic.append(MeetingsContracts.speech(1), t: 0)
            capture.system.append(MeetingsContracts.speech(1), t: 0)
            await c.stop(drainLimit: 4)
            #expect(c.meeting?.segments.map(\.text) == ["Zweiter Abschnitt."])
            #expect(c.meeting?.markers.filter { $0.detail.hasPrefix("Text fehlt") }.count == 1)
        }
    }

    @Test(arguments: [true, false])
    func unavailableOrQuietSystemAudio(microphoneOnly: Bool) async throws {
        try await run { c in
            let clock = MeetingsContracts.Clock(100)
            c.monotonic = { clock.now }
            c.callAudioExpected = { true }
            c.transcribe = { _ in "Wir starten morgen." }
            let capture = try start(c, microphoneOnly: microphoneOnly)
            clock.advance(3)
            capture.mic.append(MeetingsContracts.speech(3), t: 0)
            if !microphoneOnly { capture.system.append(MeetingsContracts.zeros(3), t: 0) }
            c.checkTracks()
            #expect(!c.systemLevelWarning)
            clock.advance(20)
            capture.mic.append(MeetingsContracts.zeros(20), t: 3)
            if !microphoneOnly { capture.system.append(MeetingsContracts.zeros(20), t: 3) }
            c.checkTracks()
            #expect(c.systemLevelWarning == !microphoneOnly)
            await c.stop()
            let id = try #require(c.meeting?.id)
            let saved = try #require(c.archiveStore.meeting(id))
            #expect(!saved.markers.contains { $0.detail.hasPrefix("Systemton fehlt") })
            #expect(MeetingAudioRecovery.transcriptReady(saved))
        }
    }

    enum Response: CaseIterable { case retry, empty, timeout }

    @Test(arguments: Response.allCases)
    func loadingAndShortSpeech(_ response: Response) async throws {
        try await run { c in
            let clock = MeetingsContracts.Clock(100)
            c.monotonic = { clock.now }
            c.recognitionReady = { false }
            c.recognitionLoading = { true }
            let capture = try start(c)
            capture.mic.append(MeetingsContracts.speech(0.16) + MeetingsContracts.zeros(30), t: 0)
            await c.drain(force: false)
            #expect(c.transcribeCalls == 0 && c.visibleSegments.isEmpty)
            clock.advance(3)
            capture.mic.append(MeetingsContracts.zeros(0.1), t: 30.16)
            c.checkTracks()
            c.checkTracks()
            #expect(capture.restarted == [.system])
            #expect(!c.liveSignal && c.trackNotice != nil)
            capture.system.append(MeetingsContracts.zeros(0.2), t: 3)
            c.checkTracks()
            #expect(capture.restarted == [.system])
            c.recognitionReady = { true }
            c.recognitionLoading = { false }
            actor Attempts {
                var count = 0
                func transcribe(_ response: Response) async throws -> String {
                    count += 1
                    switch response {
                    case .retry:
                        if count == 1 { throw MeetingsError.noTranscript }
                        return "Ja."
                    case .empty: return "  "
                    case .timeout:
                        try await Task.sleep(for: .seconds(60))
                        return "Zu spät"
                    }
                }
            }
            let attempts = Attempts()
            c.chunkLimitMS = response == .timeout ? 80 : 5000
            c.transcribe = { _ in try await attempts.transcribe(response) }
            await c.stop()
            let id = try #require(c.meeting?.id)
            let saved = try #require(c.archiveStore.meeting(id))
            #expect(c.transcribeCalls == 2)
            #expect(saved.markers.contains { $0.detail.hasPrefix("Systemton fehlt") })
            #expect(saved.markers.contains(where: MeetingAudioRecovery.isOpenGap) == (response != .retry))
            #expect(saved.segments.map(\.text) == (response == .retry ? ["Ja."] : []))
            #expect(saved.cachedSummary != nil)
        }
    }
}
