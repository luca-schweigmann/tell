import Foundation
import TellCore
import XCTest
@testable import SuperWispr

@MainActor
final class ModelSelectionTests: XCTestCase {
    private let capture = CLIContracts.Capture()

    private func profile(_ run: (inout TellCLI.Env, UserDefaults, URL) throws -> Void) throws {
        let suite = "test.tell.selection." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }
        var env = CLIContracts.makeEnv(suite: defaults, suiteName: suite, home: home, root: home, cap: capture)
        defaults.set(ASREngine.cohereNano.rawValue, forKey: ASREngine.defaultsKey)
        try run(&env, defaults, home.appendingPathComponent("models"))
    }

    private func install(_ folder: URL, _ required: [String]) throws {
        for name in required {
            let item = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: item)
        }
    }

    private func report(_ env: TellCLI.Env, _ key: String) throws -> [String: Any] {
        let response = CLIContracts.call(env, capture, ["status", "--json"])
        return try XCTUnwrap(response.json?[key] as? [String: Any])
    }

    func testCohereAloneAndLiveFallback() async throws {
        try profile { env, _, models in
            let paths = CohereModelPaths(models: models)
            try install(paths.coreMLDir, CohereModelPaths.coreMLRequired)
            var status = try XCTUnwrap(env.appStatus(true)?.status)
            status.asrEngine = CohereBackend.coreML.statusName
            env.appStatus = { [status] _ in (status, true) }
            let model = try report(env, "model")
            XCTAssertEqual(model["name"] as? String, CohereModelPaths.coreMLName)
            XCTAssertEqual(model["available"] as? Bool, true)
            let checks = CLIContracts.call(env, capture, ["doctor", "--json"]).json?["checks"] as? [[String: Any]]
            XCTAssertEqual(checks?.first { $0["id"] as? String == "model" }?["status"] as? String, "ok")
            try install(models.appendingPathComponent("parakeet-ultra"), LocalSTT.requiredFiles)
            XCTAssertEqual(try report(env, "model")["name"] as? String, CohereModelPaths.coreMLName)
            status.asrEngine = LocalSTT.parakeetName
            env.appStatus = { [status] _ in (status, true) }
            XCTAssertEqual(try report(env, "model")["name"] as? String, "parakeet-ultra")
            XCTAssertEqual(try report(env, "asr")["engine"] as? String, "parakeet")
        }
    }

    func testNoFalseReadiness() async throws {
        try profile { env, _, _ in
            var status = try XCTUnwrap(env.appStatus(true)?.status)
            status.asrEngine = LocalSTT.parakeetName
            status.modelLoaded = false
            env.appStatus = { [status] _ in (status, true) }
            XCTAssertTrue(try report(env, "asr")["engine"] is NSNull)
            XCTAssertEqual(try report(env, "model")["loaded"] as? Bool, false)
            status.modelLoaded = true
            env.appStatus = { [status] _ in (status, false) }
            XCTAssertTrue(try report(env, "model")["loaded"] is NSNull)
            XCTAssertEqual(try report(env, "asr")["source"] as? String, "expected")
        }
    }

    func testOnlyCompatibleModelsInfluenceDefault() async throws {
        try profile { _, defaults, models in
            defaults.removeObject(forKey: ASREngine.defaultsKey)
            let paths = CohereModelPaths(models: models)
            func selected(metal: Bool, parakeet: Bool) -> ASREngine {
                CohereConfig.current(defaults, paths: paths, metal4Available: metal, parakeetInstalled: parakeet).engine
            }
            XCTAssertEqual(selected(metal: true, parakeet: false), .cohereNano)
            XCTAssertEqual(selected(metal: true, parakeet: true), .parakeet)
            try install(paths.metalDir, CohereModelPaths.metalRequired)
            XCTAssertEqual(selected(metal: false, parakeet: true), .parakeet)
            XCTAssertEqual(selected(metal: true, parakeet: true), .cohereNano)
            defaults.set(ASREngine.parakeet.rawValue, forKey: ASREngine.defaultsKey)
            XCTAssertEqual(selected(metal: true, parakeet: true), .parakeet)
        }
    }
}

extension ModelSelectionTests {
    func testReadinessDoesNotInferParakeetFromMissingBackend() async {
        XCTAssertNil(AppState.activeEngine(selected: .cohereNano, backend: nil, parakeetReady: false))
        XCTAssertNil(AppState.activeEngine(selected: .parakeet, backend: .metal, parakeetReady: false))
        XCTAssertEqual(AppState.activeEngine(selected: .parakeet, backend: .metal, parakeetReady: true), "parakeet")
        XCTAssertEqual(AppState.activeEngine(selected: .cohereNano, backend: .metal, parakeetReady: true), "cohere-nano-metal")
        XCTAssertEqual(AppState.activeEngine(selected: .cohereNano, backend: .coreML, parakeetReady: false), "cohere-nano-coreml")
        XCTAssertEqual(AppState.activeEngine(selected: .cohereNano, backend: nil, parakeetReady: true), "parakeet")
        let unready = CohereRows.engineLine(selected: .cohereNano, installed: false, active: nil, failed: false, last: nil)
        XCTAssertFalse(unready.contains("übernimmt"))
        XCTAssertFalse(unready.contains("Parakeet") || unready.contains("Cohere"))
        let fallback = CohereRows.engineLine(selected: .cohereNano, installed: true, active: "parakeet", failed: true, last: nil)
        XCTAssertTrue(fallback.contains("läuft"))
        XCTAssertFalse(fallback.contains("Parakeet") || fallback.contains("Cohere"))
        let lastParakeet = CohereRows.engineLine(selected: .cohereNano, installed: true, active: "cohere-nano-metal", failed: false, last: "parakeet")
        XCTAssertTrue(lastParakeet.contains("bisherigen Erkennung"))
        XCTAssertFalse(lastParakeet.contains("Parakeet") || lastParakeet.contains("Cohere"))
        XCTAssertEqual(ASREngine.parakeet.title, "Parakeet")
    }

    func testNewSelectionInvalidatesDownloadEvenAfterSwitchingBack() async throws {
        try profile { _, defaults, _ in
            let settings = Settings(defaults: defaults)
            let started = settings.asrChoiceID
            settings.asrEngine = .parakeet
            settings.asrEngine = .cohereNano
            XCTAssertNotEqual(started, settings.asrChoiceID)
            let second = settings.asrChoiceID
            defaults.set(ASREngine.parakeet.rawValue, forKey: ASREngine.defaultsKey)
            settings.reloadFromDefaults()
            XCTAssertNotEqual(second, settings.asrChoiceID)
            XCTAssertEqual(settings.asrEngine, .parakeet)
        }
    }

    func testOnlyAttributeKnownNonprivateDictation() async {
        let rig = PipelineContracts.Rig()
        let pipeline = rig.pipeline(local: PipelineContracts.text("Probe"))
        var request = rig.req(raw: true)
        let normal = await pipeline.run(samples: [], request)
        XCTAssertEqual(normal.recognitionEngine, "parakeet")
        var output = LocalSTT.Output(text: "Probe", ms: 1)
        output.engine = CohereBackend.coreML.statusName
        let early = await pipeline.run(samples: [], request, speculated: output)
        XCTAssertEqual(early.recognitionEngine, "cohere-nano-coreml")
        let stream = await pipeline.run(samples: [], request, recognized: ("Probe", 2))
        XCTAssertNil(stream.recognitionEngine)
        request.incognito = true
        let hidden = await pipeline.run(samples: [], request, speculated: output)
        XCTAssertNil(hidden.recognitionEngine)
    }
}

private actor ChangingCohere: CohereRecognizing {
    var loadedBackend: CohereBackend? = .metal
    var hasWordTimes: Bool { false }
    func warmUp() async {}
    func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval) async throws -> CohereResult {
        if loadedBackend != nil {
            loadedBackend = nil
            throw CohereSTT.Failure.hung
        }
        loadedBackend = .coreML
        return CohereResult(text: "Probe", ms: 1, backend: .coreML)
    }
}

extension ModelSelectionTests {
    func testReadinessAfterTimeoutAndSuccessfulRetry() async throws {
        let stt = LocalSTT(fallbackCandidates: { [] })
        await stt.configure(engine: { CohereConfig(engine: .cohereNano) }, cohere: ChangingCohere())
        let before = await stt.readiness()
        XCTAssertEqual(before.backend, .metal)
        do {
            _ = try await stt.transcribe(samples: [0.2], gate: .off)
            XCTFail("Fehlender Ersatz darf keine erfolgreiche Erkennung melden")
        } catch LocalSTT.STTError.notReady {}
        let failed = await stt.readiness()
        XCTAssertNil(AppState.activeEngine(selected: .cohereNano, backend: failed.backend, parakeetReady: failed.parakeet))
        let retry = try await stt.transcribe(samples: [0.2], gate: .off)
        let after = await stt.readiness()
        XCTAssertEqual(retry.engine, "cohere-nano-coreml")
        XCTAssertEqual(AppState.activeEngine(selected: .cohereNano, backend: after.backend, parakeetReady: after.parakeet), retry.engine)
    }
}

extension ModelSelectionTests {
    func testExistingLocalModelContract() async throws {
        var count = 0
        let products = Bundle(for: ModelSelectionTests.self).bundleURL.deletingLastPathComponent()
        let kernels = try XCTUnwrap(Bundle(url: products.appendingPathComponent("SuperWispr_CohereMetal.bundle")))
        for name in ["Kernels", "Alignment"] {
            XCTAssertNotNil(kernels.url(forResource: name, withExtension: "metal"), name)
        }
        await CohereContracts.runModelContract { name, passed, _ in
            count += 1
            XCTAssertTrue(passed, name)
        }
        XCTAssertGreaterThanOrEqual(count, 10)
    }

    func testExistingCLIStatusAndDoctor() async throws {
        try profile { env, defaults, models in
            defaults.set(ASREngine.parakeet.rawValue, forKey: ASREngine.defaultsKey)
            CLIContracts.status(&env, capture, home: models.deletingLastPathComponent()) { name, ok, _ in
                XCTAssertTrue(ok, name)
            }
            CLIContracts.doctor(&env, capture) { name, ok, _ in
                XCTAssertTrue(ok, name)
            }
        }
    }
}

extension ModelSelectionTests {
    func testMigratedSettingsFollowManualOptOutEvenWhenDownloadCompletes() async throws {
        guard CohereUpgrade.supported else { throw XCTSkip("Migration nur auf Apple Silicon") }
        try profile { _, defaults, models in
            defaults.removeObject(forKey: ASREngine.defaultsKey)
            let paths = CohereModelPaths(models: models)
            let settings = Settings(defaults: defaults)
            let plan = CohereUpgrade.begin(defaults, supported: true, metal4: false,
                                           metalInstalled: false, coreMLInstalled: false, parakeetInstalled: true)
            XCTAssertEqual(plan?.download, true)
            settings.reloadFromDefaults()
            XCTAssertEqual(settings.asrEngine, .cohereNano)
            XCTAssertNil(defaults.object(forKey: ASREngine.defaultsKey))
            XCTAssertEqual(AppState.activeEngine(selected: settings.asrEngine, backend: nil, parakeetReady: true), "parakeet")
            let choice = settings.asrChoiceID
            settings.asrEngine = .parakeet
            try install(paths.coreMLDir, CohereModelPaths.coreMLRequired)
            XCTAssertNotEqual(choice, settings.asrChoiceID)
            XCTAssertEqual(CohereConfig.current(defaults, paths: paths, metal4Available: false, parakeetInstalled: true).engine, .parakeet)
            XCTAssertEqual(Settings(defaults: defaults).asrEngine, .parakeet)
        }
    }
}


private actor TimestampProbe: CohereRecognizing {
    private(set) var requested: [Bool] = []
    var loadedBackend: CohereBackend? { .metal }
    var hasWordTimes: Bool { true }
    func warmUp() async {}
    func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval) async throws -> CohereResult {
        try await recognize(samples, config: config, loadTimeout: loadTimeout, timestamps: false)
    }
    func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval, timestamps: Bool) async throws -> CohereResult {
        requested.append(timestamps)
        return CohereResult(text: "Hallo", ms: 1, backend: .metal,
                            words: timestamps ? [CohereWord(text: "Hallo", start: 0.1, end: 0.4)] : [])
    }
}

extension ModelSelectionTests {
    /// Word-Alignment auf Metal läuft nur, wenn Wortzeiten wirklich angefordert sind (Streaming), nicht bei jedem
    /// normalen Kurz-Diktat; ohne alignment.json oder für ja/zh bleibt es aus.
    func testCohereWordAlignmentOnlyWhenRequested() async throws {
        XCTAssertFalse(CohereSTT.usesWordTimestamps(requested: false, available: true, language: .de))
        XCTAssertTrue(CohereSTT.usesWordTimestamps(requested: true, available: true, language: .de))
        XCTAssertTrue(CohereSTT.usesWordTimestamps(requested: true, available: true, language: .auto))
        XCTAssertFalse(CohereSTT.usesWordTimestamps(requested: true, available: false, language: .de))
        XCTAssertFalse(CohereSTT.usesWordTimestamps(requested: true, available: true, language: .ja))
        XCTAssertFalse(CohereSTT.usesWordTimestamps(requested: true, available: true, language: .zh))

        let probe = TimestampProbe()
        let stt = LocalSTT()
        await stt.configure(engine: { CohereConfig(engine: .cohereNano, mode: .clean, languages: LanguageSelection("de")) }, cohere: probe)
        let plain = try await stt.transcribe(samples: [0.1], gate: .off)
        XCTAssertTrue(plain.tokens.isEmpty && plain.pieces.isEmpty)
        let pieces = try await stt.pieces(samples: [Int16](repeating: 0, count: 1_600))
        XCTAssertEqual(pieces.map(\.text), [" Hallo"])
        let timed = try await stt.transcribe(samples: [0.1], gate: .off, timestamps: true)
        XCTAssertEqual(timed.tokens.count, 1)
        let requests = await probe.requested
        XCTAssertEqual(requests, [false, true, true])
    }
}
