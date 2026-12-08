import AppKit
import ApplicationServices
import Foundation

/// Lernt still 1-2-Wort-Korrekturen, die der Nutzer direkt nach dem Einfuegen eines Diktats macht.
/// Liest nur das Feld, in das gerade eingefuegt wurde; nie bei Passwortfeldern; nichts wird geloggt.
@MainActor
final class AutoLearnWatcher {
    var onCorrection: ((_ pasted: String, _ corrected: String, _ pairs: [(heard: String, fixed: String)]) -> Void)?

    private static let maxDuration: TimeInterval = 60
    private static let pollInterval: TimeInterval = 1
    private static let baselineRetry: TimeInterval = 0.4
    private static let baselineAttempts = 3
    private static let stablePolls = 2
    private static let anchorLength = 48
    private static let maxFailedReads = 5
    private static let readTimeout: Float = 0.15

    private var element: AXUIElement?
    private var pasted = ""
    private var valueBefore: String?
    private var pid: pid_t = 0
    private var timer: Timer?
    private var startedAt = Date()

    // Position des eingefuegten Textes
    private var located = false
    private var baselineTries = 0
    private var prefixAnchor: NSString = ""
    private var suffixAnchor: NSString = ""
    private var regionStart = 0
    private var regionLength = 0

    private var lastRegion: String?
    private var stableCount = 0
    private var failedReads = 0

    func start(element: AXUIElement?, pasted: String, valueBefore: String?, bundleID: String?) {
        stop()
        guard let element, AXIsProcessTrusted() else { return }
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.split(whereSeparator: \.isWhitespace).count >= Self.minWords, text.utf16.count <= 4000 else { return }
        guard let app = NSWorkspace.shared.frontmostApplication,
              bundleID == nil || app.bundleIdentifier == bundleID else { return }
        self.element = element
        self.pasted = text
        self.valueBefore = valueBefore
        self.pid = app.processIdentifier
        startedAt = Date()
        located = false
        baselineTries = 0
        lastRegion = nil
        stableCount = 0
        failedReads = 0
        poll()   // erster Schnappschuss direkt nach dem Einfuegen
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        element = nil
        located = false
        valueBefore = nil
    }

    // MARK: Polling

    private func schedule(after delay: TimeInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func poll() {
        guard let element else { return }
        if Date().timeIntervalSince(startedAt) > Self.maxDuration { stop(); return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { stop(); return }
        if ContextCapture.isSecure(element) { stop(); return }
        if let focused = ContextCapture.focusedElement(), !CFEqual(focused, element) { stop(); return }

        guard let value = ContextCapture.value(of: element, timeout: Self.readTimeout) else {
            failedReads += 1
            if failedReads >= Self.maxFailedReads || !located { stop() } else { schedule(after: Self.pollInterval) }
            return
        }
        failedReads = 0
        let ns = value as NSString

        if !located {
            if locateBaseline(in: ns) {
                schedule(after: Self.pollInterval)
            } else {
                // Einfuegen evtl. noch nicht angekommen (Feld unveraendert) -> kurz nochmal versuchen
                baselineTries += 1
                if baselineTries < Self.baselineAttempts, value == valueBefore {
                    schedule(after: Self.baselineRetry)
                } else {
                    stop()
                }
            }
            return
        }

        guard let range = relocate(in: ns) else { stop(); return }
        regionStart = range.location
        regionLength = range.length
        let region = ns.substring(with: range)

        if region == lastRegion { stableCount += 1 } else { stableCount = 0; lastRegion = region }
        if region != pasted, stableCount >= Self.stablePolls,
           let pairs = Self.learnablePairs(pasted: pasted, current: region) {
            let handler = onCorrection
            let original = pasted
            stop()
            handler?(original, region, pairs)
            return
        }
        schedule(after: Self.pollInterval)
    }

    // MARK: Lokalisieren

    private func locateBaseline(in ns: NSString) -> Bool {
        let needle = pasted as NSString
        var found: [Int] = []
        var from = 0
        while found.count < 50, from <= ns.length - needle.length {
            let r = ns.range(of: pasted, options: [.literal], range: NSRange(location: from, length: ns.length - from))
            if r.location == NSNotFound { break }
            found.append(r.location)
            from = r.location + 1
        }
        guard !found.isEmpty else { return false }

        var start = found[found.count - 1]
        if let vb = valueBefore {
            let cp = Self.commonPrefixLength(vb as NSString, ns)
            start = found.min { abs($0 - cp) < abs($1 - cp) } ?? start
        }
        let end = start + needle.length
        let pStart = max(0, start - Self.anchorLength)
        let sEnd = min(ns.length, end + Self.anchorLength)
        prefixAnchor = ns.substring(with: NSRange(location: pStart, length: start - pStart)) as NSString
        suffixAnchor = ns.substring(with: NSRange(location: end, length: sEnd - end)) as NSString
        regionStart = start
        regionLength = needle.length
        lastRegion = pasted
        located = true
        return true
    }

    /// Region zwischen unveraendertem Prefix- und Suffix-Anker des ersten Schnappschusses.
    private func relocate(in ns: NSString) -> NSRange? {
        var start = 0
        if prefixAnchor.length > 0 {
            let hits = Self.occurrences(of: prefixAnchor, in: ns)
            guard let best = hits.min(by: { abs($0 + prefixAnchor.length - regionStart) < abs($1 + prefixAnchor.length - regionStart) })
            else { return nil }
            start = best + prefixAnchor.length
        }
        var end = ns.length
        if suffixAnchor.length > 0 {
            let hits = Self.occurrences(of: suffixAnchor, in: ns).filter { $0 >= start }
            guard let best = hits.min(by: { abs($0 - (start + regionLength)) < abs($1 - (start + regionLength)) })
            else { return nil }
            end = best
        }
        let len = end - start
        let base = (pasted as NSString).length
        guard len >= 0, len * 5 >= base * 2, len <= base * 3 + 200 else { return nil }   // Text weg oder Anker passt nicht
        return NSRange(location: start, length: len)
    }

    private static func occurrences(of needle: NSString, in hay: NSString) -> [Int] {
        var out: [Int] = []
        var from = 0
        while out.count < 50, from <= hay.length - needle.length {
            let r = hay.range(of: needle as String, options: [.literal], range: NSRange(location: from, length: hay.length - from))
            if r.location == NSNotFound { break }
            out.append(r.location)
            from = r.location + 1
        }
        return out
    }

    private static func commonPrefixLength(_ a: NSString, _ b: NSString) -> Int {
        let n = min(a.length, b.length)
        var i = 0
        while i < n, a.character(at: i) == b.character(at: i) { i += 1 }
        return i
    }

    // MARK: Diff + Akzeptanzregeln (rein, ohne AX)

    private static let minWords = 3
    private static let edgePunctuation = CharacterSet(charactersIn: ".,;:!?\"'()[]{}„“”‚‘’«»…")

    /// Liefert die gelernten Paare, wenn `current` eine plausible Korrektur von `pasted` ist, sonst nil.
    static func learnablePairs(pasted: String, current: String) -> [(heard: String, fixed: String)]? {
        let a = pasted.split(whereSeparator: \.isWhitespace).map(String.init)
        let b = current.split(whereSeparator: \.isWhitespace).map(String.init)
        let n = a.count, m = b.count
        guard n >= minWords, m > 0, n <= 400, m <= 600 else { return nil }

        // LCS ueber exakte Tokens (Gross-/Kleinschreibung zaehlt als Aenderung)
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        // Aenderungsbloecke (a-Bereich, b-Bereich) zwischen den gleichen Tokens
        var hunks: [(a: Range<Int>, b: Range<Int>)] = []
        var i = 0, j = 0, hi = 0, hj = 0
        func flush(_ ei: Int, _ ej: Int) {
            if ei > hi || ej > hj { hunks.append((hi..<ei, hj..<ej)) }
        }
        while i < n, j < m {
            if a[i] == b[j] { flush(i, j); i += 1; j += 1; hi = i; hj = j }
            else if dp[i + 1][j] >= dp[i][j + 1] { i += 1 } else { j += 1 }
        }
        flush(n, m)
        guard !hunks.isEmpty else { return nil }

        var pairs: [(heard: String, fixed: String)] = []
        var changed = 0
        for h in hunks {
            if h.a.isEmpty {
                // Nur Einfuegungen: am Anfang/Ende ignorieren (Nutzer tippt weiter), mittendrin ablehnen
                if h.b.lowerBound == 0 || h.b.upperBound == m { continue }
                return nil
            }
            if h.b.isEmpty { return nil }                       // reine Loeschung
            if h.a.count > 3 || h.b.count > 3 { return nil }    // Span zu lang
            let heard = trimEdges(a[h.a].joined(separator: " "))
            let fixed = trimEdges(b[h.b].joined(separator: " "))
            guard !heard.isEmpty, !fixed.isEmpty, heard != fixed else { return nil }   // nur Satzzeichen
            if heard.lowercased() == fixed.lowercased() || squash(heard) == squash(fixed) {
                guard isBrandCasing(heard, fixed) else { return nil }
            }
            changed += max(h.a.count, h.b.count)
            pairs.append((heard, fixed))
        }
        guard (1...2).contains(pairs.count) else { return nil }
        guard changed <= max(1, Int(0.3 * Double(n))) else { return nil }
        return pairs
    }

    private static func trimEdges(_ s: String) -> String {
        s.trimmingCharacters(in: edgePunctuation.union(.whitespaces))
    }

    private static func squash(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { !CharacterSet.whitespaces.contains($0) && !edgePunctuation.contains($0) })
    }

    /// "graphql" -> "GraphQL", "api" -> "API": Grossbuchstabe nicht nur am Wortanfang.
    private static func isBrandCasing(_ heard: String, _ fixed: String) -> Bool {
        guard heard != fixed else { return false }
        return fixed.split(whereSeparator: \.isWhitespace).contains { w in
            w.dropFirst().contains { $0.isUppercase }
        }
    }

    // MARK: Selbsttest

    /// Liefert Fehlermeldungen; leer = alles ok.
    static func selfCheck() -> [String] {
        var fails: [String] = []
        func expect(_ name: String, _ got: [(heard: String, fixed: String)]?, _ want: [(String, String)]?) {
            let g = got.map { $0.map { "\($0.heard)->\($0.fixed)" } }
            let w = want.map { $0.map { "\($0.0)->\($0.1)" } }
            if g != w { fails.append("\(name): erwartet \(w.map { "\($0)" } ?? "nil"), bekam \(g.map { "\($0)" } ?? "nil")") }
        }
        expect("Superbase", learnablePairs(pasted: "Ich nutze Superbase heute", current: "Ich nutze Supabase heute"), [("Superbase", "Supabase")])
        expect("Lena", learnablePairs(pasted: "ruf Lena an", current: "ruf Lea an"), [("Lena", "Lea")])
        expect("Umschreiben", learnablePairs(pasted: "Ich nutze Superbase heute fuer das Projekt", current: "Morgen starten wir ein voellig anderes Vorhaben mit neuem Team"), nil)
        expect("Angehaengt", learnablePairs(pasted: "Ich nutze Superbase heute", current: "Ich nutze Superbase heute und morgen auch"), nil)
        expect("Brand", learnablePairs(pasted: "die graphql zahlen", current: "die GraphQL zahlen"), [("graphql", "GraphQL")])
        expect("Nur Gross", learnablePairs(pasted: "ruf lena an", current: "ruf Lena an"), nil)
        expect("Nur Satzzeichen", learnablePairs(pasted: "ruf Lena an, bitte", current: "ruf Lena an bitte"), nil)
        expect("Loeschung", learnablePairs(pasted: "ruf Lena heute an", current: "ruf Lena an"), nil)
        expect("Einfuegung mitten", learnablePairs(pasted: "ruf Lena an", current: "ruf doch Lena an"), nil)
        expect("Unveraendert", learnablePairs(pasted: "ruf Lena an", current: "ruf Lena an"), nil)
        expect("Zwei Spans", learnablePairs(pasted: "Superbase und Versel sind gut fuer mein neues Projekt hier", current: "Supabase und Vercel sind gut fuer mein neues Projekt hier"), [("Superbase", "Supabase"), ("Versel", "Vercel")])
        expect("Satzzeichen am Rand", learnablePairs(pasted: "Ich nutze Superbase, heute", current: "Ich nutze Supabase, heute"), [("Superbase", "Supabase")])
        expect("Weiter getippt", learnablePairs(pasted: "Ich nutze Superbase heute", current: "Ich nutze Supabase heute und morgen"), [("Superbase", "Supabase")])
        return fails
    }
}
