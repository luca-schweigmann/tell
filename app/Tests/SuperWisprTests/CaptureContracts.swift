@testable import SuperWispr
@preconcurrency import AVFoundation
import Foundation
import TellCore

/// Aufnahme-Pfad ohne Mikrofon: Puffer direkt einspeisen, Formatwechsel simulieren, Spool gegen Samples prüfen.
@MainActor
enum CaptureContracts {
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

    static func silence(rate: Double, frames: Int) -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames))!
        b.frameLength = AVAudioFrameCount(frames)
        b.floatChannelData![0].update(repeating: 0, count: frames)
        return b
    }

    static func run(report: (String, Bool, String) -> Void) async {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sw-cap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1) 1 s @48 kHz mono -> Formatwechsel 1 s @44,1 kHz stereo -> 0,5 s @16 kHz mono
        do {
            let cap = AudioCapture(observeDevices: false)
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
            let cap = AudioCapture(observeDevices: false)
            cap.simulateRunning = true
            var ph = 0.0
            for _ in 0..<20 { cap.ingest(buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &ph)) }   // 2 s Leerlauf
            let before = cap.availablePreRollMs
            let pre = try cap.begin(spool: nil, usePreRoll: true, startEngine: false)
            cap.ingest(buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &ph))
            let got = cap.cancel()
            report("Vorpuffer: 300 ms vor dem Tastendruck vorangestellt", pre == 4_800 && abs(got.count - 6_400) <= 64 && before >= 990 && cap.availablePreRollMs == 0,
                   "Vorpuffer \(pre) Samples, gesamt \(got.count), Ring vorher \(before) ms, danach \(cap.availablePreRollMs) ms")
        } catch { report("Vorpuffer", false, "\(error)") }

        // 2c) Leerlauf-Vorpuffer ohne Konverter: warmer Eingang (48 kHz stereo, 10-ms-Puffer wie CoreAudio) rechnet nichts
        //     um; erst der Tastendruck rechnet einmal die letzten 300 ms um. Ratenwechsel leert den Roh-Ring.
        do {
            let cap = AudioCapture(observeDevices: false)
            cap.simulateRunning = true
            var ph = 0.0
            for _ in 0..<150 { cap.ingest(buffer(rate: 48_000, channels: 2, frames: 480, phase: &ph)) }   // 1,5 s Leerlauf
            let idle = cap.conversionCounts
            let idleMs = cap.availablePreRollMs
            let pre = try cap.begin(spool: nil, usePreRoll: true, startEngine: false)
            let afterBegin = cap.conversionCounts
            cap.ingest(buffer(rate: 48_000, channels: 2, frames: 480, phase: &ph))
            let rec = cap.conversionCounts
            let got = cap.cancel()
            // Inhalt stimmt: Sinus 0,3 → RMS ≈ 0,212 · 32768 ≈ 6950 (Stereo gemittelt, nicht verdoppelt)
            let head = got.prefix(pre)
            let rms = head.isEmpty ? 0 : (head.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(head.count)).squareRoot()
            cap.ingest(buffer(rate: 44_100, channels: 1, frames: 441, phase: &ph))   // Ratenwechsel im Leerlauf
            let afterSwitch = cap.availablePreRollMs
            let ok = idle.live == 0 && idle.preRoll == 0 && idleMs >= 990 && pre == 4_800 && afterBegin.preRoll == 1
                && afterBegin.live == 0 && rec.live == 1 && abs(got.count - 4_960) <= 64 && abs(rms - 6_950) < 700
                && afterSwitch == 10 && cap.conversionCounts.live == 1
            report("Vorpuffer im Leerlauf: 0 Konverter-Läufe je Puffer, 1 Umrechnung beim Tastendruck, Ratenwechsel leert",
                   ok, "Leerlauf \(idle.live)/\(idle.preRoll) Läufe, Ring \(idleMs) ms, Vorpuffer \(pre) (RMS \(Int(rms))), "
                       + "Start \(afterBegin.live)/\(afterBegin.preRoll), Aufnahme \(rec.live), gesamt \(got.count), nach Wechsel \(afterSwitch) ms")
        } catch { report("Vorpuffer im Leerlauf", false, "\(error)") }

        // 2b) Neues Diktat während des Nachlaufs: keins klaut dem anderen Samples
        do {
            let cap = AudioCapture(observeDevices: false)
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

        // 2d) Rücken an Rücken: B startet während A's Nachlauf. A's Konverter-Filterrest landet in A (Samples und Spool),
        //     nichts davon in B; B beginnt mit frischem Konverter. A spricht (Sinus), B schweigt: jedes Sample von A in
        //     B wäre laut. `simulateRunning` lässt `end()` den Nachlauf wirklich abwarten, A wird also echt geparkt.
        do {
            let cap = AudioCapture(observeDevices: false)
            cap.simulateRunning = true
            let spA = try RecordingSpool(directory: dir), spB = try RecordingSpool(directory: dir)
            var ph = 0.0
            try cap.begin(spool: spA, usePreRoll: false, startEngine: false)
            let genA = cap.recordingGeneration
            for _ in 0..<5 { cap.ingest(buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &ph)) }   // 0,5 s Sprache
            let t0 = Date()
            async let first = cap.end(tailMs: 300, generation: genA)
            try? await Task.sleep(for: .milliseconds(50))
            try cap.begin(spool: spB, usePreRoll: false, startEngine: false)                         // während Nachlauf
            let genB = cap.recordingGeneration
            for _ in 0..<10 { cap.ingest(silence(rate: 48_000, frames: 4_800)) }                       // 1 s Stille
            let a = await first
            let waited = Date().timeIntervalSince(t0)
            let b = cap.cancel()
            let fileA = spA.finalize().flatMap { try? WavReader.read16kMono($0.path) } ?? []
            let fileB = spB.finalize().flatMap { try? WavReader.read16kMono($0.path) } ?? []
            let leak = b.prefix(320).map { abs(Int($0)) }.max() ?? 0
            let ok = waited >= 0.25 && genA != genB && abs(a.count - 8_000) <= 2 && abs(b.count - 16_000) <= 2
                && leak <= 8 && fileA == a && fileB == b
            report("Rücken an Rücken: Konverter-Rest von A bleibt in A (Samples + Spool), B startet ohne Rest",
                   ok, "A \(a.count) (Datei \(fileA.count)), B \(b.count) (Datei \(fileB.count)), Rest von A in B max \(leak), "
                       + "Nachlauf \(Int(waited * 1000)) ms")
        } catch { report("Rücken an Rücken", false, "\(error)") }

        // 2e) Engine-Abbau leert den Roh-Ring: nach Ruhezustand/Gerätewechsel und Neustart mit gleicher Rate wird kein
        //     altes Audio vorangestellt. `RawRing.prepare` belegt vor dem Start vor und leert nur bei Ratenwechsel.
        do {
            let cap = AudioCapture(observeDevices: false)
            cap.simulateRunning = true
            var ph = 0.0
            for _ in 0..<100 { cap.ingest(buffer(rate: 48_000, channels: 1, frames: 480, phase: &ph)) }   // 1 s vor dem Abbau
            let before = cap.availablePreRollMs
            cap.stopEngine()
            let afterStop = cap.availablePreRollMs
            cap.ingest(silence(rate: 48_000, frames: 480))                                              // Neustart, 10 ms
            let afterRestart = cap.availablePreRollMs
            let pre = try cap.begin(spool: nil, usePreRoll: true, startEngine: false)
            let got = cap.cancel()
            let stale = got.prefix(pre).map { abs(Int($0)) }.max() ?? 0
            var ring = RawRing()
            ring.prepare(rate: 48_000)
            let cap0 = ring.capacity, count0 = ring.count
            ring.append(silence(rate: 48_000, frames: 480))
            ring.prepare(rate: 48_000)
            let kept = ring.count
            ring.prepare(rate: 44_100)
            let ringOK = cap0 == 48_000 && count0 == 0 && kept == 480 && ring.count == 0 && ring.capacity == 44_100
            let ok = before >= 990 && afterStop == 0 && afterRestart == 10 && pre <= 160 && stale <= 8 && ringOK
            report("Engine-Abbau leert den Vorpuffer: kein altes Audio nach Neustart, Ring vorbelegt",
                   ok, "vorher \(before) ms, nach Abbau \(afterStop) ms, nach Neustart \(afterRestart) ms, Vorpuffer \(pre) "
                       + "(max \(stale)), Ring vorbelegt \(cap0)/\(count0), gleiche Rate behält \(kept)")
        } catch { report("Engine-Abbau leert den Vorpuffer", false, "\(error)") }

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
