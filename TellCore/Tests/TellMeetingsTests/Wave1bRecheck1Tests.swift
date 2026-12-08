import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

/// Welle 1b, Astra Re-Check #1: Nachtragen ohne Lückenmarke, unsicherer Altdaten-Rest, Belegwiedergabe über die Zeitachse
@Suite("Welle 1b · Astra Re-Check #1: Nachtragen und Belegwiedergabe")
struct Wave1bRecheck1Tests {
    typealias W = WeakHardwareMeetingsTests

    /// fünfmal 4 s Ton + 2 s Stille auf der Mikrofonspur, kein Transkript, keine Marke
    static func emptyMeeting(_ id: String, root: URL) throws -> Meeting {
        let m = W.audioMeeting(id)
        var mic: [Int16] = []
        for _ in 0..<5 { mic += W.tone(4, amp: 6_000) + W.silence(2) }
        try W.writeTracks(root, m, mic: mic, system: nil)
        return m
    }

    @Test("Leeres Transkript ohne Marke: gescheitertes Stück bekommt eine offene Marke je Spur, Knopf bleibt, zweiter Lauf schließt sie")
    func failedChunkWithoutMarkerStaysOpen() async throws {
        let root = W.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let m = try Self.emptyMeeting("emptyfail1", root: root)
        let audio = MeetingAudioRecovery.summary(m, audioRoot: root)
        #expect(m.markers.isEmpty && MeetingAudioRecovery.canRecover(m, audio: audio))
        let n = WHCounter()
        let r = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true) { _ in
            n.add()
            if n.value == 2 { throw CocoaError(.featureUnsupported) }
            return "Gesagt."
        }
        #expect(r.failedChunks == 1 && !r.added.isEmpty && r.resolved.isEmpty)
        #expect(r.opened.count == 1)
        let marker = try #require(r.opened.first)
        #expect(MeetingAudioRecovery.isOpenGap(marker) && MeetingAudioRecovery.track(of: marker) == "mic")
        #expect(marker.detail.hasSuffix("(Erkennung im Audio fehlgeschlagen)"))
        let partly = MeetingAudioRecovery.apply(r, to: m)
        #expect(!partly.segments.isEmpty && partly.markers == [marker])
        #expect(MeetingAudioRecovery.canRecover(partly, audio: audio), "Text liegt vor, der Rest bleibt nachholbar")

        let again = try await MeetingAudioRecovery.retranscribe(partly, audioRoot: root, onDevice: true) { _ in "Rest." }
        #expect(again.resolved == [marker] && again.opened.isEmpty)
        let done = MeetingAudioRecovery.apply(again, to: partly)
        #expect(!MeetingAudioRecovery.canRecover(done, audio: audio))
    }

    @Test("Leeres Transkript ohne Marke, Lauf abgebrochen: der unbearbeitete Rest wird als offene Marke geführt und später nachgeholt")
    func cancelledRunWithoutMarkerStaysOpen() async throws {
        let root = W.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let m = try Self.emptyMeeting("emptycanc1", root: root)
        let audio = MeetingAudioRecovery.summary(m, audioRoot: root)
        let n = WHCounter()
        let r = try await Task {
            try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true) { _ in
                n.add()
                if n.value == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                return "Teil \(n.value)"
            }
        }.value
        #expect(r.cancelled && r.added.count == 2)
        #expect(r.opened.count == 1 && r.opened.first?.detail.hasSuffix("(Nachtragen abgebrochen)") == true)
        let lastAdded = r.added.map(\.t1).max() ?? 0
        #expect((r.opened.first?.t ?? 0) >= lastAdded - 0.01 && (r.opened.first?.t ?? 99) < lastAdded + 2.5, "Rest beginnt hinter dem Erkannten")
        #expect(MeetingAudioRecovery.gapEnd(r.opened.first?.detail ?? "") ?? 0 >= 29, "Rest reicht bis zum Ende des Audios")
        let partly = MeetingAudioRecovery.apply(r, to: m)
        #expect(MeetingAudioRecovery.canRecover(partly, audio: audio), "Knopf bleibt")

        let rest = try await MeetingAudioRecovery.retranscribe(partly, audioRoot: root, onDevice: true) { _ in "Rest." }
        let done = MeetingAudioRecovery.apply(rest, to: partly)
        #expect(rest.resolved == r.opened && rest.opened.isEmpty && !rest.cancelled)
        #expect(done.segments.count == partly.segments.count + rest.added.count && !MeetingAudioRecovery.canRecover(done, audio: audio))
    }

    @Test("Alt-WAV ohne Zeitachse nach Geräteausfall: Absturz- und Lückenmarke im unsicheren Rest bleiben offen, davor wird geschlossen")
    func uncertainLegacyTailNeverResolves() async throws {
        let root = W.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let outage = TimelineMarker(kind: .gap, t: 3, detail: "Mikrofon fehlt von 00:03 bis 00:08 (Gerätewechsel)")
        let early = TimelineMarker(kind: .gap, t: 0, detail: "Text fehlt von 00:00 bis 00:02" + MeetingAudioRecovery.gapLabel(.microphone))
        let late = TimelineMarker(kind: .gap, t: 10, detail: "Text fehlt von 00:10 bis 00:12" + MeetingAudioRecovery.gapLabel(.microphone))
        let crash = TimelineMarker(kind: .gap, t: 5, detail: MeetingArchive.recoveredMarker)
        let m = W.audioMeeting("legacyunc1", markers: [outage, early, late, crash])
        try W.writeTracks(root, m, mic: W.tone(20, amp: 6_000), system: nil)   // Alt-WAV: kein timeline.json
        let r = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true) { _ in "Gesagt." }
        #expect(r.uncertainAfter == 3)
        #expect(r.added.allSatisfy { $0.t1 <= 3.01 }, "im unsicheren Rest nichts eingetragen")
        #expect(r.resolved == [early], "nur die Marke vor dem Ausfall gilt als nachgetragen")
        let out = MeetingAudioRecovery.apply(r, to: m)
        #expect(out.markers.first { $0.t == 5 }?.detail == MeetingArchive.recoveredMarker, "Absturz-Ende bleibt offen")
        #expect(out.markers.first { $0.t == 10 }?.detail == late.detail)
        #expect(MeetingAudioRecovery.canRecover(out, audio: MeetingAudioRecovery.summary(m, audioRoot: root)))
        // gleicher Fall mit Zeitachse: kein unsicherer Rest, alles wird geschlossen
        var audio = try TrackAudio(files: MeetingAudioRecovery.files(audioDirectory: MeetingAudioRecovery.directory(m, audioRoot: root))["mic"] ?? [])
        #expect(audio.uncertain == nil)
        audio.clipLegacy(after: 3)
        #expect(audio.uncertain.map { $0.0 == 3 && abs($0.1 - 20) < 0.01 } == true && abs(audio.end - 3) < 0.01)
    }

    @Test("Belegwiedergabe: Meeting-Sekunde wird über timeline.json in die WAV-Position umgerechnet (Abschnitt, Ausfall, Altdaten)")
    func locateMapsMeetingTimeToFile() throws {
        let root = W.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let m = W.audioMeeting("locate0001")
        let dir = MeetingAudioRecovery.directory(m, audioRoot: root).appendingPathComponent("mic", isDirectory: true)
        let sink = try ConsentAudioSink(directory: dir, consent: m.consent)
        let block = W.tone(0.5, amp: 6_000)
        for i in 0..<6 { sink.append(block, t: Double(i) * 0.5) }          // Abschnitt 1: 0 bis 3 s
        for i in 0..<6 { sink.append(block, t: 20 + Double(i) * 0.5) }     // Abschnitt 2: ab 20 s, in der Datei ab 3 s
        let wav = try #require(sink.finalize())
        func at(_ t: Double) -> Double? { MeetingAudioRecovery.locate(m, track: "mic", at: t, audioRoot: root)?.offset }
        #expect(abs((at(1.5) ?? -1) - 1.5) < 0.001)
        #expect(abs((at(21) ?? -1) - 4) < 0.001, "21 s Meeting = 4 s in der Datei, nicht 21 s")
        #expect(abs((at(10) ?? -1) - 3) < 0.001, "im Ausfall: Beginn des nächsten Abschnitts")
        #expect(MeetingAudioRecovery.locate(m, track: "mic", at: 21, audioRoot: root)?.url.lastPathComponent == wav.lastPathComponent)
        #expect(MeetingAudioRecovery.locate(m, track: "system", at: 21, audioRoot: root) == nil)

        // Altdaten ohne Zeitachse: Dateien ab 0 aneinander, die Position liegt in der zweiten Datei
        let legacy = W.audioMeeting("locate0002")
        let ldir = MeetingAudioRecovery.directory(legacy, audioRoot: root).appendingPathComponent("mic", isDirectory: true)
        try FileManager.default.createDirectory(at: ldir, withIntermediateDirectories: true)
        _ = try WavWriter.write(samples: W.tone(5, amp: 6_000), to: ldir.appendingPathComponent("rec-a.wav"))
        let second = try WavWriter.write(samples: W.tone(5, amp: 6_000), to: ldir.appendingPathComponent("rec-b.wav"))
        let hit = MeetingAudioRecovery.locate(legacy, track: "mic", at: 7, audioRoot: root)
        #expect(hit?.url.lastPathComponent == second.lastPathComponent && abs((hit?.offset ?? -1) - 2) < 0.001)
    }
}
