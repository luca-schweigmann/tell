import Foundation

/// Design-System-Lint im Selftest (Gate A, `outtrue`-Muster): liest dieselbe `design-lint.rules.json` wie der globale
/// Hook (`~/.agents/scripts/swift-design-lint.py`), leert Kommentare (und ohne `includeStrings` auch Strings) genau wie
/// das Skript und vergleicht mit der Ratchet-Baseline `lint/design-system-baseline.json`. Jede Meldung nennt den Fix.
struct DesignLint {
    struct Rule: Decodable {
        var id: String
        var pattern: String
        var message: String
        var includeStrings: Bool?
    }
    struct Config: Decodable {
        var tokenFiles: [String]?
        var excludeGlobs: [String]?
        var baseline: String?
        var rules: [Rule]
    }
    struct Violation: CustomStringConvertible {
        var file: String
        var line: Int
        var rule: String
        var message: String
        var description: String { "\(file):\(line): [\(rule)] \(message)" }
    }

    let root: URL
    let config: Config
    private let compiled: [(Rule, NSRegularExpression)]

    /// `root` = Ordner mit `design-lint.rules.json` (App-Root `app/`)
    init?(root: URL) {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("design-lint.rules.json")),
              let cfg = try? JSONDecoder().decode(Config.self, from: data) else { return nil }
        self.init(root: root, config: cfg)
    }

    init?(root: URL, config: Config) {
        var out: [(Rule, NSRegularExpression)] = []
        for r in config.rules {
            guard let rx = try? NSRegularExpression(pattern: r.pattern, options: [.anchorsMatchLines]) else { return nil }
            out.append((r, rx))
        }
        self.root = root; self.config = config; compiled = out
    }

    /// App-Root aus dem Quell-Checkout (nil im ausgelieferten Binary ohne Repo)
    static var appRoot: URL? {
        guard let u = SelfTestRepoRoot.app else { return nil }
        return FileManager.default.fileExists(atPath: u.appendingPathComponent("design-lint.rules.json").path) ? u : nil
    }

    var ruleIDs: [String] { compiled.map(\.0.id) }

    // MARK: Treffer

    /// Treffer je Regel (Zeilennummern) in einem Quelltext
    func hits(in source: String) -> [String: [Int]] {
        var variants: [Bool: String] = [:]
        var out: [String: [Int]] = [:]
        for (rule, rx) in compiled {
            let strip = !(rule.includeStrings ?? false)
            let text = variants[strip] ?? Self.strip(source, strings: strip)
            variants[strip] = text
            let ns = text as NSString
            let lines = rx.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
                ns.substring(to: m.range.location).reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
            }
            if !lines.isEmpty { out[rule.id] = lines }
        }
        return out
    }

    /// Alle geprüften Dateien (wie das Skript: ohne Token-Dateien, `*Tests*`/`*SelfTest*`, `excludeGlobs`)
    func files() -> [String] {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        let skip: Set<String> = [".git", ".build", "build", "DerivedData", "Pods", "node_modules", ".swiftpm", "Carthage"]
        var out: [String] = []
        for case let u as URL in e {
            let name = u.lastPathComponent
            let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            // wie os.walk im Skript: nur Ordner überspringen (skipDescendants auf einer Datei kann Geschwister verlieren)
            if isDir && (skip.contains(name) || name.hasPrefix(".")) { e.skipDescendants(); continue }
            guard u.pathExtension == "swift" else { continue }
            let rel = String(u.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
            if (config.tokenFiles ?? []).contains(rel) { continue }
            if rel.split(separator: "/").contains(where: { $0.contains("Tests") || $0.contains("SelfTest") }) { continue }
            if (config.excludeGlobs ?? []).contains(where: { fnmatch($0, rel, 0) == 0 }) { continue }
            out.append(rel)
        }
        return out.sorted()
    }

    /// Verstöße über der Baseline (`{regel: {datei: anzahl}}`). Leer = grün.
    func violations(baseline: [String: [String: Int]]) -> (violations: [Violation], files: Int, shrinkable: Int) {
        var v: [Violation] = []
        var shrink = 0
        let msgs = Dictionary(compiled.map { ($0.0.id, $0.0.message) }, uniquingKeysWith: { a, _ in a })
        let all = files()
        var current: [String: [String: [Int]]] = [:]
        for f in all {
            guard let src = try? String(contentsOf: root.appendingPathComponent(f), encoding: .utf8) else { continue }
            for (rid, lines) in hits(in: src) { current[rid, default: [:]][f] = lines }
        }
        for rid in ruleIDs {
            let per = current[rid] ?? [:]
            let allowed = baseline[rid] ?? [:]
            for f in Set(per.keys).union(allowed.keys) {
                let lines = per[f] ?? []
                let ok = allowed[f] ?? 0
                if lines.count > ok {
                    let note = ok > 0 ? " (Baseline \(ok), jetzt \(lines.count))" : ""
                    v += lines.map { Violation(file: f, line: $0, rule: rid, message: (msgs[rid] ?? "") + note) }
                } else {
                    shrink += ok - lines.count
                }
            }
        }
        return (v.sorted { ($0.file, $0.line) < ($1.file, $1.line) }, all.count, shrink)
    }

    func loadBaseline() -> [String: [String: Int]] {
        let rel = config.baseline ?? "lint/design-system-baseline.json"
        guard let data = try? Data(contentsOf: root.appendingPathComponent(rel)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Int]] else { return [:] }
        return obj
    }

    // MARK: Scanner (gleiches Verhalten wie `strip_swift` im Skript)

    /// Leert Kommentare und optional String-Inhalte, Zeilenumbrüche bleiben. Versteht `//`, verschachtelte `/* */`,
    /// `"…"` mit Escapes, `"""…"""`, Raw-Strings `#"…"#` und Interpolation `\( … )` (Inhalt bleibt Code).
    static func strip(_ src: String, strings: Bool) -> String {
        let s = Array(src.unicodeScalars)
        var out = s
        let n = s.count
        func blank(_ a: Int, _ b: Int) { for k in a..<min(b, n) where out[k] != "\n" { out[k] = " " } }
        func starts(_ lit: String, at i: Int) -> Bool {
            let l = Array(lit.unicodeScalars)
            guard i + l.count <= n else { return false }
            for k in 0..<l.count where s[i + k] != l[k] { return false }
            return true
        }
        enum Frame { case code(Int), str(hashes: Int, multiline: Bool) }
        var stack: [Frame] = [.code(0)]
        var i = 0
        while i < n {
            switch stack[stack.count - 1] {
            case .code(let depth):
                if starts("//", at: i) {
                    var j = i; while j < n && s[j] != "\n" { j += 1 }
                    blank(i, j); i = j; continue
                }
                if starts("/*", at: i) {
                    var d = 1, j = i + 2
                    while j < n && d > 0 {
                        if starts("/*", at: j) { d += 1; j += 2 } else if starts("*/", at: j) { d -= 1; j += 2 } else { j += 1 }
                    }
                    blank(i, j); i = j; continue
                }
                var h = 0
                while i + h < n && s[i + h] == "#" && h < 10 { h += 1 }
                if starts("\"\"\"", at: i + h) { stack.append(.str(hashes: h, multiline: true)); i += h + 3; continue }
                if starts("\"", at: i + h) { stack.append(.str(hashes: h, multiline: false)); i += h + 1; continue }
                if s[i] == "(" { stack[stack.count - 1] = .code(depth + 1) }
                else if s[i] == ")" {
                    if depth == 0 && stack.count > 1 { stack.removeLast(); i += 1; continue }
                    stack[stack.count - 1] = .code(depth - 1)
                }
                i += 1
            case .str(let hashes, let multiline):
                let close = (multiline ? "\"\"\"" : "\"") + String(repeating: "#", count: hashes)
                let esc = "\\" + String(repeating: "#", count: hashes)
                if starts(close, at: i) { stack.removeLast(); i += close.unicodeScalars.count; continue }
                let el = esc.unicodeScalars.count
                if starts(esc + "(", at: i) {
                    if strings { blank(i, i + el + 1) }
                    stack.append(.code(0)); i += el + 1; continue
                }
                if starts(esc, at: i) {
                    if strings { blank(i, i + el + 1) }
                    i += el + 1; continue
                }
                if s[i] == "\n" && !multiline { stack.removeLast(); i += 1; continue }
                if strings { blank(i, i + 1) }
                i += 1
            }
        }
        var r = String.UnicodeScalarView()
        r.append(contentsOf: out)
        return String(r)
    }
}
