import Foundation
import TellShared

/// Tell's user dictionary (terms + heard-as aliases) stored in the shared App Group JSON
/// so both the companion app and the keyboard extension read it without SQLite, and automatically
/// mirrored into Hex's `CustomVocabularySettings` so keyboard autocorrect, swipe, and speech hints
/// use every added word immediately.
nonisolated struct TellGlossary: Codable, Equatable, Sendable {
    var terms: [String] = []
    /// Lowercased heard form → canonical written form (e.g. "super base" → "Supabase").
    var aliases: [String: String] = [:]
    var lastSync: Date?

    static let maxTerms = LocalGlossaryStore.maxTerms
    static let maxTermLength = LocalGlossaryStore.maxTermLength

    @discardableResult
    mutating func addTerm(_ raw: String) -> Bool {
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LocalGlossaryStore.validTerm(term),
              terms.count < Self.maxTerms,
              !terms.contains(where: { $0.caseInsensitiveCompare(term) == .orderedSame }) else {
            return false
        }
        terms.append(term)
        return true
    }

    mutating func removeTerm(_ term: String) {
        let key = term.lowercased()
        terms.removeAll { $0.lowercased() == key }
        aliases = aliases.filter { $0.value.lowercased() != key }
    }

    @discardableResult
    mutating func setAlias(heard rawHeard: String, written rawWritten: String) -> Bool {
        let heard = LocalGlossaryStore.heardKey(rawHeard)
        let written = rawWritten.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LocalGlossaryStore.validTerm(heard),
              LocalGlossaryStore.validTerm(written),
              heard != written.lowercased() || heard != written else {
            return false
        }
        aliases[heard] = written
        if !terms.contains(where: { $0.caseInsensitiveCompare(written) == .orderedSame }),
           terms.count < Self.maxTerms {
            terms.append(written)
        }
        return true
    }

    mutating func removeAlias(heard rawHeard: String) {
        aliases.removeValue(forKey: LocalGlossaryStore.heardKey(rawHeard))
    }

    var syncData: LocalGlossaryData {
        LocalGlossaryData(terms: terms, aliases: aliases)
    }

    mutating func replace(with data: LocalGlossaryData, syncedAt: Date? = nil) {
        var cleanTerms: [String] = []
        var seen = Set<String>()
        for term in data.terms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard LocalGlossaryStore.validTerm(trimmed),
                  seen.insert(trimmed.lowercased()).inserted,
                  cleanTerms.count < Self.maxTerms else { continue }
            cleanTerms.append(trimmed)
        }
        var cleanAliases: [String: String] = [:]
        for (heard, fixed) in data.aliases {
            let key = LocalGlossaryStore.heardKey(heard)
            let value = fixed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard LocalGlossaryStore.validTerm(key), LocalGlossaryStore.validTerm(value) else { continue }
            cleanAliases[key] = value
        }
        terms = cleanTerms
        aliases = cleanAliases
        if let syncedAt { lastSync = syncedAt }
    }
}

/// Unified row model for the `Wörter` tab: one line per canonical spelling + any heard-as aliases.
nonisolated struct TellWordEntry: Identifiable, Equatable, Sendable {
    let written: String
    let heard: [String]
    var id: String { written.lowercased() }

    static func list(_ glossary: TellGlossary) -> [TellWordEntry] {
        var heardBy: [String: [String]] = [:]
        for (heard, written) in glossary.aliases {
            heardBy[written.lowercased(), default: []].append(heard)
        }
        var seen = Set<String>()
        var entries: [TellWordEntry] = []
        let allWritten = glossary.terms + Array(glossary.aliases.values)
        for word in allWritten where seen.insert(word.lowercased()).inserted {
            let forms = (heardBy[word.lowercased()] ?? [])
                .sorted { $0.localizedCompare($1) == .orderedAscending }
            entries.append(TellWordEntry(written: word, heard: forms))
        }
        return entries.sorted {
            $0.written.localizedCaseInsensitiveCompare($1.written) == .orderedAscending
        }
    }

    var heardText: String? {
        guard !heard.isEmpty else { return nil }
        return "gehört als " + heard.map { "„\($0)“" }.joined(separator: ", ")
    }
}

nonisolated struct TellGlossaryStore: Sendable {
    let url: URL
    /// The `UserDefaults` suite holding the keyboard's own words (`CustomVocabularySettings`). Only the App Group's
    /// glossary reads them by default; a store elsewhere (tests, previews) stays on its own unless given a suite.
    let vocabularySuite: String?

    init(directory: URL = TellAppGroup.containerURL, vocabularySuite: String? = nil) {
        self.url = directory.appendingPathComponent("glossary.json")
        self.vocabularySuite = vocabularySuite
            ?? (directory.standardizedFileURL == TellAppGroup.containerURL.standardizedFileURL ? TellAppGroup.identifier : nil)
    }

    /// Words the keyboard learned or the dictionary editor added straight into `CustomVocabularySettings` join the
    /// glossary instead of being overwritten by its mirror: merge, never replace.
    func adoptingKeyboardWords(_ glossary: TellGlossary) -> TellGlossary {
        guard let vocabularySuite, let defaults = UserDefaults(suiteName: vocabularySuite) else { return glossary }
        var merged = glossary
        let known = Set((glossary.terms + Array(glossary.aliases.values)).map { $0.lowercased() })
        for term in CustomVocabularySettings(defaults: defaults).terms where !known.contains(term.lowercased()) {
            merged.addTerm(term)
        }
        return merged
    }

    /// Words for dictation: the keyboard's own when `glossary.json` can't be read. Never the base of a write; that is
    /// `loadForMutation`.
    func load() -> TellGlossary {
        (try? loadForMutation()) ?? Self.keyboardWords
    }

    /// Words as the base of a write or a sync. Only a missing file counts as new, any other error throws.
    func loadForMutation() throws -> TellGlossary {
        try TellStoredJSON.read(TellGlossary.self, from: url) ?? Self.keyboardWords
    }

    /// Seed from any existing Hex CustomVocabulary terms so nothing is lost on upgrade.
    private static var keyboardWords: TellGlossary {
        TellGlossary(terms: CustomVocabularySettings().terms)
    }

    /// Throws, with the stored file and the keyboard's words untouched, while that file can't be read.
    func save(_ glossary: TellGlossary, mirrorToCustomVocabulary: Bool = true, defaults: UserDefaults? = TellAppGroup.sharedGroupDefaults) throws {
        _ = try TellStoredJSON.read(TellGlossary.self, from: url)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder.tell.encode(glossary).write(to: url, options: [.atomic])
        if mirrorToCustomVocabulary {
            Self.mirrorToCustomVocabulary(glossary, defaults: defaults)
        }
    }

    /// Feeds Hex's `CustomVocabularySettings` directly so the keyboard's autocorrect,
    /// swipe decoder, and speech recognition hints immediately respect Tell's dictionary.
    /// On by default (`CustomVocabularySettings.isEnabled`); a switch turned off stays off.
    /// Writes and notifies only on a change.
    static func mirrorToCustomVocabulary(
        _ glossary: TellGlossary,
        defaults: UserDefaults? = TellAppGroup.sharedGroupDefaults
    ) {
        let vocab = CustomVocabularySettings(defaults: defaults)
        let merged = CustomVocabularySettings.sanitize(glossary.terms + Array(glossary.aliases.values))
        guard vocab.terms != merged else { return }
        vocab.terms = merged
        NotificationCenter.default.post(
            name: Notification.Name("app.usetell.words.listsDidChange"),
            object: nil
        )
    }
}
