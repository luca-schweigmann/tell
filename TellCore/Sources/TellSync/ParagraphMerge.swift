import Foundation

// Absatz-diff3 (D-017 · S3): Mac und iPhone bearbeiten dieselbe Notiz parallel. Statt Ganz-Notiz-LWW (verliert still
// Text) werden beide Fassungen gegen die gemeinsame Basis abgeglichen:
// - nur eine Seite ändert einen Bereich → diese Änderung gilt
// - beide ändern gleich → einmal
// - beide fügen an derselben Stelle Neues ein → beides (erst `a`, dann `b`), kein Konflikt
// - gleich lange geänderte Bereiche → Absatz für Absatz (Konflikt nur, wo derselbe Absatz verschieden geändert wurde)
// - beide ändern denselben Absatz verschieden → sichtbarer Konfliktblock mit beiden Fassungen (0 Textverlust)
// Absätze trennt `\n\n`; Teilen und Zusammensetzen ist verlustfrei. Spezifikation und Vektoren: `contract/diff3.md`,
// `contract/diff3-vectors.json`. Aufrufer ordnen `a`/`b` deterministisch (niedrigere Version zuerst), damit jedes Gerät
// denselben Text erzeugt.

public enum ParagraphMerge {
    public static let separator = "\n\n"

    public struct Result: Sendable, Equatable {
        public var text: String
        public var conflicts: Int
    }

    public static func conflictStart(_ label: String) -> String { "[Konflikt: Version \(label)]" }
    public static let conflictEnd = "[Konflikt: Ende]"
    public static let deletedPlaceholder = "(gelöscht)"

    public static func paragraphs(_ text: String) -> [String] { text.components(separatedBy: separator) }

    public static func merge(base: String, a: String, b: String, labelA: String, labelB: String) -> Result {
        merge(base: base, a: a, b: b, labelA: labelA, labelB: labelB, revertedA: false, revertedB: false)
    }

    /// Wie `merge(base:a:b:labelA:labelB:)`, zusätzlich mit dem Wissen, dass eine Seite nach eigenen Änderungen
    /// bewusst wieder auf den Basis-Text zurückgekehrt ist. Ein solcher Revert darf nicht als „unverändert" gelten
    /// und die andere Seite still überschreiben: statt LWW bleibt beides sichtbar im Konfliktblock.
    public static func merge(base: String, a: String, b: String, labelA: String, labelB: String,
                             revertedA: Bool, revertedB: Bool) -> Result {
        if a == b { return Result(text: a, conflicts: 0) }
        if a == base {
            if revertedA, b != base { return conflictOnly(a: a, b: b, labelA: labelA, labelB: labelB) }
            return Result(text: b, conflicts: 0)
        }
        if b == base {
            if revertedB, a != base { return conflictOnly(a: a, b: b, labelA: labelA, labelB: labelB) }
            return Result(text: a, conflicts: 0)
        }
        let o = paragraphs(base), pa = paragraphs(a), pb = paragraphs(b)
        let ma = Dictionary(uniqueKeysWithValues: lcs(o, pa))
        let mb = Dictionary(uniqueKeysWithValues: lcs(o, pb))
        var out: [String] = []
        var conflicts = 0
        var io = 0, ia = 0, ib = 0

        func resolve(_ so: ArraySlice<String>, _ sa: ArraySlice<String>, _ sb: ArraySlice<String>) {
            let co = Array(so), ca = Array(sa), cb = Array(sb)
            if ca == co { out += cb; return }
            if cb == co { out += ca; return }
            if ca == cb { out += ca; return }
            if co.isEmpty { out += ca + cb; return }
            // gleich lange Bereiche: Absatz für Absatz (Mac ändert Absatz 1, iPhone Absatz 2 → kein Konflikt)
            if ca.count == co.count, cb.count == co.count {
                var merged: [String] = []
                for i in co.indices {
                    if ca[i] == co[i] { merged.append(cb[i]) }
                    else if cb[i] == co[i] || ca[i] == cb[i] { merged.append(ca[i]) }
                    else { break }
                }
                if merged.count == co.count { out += merged; return }
            }
            conflicts += 1
            out.append(conflictStart(labelA))
            out += ca.isEmpty ? [deletedPlaceholder] : ca
            out.append(conflictStart(labelB))
            out += cb.isEmpty ? [deletedPlaceholder] : cb
            out.append(conflictEnd)
        }

        while true {
            var stable: (o: Int, a: Int, b: Int)?
            var k = io
            while k < o.count {
                if let x = ma[k], let y = mb[k], x >= ia, y >= ib { stable = (k, x, y); break }
                k += 1
            }
            guard let s = stable else {
                resolve(o[io...], pa[ia...], pb[ib...])
                break
            }
            if s.o == io, s.a == ia, s.b == ib {
                out.append(o[io])
                io += 1; ia += 1; ib += 1
                continue
            }
            resolve(o[io..<s.o], pa[ia..<s.a], pb[ib..<s.b])
            io = s.o; ia = s.a; ib = s.b
        }
        return Result(text: out.joined(separator: separator), conflicts: conflicts)
    }

    private static func conflictOnly(a: String, b: String, labelA: String, labelB: String) -> Result {
        let pa = a.isEmpty ? [] : paragraphs(a)
        let pb = b.isEmpty ? [] : paragraphs(b)
        var out: [String] = [conflictStart(labelA)]
        out += pa.isEmpty ? [deletedPlaceholder] : pa
        out.append(conflictStart(labelB))
        out += pb.isEmpty ? [deletedPlaceholder] : pb
        out.append(conflictEnd)
        return Result(text: out.joined(separator: separator), conflicts: 1)
    }

    /// Längste gemeinsame Teilfolge als aufsteigende Indexpaare (x in `x`, y in `y`). Gleichstand: frühester Treffer in `y`.
    static func lcs(_ x: [String], _ y: [String]) -> [(Int, Int)] {
        let n = x.count, m = y.count
        guard n > 0, m > 0 else { return [] }
        var t = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                t[i][j] = x[i] == y[j] ? t[i + 1][j + 1] + 1 : max(t[i + 1][j], t[i][j + 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var i = 0, j = 0
        while i < n, j < m {
            if x[i] == y[j] { pairs.append((i, j)); i += 1; j += 1 }
            else if t[i + 1][j] >= t[i][j + 1] { i += 1 }
            else { j += 1 }
        }
        return pairs
    }
}
