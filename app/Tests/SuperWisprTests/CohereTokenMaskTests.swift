@testable import CohereMetal
import Metal
@testable import SuperWispr
import TellCore
import XCTest

/// tell-feedback#2: Bei Deutsch und Englisch darf Cohere keine fremde Schrift schreiben. Die Sperre greift beim Dekodieren,
/// `foreignScript` prüft danach weiter.
final class CohereTokenMaskTests: XCTestCase {
    // MARK: Maske

    private static let pieces = [
        "<|endoftext|>", "<|中文|>", "<0xC3>", "<0xE4>", "▁Hallo", "ß", "äöüß", "42", ".", "。", "😀", "é",
        "漢字", "▁日", "ひら", "カナ", "한국", "▁при", "سلام", "हिन्दी", "ไทย", "עברית", "a中",
        "π", "▁Ω", "αβ",
    ]

    private func blocked(_ languages: String, count: Int = pieces.count) throws -> [String] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tell-vocab-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try JSONSerialization.data(withJSONObject: ["pieces": Self.pieces, "special": [0, 1]])
            .write(to: folder.appendingPathComponent("vocab.json"))
        let scripts = try XCTUnwrap(LanguageSelection(languages).scripts)
        let mask = try Detokenizer(folder: folder).blockedTokens(allowed: scripts, count: count)
        XCTAssertEqual(mask.count, count, "der Kernel liest ein Byte je Token-ID")
        XCTAssertTrue(mask.dropFirst(Self.pieces.count).allSatisfy { $0 == 0 }, "IDs ohne Text bleiben offen")
        return zip(Self.pieces, mask).filter { $0.1 != 0 }.map(\.0)
    }

    func testMaskBlocksExactlyTheScriptsNoChosenLanguageUses() throws {
        let foreign = ["漢字", "▁日", "ひら", "カナ", "한국", "▁при", "سلام", "हिन्दी", "ไทย", "עברית", "a中", "αβ"]
        XCTAssertEqual(try blocked("de,en"), foreign)
        XCTAssertEqual(try blocked("de"), foreign)
        XCTAssertEqual(try blocked("de,ja"), ["한국", "▁при", "سلام", "हिन्दी", "ไทย", "עברית", "αβ"])
        XCTAssertEqual(try blocked("de,el"), foreign.filter { $0 != "αβ" })
        XCTAssertEqual(try blocked("de,en", count: Self.pieces.count + 6), foreign)
    }

    // MARK: Kernel

    private static let end = 3, highest = 41, second = 7, bestAllowed = 90

    /// Logits: Token 41 vor 7 vor 90, alle anderen darunter. Läuft durch dieselben Kernel wie ein Schritt der Engine.
    private func nextToken(_ kernel: String, blocked: [UInt8]?, device: MTLDevice, library: MTLLibrary) throws -> Int {
        let N = 100, K = 1024, four = kernel.hasPrefix("gemv_q4"), perGroup = four ? 16 : 32
        func buffer<T>(_ values: [T]) -> MTLBuffer {
            values.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)! }
        }
        func pipeline(_ name: String, ints: [Int: Int32] = [:], bools: [Int: Bool] = [:]) throws -> MTLComputePipelineState {
            let constants = MTLFunctionConstantValues()
            for (index, value) in ints { withUnsafePointer(to: value) { constants.setConstantValue($0, type: .int, index: index) } }
            for (index, value) in bools { withUnsafePointer(to: value) { constants.setConstantValue($0, type: .bool, index: index) } }
            return try device.makeComputePipelineState(function: library.makeFunction(name: name, constantValues: constants))
        }
        var logits = (0..<N).map { Float($0) / 100 }
        logits[Self.highest] = 9
        logits[Self.second] = 8
        logits[Self.bestAllowed] = 7

        let weights = four ? buffer([UInt8](repeating: 0, count: N * K / 2)) : buffer([Int8](repeating: 1, count: N * K))
        let scales = four ? buffer(logits.flatMap { [SIMD2<Float16>](repeating: [0, Float16($0)], count: K / 32) }) : buffer(logits)
        let x = buffer([Float](repeating: 1 / Float(K), count: K)), norm = buffer([Float](repeating: 1, count: K))
        let pairs = buffer([Int64](repeating: 0, count: (N + perGroup - 1) / perGroup))
        let state = buffer([0, 0, 1, 8, Int32(Self.end), 0, 0, 0] as [Int32])
        let tokens = buffer([Int32](repeating: -1, count: 8)), indirect = buffer([UInt32](repeating: 1, count: 30))
        let embed = buffer([Float16](repeating: 0, count: N * K))

        let commands = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
        let e = try XCTUnwrap(commands.makeComputeCommandEncoder())
        let ints: [Int: Int32] = four ? [0: Engine.Epi.argmax.rawValue, 7: Int32(K / 32)] : [0: Engine.Epi.argmax.rawValue]
        e.setComputePipelineState(try pipeline(kernel, ints: ints, bools: [2: true, 4: true, 5: four, 6: true, 9: blocked != nil]))
        for (index, bound) in [weights, x, scales, pairs].enumerated() { e.setBuffer(bound, offset: 0, index: index) }
        var params = (Int32(N), Int32(K), Int32(1), Float(1), Float(1e-5))
        e.setBytes(&params, length: 20, index: 4)
        e.setBuffer(state, offset: 0, index: 5)
        e.setBuffer(norm, offset: 0, index: 6)
        if let blocked { e.setBuffer(buffer(blocked), offset: 0, index: 7) }
        e.setThreadgroupMemoryLength((16 * (K / 32 + 1) + K / 32 + 8) * 4, index: 0)
        let group = MTLSize(width: 256, height: 1, depth: 1)
        var groups = Int32((N + perGroup - 1) / perGroup), numIndirect = Int32(10)
        e.dispatchThreadgroups(MTLSize(width: Int(groups), height: 1, depth: 1), threadsPerThreadgroup: group)
        e.setComputePipelineState(try pipeline("dec_next"))
        for (index, bound) in [pairs, tokens, state].enumerated() { e.setBuffer(bound, offset: 0, index: index) }
        e.setBytes(&groups, length: 4, index: 3)
        e.setBuffer(embed, offset: 0, index: 4)
        e.setBuffer(device.makeBuffer(length: K * 4)!, offset: 0, index: 5)
        e.setBuffer(indirect, offset: 0, index: 6)
        e.setBytes(&numIndirect, length: 4, index: 7)
        e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: group)
        e.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw error }
        return Int(tokens.contents().assumingMemoryBound(to: Int32.self)[1])
    }

    /// Ohne Metal 4 (macOS 14 und 15) gibt es diesen Weg nicht, dort erkennt CoreML.
    func testBlockedTokenNeverWinsEvenWithTheHighestLogit() throws {
        guard #available(macOS 26, *), let device = MTLCreateSystemDefaultDevice() else { return }
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let bundle = try XCTUnwrap(Bundle(url: products.appendingPathComponent(KernelSource.bundleName)))
        let source = try String(contentsOf: XCTUnwrap(bundle.url(forResource: "Kernels", withExtension: "metal")), encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: GPU.metal4Options())

        for kernel in ["gemv_q4_r2", "gemv_q8_r4"] {
            func next(blocked ids: [Int]?) throws -> Int {
                let mask = ids.map { ids in (0..<100).map { ids.contains($0) ? UInt8(1) : 0 } }
                return try nextToken(kernel, blocked: mask, device: device, library: library)
            }
            XCTAssertEqual(try next(blocked: nil), Self.highest, "\(kernel): ohne Maske gewinnt der höchste Logit")
            XCTAssertEqual(try next(blocked: []), Self.highest, "\(kernel): leere Maske ändert nichts")
            XCTAssertEqual(try next(blocked: [Self.highest, Self.second]), Self.bestAllowed,
                           "\(kernel): gesperrtes Token gewählt statt des besten erlaubten")
            XCTAssertEqual(try next(blocked: Array(0..<100).filter { $0 != Self.end }), Self.end,
                           "\(kernel): ganz gesperrte Gruppen dürfen das Ende nicht verdrängen")
        }
    }

    // MARK: Verdrahtung

    private actor Metal: CohereMetalTranscribing {
        private(set) var calls: [(language: String, scripts: [String]?, timestamps: Bool)] = []
        func transcribe(_ audio: [Float], mode: Engine.Mode, language: String, allowedScripts: [String]?,
                        timestamps: Bool) async throws -> Engine.Transcript {
            calls.append((language, allowedScripts, timestamps))
            return Engine.Transcript(text: "Hallo.", words: [], timing: .init(), alignSeconds: 0, alignmentError: nil)
        }
    }

    func testChosenLanguagesReachTheDecoderAsScripts() async throws {
        for (stored, language, scripts) in [("de,en", "auto", []), ("de,ja", "auto", ["hiragana", "katakana", "han"]),
                                            ("de", "de", []), ("auto", "auto", nil)] as [(String, String, [String]?)] {
            for timed in [false, true] {
                let metal = Metal()
                let config = CohereConfig(engine: .cohereNano, languages: LanguageSelection(stored))
                _ = try await CohereSTT.run(metal, [0.1], config, timed: timed)
                let call = await metal.calls[0]
                XCTAssertEqual(call.language, language, stored)
                XCTAssertEqual(call.scripts, scripts, "\(stored), Wortzeiten \(timed)")
                XCTAssertEqual(call.timestamps, timed)
            }
        }
    }

    /// Merkt sich je Lauf die Wahl, mit der `LocalSTT` Cohere ruft
    private actor Recorder: CohereRecognizing {
        private(set) var languages: [LanguageSelection] = []
        var loadedBackend: CohereBackend? { .metal }
        var hasWordTimes: Bool { true }
        func warmUp() async {}
        func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval) async throws -> CohereResult {
            languages.append(config.languages)
            return CohereResult(text: "Hallo.", ms: 1, backend: .metal, words: [CohereWord(text: "Hallo.", start: 0, end: 0.4)])
        }
    }

    func testDictationStreamingMeetingAndFileKeepBothLanguages() async throws {
        let recorder = Recorder(), stt = LocalSTT()
        await stt.configure(engine: { CohereConfig(engine: .cohereNano, languages: LanguageSelection("de,en")) }, cohere: recorder)
        let pcm = await StreamingContracts.speech(seconds: 1, pauses: [])
        _ = try await stt.transcribe(samples: LocalSTT.floats(pcm), gate: .postOnly)
        _ = try await stt.pieces(samples: pcm)
        _ = try await stt.transcribe(samples: LocalSTT.floats(pcm), timestamps: true)
        let settings = await recorder.languages
        XCTAssertEqual(settings.map(\.stored), ["de,en", "de,en", "de,en"], "Diktat, Streaming, Meeting")

        // Das Profil gewinnt vor den Einstellungen, auch nach dem Weg über Speicher und Sync.
        await stt.configure(engine: { CohereConfig(engine: .cohereNano) }, cohere: recorder)
        var profile = DictationProfile(name: "Zwei Sprachen")
        profile.sttEngine = .cohere
        profile.language = LanguageSelection(["de", "en"]).stored
        profile = try JSONDecoder().decode(DictationProfile.self, from: JSONEncoder().encode(profile))
        _ = try await stt.recognizeProfile(pcm, profile: profile, terms: [])
        _ = try await stt.recognizeProfile(pcm, profile: profile, terms: [], fileChunk: true)
        let profiles = await recorder.languages.dropFirst(settings.count)
        XCTAssertEqual(profiles.map(\.stored), ["de,en", "de,en"], "Diktat und Datei mit Profil")
        XCTAssertEqual(profiles.map(\.scripts), [[], []])
    }
}
