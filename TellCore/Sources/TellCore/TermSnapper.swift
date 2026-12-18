import Foundation

/// Begriffe einrasten (Glossar + Bildschirm) auf den Erkennungstext, deterministisch und ohne Modell.
/// Basis: `daemon/postprocess.snap_terms` (Tell ≤ 5.0). Kurznamen haben einen eigenen, geschlossenen Belegpfad.
///
/// - **Exakt** (Leerzeichen, Bindestriche, Groß/Klein ignoriert): CamelCase, Akronyme, Begriffe mit Ziffern/Bindestrich,
///   mehrteilige Eigennamen (`trail map` → `TrailMap`); schlichte Namen ab 5 Zeichen nur in der Schreibweise.
/// - **Fuzzy** nur für Begriffe ab 5 Zeichen: Phonetik ≥ 0,86 **und** Schreibung ≥ 0,72, Längenverhältnis 0,75–1,35,
///   gleicher Anlaut, gleiche Ziffern (`Superbase` → `Supabase`). Reine Endungs-/Zusatz-Unterschiede nie.
/// - **Nie:** Alltagswörter, ein eigenständiges Funktionswort als Markenteil, Pfade/URLs/E-Mails/Flags, buchstabierte
///   Wörter. Reine Großbuchstaben-Wörter mit Vokal vom Bildschirm (`HEUTE`) ändern kein einzelnes Wort.
///
/// Genauigkeit vor Trefferquote: ein verpasster Begriff kostet eine Korrektur, ein verändertes Alltagswort verfälscht
/// das Diktat still. Nur die getroffenen Wörter ändern sich; Satzzeichen, Umbrüche und Zusammensetzungen bleiben.
public enum TermSnapper {
    static let minFuzzy = 5, phonNeed = 0.86, phonTight = 0.93, spellNeed = 0.72
    static let lenRange = 0.75...1.35
    static let inflectionTail = 2

    typealias Scalars = [Unicode.Scalar]

    /// ASCII-Präsenzmaske für einen verlustfreien Zeichen-Obergrenzen-Vorfilter vor `SequenceMatcher`.
    struct AsciiMask: Sendable {
        var lo: UInt64 = 0
        var hi: UInt64 = 0
        var allASCII = true

        init(_ s: Scalars) {
            for c in s {
                if c.isASCII {
                    let v = Int(c.value)
                    if v < 64 { lo |= UInt64(1) << UInt64(v) } else { hi |= UInt64(1) << UInt64(v - 64) }
                } else {
                    allASCII = false
                }
            }
        }

        @inline(__always) func containsASCII(_ c: Unicode.Scalar) -> Bool {
            let v = Int(c.value)
            if v < 64 { return lo & (UInt64(1) << UInt64(v)) != 0 }
            return hi & (UInt64(1) << UInt64(v - 64)) != 0
        }
    }

    // MARK: Begriffe

    final class Term: @unchecked Sendable {
        let term: String
        let termScalars: Scalars
        let key: Scalars
        let parts: [Scalars]
        let digits: [String]
        let ownWords: Set<String>
        let distinctive: Bool
        let casing: Bool
        let fromScreen: Bool
        let label: Bool
        let fuzzy: Bool
        let phonKey: (Scalars, Scalars)
        let keyMask: AsciiMask
        let phon0Mask: AsciiMask
        let phon1Mask: AsciiMask

        init(_ term: String, fromScreen: Bool) {
            self.term = term
            self.fromScreen = fromScreen
            termScalars = Array(term.unicodeScalars)
            let words = term.split(whereSeparator: { $0.unicodeScalars.allSatisfy(TextKit.isSpace) }).map(String.init)
            var ps: [String] = []
            for w in TermSnapper.splitSpaceHyphen(termScalars) { ps += TermSnapper.termParts(w) }
            let letters = termScalars.filter(TextKit.isAlpha)
            let camel = TermSnapper.isCamel(termScalars)
            let lettersString = String(String.UnicodeScalarView(letters))
            let caps = letters.count >= 3 && lettersString == lettersString.uppercased()
            let proper = words.count > 1
                && words.allSatisfy { w in w.unicodeScalars.first.map { TextKit.isUpper($0) || $0.properties.numericType == .decimal || $0.properties.numericType == .digit } ?? false }
                && !TermSnapper.functionWords.contains(TextKit.casefold(words[0]))
            key = TermSnapper.collapse([term])
            parts = ps.map { Array(TextKit.casefold($0).unicodeScalars) }
            digits = TextKit.digitRuns(termScalars)
            ownWords = words.count > 1 ? Set(words.map(TextKit.casefold)) : []
            distinctive = camel || caps || proper || !digits.isEmpty || term.contains("-")
            casing = distinctive || (TextKit.startsUpper(termScalars) && key.count >= 5)
            label = fromScreen && caps && TextKit.isAlphaString(term)
                && termScalars.contains { "AEIOUÄÖÜ".unicodeScalars.contains($0) }
            fuzzy = key.count >= TermSnapper.minFuzzy && !label
            phonKey = TermSnapper.phonPair(key)
            keyMask = AsciiMask(key)
            phon0Mask = AsciiMask(phonKey.0)
            phon1Mask = AsciiMask(phonKey.1)
        }
    }

    struct Index: Sendable {
        var exact: [Scalars: Term] = [:]
        var keyLengths = Set<Int>()
        var fuzzy: [Unicode.Scalar?: [Term]] = [:]
        var shortNames: [String: Term] = [:]
        var window = 0
    }

    /// Kleiner Cache der letzten Indizes (Glossar ändert sich selten; wie `functools.lru_cache` im Original)
    private final class IndexCache: @unchecked Sendable {
        let lock = NSLock()
        var entries: [(terms: [String], screen: Set<String>, index: Index)] = []
        func get(_ terms: [String], _ screen: Set<String>) -> Index {
            lock.lock(); defer { lock.unlock() }
            if let hit = entries.firstIndex(where: { $0.terms == terms && $0.screen == screen }) {
                let e = entries.remove(at: hit); entries.append(e); return e.index
            }
            let idx = TermSnapper.buildIndex(terms, screen)
            entries.append((terms, screen, idx))
            if entries.count > 16 { entries.removeFirst() }
            return idx
        }
    }
    private static let cache = IndexCache()

    /// Vorbereitete Begriffe prozessweit: ein neuer Index (andere Bildschirm-Begriffe in jedem Diktat) baut nur die neuen
    /// Begriffe, die Glossar-Begriffe kommen fertig aus dem Speicher (Index-Neubau ~0,5 ms → ~0,05 ms)
    private final class TermCache: @unchecked Sendable {
        let lock = NSLock()
        var map: [String: Term] = [:]
        func term(_ t: String, fromScreen: Bool) -> Term {
            let key = (fromScreen ? "1" : "0") + t
            lock.lock()
            if let hit = map[key] { lock.unlock(); return hit }
            lock.unlock()
            let x = Term(t, fromScreen: fromScreen)
            lock.lock()
            if map.count > 4096 { map.removeAll(keepingCapacity: true) }
            map[key] = x
            lock.unlock()
            return x
        }
    }
    private static let terms = TermCache()

    // Nur bekannte Namensvarianten zulassen. Ein allgemeiner Edit-Abstand würde
    // schon „im“ oder „Ton“ treffen. Auch ein zweites Homophon im Glossar sperrt.
    private static let shortVariants: [String: [String]] = [
        "Tim": ["Timm", "Thim", "Tym"], "Tom": ["Thom", "Tomm"], "Max": ["Maks"],
        "Lia": ["Liah", "Lya"], "Ben": ["Benn"], "Kai": ["Kay", "Cai"],
        "Lena": ["Leena"], "Finn": ["Fynn"], "Luis": ["Luiz"], "Mia": ["Miah"],
        "Luca": ["Luka"], "Jan": ["Jann"], "Nils": ["Niels"]
    ]

    static func buildIndex(_ terms: [String], _ screen: Set<String>) -> Index {
        var idx = Index()
        var maxParts = 1
        for t in terms {
            guard isTermShaped(Array(t.unicodeScalars)) else { continue }   // „C++“, „a/b“, „foo_bar“: spricht niemand
            let x = Self.terms.term(t, fromScreen: screen.contains(t))
            if x.key.count < 3 || !x.key.contains(where: TextKit.isAlpha) || idx.exact[x.key] != nil { continue }   // erster gewinnt: Glossar
            idx.exact[x.key] = x
            idx.keyLengths.insert(x.key.count)
            maxParts = max(maxParts, x.parts.count)
            if x.fuzzy { idx.fuzzy[x.phonKey.0.first, default: []].append(x) }
        }
        for name in screen {
            guard let variants = shortVariants[name], let target = idx.exact[collapse([name])],
                  target.term == name else { continue }
            // Binäre Schwelle: exakt gleicher Lautschlüssel, kein weiterer Treffer.
            guard !idx.exact.values.contains(where: { $0 !== target && $0.phonKey.0 == target.phonKey.0 }) else { continue }
            for variant in variants where phonPair(variant).0 == target.phonKey.0 {
                idx.shortNames[variant.lowercased()] = target
            }
        }
        idx.window = idx.exact.isEmpty ? 0 : max(min(5, maxParts + 1), 3)
        return idx
    }

    /// Ein Atom des Texts mit allem, was die Regeln je Fenster brauchen (einmal je Wort statt je Fenster berechnet)
    struct Atom {
        var range: Range<Int>
        /// casefold
        var low: String
        var lowScalars: Scalars
        /// casefold, nur Wortzeichen ohne Unterstrich (Teil von `_collapse`)
        var key: Scalars
        var digits: [String]
        var upperStart: Bool
    }

    // MARK: Einrasten

    /// `snapped`: kanonische Begriffe, die den Text verändert haben (Textreihenfolge, je einmal)
    public static func snap(_ text: String, terms: [String], screen: [String] = [],
                            aliases: [String: String] = [:]) -> (text: String, snapped: [String]) {
        guard !text.isEmpty, !terms.isEmpty else { return (text, []) }
        let index = cache.get(terms, Set(screen))
        let s = Array(text.unicodeScalars)
        let ranges = Self.atoms(s)
        guard !index.exact.isEmpty, !ranges.isEmpty else { return (text, []) }
        let atoms: [Atom] = ranges.map { r in
            let slice = s[r]
            let ascii = slice.allSatisfy(\.isASCII)
            let low = ascii ? String(String.UnicodeScalarView(slice)).lowercased() : TextKit.casefold(String(String.UnicodeScalarView(slice)))
            let lowScalars = Array(low.unicodeScalars)
            return Atom(range: r, low: low, lowScalars: lowScalars, key: lowScalars.filter(TextKit.isAlnum),
                        digits: TextKit.digitRuns(slice), upperStart: TextKit.isUpper(s[r.lowerBound]))
        }
        let n = atoms.count
        var joined = [Bool](repeating: false, count: n)
        for k in 0..<(n - 1) { joined[k] = isGap(s[atoms[k].range.upperBound..<atoms[k + 1].range.lowerBound]) }
        var used = spelledOut(s, ranges, joined)
        var edits: [(Int, Int, String)] = []
        var phon = PhonCache()
        var ratioScratch = SequenceMatcherScratch()

        /// freie Wortfenster ab Atom i: (Ende, Schlüssel)
        func spans(_ i: Int) -> [(Int, Scalars)] {
            var out: [(Int, Scalars)] = []
            var j = i
            var key = Scalars()
            while j < n, j - i < index.window, !used[j], j == i || joined[j - 1] {
                key += atoms[j].key
                j += 1
                out.append((j, key))
            }
            return out
        }
        func take(_ i: Int, _ j: Int, _ term: Term?) {
            for k in i..<j { used[k] = true }
            let a = atoms[i].range.lowerBound, b = atoms[j - 1].range.upperBound
            if let term, !s[a..<b].elementsEqual(term.termScalars) { edits.append((a, b, term.term)) }
        }
        func digits(_ i: Int, _ j: Int) -> [String] { atoms[i..<j].flatMap(\.digits) }

        for i in 0..<n where !used[i] {
            for (j, key) in spans(i).reversed() {
                guard index.keyLengths.contains(key.count), let x = index.exact[key] else { continue }
                let a = atoms[i].range.lowerBound, b = atoms[j - 1].range.upperBound
                if s[a..<b].elementsEqual(x.termScalars) { take(i, j, nil); break }
                if digits(i, j) != x.digits || inPath(s, a, b) { continue }
                let gaps = (i..<(j - 1)).map { String(String.UnicodeScalarView(s[atoms[$0].range.upperBound..<atoms[$0 + 1].range.lowerBound])) }
                if exactOK(atoms[i..<j], x, gaps), !splitsCompound(s, ranges, i, j, x) { take(i, j, x); break }
                if j - i == 1 { take(i, j, nil); break }   // das Wort ist so, wie gesagt, ein Begriff: kein Fuzzy
            }
        }
        if !index.shortNames.isEmpty {
            let protected = Set(aliases.values.flatMap { $0.lowercased().split { !$0.isLetter }.map(String.init) })
            for i in atoms.indices where !used[i] {
                let atom = atoms[i], a = atom.range.lowerBound, b = atom.range.upperBound
                guard atom.upperStart, let target = index.shortNames[atom.low],
                      !commonWords.contains(atom.low), !protected.contains(atom.low), s[(a + 1)..<b].allSatisfy(TextKit.isLower),
                      !inPath(s, a, b), a == 0 || s[a - 1] != "-", b == s.count || s[b] != "-" else { continue }
                take(i, i + 1, target)
            }
        }
        if !index.fuzzy.isEmpty {
            var found: [(Double, Int, Int, Int, Term)] = []
            for i in 0..<n where !used[i] {
                for (j, key) in spans(i) {
                    guard key.count >= 4, mayBeMangled(atoms[i..<j]) else { continue }
                    let onset = phon.pair(Array(key.prefix(4))).0.first
                    guard let candidates = index.fuzzy[onset] else { continue }
                    let kp = phon.pair(key)
                    let keyASCII = key.allSatisfy(\.isASCII)
                    let phon0ASCII = kp.0.allSatisfy(\.isASCII)
                    let phon1ASCII = kp.1.allSatisfy(\.isASCII)
                    let d = digits(i, j)
                    for x in candidates {
                        guard let score = fuzzyScore(atoms[i..<j], key, keyASCII, d, x, kp, phon0ASCII, phon1ASCII,
                                                     &phon, &ratioScratch),
                              !splitsCompound(s, ranges, i, j, x),
                              !inPath(s, atoms[i].range.lowerBound, atoms[j - 1].range.upperBound) else { continue }
                        found.append((-score, j - i, i, j, x))
                    }
                }
            }
            found.sort { l, r in   // beste Punktzahl zuerst, bei Gleichstand das kürzere Fenster (Python-Tupelordnung)
                if l.0 != r.0 { return l.0 < r.0 }
                if l.1 != r.1 { return l.1 < r.1 }
                if l.2 != r.2 { return l.2 < r.2 }
                if l.3 != r.3 { return l.3 < r.3 }
                // Ein aktueller Beleg entscheidet nur bei gleicher Punktzahl und gleichem Fenster.
                if l.4.fromScreen != r.4.fromScreen { return l.4.fromScreen }
                return l.4.termScalars.lexicographicallyPrecedes(r.4.termScalars) { $0.value < $1.value }
            }
            for (_, _, i, j, x) in found where !used[i..<j].contains(true) { take(i, j, x) }
        }
        guard !edits.isEmpty else { return (text, []) }
        let ordered = edits.sorted { l, r in
            if l.0 != r.0 { return l.0 < r.0 }
            if l.1 != r.1 { return l.1 < r.1 }
            return l.2.unicodeScalars.lexicographicallyPrecedes(r.2.unicodeScalars) { $0.value < $1.value }
        }
        var snapped: [String] = []
        for e in ordered where !snapped.contains(e.2) { snapped.append(e.2) }
        var out = s
        for (a, b, term) in ordered.reversed() { out.replaceSubrange(a..<b, with: Array(term.unicodeScalars)) }
        return (String(String.UnicodeScalarView(out)), snapped)
    }

    // MARK: Regeln

    static func exactOK(_ w: ArraySlice<Atom>, _ x: Term, _ gaps: [String]) -> Bool {
        if w.count == 1 { return x.casing && !x.label && !commonWords.contains(w.first!.low) }
        if !x.distinctive { return false }   // getrennte Schreibung schlichter Namen läuft über die Fuzzy-Regeln
        if w.allSatisfy({ functionWords.contains($0.low) }) { return false }
        // „check in der Pause“ ist kein „Check-In“; mit Bindestrich oder als Teil des Begriffs („North Star Studio“) schon
        for (k, a) in w.enumerated() where functionWords.contains(a.low) && !x.ownWords.contains(a.low) {
            let lo = max(0, k - 1), hi = min(gaps.count, k + 1)
            if !(lo < hi && gaps[lo..<hi].contains("-")) { return false }
        }
        return true
    }

    static func mayBeMangled(_ w: ArraySlice<Atom>) -> Bool {
        if w.count == 1 { return w.first!.upperStart && !commonWords.contains(w.first!.low) }
        return !functionWords.contains(w.first!.low) && !functionWords.contains(w.last!.low)
    }

    /// Verlustfreier Längen-Obergrenzen-Check: `SequenceMatcher.ratio` ist höchstens `2·min / (lenA+lenB)`.
    /// Zusätzlich begrenzt die Zahl der Zeichen aus `a`, die überhaupt in `b` vorkommen, die möglichen Treffer.
    @inline(__always)
    static func mayReachThreshold(_ a: Scalars, _ aAllASCII: Bool, _ b: Scalars, _ bMask: AsciiMask,
                                  threshold: Double) -> Bool {
        let total = a.count + b.count
        if total == 0 { return 1.0 >= threshold }
        let lengthBound = 2.0 * Double(min(a.count, b.count)) / Double(total)
        if lengthBound < threshold { return false }
        if aAllASCII && bMask.allASCII {
            var overlap = 0
            for c in a where bMask.containsASCII(c) { overlap += 1 }
            let multisetBound = 2.0 * Double(overlap) / Double(total)
            if multisetBound < threshold { return false }
        }
        return true
    }

    static func fuzzyScore(_ w: ArraySlice<Atom>, _ key: Scalars, _ digits: [String], _ x: Term, _ phon: inout PhonCache) -> Double? {
        let kp = phon.pair(key)
        var scratch = SequenceMatcherScratch()
        return fuzzyScore(w, key, key.allSatisfy(\.isASCII), digits, x, kp,
                          kp.0.allSatisfy(\.isASCII), kp.1.allSatisfy(\.isASCII), &phon, &scratch)
    }

    static func fuzzyScore(_ w: ArraySlice<Atom>, _ key: Scalars, _ keyASCII: Bool, _ digits: [String], _ x: Term,
                           _ kp: (Scalars, Scalars), _ phon0ASCII: Bool, _ phon1ASCII: Bool,
                           _ phon: inout PhonCache, _ scratch: inout SequenceMatcherScratch) -> Double? {
        let ratio = Double(key.count) / Double(x.key.count)
        guard lenRange.contains(ratio) else { return nil }
        guard digits == x.digits else { return nil }   // „Gemma 3“ ist nie „Gemma 4“
        let need: Double
        if w.count == 1 {
            guard w.first!.upperStart, !commonWords.contains(w.first!.low) else { return nil }
            need = phonNeed
        } else {
            if w.contains(where: { functionWords.contains($0.low) && !x.ownWords.contains($0.low) }) { return nil }
            if w.first!.upperStart { need = phonNeed } else if x.distinctive { need = phonTight } else { return nil }
        }
        guard kp.0.first == x.phonKey.0.first else { return nil }   // „Brain“ ist nicht „GBrain“
        guard mayReachThreshold(key, keyASCII, x.key, x.keyMask, threshold: spellNeed) else { return nil }
        let spell = SequenceMatcher(key, x.key).ratio(using: &scratch)
        guard spell >= spellNeed else { return nil }
        let phon0Possible = mayReachThreshold(kp.0, phon0ASCII, x.phonKey.0, x.phon0Mask, threshold: need)
        let phon1Possible = mayReachThreshold(kp.1, phon1ASCII, x.phonKey.1, x.phon1Mask, threshold: need)
        guard phon0Possible || phon1Possible else { return nil }
        var sim = -1.0
        if phon0Possible { sim = max(sim, SequenceMatcher(kp.0, x.phonKey.0).ratio(using: &scratch)) }
        if phon1Possible { sim = max(sim, SequenceMatcher(kp.1, x.phonKey.1).ratio(using: &scratch)) }
        guard sim >= need else { return nil }
        if kp.0 != x.phonKey.0 {   // kein echtes Homophon:
            if contains(x.key, key) || contains(key, x.key) { return nil }   // Wort oder Endung mehr/weniger
            let m = min(key.count, x.key.count)
            var common = m
            for p in 0..<m where key[p] != x.key[p] { common = p; break }
            if common >= m - inflectionTail { return nil }   // „Trainingsplatz“ / „Trainingsplan“
        }
        if w.count == x.parts.count, x.parts.count > 1 {
            for (a, p) in zip(w, x.parts) where !wordMatches(a.lowScalars, p, &phon, &scratch) { return nil }
        }
        return sim + spell
    }

    /// Ein Wort einer mehrteiligen Marke: „Whisper“ ~ „Wispr“, aber „Mode“ ist nicht „Code“
    static func wordMatches(_ spoken: Scalars, _ part: Scalars, _ phon: inout PhonCache) -> Bool {
        var scratch = SequenceMatcherScratch()
        return wordMatches(spoken, part, &phon, &scratch)
    }

    static func wordMatches(_ spoken: Scalars, _ part: Scalars, _ phon: inout PhonCache,
                            _ scratch: inout SequenceMatcherScratch) -> Bool {
        let sp = phon.pair(spoken), pp = phon.pair(part)
        if sp.0 == pp.0 || sp.1 == pp.1 { return true }
        guard min(spoken.count, part.count) >= 5, sp.0.first == pp.0.first else { return false }
        return max(SequenceMatcher(sp.0, pp.0).ratio(using: &scratch),
                   SequenceMatcher(sp.1, pp.1).ratio(using: &scratch)) >= 0.8
    }

    static func phonSim(_ a: (Scalars, Scalars), _ b: (Scalars, Scalars)) -> Double {
        max(SequenceMatcher(a.0, b.0).ratio(), SequenceMatcher(a.1, b.1).ratio())
    }

    /// Teil einer URL, Mailadresse, eines Pfads, Flags oder Bezeichners: wird nie umgeschrieben
    static func inPath(_ s: Scalars, _ start: Int, _ end: Int) -> Bool {
        let before: Unicode.Scalar? = start > 0 ? s[start - 1] : nil
        if let before, "./\\@_~#$=".unicodeScalars.contains(before) { return true }
        if before == "-" {
            let lo = max(0, start - 2), hi = start - 1
            if !(lo < hi && TextKit.isAlnumString(s[lo..<hi])) { return true }   // „--flag“
        }
        let a1: Unicode.Scalar? = end < s.count ? s[end] : nil
        let a2: Unicode.Scalar? = end + 1 < s.count ? s[end + 1] : nil
        if a1 == ".", let a2, TextKit.isAlnum(a2) { return true }
        if let a1, "/\\@_".unicodeScalars.contains(a1), let a2, !TextKit.isSpace(a2) { return true }
        return false
    }

    /// Ein Begriff mit Leerzeichen darf eine längere Bindestrich-Zusammensetzung nicht zerreißen („Claude-Code-Session“)
    static func splitsCompound(_ s: Scalars, _ atoms: [Range<Int>], _ i: Int, _ j: Int, _ x: Term) -> Bool {
        guard x.termScalars.contains(" ") else { return false }
        var hyphen = false
        for k in i..<max(i, j - 1) where atoms[k + 1].lowerBound - atoms[k].upperBound == 1 && s[atoms[k].upperBound] == "-" {
            hyphen = true; break
        }
        guard hyphen else { return false }
        let a = atoms[i].lowerBound, b = atoms[j - 1].upperBound
        return (a > 0 && s[a - 1] == "-") || (b < s.count && s[b] == "-")
    }

    /// Buchstabierte Wörter („H-E-R-D-R“): drei oder mehr Einzelbuchstaben hintereinander bleiben, wie gesprochen
    static func spelledOut(_ s: Scalars, _ atoms: [Range<Int>], _ joined: [Bool]) -> [Bool] {
        var out = [Bool](repeating: false, count: atoms.count)
        var run: [Int] = []
        for (k, a) in atoms.enumerated() {
            if a.count == 1, TextKit.isAlpha(s[a.lowerBound]) {
                run.append(k)
                if joined[k] { continue }
            }
            if run.count >= 3 { for m in run { out[m] = true } }
            run = []
        }
        return out
    }

    // MARK: Zerlegung

    /// `_ATOM = [^\W\d_]*\d+(?:\.\d+)+|[^\W_]+` (Versionsnummern bleiben ein Atom)
    static func atoms(_ s: Scalars) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var p = 0
        let n = s.count
        while p < n {
            // Alternative 1: Buchstaben* Ziffern+ (\.Ziffern+)+
            var q = p
            while q < n, TextKit.isLetterish(s[q]) { q += 1 }
            var d = q
            while d < n, TextKit.isDecimal(s[d]) { d += 1 }
            if d > q {
                var e = d, groups = 0
                while e + 1 < n, s[e] == ".", TextKit.isDecimal(s[e + 1]) {
                    e += 1
                    while e < n, TextKit.isDecimal(s[e]) { e += 1 }
                    groups += 1
                }
                if groups > 0 { out.append(p..<e); p = e; continue }
            }
            // Alternative 2: Wortzeichen ohne Unterstrich
            var r = p
            while r < n, TextKit.isAlnum(s[r]) { r += 1 }
            if r > p { out.append(p..<r); p = r } else { p += 1 }
        }
        return out
    }

    /// `_GAP.fullmatch`: nur Leerzeichen/Tab/NBSP oder genau ein Bindestrich
    static func isGap(_ g: ArraySlice<Unicode.Scalar>) -> Bool {
        if g.count == 1, g.first == "-" { return true }
        return !g.isEmpty && g.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\u{a0}" }
    }

    /// `_TERM_CHARS.fullmatch`: Wortzeichenfolgen, getrennt durch genau ein Leerzeichen, einen Punkt oder Bindestrich
    static func isTermShaped(_ s: Scalars) -> Bool {
        guard !s.isEmpty else { return false }
        var expectWord = true
        for c in s {
            if TextKit.isAlnum(c) { expectWord = false; continue }
            if expectWord { return false }
            guard c == " " || c == "." || c == "-" else { return false }
            expectWord = true
        }
        return !expectWord
    }

    /// `_collapse(parts)`: casefold, nur Wortzeichen ohne Unterstrich
    static func collapse(_ parts: [String]) -> Scalars {
        TextKit.casefold(parts.joined(separator: " ")).unicodeScalars.filter(TextKit.isAlnum)
    }

    static func splitSpaceHyphen(_ s: Scalars) -> [Scalars] {
        var out: [Scalars] = [], cur: Scalars = []
        var sawSep = false
        for c in s {
            if TextKit.isSpace(c) || c == "-" { sawSep = true; continue }
            if sawSep { out.append(cur); cur = []; sawSep = false }
            cur.append(c)
        }
        if sawSep { out.append(cur); cur = [] }
        out.append(cur)
        return out
    }

    private static let upperSet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÜ".unicodeScalars)
    private static let lowerSet = Set("abcdefghijklmnopqrstuvwxyzäöüß".unicodeScalars)

    /// `re.findall(r"[A-ZÄÖÜ]+(?![a-zäöüß])|[A-ZÄÖÜ]?[a-zäöüß]+|\d+", w)`
    static func termParts(_ w: Scalars) -> [String] {
        var out: [String] = []
        var p = 0
        let n = w.count
        func U(_ i: Int) -> Bool { i < n && upperSet.contains(w[i]) }
        func L(_ i: Int) -> Bool { i < n && lowerSet.contains(w[i]) }
        while p < n {
            var q = p
            while U(q) { q += 1 }
            if q > p {
                if !L(q) { out.append(String(String.UnicodeScalarView(w[p..<q]))); p = q; continue }
                if q - 1 > p { out.append(String(String.UnicodeScalarView(w[p..<(q - 1)]))); p = q - 1; continue }
            }
            var r = p
            if U(r), L(r + 1) { r += 1 }
            if L(r) {
                while L(r) { r += 1 }
                out.append(String(String.UnicodeScalarView(w[p..<r]))); p = r; continue
            }
            var d = p
            while d < n, TextKit.isDecimal(w[d]) { d += 1 }
            if d > p { out.append(String(String.UnicodeScalarView(w[p..<d]))); p = d; continue }
            p += 1
        }
        return out
    }

    /// `[a-zäöüß][A-ZÄÖÜ]|[A-ZÄÖÜ]{2,}[a-zäöüß]{2,}|^[A-ZÄÖÜ]{2}[a-zäöüß]`
    static func isCamel(_ s: Scalars) -> Bool {
        let n = s.count
        func U(_ i: Int) -> Bool { i >= 0 && i < n && upperSet.contains(s[i]) }
        func L(_ i: Int) -> Bool { i >= 0 && i < n && lowerSet.contains(s[i]) }
        if U(0), U(1), L(2) { return true }
        for i in 0..<n {
            if L(i), U(i + 1) { return true }
            if U(i), U(i + 1), L(i + 2), L(i + 3) { return true }
        }
        return false
    }

    static func contains(_ hay: Scalars, _ needle: Scalars) -> Bool {
        guard needle.count <= hay.count else { return false }
        if needle.isEmpty { return true }
        for start in 0...(hay.count - needle.count) where hay[start] == needle[0] {
            if hay[start..<(start + needle.count)].elementsEqual(needle) { return true }
        }
        return false
    }

    // MARK: Phonetik

    /// Grober deutscher Lautschlüssel (`glossary_learn.phon`): was gleich klingt, wird gleich (v/f/w, c/k/z/s, ei/ai …)
    public static func phon(_ input: String) -> String {
        String(String.UnicodeScalarView(phonScalars(Array(TextKit.casefold(input).unicodeScalars))))
    }

    private static let phonRules: [(Scalars, Scalars)] = [
        ("sch", "s"), ("ph", "f"), ("th", "t"), ("ck", "k"), ("qu", "kw"), ("ai", "ei"), ("ey", "ei"), ("ay", "ei"),
        ("ie", "i"), ("y", "i"), ("w", "v"), ("v", "f"), ("z", "s"), ("ß", "s"), ("x", "ks"), ("dt", "t"), ("h", ""),
    ].map { (Array($0.0.unicodeScalars), Array($0.1.unicodeScalars)) }

    /// `str.replace` nacheinander, dann c→s vor e/i/j, sonst c→k, dann Doppelte zusammenziehen (`(.)\1+`)
    static func phonScalars(_ input: Scalars) -> Scalars {
        var s = input
        for (from, to) in phonRules where s.count >= from.count {
            var out = Scalars(), i = 0, hit = false
            out.reserveCapacity(s.count)
            let n = s.count, m = from.count
            while i < n {
                if s[i] == from[0], i + m <= n, m == 1 || (s[i + 1] == from[1] && (m == 2 || s[i + 2] == from[2])) {
                    out.append(contentsOf: to); i += m; hit = true
                } else {
                    out.append(s[i]); i += 1
                }
            }
            if hit { s = out }
        }
        for i in s.indices where s[i] == "c" {
            let next: Unicode.Scalar? = i + 1 < s.count ? s[i + 1] : nil
            s[i] = (next == "e" || next == "i" || next == "j") ? "s" : "k"
        }
        var out = Scalars()
        out.reserveCapacity(s.count)
        for c in s where c != out.last || c == "\n" { out.append(c) }
        return out
    }

    /// Deutsches „er“ vor Konsonant klingt wie „a“ („Superbase“ = „Supabase“), nicht in der ersten Silbe („ver-“)
    static func vocaliseR(_ s: Scalars) -> Scalars {
        guard s.count >= 5 else { return s }
        var out = Scalars()
        var i = 0
        while i < s.count {
            if i >= 3, i + 1 < s.count, s[i] == "e", s[i + 1] == "r", TextKit.isWord(s[i - 1]), TextKit.isWord(s[i - 2]),
               TextKit.isWord(s[i - 3]), i + 2 == s.count || !"aeiouäöüy".unicodeScalars.contains(s[i + 2]) {
                out.append("a"); i += 2; continue
            }
            out.append(s[i]); i += 1
        }
        return out
    }

    static func vocaliseR(_ input: String) -> String {
        String(String.UnicodeScalarView(vocaliseR(Array(input.unicodeScalars))))
    }

    /// (Lautschlüssel, Lautschlüssel mit vokalisiertem r) – `_phon_pair`
    static func phonPair(_ s: Scalars) -> (Scalars, Scalars) {
        let fold = { (x: Scalars) -> Scalars in
            x.allSatisfy { $0.isASCII && !TextKit.isUpper($0) } ? x : Array(TextKit.casefold(String(String.UnicodeScalarView(x))).unicodeScalars)
        }
        return (phonScalars(fold(s)), phonScalars(fold(vocaliseR(s))))
    }

    static func phonPair(_ s: String) -> (Scalars, Scalars) { phonPair(Array(s.unicodeScalars)) }

    /// Lautschlüssel prozessweit zwischengespeichert (wie `functools.lru_cache` im Original): dieselben Fenster und
    /// Glossar-Wörter kommen in jedem Diktat wieder.
    struct PhonCache {
        private final class Store: @unchecked Sendable {
            let lock = NSLock()
            var map: [Scalars: (Scalars, Scalars)] = [:]
        }
        private static let shared = Store()
        mutating func pair(_ s: Scalars) -> (Scalars, Scalars) {
            let store = Self.shared
            store.lock.lock()
            if let p = store.map[s] { store.lock.unlock(); return p }
            store.lock.unlock()
            let p = TermSnapper.phonPair(s)
            store.lock.lock()
            if store.map.count > 16_384 { store.map.removeAll(keepingCapacity: true) }
            store.map[s] = p
            store.lock.unlock()
            return p
        }
    }

    // MARK: Wortlisten (aus `daemon/postprocess.py`, unverändert)

    static let functionWords: Set<String> = Set("""
    der die das den dem des ein eine einen einem einer eines und oder aber sondern denn weil dass wenn ob als wie was wer wo
    ich du er sie es wir ihr mich dich sich uns euch mir dir ihm ihn ihnen mein dein sein unser euer kein keine keinen
    mit von zu zum zur im in ins am an ans auf aufs für fürs bei beim aus nach vor über unter um durch gegen ohne bis seit
    ist sind war waren bin bist sei wird werden wurde würde hat habe hast haben hatte kann kannst können konnte muss musst
    müssen soll sollen sollte will willst wollen mag darf nicht nie nichts auch noch nur schon mal so dann da dort hier
    jetzt doch ja nein ne nee halt eben sehr mehr man dies diese dieser diesen dieses alle alles
    the a an and or but of to is are was be been in on at it its for with from by as if so no not do does did this that
    these those my your our their we you he she they me him her us them can will would should have has had up out
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    static let commonWords: Set<String> = functionWords.union("""
    sonst dabei damit davon dazu deshalb trotzdem außerdem also einfach genau gerade ganz gar gern gleich immer wieder
    weiter schnell langsam heute morgen gestern abend nacht früh spät bald oft selten erst erste ersten zwei drei vier fünf
    sechs sieben acht neun zehn null hundert tausend neu neue neuen alt alte alten gut gute guten besser beste schlecht
    groß große großen klein kleine kleinen lang lange kurz hoch tief voll leer leicht schwer richtig falsch wichtig fertig
    offen frei fest klar okay bitte danke hallo super toll cool schön geil krass echt wirklich vielleicht eigentlich
    irgendwie sozusagen quasi übrigens zusammen allein zurück los weg rein raus ab zwar etwa fast kaum ziemlich
    machen mache machst macht gemacht gehen gehe geht gegangen kommen komme kommt geben gebe gibt nehmen nehme nimmt
    sagen sage sagst sagt gesagt sehen sehe siehst sieht gesehen wissen weiß weißt denken denke denkt finden finde findet
    lassen lass lässt stehen steht liegen liegt bleiben bleibt bringen bringt halten hält zeigen zeigt führen führt
    brauchen brauche braucht schreiben schreibe schreibt lesen lese liest suchen suche sucht bauen baue baut testen teste
    test tests prüfen prüfe starten starte start stoppen stopp ändern ändere setzen setze senden sende schicken schicke
    laden lade öffnen öffne schließen löschen lösche speichern speichere warten warte laufen läuft passt passen
    arbeiten arbeit essen leben reden rede fragen frage antwort antworten helfen hilfe spielen spiel kaufen kauf zahlen
    zahl rechnen planen plan pläne üben ruf rufen
    jahr jahre jahren monat woche wochen tag tage tagen stunde stunden minute minuten zeit mal uhr datum termin termine
    mann frau kind kinder leute mensch menschen name namen freund chef team teams kunde kunden mitglied mitglieder
    trainer training kurs kurse studio vertrag verträge angebot preis preise geld euro cent rechnung konto bank
    haus raum ort stadt land welt weg seite seiten teil teile ende anfang mitte punkt punkte linie zeile spalte liste
    sache sachen ding dinge thema themen idee ideen ziel ziele grund fall fälle art weise stand schritt schritte
    wort worte wörter satz sätze text texte bild bilder datei dateien ordner seite buch brief post nachricht nachrichten
    aufgabe aufgaben projekt projekte problem probleme fehler lösung ergebnis info infos daten zahl nummer version
    code app apps web netz mail mails email emails chat telefon handy gerät rechner computer bildschirm fenster taste
    knopf menü button link links tool tools system server client cloud login logout update updates download upload setup
    backup feature features bug bugs build builds branch commit commits merge push pull request requests release review
    check checks run runs live online offline test demo beta pro plus mini max basic premium free light dark mode
    input output file files folder page pages note notes drive docs doc sheet sheets form forms card cards view views
    list item items type types key keys value values user users admin role roles open close closed save edit delete add
    remove create copy paste send reply search find sort filter show hide stop go back next last first new old all none
    off yes true false null main master dev prod local remote global public private draft done todo info warning error
    success help home work play set get put log logs map maps time date day week month year today now later never always
    point points brain line lines base bases code codes flow flows space spaces board boards desk door room face book
    table chair paper pen back front side sides top bottom left right center middle start end begin finish over under
    linear slack notion signal safari cursor arc keynote numbers meet zoom loop swift rust react node bun render resend
    railway fly neon turbo core studio canvas frame motion raw whisper bridge focus spark bolt copilot gemini apple meta
    windows word excel planner calendar photos music health wallet clock shortcuts terminal finder preview messages
    reminders settings sonst sonnet opus lena groß grob gross brand brot boot blatt block blick
    neu alt tag rad art bar abo akte amt arm aus bad bau bei bin bis bus tee tor tun typ uhr uns vom vor wann weg wem
    wen wer wie wir wo zug zur kein kam kann klar knapp kopf kraft mal man mein mit muss mut nah nun nur ob oft ohr
    ort pro rat rot ruf see sehr sei sich sie so tat tut um und übt viel voll von war was weil welt wenn wird zeit ziel
    neues extra job jobs fit fix top hit tipp tipps shop box pin tab tags aside
    """.split(whereSeparator: \.isWhitespace).map(String.init))
}
