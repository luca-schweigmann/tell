import Foundation
import os

/// Glossar als Wert für Oberfläche und Pipeline: Begriffe (exakte Schreibweise, auch für das Vokabel-Boosting auf der
/// Neural Engine) und gelernte Aliase („gehört“ klein → richtige Schreibweise).
public struct LocalGlossaryData: Sendable, Equatable {
    public struct Alias: Sendable, Hashable, Identifiable {
        public var heard: String
        public var fixed: String
        public var id: String { heard }
        public init(heard: String, fixed: String) { self.heard = heard; self.fixed = fixed }
    }

    public var terms: [String] = []
    public var aliases: [String: String] = [:]

    public init(terms: [String] = [], aliases: [String: String] = [:]) { self.terms = terms; self.aliases = aliases }

    /// Aliase sortiert nach „gehört“ (für Listen in der Oberfläche)
    public var aliasList: [Alias] { aliases.map { Alias(heard: $0.key, fixed: $0.value) }.sorted { $0.heard < $1.heard } }
    public var isEmpty: Bool { terms.isEmpty && aliases.isEmpty }
}

/// Lokales Glossar ohne Daemon: `<home>/data/glossary.json` (`TellHome.url`, also `SUPERWISPR_HOME`-fähig), 0600.
/// Gleiches Format wie `learning/glossary_learn.py`: `{"terms": [...], "aliases": {"gehört klein": "Schreibweise"},
/// "pending": {"gehört\tSchreibweise": n}}`; unbekannte Schlüssel bleiben beim Schreiben erhalten.
/// Schreibzugriffe von App und CLI halten `glossary.lock` bis zum atomaren Ersetzen der Nutzdatei.
public final class LocalGlossaryStore: Sendable {
    public static let shared = LocalGlossaryStore()
    /// wie `glossary_learn.MAX_TERM_LEN` / `MAX_TERMS`
    public static let maxTermLength = 64
    public static let maxTerms = 500

    /// Ein gelerntes Paar (für „Rückgängig“ in der Pille)
    public struct Learned: Sendable, Equatable {
        public var heard: String
        public var canonical: String
        /// Alias sofort gesetzt (markenartige Schreibweise oder zweites Mal gleich korrigiert)
        public var aliasSet: Bool
        /// Begriff kam durch dieses Lernen neu dazu
        public var addedTerm: Bool
        public init(heard: String, canonical: String, aliasSet: Bool, addedTerm: Bool) {
            self.heard = heard; self.canonical = canonical; self.aliasSet = aliasSet; self.addedTerm = addedTerm
        }
    }

    private struct StatStamp: Equatable, Sendable {
        let path: String
        let exists: Bool
        let dev: Int32
        let ino: UInt64
        let mSec: Int
        let mNsec: Int
        let size: Int64
    }

    private struct CacheEntry: Sendable {
        var stamp: StatStamp
        var data: LocalGlossaryData
    }

    private let fixedURL: URL?
    private let cache = OSAllocatedUnfairLock<CacheEntry?>(initialState: nil)

    /// `url` nil: immer `TellHome.url/data/glossary.json` (zur Laufzeit gelesen, Selftests mit `SUPERWISPR_HOME`
    /// bleiben dadurch isoliert).
    public init(url: URL? = nil) { fixedURL = url }

    public static func url(in home: URL) -> URL { home.appendingPathComponent("data/glossary.json") }
    public var url: URL { fixedURL ?? Self.url(in: TellHome.url) }

    private static func statStamp(for url: URL) -> StatStamp {
        let path = url.path
        var st = stat()
        guard stat(path, &st) == 0 else {
            return StatStamp(path: path, exists: false, dev: 0, ino: 0, mSec: 0, mNsec: 0, size: 0)
        }
        return StatStamp(
            path: path,
            exists: true,
            dev: st.st_dev,
            ino: st.st_ino,
            mSec: st.st_mtimespec.tv_sec,
            mNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size
        )
    }

    // MARK: Lesen

    /// Liest aus dem `stat()`-validierten Speicher-Cache, solange Datei (Pfad, Inode, mtime, Größe) unverändert ist.
    /// Externe Änderungen (CLI, Sync, Tests mit `SUPERWISPR_HOME`) werden sofort erkannt.
    public func load() -> LocalGlossaryData {
        let dataURL = url
        let stamp = Self.statStamp(for: dataURL)
        if let hit = cache.withLock({ entry in entry?.stamp == stamp ? entry?.data : nil }) {
            return hit
        }
        let fresh = stamp.exists ? Self.data(from: readObject(at: dataURL)) : LocalGlossaryData()
        let afterStamp = Self.statStamp(for: dataURL)
        if afterStamp == stamp {
            cache.withLock { $0 = CacheEntry(stamp: stamp, data: fresh) }
        }
        return fresh
    }

    // MARK: Ändern

    /// Begriff in exakter Schreibweise. false = ungültig, schon da oder Grenze (500) erreicht.
    @discardableResult
    public func addTerm(_ term: String) -> Bool {
        let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validTerm(t) else { return false }
        return mutate { o in
            var terms = Self.terms(o)
            guard !terms.contains(t), terms.count < Self.maxTerms else { return false }
            terms.append(t)
            o["terms"] = terms
            return true
        }
    }

    /// Begriff weg, dazu alle Aliase, die auf ihn zeigen (wie `set_terms` im Daemon).
    @discardableResult
    public func removeTerm(_ term: String) -> Bool {
        mutate { o in
            var terms = Self.terms(o)
            guard let i = terms.firstIndex(of: term) else { return false }
            terms.remove(at: i)
            o["terms"] = terms
            o["aliases"] = Self.aliases(o).filter { $0.value != term }
            return true
        }
    }

    /// „gehört“ → Schreibweise. „gehört“ wird klein und mit einfachen Leerzeichen gespeichert; `fixed` kommt auch in die
    /// Begriffe (sonst würde das Boosting die Schreibweise nicht kennen).
    @discardableResult
    public func setAlias(heard: String, fixed: String) -> Bool {
        let h = Self.heardKey(heard)
        let f = fixed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validTerm(h), Self.validTerm(f), h != f else { return false }
        return mutate { o in
            var aliases = Self.aliases(o)
            aliases[h] = f
            o["aliases"] = aliases
            var terms = Self.terms(o)
            if !terms.contains(f), terms.count < Self.maxTerms { terms.append(f); o["terms"] = terms }
            return true
        }
    }

    @discardableResult
    public func removeAlias(heard: String) -> Bool {
        let h = Self.heardKey(heard)
        return mutate { o in
            var aliases = Self.aliases(o)
            guard aliases.removeValue(forKey: h) != nil || aliases.removeValue(forKey: heard) != nil else { return false }
            o["aliases"] = aliases
            return true
        }
    }

    /// Auto-Lernen ohne Daemon: Paare aus `AutoLearnWatcher` übernehmen. Gibt die Zahl der gelernten Paare zurück.
    @discardableResult
    public func learnPairs(_ pairs: [(heard: String, fixed: String)]) -> Int { learn(pairs).count }

    /// Wie `glossary_learn.learn`: `fixed` kommt sofort in die Begriffe (Boosting + Schreibweise ab dem nächsten Diktat).
    /// Markenartige Schreibweisen (Ziffer, Bindestrich, CamelCase, Akronym, mehrere großgeschriebene Wörter, nur
    /// Groß/Klein anders) werden sofort Alias; ein einzelnes großgeschriebenes Wort, das ähnlich klingt („Fussel“ →
    /// „Vercel“), erst beim zweiten Mal. Alles andere (kleingeschriebene Allerweltswörter) wird nicht gelernt.
    public func learn(_ pairs: [(heard: String, fixed: String)]) -> [Learned] {
        apply(pairs.compactMap { p -> CorrectionLearning.Mapping? in
            let f = p.fixed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let strong = Self.learnStrength(heard: p.heard, fixed: f) else { return nil }
            return CorrectionLearning.Mapping(heard: p.heard, canonical: f, strong: strong)
        })
    }

    /// Gelernte Paare eintragen: Begriff sofort, Alias sofort (stark) oder beim zweiten gleichen Paar (`pending`)
    func apply(_ mappings: [CorrectionLearning.Mapping]) -> [Learned] {
        let candidates = mappings.compactMap { m -> (heard: String, fixed: String, strong: Bool)? in
            let h = Self.heardKey(m.heard)
            let f = m.canonical.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.validTerm(h), Self.validTerm(f), h != f else { return nil }
            return (h, f, m.strong)
        }
        guard !candidates.isEmpty else { return [] }
        var learned: [Learned] = []
        let saved = mutate { o in
            var terms = Self.terms(o)
            var aliases = Self.aliases(o)
            var pending = (o["pending"] as? [String: Any])?.compactMapValues { ($0 as? NSNumber)?.intValue } ?? [:]
            for c in candidates {
                var added = false
                if !terms.contains(c.fixed), terms.count < Self.maxTerms { terms.append(c.fixed); added = true }
                let key = "\(c.heard)\t\(c.fixed)"
                pending[key, default: 0] += 1
                let alias = c.strong || pending[key, default: 0] >= 2
                if alias { aliases[c.heard] = c.fixed }
                learned.append(Learned(heard: c.heard, canonical: c.fixed, aliasSet: alias, addedTerm: added))
            }
            o["terms"] = terms
            o["aliases"] = aliases
            o["pending"] = pending
            return true
        }
        return saved ? learned : []
    }

    /// „Rückgängig“ in der Gelernt-Pille: Alias, Zähler und (nur wenn neu dazugekommen) Begriff wieder weg.
    public func unlearn(_ items: [Learned]) {
        guard !items.isEmpty else { return }
        _ = mutate { o in
            var terms = Self.terms(o)
            var aliases = Self.aliases(o)
            var pending = (o["pending"] as? [String: Any])?.compactMapValues { ($0 as? NSNumber)?.intValue } ?? [:]
            for m in items {
                if aliases[m.heard] == m.canonical { aliases.removeValue(forKey: m.heard) }
                pending.removeValue(forKey: "\(m.heard)\t\(m.canonical)")
                if m.addedTerm { terms.removeAll { $0 == m.canonical } }
            }
            o["terms"] = terms
            o["aliases"] = aliases
            o["pending"] = pending
            return true
        }
    }

    // MARK: Export / Import (`glossary.json` zum Mitnehmen)

    public struct MergeResult: Sendable, Equatable {
        /// neu dazugekommene Begriffe / Korrekturen
        public var terms = 0
        public var aliases = 0
        /// Korrekturen, die nicht übernommen werden konnten (mit Daemon lernt er sie selbst)
        public var skippedAliases = 0
        public init(terms: Int = 0, aliases: Int = 0, skippedAliases: Int = 0) {
            self.terms = terms; self.aliases = aliases; self.skippedAliases = skippedAliases
        }
        public var isEmpty: Bool { terms == 0 && aliases == 0 }
    }

    /// Nur Begriffe + Korrekturen, lesbar und sortiert (Lernzähler bleiben auf dem Mac, auf dem sie entstanden sind).
    public static func exportData(_ g: LocalGlossaryData) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["terms": g.terms, "aliases": g.aliases] as [String: Any],
                                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Liest eine exportierte Datei (oder eine `glossary.json` des Daemons). nil = kein Glossar-JSON.
    /// Ungültige Einträge fallen still heraus (gleiche Regeln wie beim Laden).
    public static func parse(_ data: Data) -> LocalGlossaryData? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              o["terms"] is [Any] || o["aliases"] is [String: Any] else { return nil }
        return Self.data(from: o)
    }

    /// Dazumischen: Bestehendes bleibt, Neues kommt dazu; bei gleicher „gehört“-Form gewinnt die importierte Schreibweise.
    @discardableResult
    public func merge(_ incoming: LocalGlossaryData) -> MergeResult {
        var result = MergeResult()
        let saved = mutate { o in
            var terms = Self.terms(o)
            var aliases = Self.aliases(o)
            for t in incoming.terms where !terms.contains(t) && terms.count < Self.maxTerms { terms.append(t); result.terms += 1 }
            for (heard, fixed) in incoming.aliases {
                let h = Self.heardKey(heard)
                guard Self.validTerm(h), Self.validTerm(fixed), h != fixed, aliases[h] != fixed else { continue }
                aliases[h] = fixed
                result.aliases += 1
                if !terms.contains(fixed), terms.count < Self.maxTerms { terms.append(fixed) }
            }
            guard !result.isEmpty else { return false }
            o["terms"] = terms
            o["aliases"] = aliases
            return true
        }
        return saved ? result : MergeResult()
    }

    /// Ganz ersetzen (Geräte-Sync: zusammengeführter Stand inkl. Löschungen von anderen Geräten). Lernzähler und
    /// unbekannte Schlüssel bleiben. Ungültige Einträge fallen heraus, Grenze 500 gilt. false = nichts geändert.
    @discardableResult
    public func replace(with g: LocalGlossaryData) -> Bool {
        replace { _ in g }
    }

    /// Lesen, zusammenführen und schreiben unter demselben Store-Lock.
    @discardableResult
    public func replace(_ transform: (LocalGlossaryData) -> LocalGlossaryData) -> Bool {
        (try? replace(transform, cap: Self.maxTerms, read: { [self] in readObject(at: $0) })) ?? false
    }

    public enum SyncFailure: Error { case readFailed, writeFailed }

    public func loadForSync() throws -> LocalGlossaryData {
        let dataURL = url
        return try StoreFileLock.withExclusiveLock(for: dataURL) { Self.data(from: try readObjectForSync(at: dataURL)) }
    }

    /// Bestätigt auch einen unveränderten Stand, meldet Lesefehler und fehlgeschlagene Schreibvorgänge. Ohne die
    /// 500er-Grenze: Würde der Abgleich kürzen, buchte die nächste Runde die abgeschnittenen Begriffe als gelöscht und
    /// schickte die Grabsteine an alle Geräte.
    @discardableResult
    public func replaceForSync(_ transform: (LocalGlossaryData) -> LocalGlossaryData) throws -> Bool {
        try replace(transform, cap: .max, read: { [self] in try readObjectForSync(at: $0) })
    }

    private func replace(_ transform: (LocalGlossaryData) -> LocalGlossaryData, cap: Int,
                         read: (URL) throws -> [String: Any]) throws -> Bool {
        let dataURL = url
        return try StoreFileLock.withExclusiveLock(for: dataURL) {
            var o = try read(dataURL)
            let g = transform(Self.data(from: o))
            var terms: [String] = []
            var seen = Set<String>()
            for t in g.terms where Self.validTerm(t) && terms.count < cap && seen.insert(t).inserted { terms.append(t) }
            var aliases: [String: String] = [:]
            for (heard, fixed) in g.aliases {
                let h = Self.heardKey(heard)
                guard Self.validTerm(h), Self.validTerm(fixed), h != fixed else { continue }
                aliases[h] = fixed
            }
            guard terms != Self.terms(o) || aliases != Self.aliases(o) else { return false }
            o["terms"] = terms
            o["aliases"] = aliases
            guard write(o, to: dataURL) else { throw SyncFailure.writeFailed }
            return true
        }
    }

    // MARK: Regeln (rein, testbar)

    /// `glossary_learn.valid_term`
    public static func validTerm(_ t: String) -> Bool {
        !t.isEmpty && t.count <= maxTermLength && t == t.trimmingCharacters(in: .whitespaces) && !t.contains(where: \.isNewline)
    }

    /// Schlüssel eines Alias: klein, einfache Leerzeichen (Python: `heard.casefold()`)
    public static func heardKey(_ s: String) -> String {
        s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static let common: Set<String> = ["ich", "du", "wir", "der", "die", "das", "und", "oder", "aber", "bitte", "am", "um",
                                              "im", "in", "mit", "für", "auf"]

    /// true = sofort Alias, false = Begriff sofort, Alias beim zweiten Mal, nil = nicht lernen.
    public static func learnStrength(heard: String, fixed: String) -> Bool? {
        let words = fixed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, words.count <= 4 else { return nil }
        if heard.lowercased() == fixed.lowercased() { return words.contains { $0.dropFirst().contains(where: \.isUppercase) } ? true : nil }
        if words.count == 1, common.contains(fixed.lowercased()) { return nil }
        for w in words {
            if w.contains(where: \.isNumber) || w.contains("-") { return true }
            if w.count >= 2, w.allSatisfy({ !$0.isLetter || $0.isUppercase }), w.contains(where: \.isLetter) { return true }
            let chars = Array(w)
            if zip(chars, chars.dropFirst()).contains(where: { $0.isLowercase && $1.isUppercase }) { return true }
        }
        if words.count > 1, words.allSatisfy({ $0.first?.isUppercase == true }) { return true }
        if words.count == 1, fixed.first?.isUppercase == true, soundsAlike(heard, fixed) { return false }
        return nil
    }

    /// Grober deutscher Lautschlüssel (Port von `glossary_learn.phon`)
    public static func phonetic(_ s: String) -> String {
        var t = s.lowercased()
        for (a, b) in [("sch", "s"), ("ph", "f"), ("th", "t"), ("ck", "k"), ("qu", "kw"), ("ai", "ei"), ("ey", "ei"), ("ay", "ei"),
                       ("ie", "i"), ("y", "i"), ("w", "v"), ("v", "f"), ("z", "s"), ("ß", "s"), ("x", "ks"), ("dt", "t"), ("h", "")] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        t = t.replacingOccurrences(of: #"c(?=[eij])"#, with: "s", options: .regularExpression).replacingOccurrences(of: "c", with: "k")
        var out = ""
        for ch in t where ch != out.last { out.append(ch) }
        return out
    }

    /// Ähnlichkeit der Lautschlüssel ≥ 0,6 (2·LCS / Summe der Längen, wie `difflib.SequenceMatcher.ratio` in grob)
    public static func soundsAlike(_ a: String, _ b: String, threshold: Double = 0.6) -> Bool {
        let x = Array(phonetic(a)), y = Array(phonetic(b))
        guard !x.isEmpty, !y.isEmpty else { return false }
        var dp = Array(repeating: Array(repeating: 0, count: y.count + 1), count: x.count + 1)
        for i in 1...x.count { for j in 1...y.count { dp[i][j] = x[i - 1] == y[j - 1] ? dp[i - 1][j - 1] + 1 : max(dp[i - 1][j], dp[i][j - 1]) } }
        return 2 * Double(dp[x.count][y.count]) / Double(x.count + y.count) >= threshold
    }

    // MARK: Datei

    /// Liest ungekürzt: `maxTerms` begrenzt nur neues Hinzufügen. Ein Kürzen beim Lesen würde beim nächsten Schreiben
    /// (oder Abgleich) Begriffe still löschen.
    private static func terms(_ o: [String: Any]) -> [String] {
        var seen = Set<String>()
        return ((o["terms"] as? [Any]) ?? []).compactMap { $0 as? String }.filter { validTerm($0) && seen.insert($0).inserted }
    }

    private static func aliases(_ o: [String: Any]) -> [String: String] {
        ((o["aliases"] as? [String: Any]) ?? [:]).compactMapValues { $0 as? String }.filter { validTerm($0.key) && validTerm($0.value) }
    }

    private static func data(from o: [String: Any]) -> LocalGlossaryData {
        LocalGlossaryData(terms: terms(o), aliases: aliases(o))
    }

    /// Fehlt oder kaputt -> leer (ein kaputtes Glossar darf nie ein Diktat kosten).
    private func readObject(at url: URL) -> [String: Any] {
        (try? readObjectForSync(at: url)) ?? [:]
    }

    private func readObjectForSync(at url: URL) throws -> [String: Any] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SyncFailure.readFailed
        }
        return object
    }

    /// Lesen, ändern, atomar schreiben – alles unter einem Lock. `change` gibt false zurück = nichts schreiben.
    private func mutate(_ change: (inout [String: Any]) -> Bool) -> Bool {
        let dataURL = url
        return (try? StoreFileLock.withExclusiveLock(for: dataURL) {
            var o = readObject(at: dataURL)
            guard change(&o) else { return false }
            return write(o, to: dataURL)
        }) ?? false
    }

    private func write(_ o: [String: Any], to url: URL) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            let data = try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            let tmp = dir.appendingPathComponent(".glossary-\(UUID().uuidString).tmp")
            guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
            guard rename(tmp.path, url.path) == 0 else { try? fm.removeItem(at: tmp); return false }
            chmod(url.path, 0o600)
            cache.withLock { $0 = nil }
            return true
        } catch {
            NSLog("Tell: Glossar nicht geschrieben: %@", error.localizedDescription)
            return false
        }
    }
}
