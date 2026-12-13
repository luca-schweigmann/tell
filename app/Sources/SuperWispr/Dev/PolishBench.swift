#if DEBUG || TELL_DEV
import Foundation
import TellCore

/// `--polish-bench <jsonl> [--out <json>] [--hyps <präfix>] [--limit N] [--engine fastOnly|appleIntelligence] [--raw]`
///
/// Läuft den `LocalPolisher` über ein Textset, ohne Audio und ohne Einfügen: Stufe 0 (`fastOnly`) und Stufe 1
/// (`appleIntelligence` mit `ContentGuard`). Eingabe je Zeile `{"raw": "...", "ref": "...", "mode": "default"}`
/// (auch `stt`/`hyp`/`text` statt `raw`, `reference`/`clean` statt `ref`) oder reiner Text. Mit `ref` gibt es die WER
/// gegen die Referenz (roh, je Stufe) – Grundlage für „nur ins Produkt, was auf dem Real-Voice-Set besser ist“.
/// Ausgabe: Markdown-Tabelle + JSON (stdout oder `--out`). `--hyps p`: je Stufe `p_<stufe>.jsonl` mit `{"id", "hyp"}` für
/// `bench/real/score.py` (offizielle WER mit Normalisierung). Glossar: `LocalGlossaryStore` (`SUPERWISPR_HOME`).
@MainActor
enum PolishBench {
    struct Item: Sendable {
        var id: String?
        var raw: String
        var ref: String?
        var mode: Mode
    }

    struct EngineStats: Codable {
        var engine: String
        var count = 0
        var fastPathHits = 0
        var appleIntelligenceCalls = 0
        var appleIntelligenceAccepted = 0
        var guardFallbacks = 0
        var fallbackReasons: [String: Int] = [:]
        var fastPathReasons: [String: Int] = [:]
        var p50Ms = 0.0
        var p90Ms = 0.0
        var modelP50Ms: Double?
        var modelP90Ms: Double?
        /// mittlere WER gegen `ref` (nil = keine Referenzen)
        var wer: Double?
        var samples: [Sample] = []
    }

    struct Sample: Codable {
        var raw: String
        var out: String
        var tier: String
        var fallback: String?
    }

    struct Report: Codable {
        var input: String
        var items: Int
        var withRef: Int
        var rawWER: Double?
        var appleIntelligence: String
        var engines: [EngineStats]
    }

    static func load(_ path: String) throws -> [Item] {
        let text = try String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8)
        return text.split(whereSeparator: \.isNewline).compactMap { line -> Item? in
            let l = line.trimmingCharacters(in: .whitespaces)
            guard !l.isEmpty, !l.hasPrefix("#") else { return nil }
            if l.hasPrefix("{"), let o = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any] {
                // leere Erkennung bleibt drin (gleiche IDs wie die Baseline für score.py)
                guard let raw = ["raw", "stt", "hyp", "text"].lazy.compactMap({ o[$0] as? String }).first else { return nil }
                let ref = ["ref", "reference", "clean"].lazy.compactMap { o[$0] as? String }.first
                let mode = (o["mode"] as? String).flatMap(Mode.init(rawValue:)) ?? .default
                return Item(id: (o["id"] as? String) ?? (o["id"] as? NSNumber)?.stringValue, raw: raw, ref: ref, mode: mode)
            }
            return Item(id: nil, raw: l, ref: nil, mode: .default)
        }
    }

    /// Wortfehlerrate (Kleinschreibung, ohne Satzzeichen), Levenshtein auf Wörtern
    static func wer(_ hyp: String, _ ref: String) -> Double {
        func words(_ s: String) -> [String] {
            s.lowercased().components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "äöüß-")).inverted)
                .filter { !$0.isEmpty }
        }
        let h = words(hyp), r = words(ref)
        guard !r.isEmpty else { return h.isEmpty ? 0 : 1 }
        var prev = Array(0...h.count)
        for i in 1...r.count {
            var cur = [i] + Array(repeating: 0, count: h.count)
            for j in stride(from: 1, through: h.count, by: 1) {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (r[i - 1] == h[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return Double(prev[h.count]) / Double(r.count)
    }

    static func percentile(_ xs: [Double], _ p: Double) -> Double {
        guard !xs.isEmpty else { return 0 }
        let s = xs.sorted()
        return s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))]
    }

    static func run(path: String, args: [String] = CommandLine.arguments) async -> Int32 {
        var items: [Item]
        do { items = try load(path) } catch { print("Bench-Datei nicht lesbar: \(error.localizedDescription)"); return 2 }
        if let n = SuperWisprHome.arg("--limit", in: args).flatMap(Int.init), n > 0 { items = Array(items.prefix(n)) }
        guard !items.isEmpty else { print("Keine Zeilen in \(path)"); return 2 }
        let engines: [PolishEngine] = SuperWisprHome.arg("--engine", in: args).flatMap(PolishEngine.init(rawValue:)).map { [$0] }
            ?? [.fastOnly, .appleIntelligence]
        let g = LocalGlossaryStore.shared.load()
        let rawMode = args.contains("--raw")   // Stufe 0 wie Roh-Modus: nur Aliase, kein Begriffs-Snapping
        let refs = items.compactMap(\.ref)
        let rawWER = refs.isEmpty ? nil : items.compactMap { i in i.ref.map { wer(i.raw, $0) } }.reduce(0, +) / Double(refs.count)
        print("Polish-Bench: \(items.count) Zeilen (\(refs.count) mit Referenz), Glossar \(g.terms.count) Begriffe / \(g.aliases.count) Aliase, Apple Intelligence: \(AppleIntelligence.statusText)")

        var all: [EngineStats] = []
        for engine in engines {
            let polisher = LocalPolisher(engine: engine, terms: g.terms, aliases: g.aliases)
            var st = EngineStats(engine: engine.rawValue)
            var ms: [Double] = [], modelMs: [Double] = [], wers: [Double] = []
            var hyps = Data()
            for (n, item) in items.enumerated() {
                let r = await polisher.polish(item.raw, mode: item.mode, rawMode: rawMode)
                if let line = try? JSONSerialization.data(withJSONObject: ["id": item.id ?? "\(n)", "hyp": r.text, "tier": r.tier.rawValue,
                                                                           "fallback": r.guardFallbackReason ?? "", "ms": r.ms]) {
                    hyps.append(line); hyps.append(0x0A)
                }
                st.count += 1
                ms.append(r.ms)
                if let m = r.modelMs { modelMs.append(m); st.appleIntelligenceCalls += 1 }
                if r.tier == .appleIntelligence { st.appleIntelligenceAccepted += 1 }
                if let f = r.fastPathReason { st.fastPathHits += 1; st.fastPathReasons[f, default: 0] += 1 }
                if let reason = r.guardFallbackReason {
                    st.guardFallbacks += 1
                    st.fallbackReasons[reason.hasPrefix("fehler") ? "fehler" : reason, default: 0] += 1
                }
                if let ref = item.ref { wers.append(wer(r.text, ref)) }
                if st.samples.count < 5, r.tier == .appleIntelligence || r.guardFallbackReason != nil, r.text != item.raw {
                    st.samples.append(Sample(raw: item.raw, out: r.text, tier: r.tier.rawValue, fallback: r.guardFallbackReason))
                }
                if (n + 1) % 50 == 0 { print("  \(engine.rawValue): \(n + 1)/\(items.count)"); fflush(stdout) }
            }
            if let prefix = SuperWisprHome.arg("--hyps", in: args) {
                let url = URL(fileURLWithPath: (prefix as NSString).expandingTildeInPath + "_\(engine.rawValue).jsonl")
                do { try hyps.write(to: url); print("  Hypothesen: \(url.path)") } catch { print("  Hypothesen nicht geschrieben: \(error.localizedDescription)") }
            }
            st.p50Ms = percentile(ms, 0.5); st.p90Ms = percentile(ms, 0.9)
            if !modelMs.isEmpty { st.modelP50Ms = percentile(modelMs, 0.5); st.modelP90Ms = percentile(modelMs, 0.9) }
            if !wers.isEmpty { st.wer = wers.reduce(0, +) / Double(wers.count) }
            all.append(st)
        }

        func f(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "–" }
        func pct(_ v: Double?) -> String { v.map { String(format: "%.1f %%", $0 * 100) } ?? "–" }
        print("")
        print("| Stufe | n | Fast-Path | AI-Aufrufe | AI übernommen | Guard-Rückfälle | p50 ms | p90 ms | Modell p50/p90 ms | WER |")
        print("|---|---|---|---|---|---|---|---|---|---|")
        if let rawWER { print("| roh (ohne Politur) | \(items.count) | – | – | – | – | – | – | – | \(pct(rawWER)) |") }
        for s in all {
            print("| \(s.engine) | \(s.count) | \(s.fastPathHits) | \(s.appleIntelligenceCalls) | \(s.appleIntelligenceAccepted) | \(s.guardFallbacks) | \(f(s.p50Ms)) | \(f(s.p90Ms)) | \(f(s.modelP50Ms)) / \(f(s.modelP90Ms)) | \(pct(s.wer)) |")
        }
        for s in all where !s.fallbackReasons.isEmpty {
            print("\nRückfall-Gründe \(s.engine): " + s.fallbackReasons.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        }
        for s in all where !s.samples.isEmpty {
            print("\nBeispiele \(s.engine):")
            for x in s.samples.prefix(3) { print("  roh: \(x.raw)\n  → \(x.out) [\(x.tier)\(x.fallback.map { ", Rückfall \($0)" } ?? "")]") }
        }

        let report = Report(input: path, items: items.count, withRef: refs.count, rawWER: rawWER,
                            appleIntelligence: AppleIntelligence.statusText, engines: all)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(report) else { return 1 }
        if let out = SuperWisprHome.arg("--out", in: args) {
            do {
                try data.write(to: URL(fileURLWithPath: (out as NSString).expandingTildeInPath))
                print("\nJSON: \(out)")
            } catch { print("JSON nicht geschrieben: \(error.localizedDescription)"); return 1 }
        } else {
            print("\n" + (String(data: data, encoding: .utf8) ?? ""))
        }
        return 0
    }
}
#endif
