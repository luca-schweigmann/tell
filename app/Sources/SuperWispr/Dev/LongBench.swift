#if DEBUG || TELL_DEV
import Darwin
import Foundation
import TellCore

/// `Tell --long-bench <set|ids.txt|a.wav …> [--out <prefix>] [--variants base,turbo] [--limit N]`:
/// Post-Release-Latenz und Qualität langer Diktate auf echten Clips, headless (kein Einfügen, keine Texte in der Ausgabe).
///
/// Jeder Clip läuft wie eine echte Aufnahme in 100-ms-Schritten durch dieselben Klassen wie die App (`SpeculativeASR`
/// alle 100 ms, `StreamingASR` alle 600 ms), auf einer virtuellen Uhr: Was die Neural Engine während des Sprechens
/// rechnet, belegt sie bis `jetzt + Rechenzeit`; ist sie beim Loslassen noch belegt, zählt der Rest als Wartezeit.
/// Losgelassen wird 35 ms vor Clip-Ende. Danach genau die Schritte von `AppController.finishRecording`:
/// Nachlauf (adaptiv) → Vor-Erkennung abholen → Streaming-Rest oder Einzeldurchgang → Pegel-Gate auf dem ganzen Clip →
/// Stufe 0 + Satzanpassung. Nicht drin: Main-Thread-Hop, Speichern, Einfügen (im Alltag ~10–20 ms, `latency.jsonl`).
/// Varianten laufen je Clip abwechselnd im selben Prozess (Last-Drift trifft beide gleich).
/// `--out <prefix>` schreibt `<prefix>_<variante>.jsonl` und `<prefix>_full.jsonl` (voller Einzeldurchgang) für `score.py`.
@MainActor
enum LongBench {
    struct Phases {
        var flushMs = 0.0, waitMs = 0.0, sttMs = 0.0, gateMs = 0.0, polishMs = 0.0
        var total: Double { flushMs + waitMs + sttMs + gateMs + polishMs }
    }

    struct Run {
        var text = ""
        var phases = Phases()
        var path = ""            // treffer | stream | stream-vorab | einzel
        var chunks = 0
        var tailSeconds = 0.0
        /// Anteil des Audios, der beim Loslassen schon erkannt war (bestätigt + Vorab)
        var doneShare = 0.0
        var cpuSpeechS = 0.0, cpuReleaseS = 0.0
        var peakMB = 0.0
        var aneSpeechMs = 0.0
    }

    static func run(args all: [String]) async -> Int32 {
        var args = all, prefix: String?, limit = Int.max, variants = ["base", "turbo"]
        if let i = args.firstIndex(of: "--out"), i + 1 < args.count { prefix = args[i + 1]; args.removeSubrange(i...(i + 1)) }
        if let i = args.firstIndex(of: "--limit"), i + 1 < args.count { limit = Int(args[i + 1]) ?? limit; args.removeSubrange(i...(i + 1)) }
        if let i = args.firstIndex(of: "--variants"), i + 1 < args.count {
            variants = args[i + 1].split(separator: ",").map(String.init); args.removeSubrange(i...(i + 1))
        }
        if let i = args.firstIndex(of: "--tail-probe") {
            args.remove(at: i)
            return await tailProbe(LatencyGate.resolve(args).map(\.1))
        }
        let clips = LatencyGate.resolve(args).prefix(limit)
        guard !clips.isEmpty else { print("keine Clips"); return 2 }
        let glossary = LocalPostprocess.loadGlossary()
        let polisher = LocalPolisher(engine: .fastOnly, terms: glossary.terms, aliases: glossary.aliases)
        do {
            try await LocalSTT.shared.loadPreferred()
            print("Modell: \(await LocalSTT.shared.describe())")
            // wie `--stt-batch`: nur mit `TELL_DEFAULTS_SUITE` folgt der Lauf der Erkennungs-Wahl dieser Suite
            if ProcessInfo.processInfo.environment["TELL_DEFAULTS_SUITE"]?.isEmpty == false {
                await LocalSTT.shared.useSettings(CohereConfig.headlessDefaults())
                let backend = await LocalSTT.shared.prepareEngine()
                print("Erkennung: \(backend?.statusName ?? LocalSTT.parakeetName)")
            }
            print("Clips: \(clips.count), Varianten: \(variants.joined(separator: ", ")), Streaming ab \(StreamCut.startAfter / 16_000) s")
            _ = try await LatencyGate.stt([Int16](repeating: 0, count: 16_000), [])
            var rows: [String: [String]] = [:]
            var table: [(id: String, seconds: Double, runs: [String: Run])] = []
            for (n, (id, path)) in clips.enumerated() {
                let pcm = try WavReader.read16kMono(path)
                guard pcm.count > 16_000 / 2 else { continue }
                let t0 = Date()
                let full = try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), gate: .off).text
                let fullMs = Date().timeIntervalSince(t0) * 1000
                rows["full", default: []].append(LatencyGate.json(["id": id, "hyp": full, "stt_ms": fullMs]))
                var runs: [String: Run] = [:]
                let order = n % 2 == 0 ? variants : variants.reversed()
                for v in order {
                    let r = try await simulate(pcm: pcm, variant: v, polisher: polisher)
                    runs[v] = r
                    rows[v, default: []].append(LatencyGate.json([
                        "id": id, "hyp": r.text, "keyup_ms": r.phases.total, "flush_ms": r.phases.flushMs,
                        "wait_ms": r.phases.waitMs, "stt_tail_ms": r.phases.sttMs, "gate_ms": r.phases.gateMs,
                        "polish_ms": r.phases.polishMs, "path": r.path, "chunks": r.chunks, "tail_s": r.tailSeconds,
                        "done_share": r.doneShare, "cpu_speech_s": r.cpuSpeechS, "cpu_release_s": r.cpuReleaseS,
                        "peak_mb": r.peakMB, "seconds": Double(pcm.count) / 16_000,
                        "full_word_diff": StreamBench.distance(StreamBench.words(full), StreamBench.words(r.text)),
                        "full_words": StreamBench.words(full).count,
                    ]))
                }
                table.append((id, Double(pcm.count) / 16_000, runs))
                if (n + 1) % 10 == 0 { print("… \(n + 1)/\(clips.count)") }
            }
            if let prefix {
                for (k, v) in rows {
                    try (v.joined(separator: "\n") + "\n").write(toFile: "\(prefix)_\(k).jsonl", atomically: true, encoding: .utf8)
                }
            }
            summarize(table, variants: variants)
            return 0
        } catch { print("FEHLER: \(error.localizedDescription)"); return 1 }
    }

    /// Eine Aufnahme wie in der App, auf der virtuellen Uhr.
    static func simulate(pcm: [Int16], variant: String, polisher: LocalPolisher) async throws -> Run {
        // „base“ = ohne Turbo, „turbo“ = mit, „turboNN“ = mit und Streaming ab NN s (nur zum Messen)
        StreamTurbo.override = variant == "base" ? .off : (variant.hasPrefix("turbo") ? .on : nil)
        let startAfter = StreamCut.startAfter
        if variant.hasPrefix("turbo"), let s = Int(variant.dropFirst(5)) { StreamCut.startAfter = s * 16_000 }
        // „turbo-fit“ / „turbo-nofit“ = Turbo mit / ohne Begrenzung des Rest-Fensters auf 15 s
        if variant == "turbo-fit" { StreamTurbo.fitOverride = true }
        if variant == "turbo-nofit" { StreamTurbo.fitOverride = false }
        defer { StreamTurbo.override = nil; StreamTurbo.fitOverride = nil; StreamCut.startAfter = startAfter }
        let m = pcm.count
        let k = max(16_000 / 4, m - AudioCapture.tailMs * 16)   // Loslassen
        let tUp = Double(k) / 16_000
        var have = 0
        var virtualNow = 0.0
        var busyUntil = 0.0
        let read: (Int) -> [Int16] = { off in off < have ? Array(pcm[off..<have]) : [] }
        let readRange: (Range<Int>) -> [Int16] = { range in
            let lo = max(0, range.lowerBound), hi = min(have, range.upperBound)
            return lo < hi ? Array(pcm[lo..<hi]) : []
        }
        let spec = SpeculativeASR(read: read, ready: { true },
                                  transcribe: { p, terms in try await LatencyGate.stt(p, terms) },
                                  clock: { virtualNow })
        let stream = StreamingASR(read: read, ready: { await LocalSTT.shared.streamingReady },
                                  transcribe: { try await LocalSTT.shared.pieces(samples: $0) }, clock: { virtualNow },
                                  readRange: readRange)
        var run = Run()
        let cpu0 = cpuSeconds()
        var peak = footprintMB()
        var aneMs = 0.0
        var step = 0
        while have < k {
            have = min(k, have + 1_600)
            virtualNow = Double(have) / 16_000
            step += 1
            // Neural Engine belegt: in der App warten die Schleifen an der `LocalSTT`-Actor-Grenze
            let t0 = Date()
            if SpeculativeASR.enabled { await spec.tick(); await spec.settle() }
            if step % 6 == 0, StreamingASR.enabled { await stream.tick() }
            if StreamTurbo.enabled, StreamingASR.enabled { await stream.prepareTick() }
            let d = Date().timeIntervalSince(t0)
            if d > 0.002 { busyUntil = max(busyUntil, virtualNow) + d; aneMs += d * 1000 }
            if step % 10 == 0 { peak = max(peak, footprintMB()) }
        }
        run.cpuSpeechS = cpuSeconds() - cpu0
        run.aneSpeechMs = aneMs
        run.doneShare = Double(stream.preparedOffset) / Double(max(1, m))

        // Loslassen: ab hier zählt die Wanduhr
        let cpu1 = cpuSeconds()
        let wait = max(0, busyUntil - tUp) * 1000
        if wait > 0 { try? await Task.sleep(for: .milliseconds(Int(wait.rounded()))) }
        run.phases.waitMs = wait
        let f0 = Date()
        let pre = Array(pcm[..<k])
        let needsTail = StreamTurbo.needsTail(pre, streaming: StreamingASR.enabled && stream.chunks > 0)
        var samples = pre
        if needsTail { try? await Task.sleep(for: .milliseconds(AudioCapture.tailMs), tolerance: StreamTurbo.tailTolerance); samples = pcm }
        run.phases.flushMs = Date().timeIntervalSince(f0) * 1000

        let s0 = Date()
        let hit = await spec.take(final: samples, terms: [])
        let cut = spec.finalCut
        let audio = cut.map { Array(samples[..<$0]) } ?? samples
        let streamed = hit == nil ? await stream.finish(samples: samples) : nil
        var text: String
        if let hit {
            text = hit.output.text; run.path = "treffer"
        } else if let st = streamed {
            text = st.text; run.path = st.prepared ? "stream-vorab" : "stream"
            run.chunks = st.chunks; run.tailSeconds = st.tailSeconds
        } else {
            text = try await LatencyGate.stt(audio, []).text; run.path = "einzel"
        }
        run.phases.sttMs = Date().timeIntervalSince(s0) * 1000
        let g0 = Date()
        _ = SpeechGate.pre(samples)
        run.phases.gateMs = Date().timeIntervalSince(g0) * 1000
        let (out, pMs) = await LatencyGate.polish(text, polisher)
        run.phases.polishMs = pMs
        run.text = out
        run.cpuReleaseS = cpuSeconds() - cpu1
        run.peakMB = max(peak, footprintMB())
        return run
    }

    /// Wie wächst die Erkennungszeit mit der Fensterlänge? (fester 15-s-Encoder + Decoder je Frame)
    static func tailProbe(_ paths: [String]) async -> Int32 {
        do {
            try await LocalSTT.shared.loadPreferred()
            print("Modell: \(await LocalSTT.shared.describe())")
            _ = try await LocalSTT.shared.pieces(samples: [Int16](repeating: 0, count: 16_000))
            print("fenster_s  p50_ms  min_ms  (je 7 Läufe, über alle Clips)")
            let lengths: [Double] = [0.5, 1, 2, 3, 4, 6, 8, 10, 12, 14.9, 20, 30]
            var res: [Double: [Double]] = [:]
            for path in paths {
                let pcm = try WavReader.read16kMono(path)
                for l in lengths where Int(l * 16_000) <= pcm.count {
                    let w = Array(pcm[..<Int(l * 16_000)])
                    for _ in 0..<7 {
                        let t = Date()
                        _ = try await LocalSTT.shared.pieces(samples: w)
                        res[l, default: []].append(Date().timeIntervalSince(t) * 1000)
                    }
                }
            }
            for l in lengths { if let v = res[l] { print(String(format: "%8.1f  %6.1f  %6.1f", l, LatencyGate.pct(v, 0.5), v.min() ?? 0)) } }
            return 0
        } catch { print("FEHLER: \(error.localizedDescription)"); return 1 }
    }

    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    static func summarize(_ table: [(id: String, seconds: Double, runs: [String: Run])], variants: [String]) {
        let classes: [(String, Double, Double)] = [("5 s", 0, 9), ("15 s", 9, 22), ("30 s", 22, 42), ("60 s", 42, 90), ("120 s", 90, 200),
                                                   ("> 200 s", 200, 1e9)]
        print("\n=== Post-Release-Latenz (ms, p50 / p90) und Zerlegung (p50) ===")
        print("klasse   n  variante  gesamt p50/p90   flush  warten  stt-rest  gate  politur  erkannt  cpu_s/min  peak_MB  wege")
        for (label, lo, hi) in classes {
            let g = table.filter { $0.seconds >= lo && $0.seconds < hi }
            guard !g.isEmpty else { continue }
            for v in variants {
                let r = g.compactMap { $0.runs[v] }
                let p = { (f: (Run) -> Double) in LatencyGate.pct(r.map(f), 0.5) }
                let minutes = g.map(\.seconds).reduce(0, +) / 60
                let cpu = r.map { $0.cpuSpeechS + $0.cpuReleaseS }.reduce(0, +) / max(minutes, 1e-9)
                var paths: [String: Int] = [:]
                for x in r { paths[x.path, default: 0] += 1 }
                print(String(format: "%-6@ %3d  %-8@  %6.0f / %6.0f  %5.0f  %6.0f  %8.0f  %4.1f  %7.1f  %6.0f %%  %9.2f  %7.0f  %@",
                             label, g.count, v, LatencyGate.pct(r.map(\.phases.total), 0.5), LatencyGate.pct(r.map(\.phases.total), 0.9),
                             p(\.phases.flushMs), p(\.phases.waitMs), p(\.phases.sttMs), p(\.phases.gateMs), p(\.phases.polishMs),
                             100 * p(\.doneShare), cpu, r.map(\.peakMB).max() ?? 0,
                             paths.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")))
            }
        }
        if variants.count == 2, let a = variants.first, let b = variants.last {
            let same = table.filter { $0.runs[a]?.text == $0.runs[b]?.text }.count
            let diff = table.map { StreamBench.distance(StreamBench.words($0.runs[a]?.text ?? ""), StreamBench.words($0.runs[b]?.text ?? "")) }
            let words = table.map { StreamBench.words($0.runs[a]?.text ?? "").count }.reduce(0, +)
            print(String(format: "\nText identisch %@ vs %@: %d/%d, Wortabweichung %d / %d Wörter", a, b, same, table.count,
                         diff.reduce(0, +), words))
        }
    }
}
#endif
