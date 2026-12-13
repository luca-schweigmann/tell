import Foundation

/// Read once by the benchmark. The app's production transcriber stays greedy.
public struct CohereBeamConfig: Sendable {
    public let enabled: Bool
    public let width: Int
    public let margin: Float
    public let alpha: Double

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        enabled = environment["TELL_COHERE_BEAM"] == "1"
        let w = Int(environment["TELL_COHERE_BEAM_WIDTH"] ?? "") ?? 4
        let m = Float(environment["TELL_COHERE_BEAM_MARGIN"] ?? "") ?? 0.5
        let a = Double(environment["TELL_COHERE_BEAM_ALPHA"] ?? "") ?? 0.8
        width = (2...4).contains(w) ? w : 4
        margin = m.isFinite && m >= 0 && m < 1e9 ? m : 0.5
        alpha = (0...2).contains(a) ? a : 0.8
    }

    static func shouldRescore(_ minimum: Float, threshold: Float, width: Int) -> Bool {
        width > 1 && minimum.isFinite && minimum >= 0 && threshold.isFinite && minimum < threshold
    }
}

/// Same on-disk object as Detokenizer. Special tokens (including EOS), byte
/// escapes and punctuation alone give no evidence of an uncertain word.
struct BeamVocabulary: Decodable {
    let pieces: [String]
    let special: [Int]

    func wordMask(eos: Int) -> [UInt8] {
        let skip = Set(special).union([eos])
        return pieces.enumerated().map { id, piece in
            if skip.contains(id) || (piece.hasPrefix("<0x") && piece.hasSuffix(">")) { return 0 }
            return piece.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) ? 1 : 0
        }
    }
}
