@testable import SuperWispr
import Foundation
import TellCore

/// Sprach-Gate und Mikrofonwahl headless: synthetische Signale, Attrappen-Erkennung, eingespeiste Gerätelisten.
@MainActor
enum GateContracts {
    static func noise(_ n: Int, db: Float, seed: UInt64 = 1) -> [Float] {
        var g = SystemRandomNumberGenerator()
        _ = seed
        let a = powf(10, db / 20) * 1.732   // gleichverteilt: RMS = a/√3
        return (0..<n).map { _ in Float.random(in: -a...a, using: &g) }
    }

    /// Silben-artig: 180 ms Klang (Grundton + Obertöne, Hüllkurve) / 140 ms Pause über leisem Rauschen
    static func syllables(seconds: Double, db: Float = -22) -> [Float] {
        let n = Int(seconds * 16_000)
        var x = noise(n, db: -62)
        let amp = powf(10, db / 20) * 1.4
        var start = 1_600
        while start + 2_880 < n {
            let f0 = Float.random(in: 110...190)
            for i in 0..<2_880 {
                let t = Float(i) / 16_000, env = sinf(Float.pi * Float(i) / 2_880)
                x[start + i] += amp * env * (sinf(2 * .pi * f0 * t) + 0.5 * sinf(4 * .pi * f0 * t) + 0.3 * sinf(6 * .pi * f0 * t)) / 1.8
            }
            start += 2_880 + 2_240
        }
        return x
    }

    static func run(report: (String, Bool, String) -> Void) async {
        // 1) Negative: Stille, Rauschen, Klicks, Bluetooth-artiges Band-Rauschen -> zu
        var clicks = noise(5 * 16_000, db: -65)
        for k in 0..<10 { let p = 4_000 + k * 7_000; for i in 0..<200 { clicks[p + i] += 0.5 * expf(-Float(i) / 25) * (i % 2 == 0 ? 1 : -1) } }
        let negatives: [(String, [Float])] = [
            ("Stille 1 s", [Float](repeating: 0, count: 16_000)),
            ("Stille 0,2 s", [Float](repeating: 0, count: 3_200)),
            ("Rauschen −40 dB 5 s", noise(80_000, db: -40)),
            ("Rauschen −30 dB 30 s", noise(480_000, db: -30)),
            ("Rauschen −60 dB 1 s", noise(16_000, db: -60)),
            ("Klicks 5 s", clicks),
        ]
        let open = negatives.filter { SpeechGate.pre($0.1) == nil }.map(\.0)
        report("Sprach-Gate: Stille, Rauschen (−60…−30 dB), Klicks, 0,2 s → zu", open.isEmpty,
               open.isEmpty ? "\(negatives.count) Fälle" : "offen: \(open)")

        // 2) Positive: silbenartiges Signal 1 s, 3 s und leise (−34 dB) -> offen
        let positives: [(String, [Float])] = [("Silben 1 s", syllables(seconds: 1)), ("Silben 3 s", syllables(seconds: 3)),
                                               ("Silben leise −34 dB", syllables(seconds: 2, db: -34))]
        let shut = positives.compactMap { p in SpeechGate.pre(p.1).map { "\(p.0): \($0)" } }
        report("Sprach-Gate: silbenartige Signale (auch leise) → offen", shut.isEmpty, shut.joined(separator: "; "))

        // 3) Nach der Erkennung: wenige Wörter mit niedriger Konfidenz = Phantom
        let post = SpeechGate.post(text: "Swift.", confidence: 0.45) != nil && SpeechGate.post(text: "Okay.", confidence: 0.55) != nil
            && SpeechGate.post(text: "Das hier.", confidence: 0.855) == nil
            && SpeechGate.post(text: "eins zwei drei vier fünf", confidence: 0.5) == nil
        report("Sprach-Gate: „Swift.“ (0,45) und „Okay.“ (0,55) verworfen, „Das hier.“ (0,86) bleibt", post, "")

        // 4) Pipeline: Gate an = nichts erkannt, kein Modell; Gate aus = Phantom wird eingefügt (alter Zustand)
        do {
            let r = PipelineContracts.Rig()
            let calls = LogBox()
            let phantom: DictationPipeline.LocalTranscribe = { _, _ in
                await MainActor.run { calls.items.append("local") }
                return LocalSTT.Output(text: "Vielen Dank fürs Zuschauen.", ms: 5)
            }
            let hiss = noise(32_000, db: -55).map { Int16(max(-32767, min(32767, $0 * 32767))) }
            var on = r.pipeline(local: phantom); on.speechGate = true
            let a = await on.run(samples: hiss, r.req("x", raw: true))
            let aOK = a.kind == .nothingRecognized && r.pasted.isEmpty && calls.items.isEmpty && r.history.count() == 0
                && a.hudMessage == "Nichts gehört. Aufnahme gesichert." && r.audioKept
            var off = r.pipeline(local: phantom); off.speechGate = false
            let b = await off.run(samples: hiss, r.req("x", raw: true))
            report("Sprach-Gate an: Rauschen → „Nichts gehört“, Aufnahme bleibt, kein Modell; aus: Phantom wird eingefügt",
                   aOK && b.kind == .pasted(.pasted) && r.pasted == ["Vielen Dank fürs Zuschauen."], "an: \(a.kind), aus: \(b.kind)")
        }

        // 5) Kosten: Pegelprüfung auf 2 s und 25 min
        do {
            let short = syllables(seconds: 2), long = noise(25 * 60 * 16_000, db: -50)
            var t = Date(); for _ in 0..<20 { _ = SpeechGate.pre(short) }
            let msShort = Date().timeIntervalSince(t) * 1000 / 20
            t = Date(); _ = SpeechGate.pre(long)
            let msLong = Date().timeIntervalSince(t) * 1000
            report("Sprach-Gate: Kosten wenige ms (2 s Audio), < 300 ms für 25 min", msShort < 5 && msLong < 300,
                   String(format: "2 s: %.2f ms, 25 min: %.0f ms", msShort, msLong))
        }

        // 6) Mikrofonwahl mit eingespeisten Gerätelisten
        let rode = AudioDevices.Device(id: 70, uid: "RODE-PodMic-UID", name: "RØDE PodMic USB", bluetooth: false)
        let airpods = AudioDevices.Device(id: 81, uid: "AirPods-UID", name: "AirPods Pro", bluetooth: true)
        let mac = AudioDevices.Device(id: 90, uid: "BuiltIn-UID", name: "MacBook-Mikrofon", bluetooth: false)
        let both = [rode, airpods, mac]
        let chosen = AudioDevices.resolve(preferredUID: rode.uid, devices: both, systemDefault: airpods)
        let gone = AudioDevices.resolve(preferredUID: rode.uid, devices: [airpods, mac], systemDefault: airpods, avoidBluetooth: true)
        let system = AudioDevices.resolve(preferredUID: "", devices: both, systemDefault: airpods)
        // RØDE kommt mit neuer AudioDeviceID zurück: die UID zählt
        let back = AudioDevices.resolve(preferredUID: rode.uid, devices: [airpods, AudioDevices.Device(id: 99, uid: rode.uid, name: rode.name, bluetooth: false)],
                                        systemDefault: airpods)
        let ok = chosen == .init(device: rode, fellBack: false) && chosen.overrideID == 70
            && gone == .init(device: mac, fellBack: true, avoidedBluetooth: airpods) && gone.overrideID == 90 && gone.device?.bluetooth == false
            && system == .init(device: airpods, fellBack: false) && system.overrideID == 81
            && back.device?.id == 99 && !back.fellBack && chosen.device?.bluetooth == false
        report("Mikrofon: gewähltes per UID, fehlt → Built-in statt Bluetooth (Rückfall), kommt mit neuer ID zurück; Bluetooth-Regel nach benutztem Gerät",
               ok, "gewählt \(chosen.device?.name ?? "-"), fehlt → \(gone.device?.name ?? "-"), zurück → ID \(back.device?.id ?? 0)")

        // 7) Umschalten nie mitten in der Aufnahme
        let sw = [
            AudioCapture.switchAction(running: true, recording: true, activeUID: airpods.uid, wantUID: rode.uid, stayWarm: true),
            AudioCapture.switchAction(running: true, recording: false, activeUID: airpods.uid, wantUID: rode.uid, stayWarm: true),
            AudioCapture.switchAction(running: true, recording: false, activeUID: airpods.uid, wantUID: rode.uid, stayWarm: false),
            AudioCapture.switchAction(running: true, recording: false, activeUID: rode.uid, wantUID: rode.uid, stayWarm: true),
            AudioCapture.switchAction(running: false, recording: false, activeUID: nil, wantUID: rode.uid, stayWarm: true),
        ]
        report("Mikrofon: Wechsel während der Aufnahme erst danach, sonst sofort (warm) bzw. Engine aus",
               sw == [.afterRecording, .rebuild, .stop, .none, .none], "\(sw)")
    }
}
