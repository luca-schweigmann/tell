#if DEBUG || TELL_DEV
import AppKit
import AVFoundation
import TellCore

/// `Tell --tempo <clips.jsonl> --out <zeilen.jsonl> [--cohere] [--limit N]`: Loslassen bis Text im Feld, in Echtzeit.
///
/// Derselbe Weg wie `AppController.finishRecording`: `AudioCapture` (Puffer digital eingespeist, kein Mikrofon),
/// Vor-Erkennung, adaptiver Nachlauf, WAV-Abschluss parallel, `DictationPipeline` mit Speichern vor dem Einfügen,
/// Übergabe über ein privates Pasteboard und ⌘V-Weg ins eigene Textfeld, Rücklesen mit `DeliveryProbe`.
/// Nicht drin: Event-Tap, HUD, Töne und der Weg von ⌘V in eine fremde App.
///
/// Zeile je Clip: {"id","wav","ref","release_ms"}; losgelassen wird bei `release_ms`, danach läuft der Ton weiter.
/// `SUPERWISPR_HOME` muss gesetzt sein, die Ausgabe enthält nur synthetische Texte.
@MainActor
enum TempoProbe {
    struct Clip: Decodable { var id: String; var wav: String; var ref: String; var release_ms: Int }

    static func run(args: [String]) async -> Int32 {
        guard ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]?.isEmpty == false else { print("SUPERWISPR_HOME fehlt"); return 2 }
        guard let path = args.first, let out = SuperWisprHome.arg("--out", in: args),
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { print("Nutzung: --tempo <clips.jsonl> --out <datei>"); return 2 }
        let limit = SuperWisprHome.arg("--limit", in: args).flatMap(Int.init) ?? .max
        let clips = text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Clip.self, from: Data($0.utf8)) }.prefix(limit)
        guard let profile = await prepare(cohere: args.contains("--cohere")) else { return 1 }
        print("Clips \(clips.count), Pause \(profile.pauseFrames * 10) ms, Takt \(profile.pollMs) ms, Abstand \(Int(profile.minInterval * 1000)) ms")
        let rig = Rig(profile: profile)
        var lines: [String] = []
        for (i, clip) in clips.enumerated() {
            guard let pcm = try? WavReader.read16kMono(clip.wav) else { print("nicht lesbar: \(clip.id)"); return 1 }
            guard let row = await rig.dictate(id: clip.id, pcm: pcm, release: clip.release_ms * 16) else { print("Aufnahme fehlgeschlagen"); return 1 }
            guard i > 0 else { continue }   // erster Lauf wärmt an
            var r = row
            r["ref"] = clip.ref
            lines.append(LatencyGate.json(r))
        }
        do { try (lines.joined(separator: "\n") + "\n").write(toFile: out, atomically: true, encoding: .utf8) } catch { print("\(error)"); return 1 }
        print("geschrieben: \(lines.count)")
        return 0
    }

    /// Modell laden wie die App; nil = nicht ladbar
    static func prepare(cohere: Bool) async -> SpeculationProfile? {
        var profile = SpeculationProfile.standard
        let t0 = ProcessInfo.processInfo.systemUptime
        do {
            if cohere {
                await LocalSTT.shared.configure(engine: { CohereConfig(engine: .cohereNano) })
                guard let backend = await LocalSTT.shared.prepareEngine() else { print("Cohere lädt nicht"); return nil }
                profile = .forBackend(backend)
            } else { try await LocalSTT.shared.loadPreferred() }
        } catch { print("Modell lädt nicht: \(error.localizedDescription)"); return nil }
        print("Modell geladen in \(Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)) ms: \(await LocalSTT.shared.describe())")
        let env = ProcessInfo.processInfo.environment
        if let v = env["SUPERWISPR_SPEC_PAUSE_MS"].flatMap(Int.init), v >= 50 { profile.pauseFrames = v / 10 }
        if let v = env["SUPERWISPR_SPEC_POLL_MS"].flatMap(Int.init), v >= 20 { profile.pollMs = v }
        if let v = env["SUPERWISPR_SPEC_MIN_INTERVAL_MS"].flatMap(Double.init), v >= 100 { profile.minInterval = v / 1000 }
        return profile
    }

    /// Eigenes Textfeld: liest ⌘V nur aus dem privaten Pasteboard, nie aus der Zwischenablage des Nutzers.
    final class Field: NSTextView {
        static let board = NSPasteboard(name: .init("tell.tempo.\(UUID().uuidString)"))
        override func paste(_ sender: Any?) { _ = readSelection(from: Self.board, type: .string) }
    }

    @MainActor final class Rig {
        let profile: SpeculationProfile
        let capture = AudioCapture(observeDevices: false)
        let field: Field
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-tempo-\(UUID().uuidString)")
        var polisher: LocalPolisher
        var onKey: (Bool) -> Void = { _ in }
        /// Loslassen und sichtbarer Text (Systemzeit) für das Video
        private(set) var released: TimeInterval = 0

        init(profile: SpeculationProfile, field: Field = Field(frame: NSRect(x: 0, y: 0, width: 480, height: 120))) {
            self.profile = profile
            self.field = field
            field.isRichText = false
            capture.simulateRunning = true
            polisher = LocalPolisher(engine: .auto, terms: [], aliases: [:])
            polisher.budgetMs = LocalPolisher.feltBudgetMs
        }
        deinit { try? FileManager.default.removeItem(at: dir) }

        func dictate(id: String, pcm: [Int16], release: Int) async -> [String: Any]? {
            field.string = ""
            let load = Self.load()
            guard let spool = try? RecordingSpool(directory: dir), (try? capture.begin(spool: spool, usePreRoll: false, startEngine: false)) != nil,
                  let gen = capture.recordingGeneration else { return nil }
            onKey(true)
            let capture = self.capture, profile = self.profile
            let spec = SpeculativeASR(read: { capture.snapshotSamples(from: $0, generation: gen) },
                                      ready: { await LocalSTT.shared.isReady },
                                      transcribe: { pcm, terms in
                                          try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), boostTerms: terms,
                                                                               gate: SpeechGate.enabled ? .postOnly : .off)
                                      }, profile: profile)
            spec.start()
            // Tonquelle: 10-ms-Puffer auf einem eigenen Thread, läuft über das Loslassen hinaus weiter wie ein Mikrofon
            let start = ProcessInfo.processInfo.systemUptime
            let feeder = Feeder(pcm: pcm, capture: capture, start: start)
            feeder.run()
            let keyUp = start + Double(release) / 16_000
            await Self.wait(until: keyUp)

            // ab hier wie finishRecording
            let clock = PhaseClock(keyUp: keyUp)
            clock.mark(.main)
            released = keyUp
            onKey(false)
            let timings = DictationTimings()
            spec.stop()
            let observed = spec.stopActivity
            let stop = Task.detached(priority: .userInitiated) {
                let r = await capture.endAdaptive(profile: profile, generation: gen, observed: observed, keyUp: keyUp)
                clock.mark(.audioStop)
                return r
            }
            let finalizing = Task.detached(priority: .userInitiated) { _ = await stop.value; return spool.finish() }
            let (samples, tail) = await stop.value
            feeder.stop()
            let hit = await spec.take(final: samples, terms: [])
            let audio = spec.finalCut.map { Array(samples[..<$0]) } ?? samples

            var p = DictationPipeline(local: { pcm, terms in
                try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), boostTerms: terms, gate: SpeechGate.enabled ? .postOnly : .off)
            }, paste: { [field] text in
                let before = field.string, range = field.selectedRange()
                let probe = DeliveryProbe(before: before, range: CFRange(location: range.location, length: range.length), text: text,
                                          read: { field.string })
                let r = Paster.handoff(insert: true, incognito: false, initial: Field.board.changeCount, count: { Field.board.changeCount },
                                       writeText: { Paster.write(text, to: Field.board, transient: false) },
                                       paste: { DispatchQueue.main.async { field.paste(nil) } }, restore: { _ in })
                clock.mark(.sent)
                guard r == .pasted else { return r }
                return await probe.confirmed(immediate: false) ? .pasted : .notDelivered
            }, sendReturn: {})
            p.polisher = polisher
            p.store = DictationStore(url: dir.appendingPathComponent("dictations.jsonl"))
            p.history = history
            p.recordingIntact = DictationPipeline.spoolIntact(finalizing)
            if hit == nil { p.preRecognize(audio, terms: [], clock: clock) }
            let req = DictationRequest(mode: .default, app: "tempo", ctx: DictationContext(bundleID: "tempo"), terms: [], rawMode: false,
                                       rewrite: false, boostTerms: [], sendEnter: false, recording: await finalizing.value.url,
                                       clock: clock, timings: timings)
            let o = await p.run(samples: audio, req, speculated: hit?.output)
            if let u = req.recording { try? FileManager.default.removeItem(at: u) }
            var row: [String: Any] = ["id": id, "hyp": o.text, "pasted": o.kind == .pasted(.pasted), "hit": hit != nil, "runs": spec.runs,
                                      "tail_ms": tail, "audio_s": Double(samples.count) / 16_000, "engine": o.recognitionEngine ?? "-", "load": load]
            for phase in PhaseClock.Phase.allCases { row[phase.rawValue] = clock.exactMs(phase) ?? -1 }
            return row
        }

        private lazy var history = DictationHistory(url: dir.appendingPathComponent("history.db"))

        static func load() -> Double { var l = [0.0, 0, 0]; getloadavg(&l, 3); return (l[0] * 10).rounded() / 10 }

        static func wait(until t: TimeInterval) async {
            let left = t - ProcessInfo.processInfo.systemUptime
            if left > 0 { try? await Task.sleep(for: .seconds(left), tolerance: .zero) }
        }
    }

    /// Spielt PCM im Takt der Wanduhr in die Aufnahme; hinter dem Ende folgt leises Rauschen aus dem Clip selbst.
    final class Feeder: @unchecked Sendable {
        private let pcm: [Int16], capture: AudioCapture, start: TimeInterval
        private let lock = NSLock()
        private var stopped = false
        init(pcm: [Int16], capture: AudioCapture, start: TimeInterval) { self.pcm = pcm; self.capture = capture; self.start = start }
        func stop() { lock.withLock { stopped = true } }
        func run() {
            let t = Thread { [self] in
                let fmt = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
                var at = 0
                while !lock.withLock({ stopped }), at + 160 <= pcm.count {
                    let due = start + Double(at + 160) / 16_000 - ProcessInfo.processInfo.systemUptime
                    if due > 0 { Thread.sleep(forTimeInterval: due) }
                    let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 160)!
                    b.frameLength = 160
                    for i in 0..<160 { b.floatChannelData![0][i] = Float(pcm[at + i]) / 32768 }
                    capture.ingest(b)
                    at += 160
                }
            }
            t.qualityOfService = .userInteractive
            t.start()
        }
    }
}
#endif
