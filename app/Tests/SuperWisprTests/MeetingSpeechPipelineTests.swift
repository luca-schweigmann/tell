import Foundation
import Testing
import TellCore
import TellMeetings
@testable import SuperWispr

/// Ohne Modell prüft derselbe Weg digitale Stille. Mit scripts/test-meeting-speech.sh
/// laufen zusätzlich beide synthetischen Stimmen durch die lokale Spracherkennung.
@Suite(.serialized)
struct MeetingSpeechPipelineTests {
    @Test func noiseWithoutSpeech() async throws {
        let unavailable = LocalSTT(fallbackCandidates: { [] })
        let path = ProcessInfo.processInfo.environment["TELL_MEETING_SPEECH"]
        let stt = LocalSTT(fallbackCandidates: { [] })
        if let path {
            let root = URL(fileURLWithPath: path)
            try await stt.load(modelDir: root.appendingPathComponent("parakeet-ultra"))
            let short = try WavReader.read16kMono(root.appendingPathComponent("short.wav").path)
            let pcm = short + Array(repeating: 0, count: 16_000)
            #expect(SpeechGate.features(pcm).longestRun < SpeechGate.minSeconds)
            let answer = try await stt.transcribeMeeting(pcm, glossary: .init())
            #expect(["ja", "yeah"].contains(answer.lowercased().trimmingCharacters(in: .punctuationCharacters)))
        }
        var seed: UInt32 = 17
        func noise(_ amplitude: (Int) -> Int) -> [Int16] {
            (0..<48_000).map { i in
                seed = 1_664_525 &* seed &+ 1_013_904_223
                return Int16((Int(seed >> 16) - 32_768) * amplitude(i) / 32_768)
            }
        }
        var clips: [[Int16]] = []
        for level in [900, 1800, 3600] {
            clips.append(noise { _ in level })
            clips.append(noise { $0 % 4_000 < 240 ? 9_000 : level })
        }
        // Je 20 ms pro Rahmen. Taste drücken/loslassen, 100-ms-Impuls, schwankender Lüfter.
        let typing = noise { [0, 4].contains($0 / 320 % 20) ? 8_000 : 300 }
        let burst = noise { (50..<55).contains($0 / 320) ? 6_000 : 300 }
        let fan = noise { i in
            let frame = i / 320 % 40
            return frame < 13 ? 3_500 - abs(frame - 6) * 300 : 300
        }
        #expect([typing, burst, fan].map { SpeechGate.features($0).longestRun } == [0.10, 0.10, 0.26])
        for pcm in clips + [typing, burst, fan] {
            try #require(!PauseCutter().isSilent(pcm))
            do {
                _ = try await unavailable.transcribeMeeting(pcm, glossary: .init())
                Issue.record("Ein fehlender Decoder darf nicht als geprüfte Stille gelten")
            } catch LocalSTT.STTError.notReady {}
            if path != nil {
                do {
                    let text = try await stt.transcribeMeeting(pcm, glossary: .init())
                    #expect(text.isEmpty)
                } catch MeetingsError.noTranscript {
                    Issue.record("Textlücke durch Rauschen, längste Pegelspitze \(SpeechGate.features(pcm).longestRun) s")
                }
            }
        }
        if path != nil {
            let sustained = noise { (50..<71).contains($0 / 320) ? 6_000 : 300 }
            do {
                _ = try await stt.transcribeMeeting(sustained, glossary: .init())
                Issue.record("Anhaltender Sprachpegel ohne Text braucht eine sichtbare Lücke")
            } catch MeetingsError.noTranscript {}
        }
    }

    @Test(arguments: [MeetingPrivacyProfile.point, .kunde, .privat])
    func interruptedMeeting(profile: MeetingPrivacyProfile) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = InMemoryJournalKey()
        func archive() -> MeetingArchive { MeetingArchive(dir: root, keys: keys) }
        let writer = MeetingJournalWriter()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let consent = ConsentRecord(mode: .consentAudio, givenAt: start, by: .chat)
        var m = Meeting(id: "dualtrack01", title: "Planung", startedAt: start, profile: profile,
                        consent: consent, owner: Attendee(name: "Du"))
        try #require(archive().begin(m))
        let audio = root.appendingPathComponent("audio")
        let dir = MeetingAudioRecovery.directory(m, audioRoot: audio)
        let fixture = ProcessInfo.processInfo.environment["TELL_MEETING_SPEECH"].map { URL(fileURLWithPath: $0) }
        let silence = [Int16](repeating: 0, count: 16_000)
        let tracks = try MeetingAudioRecovery.tracks.map { track in
            let sink = try ConsentAudioSink(directory: dir.appendingPathComponent(track), consent: consent)
            sink.append(silence, t: 0)
            return sink
        }
        var swaps = HotSwapTracker()
        swaps.record(.init(track: .microphone, phase: .lost, t: 1), in: &m.markers)
        tracks[0].routeChanged()
        let notes = NoteParagraphs.reconcile([.init(id: nil, text: "Budget pro Stunde")], stamps: [:], now: 2) { "n1" }
        m.notes = NoteParagraphs.notes(ids: notes.ids, stamps: notes.stamps)
        m.markers.append(.init(kind: .highlight, t: 2, detail: "Budget"))
        writer.enqueue(m, archive: archive())
        swaps.record(.init(track: .microphone, phase: .restored, t: 6), in: &m.markers)
        for (track, sink) in zip(MeetingAudioRecovery.tracks, tracks) {
            let voice = try fixture.map { try WavReader.read16kMono($0.appendingPathComponent("\(track).wav").path) } ?? silence
            sink.append(voice + silence, t: track == "mic" ? 6 : 1)
            sink.checkpoint()
            sink.spool.simulateCrash()
        }
        try #require(writer.saveNow(m, archive: archive()))
        for track in MeetingAudioRecovery.tracks {
            let folder = dir.appendingPathComponent(track)
            try #require(RecordingStore.recoverOrphans(in: folder).count == 1)
            #expect(RecordingStore.recoverOrphans(in: folder).isEmpty)
        }
        let reopened = try #require(archive().recover().first)
        #expect(archive().recover().isEmpty)
        #expect(reopened.profile == profile && reopened.notes == m.notes)
        #expect(reopened.markers.contains { $0.kind == .highlight && $0.t == 2 })
        let stt = LocalSTT(fallbackCandidates: { [] })
        if let fixture {
            try await stt.load(modelDir: fixture.appendingPathComponent("parakeet-ultra"))
        }
        let recognize: MeetingAudioRecovery.Transcribe = { pcm in
            try await stt.transcribeMeeting(pcm, glossary: .init())
        }
        if profile != .privat {
            await #expect(throws: MeetingAudioRecovery.Failure.notOnDevice(profile)) {
                try await MeetingAudioRecovery.retranscribe(reopened, audioRoot: audio, onDevice: false, transcribe: recognize)
            }
        }
        let delta = try await MeetingAudioRecovery.retranscribe(reopened, audioRoot: audio, onDevice: true, transcribe: recognize)
        try #require(delta.failedChunks == 0)
        let done = MeetingAudioRecovery.apply(delta, to: reopened)
        try #require(writer.saveNow(MeetingAudioRecovery.apply(delta, to: done), archive: archive()))
        let saved = try #require(archive().meeting(m.id))
        #expect(!MeetingAudioRecovery.transcriptReady(saved))
        #expect(saved.markers.filter { $0.detail.hasPrefix("Mikrofon fehlt") }.count == 1)
        let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(saved)
        #expect(summary.bullets.map(\.original) == ["Budget pro Stunde"])
        #expect(summary.bullets.first?.typedAtOffset == 2)
        if fixture != nil {
            try #require(saved.segments.count == 2)
            let me = try #require(saved.segments.first { $0.role == .me })
            let them = try #require(saved.segments.first { $0.role == .them })
            #expect(me.t0 >= 6 && me.text.localizedCaseInsensitiveContains("Entwurf"))
            #expect(them.t0 >= 1 && them.t1 < 6 && them.text.localizedCaseInsensitiveContains("Budget"))
            let claim = try #require(summary.bullets.first?.claims.first)
            #expect(claim.evidence.first?.segmentId == them.id)
            #expect(claim.text.contains("50") || claim.text.lowercased().contains("fünfzig"))
            #expect(NumberGuard.verify(claim, segments: saved.segments).isEmpty)
            #expect(summary.todos.contains { $0.speakerId == me.attribution.speakerId })
            var invention = claim
            invention.text = "Budget 999 Euro"
            #expect(!NumberGuard.verify(invention, segments: saved.segments).isEmpty)
        } else {
            #expect(saved.segments.isEmpty && summary.todos.isEmpty && delta.seconds > 0)
        }
        let output = root.appendingPathComponent("export")
        if profile == .privat {
            let bundle = try GranolaBundleExporter.export(saved, summary: summary, to: output)
            #expect(FileManager.default.fileExists(atPath: bundle.url.appendingPathComponent("summary.md").path))
        } else {
            #expect(archive().exportableMeeting(m.id) == nil)
            #expect(throws: GranolaBundleExporter.ExportError.protectedMeeting) {
                try GranolaBundleExporter.export(saved, summary: summary, to: output)
            }
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
    }
}
