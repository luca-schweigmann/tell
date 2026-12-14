#if DEBUG || TELL_DEV
import Foundation
import TellCore

/// `--residency-probe <a.wav>`: Wie viel Speicher und CPU die Erkennung im Leerlauf kostet, geladen und entladen.
/// Wahl wie in der App (`TELL_DEFAULTS_SUITE`). Druckt nur Zahlen, nie Text.
@MainActor
enum ResidencyProbe {
    static func run(_ path: String) async -> Int32 {
        do {
            let pcm = LocalSTT.floats(try WavReader.read16kMono(path))
            let stt = LocalSTT.shared
            func line(_ name: String) async {
                let cpu = LongBench.cpuSeconds()
                try? await Task.sleep(for: .seconds(20))
                print(String(format: "%@: %.0f MB, CPU %.2f %%", name, LongBench.footprintMB(), (LongBench.cpuSeconds() - cpu) / 20 * 100))
            }
            func dictate(_ name: String) async throws {
                let t = Date()
                let out = try await stt.transcribe(samples: pcm, boostTerms: ["Birkenhof"])
                print(String(format: "%@: %.0f ms, %d Wörter, %@", name, Date().timeIntervalSince(t) * 1000, out.text.split(separator: " ").count, out.engine))
            }
            await line("leer")
            await stt.useSettings(CohereConfig.headlessDefaults())
            let cohere = await stt.prepareEngine() != nil
            try await stt.loadPreferred()
            await stt.prepareBoost(terms: ["Birkenhof"])
            try await dictate("erstes Diktat"); try await dictate("zweites Diktat")
            await line("warm, alles geladen")
            if cohere {
                print("Parakeet frei: \(await stt.releaseFallbackIfIdle())")
                await line("nur Cohere")
            }
            print("entladen: \(await stt.unloadIfIdle(after: .zero))")
            await line("entladen")
            let t = Date()
            await stt.resumeOnIntent(warm: false)
            print(String(format: "Nachladen: %.0f ms", Date().timeIntervalSince(t) * 1000))
            try await dictate("Diktat nach dem Nachladen")
            return 0
        } catch { print("Fehler: \(error)"); return 1 }
    }
}
#endif
