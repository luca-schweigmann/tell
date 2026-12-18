#if DEBUG || TELL_DEV
import Foundation
import TellCore

/// `SuperWispr --stream-bench <a.wav> [b.wav …]`: Streaming-Erkennung gegen volle Erkennung auf echten Clips.
/// Spielt jede Aufnahme im 0,6-s-Takt in den echten Koordinator (Neural Engine), misst die Zeit ab „Taste los“
/// (laufendes Stück abwarten + Rest erkennen) gegen die volle Erkennung und die Wortabweichung zwischen beiden.
/// Gibt nur Kennzahlen aus, keine Texte.
@MainActor
enum StreamBench {
    static func run(paths all: [String]) async -> Int32 {
        var paths = all, prefix: String?
        if let i = paths.firstIndex(of: "--jsonl"), i + 1 < paths.count { prefix = paths[i + 1]; paths.removeSubrange(i...(i + 1)) }
        var fullRows: [String] = [], streamRows: [String] = []
        func row(_ id: String, _ hyp: String, _ ms: Double) -> String {
            let d = try! JSONSerialization.data(withJSONObject: ["id": id, "hyp": hyp, "keyup_ms": ms])
            return String(decoding: d, as: UTF8.self)
        }
        do {
            try await LocalSTT.shared.loadPreferred()
            print("Modell: \(await LocalSTT.shared.describe())")
            print("clip            dauer  stücke  rest   voll_ms  stream_ms  wortabw.  wörter voll/stream")
            for path in paths {
                let pcm = try WavReader.read16kMono(path)
                let seconds = Double(pcm.count) / 16_000
                let t0 = Date()
                let full = try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), gate: .off).text
                let fullMs = Date().timeIntervalSince(t0) * 1000

                var have = 0
                let readRange: (Range<Int>) -> [Int16] = { range in
                    let lo = max(0, range.lowerBound), hi = min(have, range.upperBound)
                    return lo < hi ? Array(pcm[lo..<hi]) : []
                }
                let stream = StreamingASR(read: { off in off < have ? Array(pcm[off..<have]) : [] },
                                          ready: { true },
                                          transcribe: { try await LocalSTT.shared.pieces(samples: $0) },
                                          readRange: readRange)
                while have < pcm.count {
                    have = min(pcm.count, have + 16_000 * 6 / 10)
                    await stream.tick()
                }
                let t1 = Date()
                let r = await stream.finish(samples: pcm)
                let keyUpMs = Date().timeIntervalSince(t1) * 1000
                let a = words(full), b = words(r?.text ?? full)
                let wer = a.isEmpty ? 0 : Double(distance(a, b)) / Double(a.count)
                let name = (path as NSString).lastPathComponent
                let id = (name as NSString).deletingPathExtension
                fullRows.append(row(id, full, fullMs))
                streamRows.append(row(id, r?.text ?? full, r == nil ? fullMs : keyUpMs))
                print(String(format: "%@  %5.0fs  %6d  %4.1fs  %7.0f  %9.0f  %7.1f%%  %d/%d%@", name.padding(toLength: 14, withPad: " ", startingAt: 0),
                             seconds, r?.chunks ?? 0, r?.tailSeconds ?? 0, fullMs, r == nil ? fullMs : keyUpMs, wer * 100,
                             a.count, b.count, r == nil ? "  (kein Streaming → voll)" : ""))
            }
            if let prefix {
                try (fullRows.joined(separator: "\n") + "\n").write(toFile: prefix + "_full.jsonl", atomically: true, encoding: .utf8)
                try (streamRows.joined(separator: "\n") + "\n").write(toFile: prefix + "_stream.jsonl", atomically: true, encoding: .utf8)
            }
            return 0
        } catch { print("FEHLER: \(error.localizedDescription)"); return 1 }
    }

    static func words(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Wort-Levenshtein (Einfügen, Löschen, Ersetzen)
    static func distance(_ a: [String], _ b: [String]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count), cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}
#endif
