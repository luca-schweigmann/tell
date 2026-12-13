#if DEBUG || TELL_DEV
import Foundation
import TellCore

/// `Tell --latency-gate <set|ids.txt|a.wav …> [--out <prefix>] [--limit N] [--boost]`: Vorher/Nachher der Key-up-Latenz
/// auf echten Clips mit derselben Neural Engine (headless, kein Einfügen, keine Texte in der Ausgabe).
///
/// Jeder Clip wird in 100-ms-Schritten wie eine laufende Aufnahme abgespielt. Losgelassen wird 35 ms vor Clip-Ende
/// (die letzten 35 ms sind der Nachlauf, den der alte Weg immer mitnimmt).
/// - **vorher** (d7bd0d7): 35 ms Nachlauf → WAV synchron abschließen → Einzeldurchgang auf allem → Stufe 0
/// - **nachher**: Vor-Erkennung am Sprechende (`SpeculationPolicy`, Treffer-Prüfung wie in der App), sonst bei ≥ 250 ms
///   Stille Einzeldurchgang am festen Schnitt ohne Nachlauf, sonst wie vorher; WAV parallel → Stufe 0
/// Gemessen wird echte Wanduhr-Zeit je Phase. Ein noch laufender Vorab-Lauf beim Loslassen wird als Wartezeit gezählt
/// (Treffer: bis er fertig ist; Fehlschuss: Neural Engine belegt). Main-Thread und Einfügen sind nicht drin.
/// `--out <prefix>` schreibt `<prefix>_before.jsonl` und `<prefix>_after.jsonl` für `bench/real/score.py`.
@MainActor
enum LatencyGate {
    struct Row {
        var id: String
        var seconds: Double
        var before: Double, after: Double
        var hit: Bool, kind: String, identical: Bool?, runs: Int, tailMs: Int, waitMs: Double
        var beforeFinalizeMs: Double, beforeSttMs: Double, afterSttMs: Double, polishMs: Double
        var sameText: Bool, wordDiff: Int, words: Int
        var trailingSilenceMs: Int
    }

    static let realData = ProcessInfo.processInfo.environment["TELL_REAL_DATA"]
        ?? ProcessInfo.processInfo.environment["SUPERWISPR_REAL_DATA"]
        ?? DevCheckout.find()?.appendingPathComponent("bench/real").path ?? "bench/real"

    static func run(args all: [String]) async -> Int32 {
        var args = all, prefix: String?, limit = Int.max, boost = false, useCohere = false
        if let i = args.firstIndex(of: "--out"), i + 1 < args.count { prefix = args[i + 1]; args.removeSubrange(i...(i + 1)) }
        if let i = args.firstIndex(of: "--limit"), i + 1 < args.count { limit = Int(args[i + 1]) ?? limit; args.removeSubrange(i...(i + 1)) }
        if let i = args.firstIndex(of: "--boost") { boost = true; args.remove(at: i) }
        if let i = args.firstIndex(of: "--cohere") { useCohere = true; args.remove(at: i) }
        let clips = resolve(args).prefix(limit)
        guard !clips.isEmpty else { print("keine Clips"); return 2 }
        let terms = boost ? LocalPostprocess.loadGlossary().terms : []
        let glossary = LocalPostprocess.loadGlossary()
        let polisher = LocalPolisher(engine: .fastOnly, terms: glossary.terms, aliases: glossary.aliases)
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-latency-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            var profile: SpeculationProfile = .standard
            if useCohere {
                await LocalSTT.shared.configure(engine: { CohereConfig(engine: .cohereNano) })
                guard let backend = await LocalSTT.shared.prepareEngine() else {
                    print("FEHLER: Cohere-Modell nicht geladen (\(await CohereSTT.shared.lastError ?? "fehlt"))")
                    return 1
                }
                profile = SpeculationProfile.forBackend(backend)
                print("Modell: \(backend.statusName) (geladen in \(Int(await CohereSTT.shared.loadMs)) ms)")
            } else {
                try await LocalSTT.shared.loadPreferred()
                print("Modell: \(await LocalSTT.shared.describe())")
            }
            if let envPause = ProcessInfo.processInfo.environment["SUPERWISPR_SPEC_PAUSE_MS"].flatMap(Int.init), envPause >= 50 {
                profile.pauseFrames = envPause / 10
            }
            if let envPoll = ProcessInfo.processInfo.environment["SUPERWISPR_SPEC_POLL_MS"].flatMap(Int.init), envPoll >= 20 {
                profile.pollMs = envPoll
            }
            if let envInt = ProcessInfo.processInfo.environment["SUPERWISPR_SPEC_MIN_INTERVAL_MS"].flatMap(Double.init), envInt >= 100 {
                profile.minInterval = envInt / 1000.0
            }
            print("Clips: \(clips.count), Boost-Begriffe: \(terms.count), Nachlauf \(AudioCapture.tailMs) ms, Profil pause=\(profile.pauseFrames * 10)ms interval=\(Int(profile.minInterval * 1000))ms poll=\(profile.pollMs)ms")
            _ = try await stt([Int16](repeating: 0, count: 16_000), terms)   // warm
            var rows: [Row] = [], beforeRows: [String] = [], afterRows: [String] = []
            for (id, path) in clips {
                let pcm = try WavReader.read16kMono(path)
                guard pcm.count > 16_000 / 2 else { continue }
                let r = try await measure(id: id, pcm: pcm, terms: terms, polisher: polisher, tmp: tmp, profile: profile)
                rows.append(r.row)
                beforeRows.append(json(["id": id, "hyp": r.beforeText, "keyup_ms": r.row.before]))
                afterRows.append(json(["id": id, "hyp": r.afterText, "keyup_ms": r.row.after, "spec_hit": r.row.hit, "kind": r.row.kind,
                                       "spec_runs": r.row.runs, "tail_ms": r.row.tailMs]))
                if rows.count % 50 == 0 { print("… \(rows.count)/\(clips.count)") }
            }
            if let prefix {
                try (beforeRows.joined(separator: "\n") + "\n").write(toFile: prefix + "_before.jsonl", atomically: true, encoding: .utf8)
                try (afterRows.joined(separator: "\n") + "\n").write(toFile: prefix + "_after.jsonl", atomically: true, encoding: .utf8)
            }
            summarize(rows)
            return 0
        } catch { print("FEHLER: \(error.localizedDescription)"); return 1 }
    }

    /// Set-Name (`test400`), Datei mit IDs oder direkte WAV-Pfade → (id, wav)
    static func resolve(_ args: [String]) -> [(String, String)] {
        var out: [(String, String)] = []
        for a in args {
            if a.hasSuffix(".wav") { out.append((((a as NSString).lastPathComponent as NSString).deletingPathExtension, a)); continue }
            let list = FileManager.default.fileExists(atPath: a) ? a : "\(realData)/sets/\(a).txt"
            guard let text = try? String(contentsOfFile: list, encoding: .utf8) else { print("nicht gefunden: \(a)"); continue }
            for id in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) where !id.isEmpty {
                // Zeile mit WAV-Pfad (z. B. eigens umgewandelte Clips außerhalb von `wav/`) oder Clip-ID
                if id.hasSuffix(".wav") { out.append((((id as NSString).lastPathComponent as NSString).deletingPathExtension, id)); continue }
                out.append((id, "\(realData)/wav/\(id).wav"))
            }
        }
        return out
    }

    /// derselbe Aufruf wie in der App (Pipeline und Vor-Erkennung)
    static func stt(_ pcm: [Int16], _ terms: [String]) async throws -> LocalSTT.Output {
        try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), boostTerms: terms, gate: SpeechGate.enabled ? .postOnly : .off)
    }

    static func polish(_ text: String, _ p: LocalPolisher) async -> (String, Double) {
        let t0 = Date()
        let r = await p.polish(StreamCut.collapseRepetitionLoops(text), mode: .default, rawMode: false)
        let out = ContextText.adapt(r.text.trimmingCharacters(in: .whitespacesAndNewlines), to: DictationContext())
        return (out, Date().timeIntervalSince(t0) * 1000)
    }

    struct Measured { var row: Row; var beforeText: String; var afterText: String }

    static func measure(id: String, pcm: [Int16], terms: [String], polisher: LocalPolisher, tmp: URL,
                        profile: SpeculationProfile = .standard) async throws -> Measured {
        let m = pcm.count
        let tail = AudioCapture.tailMs * 16
        let k = max(16_000 / 4, m - tail)          // Loslassen
        let tUp = Double(k) / 16_000

        // vorher: Nachlauf 35 ms, WAV synchron, voller Durchgang auf [0, m)
        let b0 = Date()
        try? await Task.sleep(for: .milliseconds(AudioCapture.tailMs))
        let f0 = Date()
        let spool = try RecordingSpool(directory: tmp)
        spool.append(pcm)
        _ = spool.finalize()
        let beforeFinalize = Date().timeIntervalSince(f0) * 1000
        let s0 = Date()
        let full = try await stt(pcm, terms)
        let beforeStt = Date().timeIntervalSince(s0) * 1000
        let (beforeText, pMs) = await polish(full.text, polisher)
        let before = Date().timeIntervalSince(b0) * 1000

        // nachher: Aufnahme in `profile.pollMs`-Schritten, Vor-Erkennung nach SpeculationPolicy (gleiche Regeln wie die App)
        let stepSamples = max(160, profile.pollMs * 16)
        var act = SpeechActivity()
        var fed = 0, runs = 0
        var lastStart: Double?
        var busyUntil = 0.0
        var result: (cut: Int, out: LocalSTT.Output, readyAt: Double)?
        while fed < k {
            let next = min(k, fed + stepSamples)
            act.append(pcm[fed..<next]); fed = next
            let now = Double(fed) / 16_000
            if let r = result, act.cut(margin: profile.pauseFrames) != r.cut { result = nil }
            if now >= busyUntil, result == nil, let c = SpeculationPolicy.start(act, now: now, lastStart: lastStart, profile: profile) {
                let t0 = Date()
                let o = try await stt(Array(pcm[..<c]), terms)
                let d = Date().timeIntervalSince(t0)
                lastStart = now; runs += 1; busyUntil = now + d
                if act.cut(margin: profile.pauseFrames) == c { result = (c, o, now + d) }
            }
        }
        let trailingMs = act.trailingSilenceFrames(strict: true) * 10
        let finalCut = SpeculationPolicy.finalCut(act, profile: profile)
        var afterText: String, after: Double, kind: String, tailMs = 0, wait = 0.0, afterStt = 0.0, identical: Bool?
        if let r = result, let finalCut, r.cut == finalCut, !r.out.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            kind = "treffer"
            wait = max(0, r.readyAt - tUp) * 1000
            let a0 = Date()
            _ = SpeechGate.pre(LocalSTT.floats(Array(pcm[..<finalCut])))   // die Pipeline prüft den Clip wie immer
            (afterText, _) = await polish(r.out.text, polisher)
            after = wait + Date().timeIntervalSince(a0) * 1000
            // Beweis „derselbe Aufruf“: regulärer Einzeldurchgang auf demselben Schnitt (nicht gemessen)
            identical = try await stt(Array(pcm[..<finalCut]), terms).text == r.out.text
        } else {
            wait = max(0, busyUntil - tUp) * 1000   // Erkennung noch belegt
            let a0 = Date()
            var audio: [Int16]
            if let finalCut {
                kind = "schnitt"; audio = Array(pcm[..<finalCut])
            } else if !SpeechActivity.adaptiveTailEnabled || SpeechActivity.needsTail(pcm[..<k], profile: profile) {
                kind = "nachlauf"; tailMs = AudioCapture.tailMs; audio = pcm
                try? await Task.sleep(for: .milliseconds(tailMs))
            } else {
                kind = "ohne-nachlauf"; audio = Array(pcm[..<k])
            }
            let keep = audio
            let finalizing = Task.detached(priority: .utility) { () -> URL? in
                let sp = try? RecordingSpool(directory: tmp); sp?.append(keep); return sp?.finalize()
            }
            let s1 = Date()
            let o = try await stt(audio, terms)
            afterStt = Date().timeIntervalSince(s1) * 1000
            (afterText, _) = await polish(o.text, polisher)
            after = wait + Date().timeIntervalSince(a0) * 1000
            _ = await finalizing.value
        }
        let hit = kind == "treffer"
        let a = StreamBench.words(beforeText), b = StreamBench.words(afterText)
        let row = Row(id: id, seconds: Double(m) / 16_000, before: before, after: after, hit: hit, kind: kind, identical: identical,
                      runs: runs, tailMs: tailMs,
                      waitMs: wait, beforeFinalizeMs: beforeFinalize, beforeSttMs: beforeStt, afterSttMs: afterStt, polishMs: pMs,
                      sameText: beforeText == afterText, wordDiff: StreamBench.distance(a, b), words: a.count,
                      trailingSilenceMs: trailingMs)
        return Measured(row: row, beforeText: beforeText, afterText: afterText)
    }

    static func pct(_ v: [Double], _ q: Double) -> Double {
        guard !v.isEmpty else { return .nan }
        let s = v.sorted()
        return s[min(s.count - 1, Int((Double(s.count - 1) * q).rounded()))]
    }

    static func line(_ name: String, _ v: [Double]) -> String {
        String(format: "%@ n=%3d  p50 %6.1f  p90 %6.1f  mittel %6.1f", name.padding(toLength: 30, withPad: " ", startingAt: 0),
               v.count, pct(v, 0.5), pct(v, 0.9), v.isEmpty ? .nan : v.reduce(0, +) / Double(v.count))
    }

    static func summarize(_ rows: [Row]) {
        let hits = rows.filter(\.hit), misses = rows.filter { !$0.hit }
        print("\n=== Key-up bis Text (ms, ohne Main-Thread/Einfügen) ===")
        print(line("vorher (alle)", rows.map(\.before)))
        print(line("nachher (alle)", rows.map(\.after)))
        print(line("nachher Treffer", hits.map(\.after)))
        print(line("nachher Fehlschuss", misses.map(\.after)))
        for (label, lo, hi) in [("< 6 s", 0.0, 6.0), ("6–12 s", 6, 12), ("12–25 s", 12, 25), ("≥ 25 s", 25, 1e9)] {
            let g = rows.filter { $0.seconds >= lo && $0.seconds < hi }
            guard !g.isEmpty else { continue }
            print(String(format: "  %@: vorher p50 %.0f / p90 %.0f → nachher p50 %.0f / p90 %.0f (Treffer %d/%d)",
                         label, pct(g.map(\.before), 0.5), pct(g.map(\.before), 0.9), pct(g.map(\.after), 0.5),
                         pct(g.map(\.after), 0.9), g.filter(\.hit).count, g.count))
        }
        print("\n=== Phasen (ms) ===")
        print(line("vorher Nachlauf (fix)", rows.map { _ in Double(AudioCapture.tailMs) }))
        print(line("vorher WAV abschließen", rows.map(\.beforeFinalizeMs)))
        print(line("vorher Erkennung", rows.map(\.beforeSttMs)))
        print(line("Stufe 0 + Satzanpassung", rows.map(\.polishMs)))
        print(line("nachher Nachlauf", rows.map { Double($0.tailMs) }))
        print(line("nachher Erkennung (Fehlschuss)", misses.map(\.afterSttMs)))
        print(line("nachher Wartezeit Vorab-Lauf", rows.map(\.waitMs)))
        let tailSkipped = misses.filter { $0.tailMs == 0 }.count
        for kind in ["treffer", "schnitt", "ohne-nachlauf", "nachlauf"] {
            let g = rows.filter { $0.kind == kind }
            print(String(format: "  Weg %@: n=%d · vorher p50 %.0f → nachher p50 %.0f · Text identisch %d/%d", kind, g.count,
                         pct(g.map(\.before), 0.5), pct(g.map(\.after), 0.5), g.filter(\.sameText).count, g.count))
        }
        let checked = hits.compactMap(\.identical)
        print("Treffer = regulärer Einzeldurchgang auf demselben Schnitt (Neu-Erkennung): \(checked.filter { $0 }.count)/\(checked.count) identisch")
        print(String(format: "\nTrefferquote: %d/%d = %.1f %% · Nachlauf gespart bei %d/%d Fehlschüssen · Vorab-Läufe je Diktat %.2f (max %d)",
                     hits.count, rows.count, 100 * Double(hits.count) / Double(max(1, rows.count)), tailSkipped, misses.count,
                     Double(rows.map(\.runs).reduce(0, +)) / Double(max(1, rows.count)), rows.map(\.runs).max() ?? 0))
        let words = rows.map(\.words).reduce(0, +), diff = rows.map(\.wordDiff).reduce(0, +)
        print(String(format: "Text identisch: %d/%d · Wortabweichung nachher vs. vorher: %d / %d Wörter (%.2f %%)",
                     rows.filter(\.sameText).count, rows.count, diff, words, 100 * Double(diff) / Double(max(1, words))))
        let st = rows.map { Double($0.trailingSilenceMs) }
        print(line("Stille am Ende (ms, Pegel)", st))
    }

    static func json(_ o: [String: Any]) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: d, as: UTF8.self)
    }
}
#endif
