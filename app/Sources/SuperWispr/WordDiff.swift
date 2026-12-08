import SwiftUI

/// Einfacher Wort-Diff (LCS) zwischen Rohtext und polierter Fassung.
enum WordDiff {
    struct Result {
        var left: [(word: String, changed: Bool)]
        var right: [(word: String, changed: Bool)]
    }

    private static func key(_ w: String) -> String {
        w.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
    }

    static func compute(_ a: String, _ b: String) -> Result {
        let aw = a.split(whereSeparator: \.isWhitespace).map(String.init)
        let bw = b.split(whereSeparator: \.isWhitespace).map(String.init)
        let ak = aw.map(key), bk = bw.map(key)
        let n = aw.count, m = bw.count
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        if n > 0, m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    dp[i][j] = ak[i] == bk[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }
        var left = aw.map { ($0, true) }, right = bw.map { ($0, true) }
        var i = 0, j = 0
        while i < n, j < m {
            if ak[i] == bk[j] { left[i].1 = false; right[j].1 = false; i += 1; j += 1 }
            else if dp[i + 1][j] >= dp[i][j + 1] { i += 1 } else { j += 1 }
        }
        return Result(left: left, right: right)
    }

    static func attributed(_ words: [(word: String, changed: Bool)], highlight: Color) -> AttributedString {
        var out = AttributedString()
        for (idx, w) in words.enumerated() {
            var piece = AttributedString(w.word)
            if w.changed { piece.backgroundColor = highlight.opacity(0.28) }
            out += piece
            if idx < words.count - 1 { out += AttributedString(" ") }
        }
        return out
    }
}
