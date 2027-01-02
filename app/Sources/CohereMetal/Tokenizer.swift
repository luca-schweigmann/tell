import Foundation
import TellCore

/// Token ids to text, as the model's tokenizer decodes them: special tokens dropped, "▁" to a space, byte-fallback
/// pieces (<0xNN>) joined into UTF-8, the leading space stripped, then trimmed (as the processor does).
final class Detokenizer {
    private let pieces: [[UInt8]]
    private let isByte: [Bool]
    private let special: Set<Int>

    private struct Vocab: Decodable {
        let pieces: [String]
        let special: [Int]
    }

    init(folder: URL) throws {
        let vocab = try JSONDecoder().decode(Vocab.self, from: Data(contentsOf: folder.appendingPathComponent("vocab.json")))
        special = Set(vocab.special)
        var bytes: [[UInt8]] = []
        var flags: [Bool] = []
        for piece in vocab.pieces {
            if piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">"), let b = UInt8(piece.dropFirst(3).prefix(2), radix: 16) {
                bytes.append([b])
                flags.append(true)
            } else {
                bytes.append(Array(piece.replacingOccurrences(of: "\u{2581}", with: " ").utf8))
                flags.append(false)
            }
        }
        pieces = bytes
        isByte = flags
    }

    /// One byte per token id below `count`, 1 for a token the decoder must not write: its text holds a script outside
    /// `allowed` (names as in `LanguageSelection.scripts`, whose rule this is; Latin is always allowed). Special tokens
    /// and byte-fallback pieces stay open, so decoding can always end and any character can still be spelled.
    func blockedTokens(allowed: [String], count: Int) -> [UInt8] {
        (0..<count).map { id in
            guard id < pieces.count, !special.contains(id), !isByte[id] else { return 0 }
            return LanguageSelection.foreignScript(in: String(decoding: pieces[id], as: UTF8.self), allowed: allowed) == nil ? 0 : 1
        }
    }

    func decode(_ ids: [Int]) -> String {
        var out: [UInt8] = []
        for id in ids where id >= 0 && id < pieces.count && !special.contains(id) {
            out += pieces[id]
        }
        var text = String(decoding: out, as: UTF8.self)
        if text.hasPrefix(" ") { text.removeFirst() }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
