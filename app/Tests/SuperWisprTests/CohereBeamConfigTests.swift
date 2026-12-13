import Foundation
import XCTest
@testable import CohereMetal

final class CohereBeamConfigTests: XCTestCase {
    func testGreedyUnlessExplicitlyEnabled() {
        for env in [[:], ["TELL_COHERE_BEAM": "true"], ["TELL_COHERE_BEAM": "0"], ["TELL_COHERE_BEAM_MARGIN": "1"]] {
            XCTAssertFalse(CohereBeamConfig(environment: env).enabled)
        }
        let config = CohereBeamConfig(environment: ["TELL_COHERE_BEAM": "1", "TELL_COHERE_BEAM_WIDTH": "2",
                                                   "TELL_COHERE_BEAM_MARGIN": "0.25", "TELL_COHERE_BEAM_ALPHA": "1"])
        XCTAssertTrue(config.enabled)
        XCTAssertEqual(config.width, 2)
        XCTAssertEqual(config.margin, 0.25)
        XCTAssertEqual(config.alpha, 1)
    }

    func testInvalidThresholdsAndMarginBoundary() {
        let config = CohereBeamConfig(environment: ["TELL_COHERE_BEAM_WIDTH": "99", "TELL_COHERE_BEAM_MARGIN": "inf",
                                                   "TELL_COHERE_BEAM_ALPHA": "nan"])
        XCTAssertEqual(config.width, 4)
        XCTAssertEqual(config.margin, 0.5)
        XCTAssertEqual(config.alpha, 0.8)
        XCTAssertTrue(CohereBeamConfig.shouldRescore(0.49, threshold: 0.5, width: 4))
        for margin: Float in [0.5, 0.75, .nan, .infinity, -1] {
            XCTAssertFalse(CohereBeamConfig.shouldRescore(margin, threshold: 0.5, width: 4))
        }
        XCTAssertFalse(CohereBeamConfig.shouldRescore(0, threshold: 0.5, width: 1))
    }

    func testTokenMaskMatchesModelFormat() throws {
        let json = #"{"pieces":["<s>","▁","!","▁Zeit","ä","123","<0xAB>","EOS"],"special":[0]}"#
        let vocab = try JSONDecoder().decode(BeamVocabulary.self, from: Data(json.utf8))
        XCTAssertEqual(vocab.wordMask(eos: 7), [0, 0, 0, 1, 1, 1, 0, 0])
    }
}
