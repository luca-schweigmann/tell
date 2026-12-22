import Foundation
import XCTest
import TellCore
@testable import SuperWispr

/// Regression: Aktives Glossar/Boosting darf das laufende Cohere-Streaming langer Diktate nicht abschalten.
@MainActor
final class CohereStreamingGlossaryTests: XCTestCase {
    private actor NoOpCohere: CohereRecognizing {
        var loadedBackend: CohereBackend? { .metal }
        var hasWordTimes: Bool { true }
        func warmUp() async {}
        func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval) async throws -> CohereResult {
            CohereResult(text: "", ms: 0, backend: .metal)
        }
        func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval, timestamps: Bool) async throws -> CohereResult {
            try await recognize(samples, config: config, loadTimeout: loadTimeout)
        }
    }

    func testEmptyCohereChunkIsAllowedOnlyForFileImport() async throws {
        let stt = LocalSTT()
        await stt.configure(engine: { CohereConfig(engine: .cohereNano) }, cohere: NoOpCohere())
        let pcm = StreamingContracts.speech(seconds: 2, pauses: [(0, 0.5)])
        var profile = DictationProfile(name: "Cohere")
        profile.sttEngine = .cohere
        do {
            _ = try await stt.recognizeProfile(pcm, profile: profile, terms: [])
            XCTFail("Leeres Live-Diktat wurde als Erfolg behandelt")
        } catch LocalSTT.STTError.notReady {}
        let chunk = try await stt.recognizeProfile(pcm, profile: profile, terms: [], fileChunk: true)
        XCTAssertEqual(chunk.text, "")
        XCTAssertNil(chunk.gated)
    }

    func testCohereStreamsWithActiveGlossaryWhileParakeetBoostAndRewriteStayWholeClip() async {
        XCTAssertTrue(LocalSTT.allowsStreaming(rewrite: false, boostTerms: ["Nordwind"], engine: .cohereNano))
        XCTAssertTrue(LocalSTT.allowsStreaming(rewrite: false, boostTerms: [], engine: .cohereNano))
        XCTAssertFalse(LocalSTT.allowsStreaming(rewrite: true, boostTerms: ["Nordwind"], engine: .cohereNano))
        XCTAssertFalse(LocalSTT.allowsStreaming(rewrite: false, boostTerms: ["Nordwind"], engine: .parakeet))
        XCTAssertTrue(LocalSTT.allowsStreaming(rewrite: false, boostTerms: [], engine: .parakeet))

        let cohere = LocalSTT()
        await cohere.configure(engine: { CohereConfig(engine: .cohereNano) }, cohere: NoOpCohere())
        let cohereAllows = await cohere.allowsStreaming(rewrite: false, boostTerms: ["Nordwind", "Supabase"])
        let parakeet = LocalSTT()
        let parakeetAllows = await parakeet.allowsStreaming(rewrite: false, boostTerms: ["Nordwind"])
        XCTAssertTrue(cohereAllows, "Cohere + aktives Glossar streamt weiter")
        XCTAssertFalse(parakeetAllows, "Parakeet-Boosting braucht weiterhin den ganzen Clip")
    }

    func testStreamingStaysActiveWithGlossaryAndGlossaryAppliesAtEnd() async throws {
        let glossaryTerms = ["Nordwind", "Supabase"]
        let glossaryAliases = ["nord wind": "Nordwind"]
        // dieselbe Entscheidung wie AppController beim Start/applyContext
        let enabled = LocalSTT.allowsStreaming(rewrite: false, boostTerms: glossaryTerms, engine: .cohereNano)
        XCTAssertTrue(enabled)

        let audio = StreamingContracts.speech(seconds: 60, pauses: stride(from: 3.0, to: 60, by: 3.3).map { ($0, 0.4) })
        let fake = StreamingContracts.Fake()
        let (stream, result) = await StreamingContracts.replay(audio, fake: fake, enabled: enabled)
        let resultText = try XCTUnwrap(result?.text, "Cohere-Streaming muss mit aktivem Glossar Stücke liefern")
        XCTAssertGreaterThanOrEqual(stream.chunks, 2)
        XCTAssertGreaterThanOrEqual(result!.chunks, 2)

        // Glossar/Alias wird am Ende der Pipeline auf den ganzen gestreamten Text angewendet.
        let rig = PipelineContracts.Rig()
        var pipeline = rig.pipeline(local: { _, _ in LocalSTT.Output(text: "DOPPELT", ms: 1) })
        pipeline.glossary = (glossaryTerms, glossaryAliases)
        pipeline.polisher = LocalPolisher(engine: .fastOnly, terms: glossaryTerms, aliases: glossaryAliases)
        let streamed = "\(resultText) Danke nord wind."
        let out = await pipeline.run(samples: [Int16](repeating: 0, count: 16_000), rig.req(raw: true),
                                     recognized: (streamed, 40))
        XCTAssertEqual(out.route, .neuralEngine)
        XCTAssertEqual(out.sttMs, 40)
        let pasted = try XCTUnwrap(rig.pasted.first)
        XCTAssertTrue(pasted.contains("Nordwind"), "Glossar-Alias am Ende angewendet: \(pasted)")
        XCTAssertFalse(pasted.contains("DOPPELT"), "keine zweite volle Erkennung nach dem Loslassen")

        // Gegenfall Parakeet + Glossar: Streaming bleibt aus, volle Erkennung übernimmt.
        let parakeetEnabled = LocalSTT.allowsStreaming(rewrite: false, boostTerms: glossaryTerms, engine: .parakeet)
        XCTAssertFalse(parakeetEnabled)
        let fakeOff = StreamingContracts.Fake()
        let (sOff, rOff) = await StreamingContracts.replay(audio, fake: fakeOff, enabled: parakeetEnabled)
        XCTAssertNil(rOff)
        XCTAssertEqual(sOff.chunks, 0)
        XCTAssertTrue(fakeOff.sizes.isEmpty)
    }
}
