#if DEBUG || TELL_DEV
import Foundation
import TellCore

/// `SuperWispr --stt-batch <clips.jsonl> <out.jsonl> [--model-dir <dir>] [--boost-terms <file>] [--no-speech-gate] [--gate-features]`
/// Reine Erkennung (Neural Engine, ohne Politur). Eingabe pro Zeile `{"clip": id, "wav": "/abs.wav"}` (16 kHz mono Int16),
/// Ausgabe hängt pro Clip `{"clip","stt","stt_ms","audio_s"}` an. Clips, die schon in der Ausgabe stehen,
/// werden übersprungen (fortsetzbar).
@MainActor
enum STTBatch {
    /// Gerundete Zahl, die JSONSerialization ohne Binär-Rest schreibt (3.467 statt 3.4670000000000001).
    static func num(_ v: Double, _ digits: Int) -> NSDecimalNumber {
        NSDecimalNumber(string: String(format: "%.\(digits)f", v))
    }

    static func run(clips: String, out: String) async -> Int32 {
        let modelDir = SuperWisprHome.resolveModelDir(SuperWisprHome.arg("--model-dir"))
        let features = CommandLine.arguments.contains("--gate-features")
        // Sprach-Gate wie in der App (Standard an); `--no-speech-gate` für den Vergleich ohne
        let gateOn = !CommandLine.arguments.contains("--no-speech-gate") && SpeechGate.enabled
        do {
            let boostTerms = try SuperWisprHome.arg("--boost-terms").map(SuperWisprHome.readTerms) ?? []
            // Benches rechnen mit Parakeet; nur mit `TELL_DEFAULTS_SUITE` folgt der Lauf der Wahl dieser Suite
            var cohereReady = false
            if ProcessInfo.processInfo.environment["TELL_DEFAULTS_SUITE"]?.isEmpty == false {
                await LocalSTT.shared.useSettings(CohereConfig.headlessDefaults())
                let backend = await LocalSTT.shared.prepareEngine()
                cohereReady = backend != nil
                let config = await LocalSTT.shared.config
                print("SuperWispr STT: Erkennung \(backend?.statusName ?? LocalSTT.parakeetName), \(config.mode.rawValue), Sprache \(config.languages.stored)")
            }
            if cohereReady {
                try? await LocalSTT.shared.load(modelDir: modelDir)
            } else {
                try await LocalSTT.shared.load(modelDir: modelDir)
                print("SuperWispr STT: Modell \(await LocalSTT.shared.describe()), Sprach-Gate \(gateOn ? "an" : "aus")")
            }
            if !boostTerms.isEmpty {
                await LocalSTT.shared.prepareBoost(terms: boostTerms)   // CTC-Modell + Sitzung vorab, nicht im ersten Clip
                print("SuperWispr STT: Boosting an, \(boostTerms.count) Begriffe (\(LocalSTT.boostProfile))")
            }

            let outURL = URL(fileURLWithPath: out)
            var done = Set<String>()
            if let existing = try? String(contentsOf: outURL, encoding: .utf8) {
                for line in existing.split(whereSeparator: \.isNewline) {
                    if let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let c = o["clip"] {
                        done.insert("\(c)")
                    }
                }
            }
            if !FileManager.default.fileExists(atPath: out) { FileManager.default.createFile(atPath: out, contents: nil) }
            let handle = try FileHandle(forWritingTo: outURL)
            defer { try? handle.close() }
            try handle.seekToEnd()

            let lines = try String(contentsOfFile: clips, encoding: .utf8).split(whereSeparator: \.isNewline)
            var written = 0, skipped = 0, failed = 0
            for line in lines {
                guard let c = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let clip = c["clip"], let wav = c["wav"] as? String else { failed += 1; continue }
                if done.contains("\(clip)") { skipped += 1; continue }
                do {
                    let pcm = try WavReader.read16kMono(wav)
                    let r = try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), boostTerms: boostTerms,
                                                                 gate: gateOn ? .full : .off)
                    var row: [String: Any] = ["clip": clip, "stt": r.text, "stt_ms": num(r.ms, 1), "engine": r.engine,
                                              "audio_s": num(Double(pcm.count) / 16_000, 3)]
                    if let b = r.boostMs { row["boost_ms"] = num(b, 1) }
                    if !r.replacements.isEmpty { row["boost_replaced"] = r.replacements }
                    if let sk = r.boostSkipped { row["boost_skipped"] = sk }
                    if r.boostRejected > 0 { row["boost_rejected"] = r.boostRejected }
                    if r.engine != LocalSTT.parakeetName, !r.tokens.isEmpty {
                        row["words"] = zip(r.pieces, r.tokens).map { [$0.0.trimmingCharacters(in: .whitespaces), num($0.1.start, 2), num($0.1.end, 2)] }
                    }
                    if let g = r.gated { row["gated"] = g; if let t = r.gatedText { row["gated_text"] = t } }
                    if features {
                        let f = SpeechGate.features(pcm)
                        row["gate"] = ["peak": num(Double(f.peakDb), 1), "floor": num(Double(f.floorDb), 1), "p50": num(Double(f.p50Db), 1),
                                       "p95": num(Double(f.p95Db), 1), "loud_s": num(f.loudSeconds, 2), "run_s": num(f.longestRun, 2),
                                       "conf": r.confidence.map { num(Double($0), 3) as Any } ?? NSNull(),
                                       "tok": r.tokens.map { t -> [Any] in [num(t.start, 2), num(t.end, 2), t.conf.map { num(Double($0), 3) as Any } ?? NSNull()] }] as [String: Any]
                    }
                    var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
                    data.append(0x0A)
                    try handle.write(contentsOf: data)
                    done.insert("\(clip)")
                    written += 1
                } catch {
                    failed += 1
                    FileHandle.standardError.write(Data("FEHLER \(clip): \(error.localizedDescription)\n".utf8))
                }
            }
            print("SuperWispr STT: \(written) neu, \(skipped) übersprungen, \(failed) Fehler -> \(out)")
            return failed == 0 ? 0 : 1
        } catch {
            print("FEHLER: \(error.localizedDescription)")
            return 1
        }
    }
}
#endif
