#if DEBUG || TELL_DEV
import Foundation
import TellCore

/// `SuperWispr --e2e-bench <clips.jsonl> <out.json>`: misst die echte v3-Pipeline der App auf Testclips
/// (Neural-Engine-Erkennung + native Politur, alles in diesem Prozess), ab „Taste los“ = Samples liegen vor.
/// Einfügen (Cmd-V, < 5 ms) ist nicht enthalten. `--model-dir <dir>` und `--boost-terms <file>` wie bei `--stt-batch`.
@MainActor
enum E2EBench {
    static func run(clips: String, out: String) async -> Int32 {
        let g = LocalGlossaryStore.shared.load()
        let polisher = LocalPolisher(engine: Settings.shared.polishEngine, terms: g.terms, aliases: g.aliases)
        do {
            let boost = try SuperWisprHome.arg("--boost-terms").map(SuperWisprHome.readTerms) ?? []
            try await LocalSTT.shared.load(modelDir: SuperWisprHome.resolveModelDir(SuperWisprHome.arg("--model-dir")))
            print("SuperWispr E2E: Modell \(await LocalSTT.shared.describe()), Boosting \(boost.isEmpty ? "aus" : "\(boost.count) Begriffe")")
            let lines = try String(contentsOfFile: clips, encoding: .utf8).split(separator: "\n")
            let items = lines.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            var rows: [[String: Any]] = []
            for (i, c) in items.enumerated() {
                let pcm = try WavReader.read16kMono(c["wav"] as! String)
                let mode = Mode(rawValue: c["mode"] as? String ?? "default") ?? .default
                let raw = (c["raw"] as? Bool ?? false) && mode == .code
                let t0 = Date()
                let o = try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), boostTerms: boost); let (stt, sttMs) = (o.text, o.ms)
                let r = await polisher.polish(stt, mode: mode, rawMode: raw && CommandLine.arguments.contains("--raw-code"))
                let ms = Date().timeIntervalSince(t0) * 1000
                if i < 2 { continue }  // Aufwärmen
                rows.append(["clip": c["clip"]!, "stt": stt, "text": r.text, "stt_ms": sttMs, "polish_ms": r.ms, "e2e_ms": ms])
            }
            for (i, c) in items.prefix(2).enumerated() {  // die zwei Aufwärm-Clips warm nachmessen
                let pcm = try WavReader.read16kMono(c["wav"] as! String); let mode = Mode(rawValue: c["mode"] as? String ?? "default") ?? .default
                let t0 = Date(); let o = try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), boostTerms: boost); let (stt, sttMs) = (o.text, o.ms)
                let r = await polisher.polish(stt, mode: mode, rawMode: false)
                rows.insert(["clip": c["clip"]!, "stt": stt, "text": r.text, "stt_ms": sttMs, "polish_ms": r.ms,
                             "e2e_ms": Date().timeIntervalSince(t0) * 1000], at: i)
            }
            let lat = rows.map { $0["e2e_ms"] as! Double }.sorted()
            let res: [String: Any] = ["engine": "app-v5.1 (FluidAudio ANE + native Swift-Politur)", "n": rows.count,
                                      "e2e_p50_ms": lat[lat.count / 2], "e2e_p90_ms": lat[Int(Double(lat.count - 1) * 0.9)], "rows": rows]
            try JSONSerialization.data(withJSONObject: res, options: [.prettyPrinted]).write(to: URL(fileURLWithPath: out))
            print(String(format: "app-v5.1 E2E: n=%d p50 %.1f ms p90 %.1f ms", rows.count, lat[lat.count / 2], lat[Int(Double(lat.count - 1) * 0.9)]))
            return 0
        } catch { print("FEHLER: \(error)"); return 1 }
    }
}
#endif
