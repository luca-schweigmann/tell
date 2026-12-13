import Foundation

/// Standalone, headless comparison. No access to app defaults or dictation history.
@main
enum CohereBeamBench {
    struct Row: Encodable {
        let id: String
        let hyp: String
        let stt_ms: Double
        let didBeam: Bool
        let minMargin: Float?
    }

    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count >= 5 else { throw EngineError.badModel("missing benchmark arguments") }
        let data = URL(fileURLWithPath: args[1])
        let out = URL(fileURLWithPath: args[2])
        let decoder = try CohereBeamDecoder(folder: URL(fileURLWithPath: args[3]))
        let greedy = CohereBeamConfig(environment: [:])
        let beam = CohereBeamConfig()
        guard beam.enabled else { throw EngineError.badModel("set TELL_COHERE_BEAM=1 for A/B") }
        print("Beam width=\(beam.width) margin=\(beam.margin) alpha=\(beam.alpha)")
        let encoder = JSONEncoder()
        for set in args.dropFirst(4) {
            let list = try String(contentsOf: data.appendingPathComponent("sets/\(set).txt"), encoding: .utf8)
            let ids = list.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !ids.isEmpty else { throw EngineError.badModel("empty benchmark set") }
            var baseline = Data(), candidate = Data(), gated = 0, drift = 0
            for (index, id) in ids.enumerated() {
                let samples = try WavReader.read16kMono(data.appendingPathComponent("wav/\(id).wav").path)
                    .map { Float($0) / 32768 }
                if index == 0 {
                    _ = try await decoder.transcribe(samples, config: greedy)
                    _ = try await decoder.transcribe(samples, config: beam)
                }
                let t0 = DispatchTime.now().uptimeNanoseconds
                let a = try await decoder.transcribe(samples, config: greedy)
                let t1 = DispatchTime.now().uptimeNanoseconds
                let b = try await decoder.transcribe(samples, config: beam)
                let t2 = DispatchTime.now().uptimeNanoseconds
                if b.didBeam { gated += 1 }
                if a.text != b.greedyText { drift += 1 }
                baseline.append(try encoder.encode(Row(id: id, hyp: a.text, stt_ms: Double(t1 - t0) / 1e6,
                                                       didBeam: false, minMargin: nil)))
                baseline.append(10)
                candidate.append(try encoder.encode(Row(id: id, hyp: b.text, stt_ms: Double(t2 - t1) / 1e6,
                                                        didBeam: b.didBeam, minMargin: b.minMargin)))
                candidate.append(10)
            }
            try baseline.write(to: out.appendingPathComponent("\(set)_greedy.jsonl"), options: .atomic)
            try candidate.write(to: out.appendingPathComponent("\(set)_beam.jsonl"), options: .atomic)
            print("\(set) clips=\(ids.count) rescored=\(gated) greedyDrift=\(drift)")
        }
    }
}
