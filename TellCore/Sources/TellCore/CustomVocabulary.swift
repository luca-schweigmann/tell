import Foundation

/// Pflegbare Custom-Vocabulary-Liste: benannte Begriffe mit optionalen gesprochenen Fehltranskriptionen
/// („p-sack“ → „pstack“, „g brain“ → „GBrain“). Gespeichert wird schlichtes, sortiertes JSON unter
/// `<home>/data/vocabulary.json` (0600); bestehende `glossary.json`-Daten werden beim Import ebenfalls verstanden.
///
/// Gematcht wird ausschließlich über die bestehende, wortgrenzen-treue Nachbearbeitung (`LocalPostprocess.snapTerms`
/// bzw. `run(vocabulary:)`), nie über einen zweiten Matcher. So gelten dieselben Regeln für Wortgrenzen, Adressen,
/// Satzzeichenbestand und deterministische Reihenfolge (längere Phrasen zuerst).
public struct CustomVocabulary: Sendable, Equatable {
    public static let format = "tell-custom-vocabulary"
    public static let version = 1
    public static let maxEntries = LocalGlossaryStore.maxTerms
    public static let maxTermLength = LocalGlossaryStore.maxTermLength

    public struct Entry: Sendable, Equatable, Hashable {
        public var term: String
        /// gesprochene Fehltranskriptionen, normalisiert auf `LocalGlossaryStore.heardKey`
        public var spoken: [String]

        public init(term: String, spoken: [String] = []) {
            self.term = term
            self.spoken = spoken
        }
    }

    public struct MergeResult: Sendable, Equatable {
        public var addedTerms: Int
        public var addedSpoken: Int
        public var skipped: Int

        public init(addedTerms: Int = 0, addedSpoken: Int = 0, skipped: Int = 0) {
            self.addedTerms = addedTerms
            self.addedSpoken = addedSpoken
            self.skipped = skipped
        }

        public var isEmpty: Bool { addedTerms == 0 && addedSpoken == 0 }
    }

    /// deterministisch sortiert (case-insensitiv, Tiebreak exakte Schreibweise), je Begriff ein Eintrag
    public private(set) var entries: [Entry]

    public init(entries: [Entry] = []) {
        self.entries = Self.normalized(entries)
    }

    /// Brücke zum bestehenden Glossar (`glossary.json` / `LocalGlossaryStore`): Begriffe bleiben Begriffe,
    /// Aliase werden zu gesprochenen Formen ihres Zielbegriffs.
    public init(_ glossary: LocalGlossaryData) {
        let terms = glossary.terms.map { Entry(term: $0) }
        let aliases = glossary.aliases.sorted { $0.key < $1.key }
            .map { Entry(term: $0.value, spoken: [$0.key]) }
        self.init(entries: terms + aliases)
    }

    public var isEmpty: Bool { entries.isEmpty }

    public var terms: [String] { entries.map(\.term) }

    /// gesprochene Form → kanonische Schreibweise (nur explizite Aliase, ohne die Begriffe selbst)
    public var aliases: [String: String] {
        var out: [String: String] = [:]
        for entry in entries {
            for heard in entry.spoken { out[heard] = entry.term }
        }
        return out
    }

    /// vollständige exakte Zuordnung inkl. Begriff → eigene Schreibweise und gesprochener Aliase
    public var exactMappings: [String: String] {
        var out: [String: String] = [:]
        for entry in entries {
            out[LocalGlossaryStore.heardKey(entry.term)] = entry.term
            for heard in entry.spoken { out[heard] = entry.term }
        }
        return out
    }

    /// Bestehendes Glossar-Format für `LocalGlossaryStore`/`LocalPostprocess(terms:aliases:)`.
    public var glossaryData: LocalGlossaryData {
        LocalGlossaryData(terms: terms, aliases: aliases)
    }

    /// Ersetzt Begriffe und gesprochene Aliase wortgrenzen-treu über den bestehenden `snapTerms`-Pfad.
    public func apply(to text: String) -> String {
        guard !text.isEmpty, !entries.isEmpty else { return text }
        return LocalPostprocess.snapTerms(text, terms: terms, aliases: aliases)
    }

    // MARK: Import / Export / Merge

    /// Liest das eigene Format oder ein bestehendes TellCore-Glossar (`{"terms": [...], "aliases": {...}}`).
    /// nil = kein erkennbares Vokabular-JSON. Ungültige Einträge fallen still heraus.
    public static func parse(_ data: Data) -> CustomVocabulary? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let rows = object["entries"] as? [Any] {
            var entries: [Entry] = []
            for case let row as [String: Any] in rows {
                guard let term = row["term"] as? String else { continue }
                let spoken = (row["spoken"] as? [Any] ?? []).compactMap { $0 as? String }
                entries.append(Entry(term: term, spoken: spoken))
            }
            return CustomVocabulary(entries: entries)
        }
        if object["terms"] is [Any] || object["aliases"] is [String: Any] {
            guard let glossary = LocalGlossaryStore.parse(data) else { return nil }
            return CustomVocabulary(glossary)
        }
        return nil
    }

    /// Menschenlesbares, deterministisch sortiertes JSON (mit abschließendem Zeilenumbruch).
    public func exportData() -> Data? {
        let rows: [[String: Any]] = entries.map { entry in
            var row: [String: Any] = ["term": entry.term]
            if !entry.spoken.isEmpty { row["spoken"] = entry.spoken }
            return row
        }
        let object: [String: Any] = ["format": Self.format, "version": Self.version, "entries": rows]
        guard var data = try? JSONSerialization.data(withJSONObject: object,
                                                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
        data.append(0x0A)
        return data
    }

    /// Dazumischen: Bestehendes bleibt (Schreibweise und Alias-Zuordnung gewinnen), Neues kommt dazu.
    @discardableResult
    public mutating func merge(_ incoming: CustomVocabulary) -> MergeResult {
        let beforeTerms = entries.count
        let beforeSpoken = Set(aliases.keys)
        let incomingTerms = Set(incoming.entries.map { LocalGlossaryStore.heardKey($0.term) })
        let incomingSpoken = incoming.aliases.count

        self = CustomVocabulary(entries: entries + incoming.entries)

        let addedTerms = max(0, entries.count - beforeTerms)
        let addedSpoken = Set(aliases.keys).subtracting(beforeSpoken).count
        let skipped = max(0, incomingTerms.count - addedTerms) + max(0, incomingSpoken - addedSpoken)
        return MergeResult(addedTerms: addedTerms, addedSpoken: addedSpoken, skipped: skipped)
    }

    /// reiner Wert-Merge für Aufrufer, die das Original behalten wollen
    public func merging(_ incoming: CustomVocabulary) -> (vocabulary: CustomVocabulary, result: MergeResult) {
        var copy = self
        let result = copy.merge(incoming)
        return (copy, result)
    }

    // MARK: Normalisierung

    private static func normalized(_ input: [Entry]) -> [Entry] {
        var out: [Entry] = []
        var indexByTerm: [String: Int] = [:]
        var spokenOwner: [String: Int] = [:]

        for raw in input {
            let term = raw.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard LocalGlossaryStore.validTerm(term) else { continue }
            let key = LocalGlossaryStore.heardKey(term)
            let index: Int
            if let existing = indexByTerm[key] {
                index = existing
            } else {
                guard out.count < maxEntries else { continue }
                index = out.count
                indexByTerm[key] = index
                out.append(Entry(term: term))
            }
            for rawSpoken in raw.spoken {
                let heard = LocalGlossaryStore.heardKey(rawSpoken)
                guard LocalGlossaryStore.validTerm(heard), heard != key, spokenOwner[heard] == nil else { continue }
                spokenOwner[heard] = index
                out[index].spoken.append(heard)
            }
        }

        for i in out.indices { out[i].spoken = out[i].spoken.sorted() }
        out.sort { l, r in
            let lk = LocalGlossaryStore.heardKey(l.term), rk = LocalGlossaryStore.heardKey(r.term)
            return lk == rk ? l.term < r.term : lk < rk
        }
        return out
    }
}

/// Datei-Store für die Custom-Vocabulary-Liste: `<home>/data/vocabulary.json`, atomar und 0600, Schreibvorgänge
/// unter `StoreFileLock` (gleiches Muster wie `LocalGlossaryStore`). Fehlt oder kaputt → leeres Vokabular.
public final class CustomVocabularyStore: Sendable {
    public static let shared = CustomVocabularyStore()
    private let fixedURL: URL?

    public init(url: URL? = nil) { fixedURL = url }

    public static func url(in home: URL) -> URL { home.appendingPathComponent("data/vocabulary.json") }
    public var url: URL { fixedURL ?? Self.url(in: TellHome.url) }

    public func load() -> CustomVocabulary { Self.read(at: url) }

    @discardableResult
    public func save(_ vocabulary: CustomVocabulary) -> Bool {
        let target = url
        return (try? StoreFileLock.withExclusiveLock(for: target) { Self.write(vocabulary, to: target) }) ?? false
    }

    /// Liest eine Vokabular- oder Glossar-Datei und mischt sie in die gespeicherte Liste. nil = nicht lesbar.
    @discardableResult
    public func importData(_ data: Data) -> CustomVocabulary.MergeResult? {
        guard let incoming = CustomVocabulary.parse(data) else { return nil }
        let target = url
        return (try? StoreFileLock.withExclusiveLock(for: target) {
            var current = Self.read(at: target)
            let result = current.merge(incoming)
            guard !result.isEmpty, Self.write(current, to: target) else { return CustomVocabulary.MergeResult() }
            return result
        }) ?? CustomVocabulary.MergeResult()
    }

    public func exportData() -> Data? { load().exportData() }

    private static func read(at url: URL) -> CustomVocabulary {
        guard let data = try? Data(contentsOf: url), let vocabulary = CustomVocabulary.parse(data) else { return CustomVocabulary() }
        return vocabulary
    }

    @discardableResult
    private static func write(_ vocabulary: CustomVocabulary, to url: URL) -> Bool {
        guard let data = vocabulary.exportData() else { return false }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmp = dir.appendingPathComponent(".vocabulary-\(UUID().uuidString).tmp")
            guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
            guard rename(tmp.path, url.path) == 0 else { try? fm.removeItem(at: tmp); return false }
            chmod(url.path, 0o600)
            return true
        } catch {
            NSLog("Tell: Vokabular nicht geschrieben: %@", error.localizedDescription)
            return false
        }
    }
}
