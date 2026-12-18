import Foundation

/// Die Texterkennung verliest Code („COUPONS[codel;“). Steht dieselbe Zeile exakt im Fenstertext, im Terminal oder in der
/// Datei, gilt der exakte Wortlaut. Aus der Datei kommt außerdem die Zeilennummer.
enum AppShotSnap {
    private struct Candidate { var text: String; var key: [Character]; var digits: String; var line: Int? }

    private static func key(_ s: String) -> [Character] { s.lowercased().filter { !$0.isWhitespace } }
    private static func candidate(_ s: String, line: Int? = nil) -> Candidate? {
        let t = s.trimmingCharacters(in: .whitespaces), k = key(t)
        return k.count >= 4 ? Candidate(text: t, key: k, digits: t.filter(\.isNumber), line: line) : nil
    }

    /// 1 = gleich. Bricht ab, sobald `floor` nicht mehr erreichbar ist.
    static func similarity(_ a: [Character], _ b: [Character], floor: Double) -> Double {
        if a == b { return 1 }
        let n = max(a.count, b.count), limit = Int(Double(n) * (1 - floor))
        guard n > 0, abs(a.count - b.count) <= limit else { return 0 }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]; row[0] = i
            var best = i
            for j in 1...b.count {
                let v = min(row[j] + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = row[j]; row[j] = v; best = min(best, v)
            }
            if best > limit { return 0 }
        }
        return 1 - Double(row[b.count]) / Double(n)
    }

    /// Der eindeutig ähnlichste Kandidat. Andere Ziffern sind eine andere Zeile, kein Lesefehler.
    private static func match(_ line: Candidate, _ pool: [Candidate], floor: Double) -> (hit: Candidate, unique: Bool)? {
        guard !line.key.isEmpty else { return nil }
        let found = pool.compactMap { c -> (Candidate, Double)? in
            guard c.digits == line.digits else { return nil }
            let s = similarity(line.key, c.key, floor: floor)
            return s >= floor ? (c, s) : nil
        }.sorted { $0.1 > $1.1 }
        guard let best = found.first else { return nil }
        let rivals = found.dropFirst().filter { best.1 - $0.1 < 0.03 }
        guard rivals.allSatisfy({ $0.0.key == best.0.key }) else { return nil }
        return (best.0, rivals.isEmpty)
    }

    /// Zeilen des Codeausschnitts („14: const …“) mit Nummer
    static func numbered(_ snippet: String?) -> [(line: Int, text: String)] {
        (snippet ?? "").components(separatedBy: "\n").compactMap { row in
            guard let c = row.firstIndex(of: ":"), let n = Int(row[..<c]) else { return nil }
            return (n, String(row[row.index(after: c)...]).trimmingCharacters(in: .whitespaces))
        }
    }

    /// Nur die Zeilen in `rows`: der Rest des Bildes braucht die Rechnung nicht.
    static func snap(_ f: inout AppShotFacts, rows: Set<Int>) {
        let file = numbered(f.ctx.deepContext?.fileSnippet).compactMap { candidate($0.text, line: $0.line) }
        let exact = (f.text.flatMap { $0.components(separatedBy: "\n") } + (f.ctx.deepContext?.terminalTail ?? "").components(separatedBy: "\n"))
            .prefix(800).compactMap { candidate($0) }
        guard !file.isEmpty || !exact.isEmpty else { return }
        for r in rows where f.ocr.indices.contains(r) {
            // Im Editor kann die Zeilennummer vor dem Code mitgelesen sein
            let raw = f.ocr[r].text
            let bare = raw.replacingOccurrences(of: #"^\s*\d{1,5}\s+"#, with: "", options: .regularExpression)
            for option in Set([raw, bare]).sorted(by: { $0.count > $1.count }) {
                guard let line = candidate(option) else { continue }
                // Die Datei auf der Platte kann älter sein als das Bild: dort zählt nur fast Gleiches
                let seen = match(line, exact, floor: 0.8), disk = match(line, file, floor: 0.9)
                guard let hit = seen ?? disk else { continue }
                f.ocr[r].text = hit.hit.text
                if let d = match(candidate(hit.hit.text) ?? line, file, floor: 0.9), d.unique { f.ocr[r].fileLine = d.hit.line }
                break
            }
        }
    }
}
