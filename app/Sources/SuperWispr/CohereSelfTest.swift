import CohereMetal
import Foundation
import TellCore

/// Cohere 2.0 Nano ohne Modelle prüfen: Wahl, Rückfall auf Parakeet, Sprach-Gate, Download-Aufräumen, `tell config`.
/// Eigener Temp-Home und eigene UserDefaults-Suite, nie echte Einstellungen, nie Netz.
@MainActor
enum CohereSelfTest {
    typealias Report = (String, Bool, String) -> Void

    /// Attrappe statt GPU/Neural Engine
    private actor Fake: CohereRecognizing {
        private var result: CohereResult?
        private(set) var calls = 0
        init(_ result: CohereResult?) { self.result = result }
        var loadedBackend: CohereBackend? { result?.backend }
        var hasWordTimes: Bool { !(result?.words.isEmpty ?? true) }
        func warmUp() async {}
        func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval) async throws -> CohereResult {
            calls += 1
            guard let result else { throw CohereSTT.Failure.loadFailed("Attrappe") }
            return result
        }
    }

    static func run(report: @escaping Report) async {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-cohere-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "app.usetell.Tell.cohere-selftest-\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else { report("Cohere: eigene UserDefaults-Suite", false, suiteName); return }
        let old = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", root.appendingPathComponent("home").path, 1)
        defer {
            if let old { setenv("SUPERWISPR_HOME", old, 1) } else { unsetenv("SUPERWISPR_HOME") }
            suite.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        selection(report, root: root.appendingPathComponent("paths"))
        pieces(report)
        await fallback(report, root: root.appendingPathComponent("empty"))
        await download(report, root: root.appendingPathComponent("download"))
        cli(report, root: root, suite: suite, suiteName: suiteName)
    }

    private nonisolated static func touch(_ dir: URL, _ files: [String]) {
        for f in files {
            let url = dir.appendingPathComponent(f)
            if f.hasSuffix(".mlmodelc") { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            else {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: url.path, contents: Data("{}".utf8))
            }
        }
    }

    private static func selection(_ report: Report, root: URL) {
        let engines = [
            CohereConfig.engine(stored: nil, cohereInstalled: false),
            CohereConfig.engine(stored: nil, cohereInstalled: true),
            CohereConfig.engine(stored: "parakeet", cohereInstalled: true),
            CohereConfig.engine(stored: "cohereNano", cohereInstalled: false),
            CohereConfig.engine(stored: "quatsch", cohereInstalled: false),
            // Frischer Erststart auf macOS 26+ (kein Parakeet lokal) → Cohere Metal 4 Standard
            CohereConfig.engine(stored: nil, cohereInstalled: false, metal4Available: true, parakeetInstalled: false),
            // Bestehende macOS-26-Installation mit Parakeet → bleibt Parakeet (kein unerwarteter Download)
            CohereConfig.engine(stored: nil, cohereInstalled: false, metal4Available: true, parakeetInstalled: true),
            // macOS 14–25 frisch → Parakeet Standard
            CohereConfig.engine(stored: nil, cohereInstalled: false, metal4Available: false, parakeetInstalled: false),
        ]
        report("Cohere-Wahl: frischer macOS-26-Start wählt Cohere Metal 4, bestehendes Parakeet & macOS 14–25 bleiben stabil, Wahl gilt immer",
               engines == [.parakeet, .cohereNano, .parakeet, .cohereNano, .parakeet, .cohereNano, .parakeet, .parakeet],
               engines.map(\.rawValue).joined(separator: ","))

        let ok = CohereSTT.backends(metal: true, coreML: true, metal4: true) == [.metal, .coreML]
            && CohereSTT.backends(metal: true, coreML: true, metal4: false) == [.coreML]
            && CohereSTT.backends(metal: true, coreML: false, metal4: false).isEmpty
            && CohereSTT.backends(metal: false, coreML: true, metal4: true) == [.coreML]
            && CohereSTT.backends(metal: true, coreML: true, metal4: true, forced: .coreML) == [.coreML]
        report("Cohere-Weg: Metal ab macOS 26, sonst CoreML auf der Neural Engine", ok, "")

        let paths = CohereModelPaths(models: root)
        let before = paths.installed
        touch(paths.metalDir, CohereModelPaths.metalRequired)
        touch(paths.coreMLDir, CohereModelPaths.coreMLRequired)
        let after = paths.metalComplete && paths.coreMLComplete && !paths.metalHasAlignment
        try? Data().write(to: LocalSTT.downloadMarker(for: paths.coreMLDir))
        report("Cohere-Modelle: vollständig erkannt, halb geladener Ordner (Marker) zählt nicht",
               !before && after && !paths.coreMLComplete && paths.installed, "")
        report("Cohere-Kernels im Bundle gefunden (Metal-Quellen reisen mit der App)",
               ["Kernels", "Alignment", "Compact"].allSatisfy { KernelSource.url($0) != nil },
               KernelSource.url("Kernels")?.deletingLastPathComponent().lastPathComponent ?? "fehlt")
    }

    private static func pieces(_ report: Report) {
        let words = [CohereWord(text: "Hallo", start: 0.1, end: 0.4), CohereWord(text: "Welt.", start: 0.9, end: 1.3)]
        let p = CohereSTT.timedPieces(text: "Hallo – Welt.", words: words)
        let streamed = StreamCut.text(StreamCut.words(zip(p.pieces, p.times).map { StreamCut.Piece(text: $0.0, start: $0.1.start) }, offset: 0))
        report("Cohere-Wortzeiten: Text bleibt vollständig, Satzzeichen erbt die Zeit davor",
               streamed == "Hallo – Welt." && p.times.map(\.start) == [0.1, 0.4, 0.9] && CohereSTT.timedPieces(text: "x", words: []).pieces.isEmpty,
               streamed)
    }

    /// 0,5 s Stille, 0,5 s Ton: kommt am Pegel-Gate vorbei
    private static let speech: [Float] = [Float](repeating: 0, count: 8_000)
        + (0..<8_000).map { Float(sin(2 * Double.pi * 220 * Double($0) / 16_000)) * 0.3 }

    private static func fallback(_ report: Report, root: URL) async {
        let config: @Sendable () -> CohereConfig = { CohereConfig(engine: .cohereNano) }

        // Cohere wirft -> Parakeet ist an der Reihe (hier ohne Modell: `notReady`, die Aufnahme bleibt gesichert)
        let broken = Fake(nil)
        let stt = LocalSTT()
        await stt.configure(engine: config, cohere: broken)
        var reached = false
        do { _ = try await stt.transcribe(samples: speech, gate: .full) }
        catch LocalSTT.STTError.notReady { reached = true }
        catch {}
        let calls = await broken.calls
        let why = await stt.cohereFallback
        report("Cohere-Fehler -> Rückfall auf Parakeet, nie ein eigener Fehler",
               reached && calls == 1 && why?.contains("Attrappe") == true, why ?? "-")

        // Echte Cohere-Anbindung ohne Modell auf der Platte
        let missing = LocalSTT()
        await missing.configure(engine: config, cohere: CohereSTT(paths: { CohereModelPaths(models: root) }))
        var fell = false
        do { _ = try await missing.transcribe(samples: speech, gate: .full) }
        catch LocalSTT.STTError.notReady { fell = true }
        catch {}
        let reason = await missing.cohereFallback
        report("Cohere gewählt, Modell fehlt -> Parakeet", fell && reason == CohereSTT.Failure.noModel.localizedDescription, reason ?? "-")

        // Cohere liefert: kurzer Text ohne Konfidenz darf nicht am Nachprüfungs-Gate hängen bleiben
        let words = [CohereWord(text: "Ja", start: 0.5, end: 0.8), CohereWord(text: "bitte.", start: 0.8, end: 1.0)]
        let good = Fake(CohereResult(text: "Ja bitte.", ms: 12, backend: .metal, words: words))
        let ok = LocalSTT()
        await ok.configure(engine: config, cohere: good)
        let out = try? await ok.transcribe(samples: speech, boostTerms: ["Tell"], gate: .full)
        let silent = try? await ok.transcribe(samples: [Float](repeating: 0, count: 16_000), gate: .full)
        let goodCalls = await good.calls
        let ready = await ok.isReady
        let streaming = await ok.streamingReady
        report("Cohere-Text (2 Wörter, Konfidenz 0) kommt durch das Sprach-Gate, mit Wortzeiten",
               out?.text == "Ja bitte." && out?.gated == nil && out?.confidence == 0 && out?.engine == "cohere-nano-metal"
               && out?.pieces == [" Ja", " bitte."] && out?.tokens.count == 2 && out?.boostSkipped == "Cohere" && ready && streaming,
               "\(out?.text ?? "-") · \(out?.gated ?? "kein Gate")")
        report("Pegel-Gate läuft vor Cohere: Stille erreicht das Modell nie",
               silent?.text == "" && silent?.gated != nil && goodCalls == 1, silent?.gated ?? "-")
        var parakeet = LocalSTT.Output(text: "Ja bitte.", ms: 0)
        parakeet.confidence = 0.4
        var cohere = parakeet
        cohere.engine = "cohere-nano-coreml"
        report("Nachprüfung über Konfidenz gilt nur für Parakeet",
               LocalSTT.postGate(parakeet) != nil && LocalSTT.postGate(cohere) == nil, "")

        let empty = LocalSTT()
        await empty.configure(engine: config, cohere: Fake(CohereResult(text: "  ", ms: 1, backend: .coreML)))
        _ = try? await empty.transcribe(samples: speech, gate: .full)
        let emptyReason = await empty.cohereFallback
        report("Cohere leer -> Parakeet", emptyReason == CohereSTT.Failure.empty.localizedDescription, emptyReason ?? "-")

        let plain = LocalSTT()
        let plainConfig = await plain.config
        report("Ohne App-Konfiguration rechnet LocalSTT mit Parakeet (Benches, Selftest unverändert)", plainConfig == .parakeet, "")
    }

    private static func download(_ report: Report, root: URL) async {
        let fm = FileManager.default
        let paths = CohereModelPaths(models: root)
        let staging = root.appendingPathComponent("\(CohereModelPaths.coreMLName).partial")
        let marker = LocalSTT.downloadMarker(for: paths.coreMLDir)
        func clean() -> Bool {
            !fm.fileExists(atPath: paths.coreMLDir.path) && !fm.fileExists(atPath: staging.path) && !fm.fileExists(atPath: marker.path)
        }
        struct Offline: Error {}
        var failed = false
        do {
            try await CohereSTT.downloadCoreMLModel(paths: paths, fetch: { dir, _ in
                touch(dir, [CohereModelPaths.coreMLVocab]); throw Offline()
            })
        } catch is Offline { failed = true } catch {}
        let afterError = clean()
        var incomplete = false
        do { try await CohereSTT.downloadCoreMLModel(paths: paths, fetch: { dir, _ in touch(dir, [CohereModelPaths.coreMLVocab]) }) }
        catch { incomplete = clean() }
        let cancelled = Task {
            try await CohereSTT.downloadCoreMLModel(paths: paths, fetch: { dir, _ in
                touch(dir, CohereModelPaths.coreMLRequired)
                try await Task.sleep(for: .seconds(30))
            })
        }
        try? await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        let cancelThrew = (try? await cancelled.value) == nil
        let afterCancel = clean()
        let steps = Counter()
        try? await CohereSTT.downloadCoreMLModel(paths: paths, fetch: { dir, progress in
            progress(0.5); touch(dir, CohereModelPaths.coreMLRequired)
        }, onProgress: { steps.add($0) })
        report("Cohere-Download: Fehler, Abbruch und Lücke räumen auf, erst vollständig entsteht der Modellordner",
               failed && afterError && incomplete && cancelThrew && afterCancel && paths.coreMLComplete
               && !fm.fileExists(atPath: staging.path) && !fm.fileExists(atPath: marker.path) && steps.last == 1,
               "fehler=\(afterError) lücke=\(incomplete) abbruch=\(afterCancel) fertig=\(paths.coreMLComplete) \(steps.last)")

        // Metal-4-Download: SHA-256-Prüfung (fail-closed bei Manipulierung) und atomare Übernahme
        let metalPaths = CohereModelPaths(models: root.appendingPathComponent("metal-dl", isDirectory: true))
        let metalStaging = metalPaths.models.appendingPathComponent("\(CohereModelPaths.metalName).partial", isDirectory: true)
        let metalMarker = LocalSTT.downloadMarker(for: metalPaths.metalDir)
        let payloads: [String: Data] = [
            "index.json": Data("{\"ok\":1}".utf8),
            "vocab.json": Data("[]".utf8),
            "alignment.json": Data("{}".utf8),
            "weights.bin": Data(repeating: 0x2A, count: 4096),
        ]
        func hashOf(_ data: Data) -> String {
            let tmp = root.appendingPathComponent("h-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmp) }
            try? data.write(to: tmp)
            return (try? CohereSTT.sha256Hex(of: tmp)) ?? ""
        }
        let manifest = payloads.keys.sorted().map { name in
            CohereSTT.MetalModelFile(name: name, bytes: Int64(payloads[name]!.count), sha256: hashOf(payloads[name]!))
        }
        var mismatchCaught = false
        do {
            try await CohereSTT.downloadMetalModel(paths: metalPaths, manifest: manifest, fetchFile: { src, dst, cb in
                let data = src.lastPathComponent == "weights.bin" ? Data("corrupt".utf8) : (payloads[src.lastPathComponent] ?? Data())
                try data.write(to: dst); cb(Int64(data.count))
            })
        } catch CohereSTT.DownloadError.checksumMismatch("weights.bin") { mismatchCaught = true } catch {}
        let metalCleanAfterBad = !fm.fileExists(atPath: metalPaths.metalDir.path)
            && !fm.fileExists(atPath: metalStaging.path) && !fm.fileExists(atPath: metalMarker.path)
        let metalSteps = Counter()
        try? await CohereSTT.downloadMetalModel(paths: metalPaths, manifest: manifest, fetchFile: { src, dst, cb in
            let data = payloads[src.lastPathComponent] ?? Data()
            try data.write(to: dst); cb(Int64(data.count))
        }, onProgress: { metalSteps.add($0) })
        report("Cohere-Metal-4-Download: SHA-256 fail-closed bei Manipulation, atomar fertig mit Fortschritt 1,0",
               mismatchCaught && metalCleanAfterBad && metalPaths.metalComplete && metalPaths.metalHasAlignment && metalSteps.last == 1,
               "mismatch=\(mismatchCaught) clean=\(metalCleanAfterBad) complete=\(metalPaths.metalComplete) steps=\(metalSteps.last)")
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0.0
        var last: Double { lock.withLock { value } }
        func add(_ v: Double) { lock.withLock { value = v } }
    }

    private static func cli(_ report: Report, root: URL, suite: UserDefaults, suiteName: String) {
        let home = root.appendingPathComponent("home", isDirectory: true)
        let cap = TellCLISelfTest.Capture()
        var env = TellCLISelfTest.makeEnv(suite: suite, suiteName: suiteName, home: home, root: root, cap: cap)
        env.appStatus = { _ in nil }
        func call(_ args: [String]) -> (code: Int32, json: [String: Any]?, text: String) { TellCLISelfTest.call(env, cap, args) }
        func asr() -> [String: Any] { call(["status", "--json"]).json?["asr"] as? [String: Any] ?? [:] }

        let defaultEngine = call(["config", "get", "asr-engine", "--json"]).json?["value"] as? String
        // Standard-Wahl ausdrücklich setzen: muss gespeichert werden, sonst kippt ein späteres Modell sie um
        let keep = call(["config", "set", "asr-engine", "parakeet"])
        let kept = suite.string(forKey: "asrEngine")
        let set = call(["config", "set", "asr-engine", "cohere-nano", "--json"])
        let mode = call(["config", "set", "cohere-mode", "verbatim"])
        let lang = call(["config", "set", "cohere-language", "de"])
        let bad = call(["config", "set", "cohere-language", "xx"])
        let badEngine = call(["config", "set", "asr-engine", "whisper"])
        let settings = Settings(defaults: suite)
        let expectedDefault = CohereSTT.metal4Available ? "cohere-nano" : "parakeet"
        report("tell config set asr-engine / cohere-mode / cohere-language: gespeichert, geprüft, Standard bleibt wählbar",
               defaultEngine == expectedDefault && keep.code == 0 && kept == "parakeet" && set.code == 0 && set.json?["value"] as? String == "cohere-nano"
               && mode.code == 0 && lang.code == 0 && bad.code != 0 && badEngine.code != 0
               && settings.asrEngine == .cohereNano && settings.cohereMode == .verbatim && settings.cohereLanguage == .de,
               "\(defaultEngine ?? "-") \(kept ?? "-") \(set.json ?? [:])")

        let without = asr()
        let doctor = call(["doctor", "--json"])
        let warned = ((doctor.json?["checks"] as? [[String: Any]]) ?? []).contains { $0["id"] as? String == "asr.cohere" }
        let paths = CohereModelPaths(models: home.appendingPathComponent("models", isDirectory: true))
        touch(paths.coreMLDir, CohereModelPaths.coreMLRequired)
        let coreML = asr()
        touch(paths.metalDir, CohereModelPaths.metalRequired)
        let metal = asr()
        var reported = TellAppStatus(pid: 1, version: nil, build: nil, bundleID: nil, updatedAt: 0, microphone: "granted", accessibility: true,
                                     inputMonitoring: true, screenRecording: true, hotkeyActive: true, tapActive: true, modelLoaded: true,
                                     micInUse: nil)
        reported.asrEngine = "parakeet"
        let live = reported
        env.appStatus = { _ in (live, true) }
        let running = asr()
        report("tell status --json: aktive Erkennung (parakeet / cohere-nano-coreml / cohere-nano-metal) und Modus",
               without["engine"] as? String == "parakeet" && warned && coreML["engine"] as? String == "cohere-nano-coreml"
               && metal["engine"] as? String == (CohereSTT.metal4Available ? "cohere-nano-metal" : "cohere-nano-coreml")
               && metal["mode"] as? String == "verbatim" && metal["selected"] as? String == "cohere-nano"
               && running["engine"] as? String == "parakeet" && running["source"] as? String == "app",
               "\(without["engine"] ?? "-") → \(coreML["engine"] ?? "-") → \(metal["engine"] ?? "-"), App meldet \(running["engine"] ?? "-")")

        let live2 = Settings(defaults: suite)
        suite.set("parakeet", forKey: "asrEngine")
        suite.set("clean", forKey: "cohereTranscriptMode")
        let changed = live2.reloadFromDefaults()
        report("Live-Reload: laufende App übernimmt Erkennung und Schreibweise",
               changed == ["asrEngine", "cohereMode"] && live2.asrEngine == .parakeet && live2.cohereMode == .clean, "\(changed)")
    }
}
