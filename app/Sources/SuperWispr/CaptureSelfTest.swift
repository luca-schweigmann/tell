@preconcurrency import AVFoundation
import Foundation
import TellCore

/// Aufnahme-Pfad ohne Mikrofon: Puffer direkt einspeisen, Formatwechsel simulieren, Spool gegen Samples prüfen.
@MainActor
enum CaptureSelfTest {
    static func buffer(rate: Double, channels: AVAudioChannelCount, frames: Int, phase: inout Double) -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames))!
        b.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            let v = Float(sin(phase) * 0.3)
            for c in 0..<Int(channels) { b.floatChannelData![c][i] = v }
            phase += 2 * Double.pi * 330 / rate
            _ = i
        }
        return b
    }

    static func run(report: (String, Bool, String) -> Void) async {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sw-cap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1) 1 s @48 kHz mono -> Formatwechsel 1 s @44,1 kHz stereo -> 0,5 s @16 kHz mono
        do {
            let cap = AudioCapture()
            let sp = try RecordingSpool(directory: dir)
            try cap.begin(spool: sp, usePreRoll: false, startEngine: false)
            var ph = 0.0
            for _ in 0..<10 { cap.ingest(buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &ph)) }
            for _ in 0..<10 { cap.ingest(buffer(rate: 44_100, channels: 2, frames: 4_410, phase: &ph)) }
            for _ in 0..<5 { cap.ingest(buffer(rate: 16_000, channels: 1, frames: 1_600, phase: &ph)) }
            let got = await cap.end(tailMs: 0)
            let url = sp.finalize()
            let file = url.flatMap { try? WavReader.read16kMono($0.path) } ?? []
            let expected = 40_000
            let lost = expected - got.count
            report("Aufnahme: Formatwechsel mitten im Strom, nichts verloren, Spool == Samples",
                   abs(lost) <= 64 && file == got && url?.pathExtension == "wav",
                   "erwartet \(expected), bekommen \(got.count) (Δ \(lost)), Datei \(file.count) Samples")
        } catch { report("Aufnahme: Formatwechsel", false, "\(error)") }

        // 2) Vorpuffer: läuft die Engine schon, beginnt das Diktat 300 ms früher
        do {
            let cap = AudioCapture()
            cap.simulateRunning = true
            var ph = 0.0
            for _ in 0..<20 { cap.ingest(buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &ph)) }   // 2 s Leerlauf
            let pre = try cap.begin(spool: nil, usePreRoll: true, startEngine: false)
            cap.ingest(buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &ph))
            let got = cap.cancel()
            report("Vorpuffer: 300 ms vor dem Tastendruck vorangestellt", pre == 4_800 && abs(got.count - 6_400) <= 64 && cap.availablePreRollMs >= 990,
                   "Vorpuffer \(pre) Samples, gesamt \(got.count), Ring \(cap.availablePreRollMs) ms")
        } catch { report("Vorpuffer", false, "\(error)") }

        // 2b) Neues Diktat während des Nachlaufs: keins klaut dem anderen Samples
        do {
            let cap = AudioCapture()
            cap.simulateRunning = true
            var ph = 0.0
            try cap.begin(spool: nil, usePreRoll: false, startEngine: false)
            for _ in 0..<5 { cap.ingest(buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &ph)) }   // 0,5 s
            async let first = cap.end(tailMs: 200)
            try? await Task.sleep(for: .milliseconds(50))
            try cap.begin(spool: nil, usePreRoll: false, startEngine: false)                         // während Nachlauf
            for _ in 0..<10 { cap.ingest(buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &ph)) }  // 1 s
            let a = await first
            let b = cap.cancel()
            report("Nachlauf: neues Diktat während des alten bleibt getrennt", abs(a.count - 8_000) <= 400 && abs(b.count - 16_000) <= 400,
                   "erstes \(a.count), zweites \(b.count)")
        } catch { report("Nachlauf", false, "\(error)") }

        // 3) Spool schreibt während der Aufnahme (nicht erst am Ende) und überlebt einen Absturz
        do {
            let sp = try RecordingSpool(directory: dir)
            sp.append([Int16](repeating: 1000, count: 32_000))
            try? await Task.sleep(for: .milliseconds(1_300))
            let size = (try? sp.partURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            // läuft die Aufnahme noch, hält sie die Sperre: ein zweiter Start darf sie nicht anfassen
            let whileLive = RecordingStore.recoverOrphans(in: dir)
            // „Absturz“: Spool nie finalisiert (Prozessende gibt die Sperre frei) -> beim Start retten
            sp.simulateCrash()
            let rescued = RecordingStore.recoverOrphans(in: dir)
            let audio = rescued.first.flatMap { try? WavReader.read16kMono($0.path) }
            let mode = rescued.first.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.posixPermissions] as? NSNumber }?.intValue
            let dmode = ((try? FileManager.default.attributesOfItem(atPath: dir.path))?[.posixPermissions] as? NSNumber)?.intValue
            report("Spool: schreibt laufend, Absturz-Rest wird gerettet (0600, Ordner 0700)",
                   size == 44 + 64_000 && whileLive.isEmpty && rescued.count == 1 && audio?.count == 32_000 && mode == 0o600 && dmode == 0o700,
                   "Datei nach 1,3 s \(size) B, gerettet \(rescued.count), \(audio?.count ?? -1) Samples")
        } catch { report("Spool", false, "\(error)") }

        // 4) Aufbewahrung: neueste 20, nichts > 7 Tage, erledigte erst ab Platz 6
        do {
            let now = Date()
            let recs = (0..<25).map { i in
                RecordingStore.Recording(url: URL(fileURLWithPath: "/tmp/r\(i).wav"), date: now.addingTimeInterval(Double(-i) * 3600),
                                         seconds: 5, done: i % 2 == 0)
            } + [RecordingStore.Recording(url: URL(fileURLWithPath: "/tmp/old.wav"), date: now.addingTimeInterval(-8 * 86_400), seconds: 5, done: false)]
            let del = Set(RecordingStore.toDelete(recs, now: now).map(\.url.lastPathComponent))
            let keepsNewestDone = !del.contains("r0.wav") && !del.contains("r4.wav")
            let dropsOldDone = del.contains("r6.wav") && !del.contains("r7.wav")
            // nicht zugestellte nie nach Anzahl (r21, r23 bleiben), nur nach Alter oder 8-h-Grenze
            let undeliveredKept = !del.contains("r21.wav") && !del.contains("r23.wav") && del.contains("old.wav")
            let big = [RecordingStore.Recording(url: URL(fileURLWithPath: "/tmp/a.wav"), date: now, seconds: 5 * 3600, done: false),
                       RecordingStore.Recording(url: URL(fileURLWithPath: "/tmp/b.wav"), date: now.addingTimeInterval(-60), seconds: 4 * 3600, done: false)]
            let bigDel = RecordingStore.toDelete(big, now: now).map(\.url.lastPathComponent)
            report("Aufbewahrung: erledigte nach Platz 5 weg; nicht zugestellte nie nach Anzahl, nur 7 Tage oder > 8 h (älteste zuerst)",
                   keepsNewestDone && dropsOldDone && undeliveredKept && bigDel == ["b.wav"], "\(del.count) zu löschen, Grenze → \(bigDel)")
        }

        // 5) Textspeicher: 0600, höchstens 200 (+20 Puffer), letzter Eintrag nach „Neustart“ lesbar
        do {
            let url = dir.appendingPathComponent("dictations.jsonl")
            let st = DictationStore(url: url)
            for i in 0..<230 {
                st.append(.init(ts: Double(i), raw: "roh \(i)", text: "Text \(i)", app: nil, mode: nil, stt: nil, recording: nil, status: "pending"))
            }
            let reopened = DictationStore(url: url)
            let n = reopened.all().count
            let mode = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue
            report("Textspeicher: begrenzt, 0600, letzter Eintrag nach Neustart", n <= 220 && n >= 200 && reopened.last()?.text == "Text 229" && mode == 0o600,
                   "\(n) Einträge, letzter \(reopened.last()?.text ?? "-")")
        }
    }
}
