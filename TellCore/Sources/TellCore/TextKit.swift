import Foundation

/// Zeichenklassen und Textwerkzeuge mit genau der Semantik, die die frühere Python-Nachbearbeitung hatte
/// (`str.isalpha`, `str.isalnum`, `\w`, `\d`, `casefold`, `difflib.SequenceMatcher`). Gearbeitet wird auf
/// Unicode-Skalaren, also mit denselben Indizes wie Python-`str`. Rein, ohne Abhängigkeiten.
public enum TextKit {
    // MARK: Zeichenklassen (Python-`str`-Semantik)

    @inline(__always) public static func isAlpha(_ c: Unicode.Scalar) -> Bool {
        if c.isASCII { let v = c.value; return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) }
        switch c.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }

    /// `\d` in einem Python-`str`-Muster: Dezimalziffer (Kategorie Nd)
    @inline(__always) public static func isDecimal(_ c: Unicode.Scalar) -> Bool {
        if c.isASCII { return c.value >= 48 && c.value <= 57 }
        return c.properties.generalCategory == .decimalNumber
    }

    @inline(__always) public static func isNumeric(_ c: Unicode.Scalar) -> Bool {
        if c.isASCII { return c.value >= 48 && c.value <= 57 }
        return c.properties.numericType != nil
    }

    /// `str.isalnum` für ein Zeichen
    @inline(__always) public static func isAlnum(_ c: Unicode.Scalar) -> Bool { isAlpha(c) || isNumeric(c) }

    /// `\w` in einem Python-`str`-Muster
    @inline(__always) public static func isWord(_ c: Unicode.Scalar) -> Bool { c == "_" || isAlnum(c) }

    /// `[^\W\d_]`: Wortzeichen ohne Dezimalziffer und Unterstrich
    @inline(__always) public static func isLetterish(_ c: Unicode.Scalar) -> Bool { isAlnum(c) && !isDecimal(c) }

    @inline(__always) public static func isUpper(_ c: Unicode.Scalar) -> Bool {
        if c.isASCII { return c.value >= 65 && c.value <= 90 }
        return c.properties.isUppercase
    }

    @inline(__always) public static func isLower(_ c: Unicode.Scalar) -> Bool {
        if c.isASCII { return c.value >= 97 && c.value <= 122 }
        return c.properties.isLowercase
    }

    @inline(__always) public static func isSpace(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x20, 0x09...0x0D, 0x1C...0x1F, 0x85, 0xA0: return true
        default: return c.value > 0x7F && c.properties.isWhitespace
        }
    }

    /// `s[:1].isupper()`
    public static func startsUpper<S: Sequence>(_ s: S) -> Bool where S.Element == Unicode.Scalar {
        var it = s.makeIterator()
        guard let first = it.next() else { return false }
        return isUpper(first)
    }

    /// `str.isupper()`: mindestens ein Buchstabe mit Groß/Klein, keiner davon klein
    public static func isUpperString(_ s: String) -> Bool {
        var cased = false
        for c in s.unicodeScalars {
            if isLower(c) { return false }
            if isUpper(c) { cased = true }
        }
        return cased
    }

    public static func isAlphaString(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy(isAlpha)
    }

    public static func isAlnumString<S: Collection>(_ s: S) -> Bool where S.Element == Unicode.Scalar {
        !s.isEmpty && s.allSatisfy(isAlnum)
    }

    // MARK: casefold

    /// `str.casefold()` für alles, was in Diktaten vorkommt (klein, ß/ẞ → ss)
    public static func casefold(_ s: String) -> String {
        var ascii = true
        for c in s.unicodeScalars where !c.isASCII { ascii = false; break }
        if ascii { return s.lowercased() }
        var out = s.lowercased()
        if out.unicodeScalars.contains(where: { $0 == "ß" || $0 == "ẞ" }) {
            out = out.replacingOccurrences(of: "ß", with: "ss").replacingOccurrences(of: "ẞ", with: "ss")
        }
        return out
    }

    // MARK: Ziffernfolgen

    /// `re.findall(r"\d+", s)`
    public static func digitRuns<S: Sequence>(_ s: S) -> [String] where S.Element == Unicode.Scalar {
        var out: [String] = [], cur = String.UnicodeScalarView()
        for c in s {
            if isDecimal(c) { cur.append(c) } else if !cur.isEmpty { out.append(String(cur)); cur = String.UnicodeScalarView() }
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }
}

/// Port von `difflib.SequenceMatcher(None, a, b, autojunk=False)`: dieselben Blöcke, dieselben Opcodes, dieselbe
/// `ratio()` wie Python (Ratcliff/Obershelp, nicht LCS). Ohne Junk-Heuristik, wie überall im Projekt verwendet.
public struct SequenceMatcher<Element: Hashable> {
    public enum Tag: String, Sendable { case equal, replace, delete, insert }
    public struct Opcode: Equatable, Sendable {
        public var tag: Tag
        public var i1: Int, i2: Int, j1: Int, j2: Int
    }

    public let a: [Element]
    public let b: [Element]

    public init(_ a: [Element], _ b: [Element]) { self.a = a; self.b = b }

    /// `find_longest_match` ohne Junk: früheste längste Übereinstimmung in a[alo..<ahi] / b[blo..<bhi].
    /// Gleiche Suchreihenfolge wie Python (i aufsteigend, j aufsteigend, nur echtes `>` ersetzt), also gleiche Blöcke.
    private func longestMatch(_ alo: Int, _ ahi: Int, _ blo: Int, _ bhi: Int, _ prev: inout [Int], _ cur: inout [Int]) -> (Int, Int, Int) {
        var besti = alo, bestj = blo, bestsize = 0
        let width = bhi - blo
        for x in 0...width { prev[x] = 0 }
        for i in alo..<ahi {
            let ai = a[i]
            cur[0] = 0
            for j in blo..<bhi {
                let x = j - blo + 1
                if b[j] == ai {
                    let k = prev[x - 1] + 1
                    cur[x] = k
                    if k > bestsize { besti = i - k + 1; bestj = j - k + 1; bestsize = k }
                } else {
                    cur[x] = 0
                }
            }
            swap(&prev, &cur)
        }
        return (besti, bestj, bestsize)
    }

    public func matchingBlocks() -> [(Int, Int, Int)] {
        var queue = [(0, a.count, 0, b.count)]
        var blocks: [(Int, Int, Int)] = []
        var prev = [Int](repeating: 0, count: b.count + 1), cur = prev
        while let (alo, ahi, blo, bhi) = queue.popLast() {
            let (i, j, k) = longestMatch(alo, ahi, blo, bhi, &prev, &cur)
            if k > 0 {
                blocks.append((i, j, k))
                if alo < i && blo < j { queue.append((alo, i, blo, j)) }
                if i + k < ahi && j + k < bhi { queue.append((i + k, ahi, j + k, bhi)) }
            }
        }
        blocks.sort { $0.0 != $1.0 ? $0.0 < $1.0 : ($0.1 != $1.1 ? $0.1 < $1.1 : $0.2 < $1.2) }
        var merged: [(Int, Int, Int)] = []
        var (i1, j1, k1) = (0, 0, 0)
        for (i2, j2, k2) in blocks {
            if i1 + k1 == i2 && j1 + k1 == j2 { k1 += k2 } else {
                if k1 > 0 { merged.append((i1, j1, k1)) }
                (i1, j1, k1) = (i2, j2, k2)
            }
        }
        if k1 > 0 { merged.append((i1, j1, k1)) }
        merged.append((a.count, b.count, 0))
        return merged
    }

    public func ratio() -> Double {
        let total = a.count + b.count
        guard total > 0 else { return 1.0 }
        let m = matchingBlocks().reduce(0) { $0 + $1.2 }
        return 2.0 * Double(m) / Double(total)
    }

    public func opcodes() -> [Opcode] {
        var i = 0, j = 0
        var out: [Opcode] = []
        for (ai, bj, size) in matchingBlocks() {
            let tag: Tag? = (i < ai && j < bj) ? .replace : (i < ai ? .delete : (j < bj ? .insert : nil))
            if let tag { out.append(Opcode(tag: tag, i1: i, i2: ai, j1: j, j2: bj)) }
            i = ai + size; j = bj + size
            if size > 0 { out.append(Opcode(tag: .equal, i1: ai, i2: i, j1: bj, j2: j)) }
        }
        return out
    }
}

extension SequenceMatcher where Element == Unicode.Scalar {
    /// `SequenceMatcher(None, a, b, autojunk=False).ratio()` auf zwei Strings
    public static func ratio(_ a: String, _ b: String) -> Double {
        SequenceMatcher(Array(a.unicodeScalars), Array(b.unicodeScalars)).ratio()
    }
}
