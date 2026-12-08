import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

@Suite("§ 201 StGB: Einwilligung und kein Autostart")
struct ConsentTests {
    @Test("Call-Erkennung schlägt nur vor, startet nie")
    func detectionNeverStarts() {
        var s = MeetingSessionState()
        s.callDetected(MeetingSuggestion(bundleID: "us.zoom.xos", appName: "Zoom"))
        #expect(s.phase == .suggested(MeetingSuggestion(bundleID: "us.zoom.xos", appName: "Zoom")))
        #expect(!s.isRecording)
        s.callDetected(MeetingSuggestion(bundleID: "com.microsoft.teams2", appName: "Teams"))
        #expect(!s.isRecording)
        s.dismissSuggestion()
        #expect(s.phase == .idle)
    }

    @Test("Mit Audio nur mit Einwilligung (Zeitpunkt + Kanal)")
    func consentAudioNeedsConsent() throws {
        var s = MeetingSessionState()
        #expect(throws: MeetingSessionState.StartError.consentMissing) {
            try s.userStarted(consent: ConsentRecord(mode: .consentAudio))
        }
        #expect(!s.isRecording)
        try s.userStarted(consent: ConsentRecord(mode: .consentAudio, givenAt: Date(), by: .chat))
        #expect(s.phase == .recording(mode: .consentAudio))
        #expect(throws: MeetingSessionState.StartError.alreadyRunning) { try s.userStarted(consent: .memoryOnly) }
        s.userStopped()
        #expect(s.phase == .finished)
    }

    @Test("Nur-Text-Modus braucht keine Audio-Einwilligung")
    func memoryOnlyStarts() throws {
        var s = MeetingSessionState()
        try s.userStarted(consent: .memoryOnly)
        #expect(s.phase == .recording(mode: .memoryOnlyTranscript))
    }

    @Test("Ein-Klick-Hinweis sagt die Wahrheit je Modus und Profil")
    func noticeText() {
        let a = ConsentNotice.chatText(mode: .memoryOnlyTranscript, profile: .point)
        #expect(a.contains("kein Audio gespeichert") && a.contains("nichts geht in eine Cloud"))
        let b = ConsentNotice.chatText(mode: .consentAudio, profile: .genai)
        #expect(b.contains("aufnehmen") && b.contains("gelöscht") && !b.contains("nichts geht in eine Cloud"))
    }

    @Test("Call-Erkennung: nur Apps mit laufendem Mikrofon, nie Tell selbst")
    func detectionPolicy() {
        #expect(CallDetectionPolicy.suggestion(processes: [("us.zoom.xos", false)], selfBundleID: nil) == nil)
        #expect(CallDetectionPolicy.suggestion(processes: [("com.tell.app", true), ("us.zoom.xos", true)], selfBundleID: "com.tell.app")?.appName == "Zoom")
        #expect(CallDetectionPolicy.suggestion(processes: [("com.example.random", true)], selfBundleID: nil) == nil)
    }
}

@Suite("Audio nur im RAM / Einwilligungs-Spool")
struct AudioSinkTests {
    @Test("RAM-Puffer gibt Blöcke heraus und überschreibt sie")
    func blocks() throws {
        let b = MemoryOnlyAudioBuffer(blockSeconds: 1)
        b.append([Int16](repeating: 7, count: 16_000 + 4_000), t: 5)
        let block = try #require(b.takeBlock())
        #expect(block.samples.count == 16_000 && block.t == 5)
        #expect(b.takeBlock() == nil)                          // Rest < 1 Block
        let rest = try #require(b.takeBlock(force: true))
        #expect(rest.samples.count == 4_000 && abs(rest.t - 6) < 1e-9)
        #expect(b.bufferedSeconds == 0 && b.discardedSamples == 20_000)
    }

    @Test("RAM-Puffer hält höchstens zwei Blöcke, auch wenn die Erkennung hängt")
    func cap() {
        let b = MemoryOnlyAudioBuffer(blockSeconds: 1)
        for i in 0..<10 { b.append([Int16](repeating: 1, count: 16_000), t: Double(i)) }
        #expect(b.bufferedSeconds == 2)
        b.purge()
        #expect(b.bufferedSeconds == 0)
    }

    @Test("Nur-Text-Typ hat keinen Dateizugriff (Quelltext-Prüfung)")
    func memoryOnlyHasNoFileAPI() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TellMeetings/AudioSinks.swift")
        let text = try String(contentsOf: src, encoding: .utf8)
        let start = try #require(text.range(of: "public final class MemoryOnlyAudioBuffer"))
        let end = try #require(text.range(of: "public final class ConsentAudioSink"))
        let body = String(text[start.lowerBound..<end.lowerBound]).split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        for api in ["FileManager", "FileHandle", "write(", "URL(", "Data(", "RecordingSpool", "fopen", "NSData"] {
            #expect(!body.contains(api), "MemoryOnlyAudioBuffer nutzt \(api)")
        }
    }

    @Test("Einwilligungs-Spool nur mit gültiger Einwilligung, schreibt in den angegebenen Ordner")
    func consentSink() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tm-consent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: ConsentAudioSink.Failure.self) { try ConsentAudioSink(directory: dir, consent: .memoryOnly) }
        #expect(throws: ConsentAudioSink.Failure.self) { try ConsentAudioSink(directory: dir, consent: ConsentRecord(mode: .consentAudio)) }
        let sink = try ConsentAudioSink(directory: dir, consent: ConsentRecord(mode: .consentAudio, givenAt: Date(), by: .verbal))
        sink.append([Int16](repeating: 3, count: 1600), t: 0)
        let url = try #require(sink.spool.finalize())
        #expect(url.pathExtension == "wav" && url.path.hasPrefix(dir.path))
    }

    @Test("Löschfrist: POINT-Audio nach 2 h weg, frisches bleibt, Protokoll ohne Inhalt")
    func retentionSweep() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("tm-retention-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let now = Date()
        for (name, age) in [("old.wav", 7_300.0), ("old2.wav.part", 9_000.0), ("fresh.wav", 60.0), ("notes.txt", 99_999.0)] {
            let u = dir.appendingPathComponent(name)
            fm.createFile(atPath: u.path, contents: Data([1, 2, 3]))
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: u.path)
        }
        let d = AudioRetention.sweep(directory: dir, profile: .point, meetingTitle: "Teammeeting", now: now)
        #expect(d.files == 2)
        #expect(Set(try fm.contentsOfDirectory(atPath: dir.path)) == ["fresh.wav", "notes.txt"])
        #expect(d.logLine.hasPrefix("2 Audiodateien von Meeting „Teammeeting“ gelöscht"))
    }

    @Test("48 kHz Stereo → 16 kHz Mono Int16")
    func convert() {
        var stereo = [Float](repeating: 0, count: 48_000 * 2)
        for i in 0..<48_000 { stereo[2 * i] = 0.5; stereo[2 * i + 1] = -0.5 + 1.0 }  // L 0,5 · R 0,5
        let mono = stereo.withUnsafeBufferPointer { AudioConvert.downmix(interleaved: $0, channels: 2) }
        #expect(mono.count == 48_000 && abs(mono[100] - 0.5) < 1e-6)
        let r = AudioConvert.resample(mono, from: 48_000)
        #expect(r.count == 16_000 && abs(r[500] - 0.5) < 1e-6)
        #expect(AudioConvert.int16([2, -2, 0.5]) == [32_767, -32_767, 16_383])
    }
}
