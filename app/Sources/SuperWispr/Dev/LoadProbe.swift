#if DEBUG || TELL_DEV
import CoreML
import FluidAudio
import Foundation
import TellCore

/// `Tell --load-probe <ane|cpu|gpu> <clips.jsonl>`: Ladezeit und Tempo je Rechenwerk. Für eine kalte Messung das
/// Programm vorher an einen neuen Ort kopieren: CoreML hält den übersetzten Stand je Programm.
enum LoadProbe {
    static func run(args: [String]) async -> Int32 {
        guard args.count >= 2, let list = try? String(contentsOfFile: args[1], encoding: .utf8) else { return 2 }
        let clips = list.split(separator: "\n").compactMap { try? JSONDecoder().decode(TempoProbe.Clip.self, from: Data($0.utf8)) }.prefix(20)
        if args[0] == "app" {
            // Wie nach dem App-Start: laden lassen und sofort diktieren
            let t0 = Date()
            let loading = Task { try await LocalSTT.shared.loadPreferred() }
            while !(await LocalSTT.shared.isReady) { try? await Task.sleep(for: .milliseconds(50)) }
            let ready = Date().timeIntervalSince(t0) * 1000
            var texts = "", first = 0.0
            for (i, c) in clips.enumerated() {
                guard let pcm = try? WavReader.read16kMono(c.wav), let o = try? await LocalSTT.shared.transcribe(samples: LocalSTT.floats(Array(pcm.prefix(c.release_ms * 16)))) else { return 1 }
                if i == 0 { first = Date().timeIntervalSince(t0) * 1000 }
                texts += o.text
            }
            _ = try? await loading.value
            print(String(format: "app bereit nach %.0f ms, erster Text nach %.0f ms, voll geladen nach %.0f ms, Texte %@", ready, first,
                         await LocalSTT.shared.loadMs, String(StableHash.of(texts))))
            return 0
        }
        let units: MLComputeUnits = args[0] == "cpu" ? .cpuOnly : args[0] == "gpu" ? .cpuAndGPU : .cpuAndNeuralEngine
        let config = MLModelConfiguration()
        config.computeUnits = units
        let t0 = Date()
        do {
            let dir = SuperWisprHome.asrModelDir
            let models = try AsrModels.loadLocal(from: dir, version: dir.lastPathComponent.contains("ultra") ? .ultra : .v3, configuration: config)
            let m = AsrManager(config: .default)
            try await m.loadModels(models)
            let loaded = Date()
            var ms: [Double] = [], texts: [String] = []
            for c in clips {
                let pcm = LocalSTT.floats(Array(try WavReader.read16kMono(c.wav).prefix(c.release_ms * 16)))
                var state = TdtDecoderState.make(decoderLayers: await m.decoderLayerCount)
                let t = Date()
                texts.append(try await m.transcribe(pcm, decoderState: &state, language: .german).text)
                ms.append(Date().timeIntervalSince(t) * 1000)
            }
            let rest = ms.dropFirst().sorted()
            print(String(format: "%@ laden %.0f ms, erstes Diktat %.0f ms, danach Median %.0f ms, max %.0f ms, Texte %@", args[0],
                         loaded.timeIntervalSince(t0) * 1000, ms[0], rest[rest.count / 2], rest.last!, String(StableHash.of(texts.joined()))))
            return 0
        } catch { print("\(error)"); return 1 }
    }

    enum StableHash {
        static func of(_ s: String) -> UInt64 { s.utf8.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 } }
    }
}
#endif
