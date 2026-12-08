import Foundation

/// A voice or typed shortcut: say or type the trigger, get the full text
/// (e.g. "mfg" → "Mit freundlichen Grüßen"). Stored in the App Group JSON so both the app
/// and the keyboard extension read it with zero SQLite usage.
nonisolated struct TellSnippet: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var trigger: String
    var text: String
    var updatedAt: Date = Date()

    init(id: UUID = UUID(), trigger: String, text: String, updatedAt: Date = Date()) {
        self.id = id
        self.trigger = trigger
        self.text = text
        self.updatedAt = updatedAt
    }
}

nonisolated struct TellSnippetBook: Codable, Equatable, Sendable {
    var snippets: [TellSnippet] = []

    static let maxTriggerLength = 40

    @discardableResult
    mutating func add(trigger rawTrigger: String, text rawText: String, now: Date = Date()) -> Bool {
        let trigger = rawTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trigger.isEmpty,
              !text.isEmpty,
              trigger.count <= Self.maxTriggerLength,
              !snippets.contains(where: { $0.trigger.caseInsensitiveCompare(trigger) == .orderedSame }) else {
            return false
        }
        snippets.append(TellSnippet(trigger: trigger, text: text, updatedAt: now))
        snippets.sort { $0.trigger.localizedCaseInsensitiveCompare($1.trigger) == .orderedAscending }
        return true
    }

    mutating func remove(id: UUID) {
        snippets.removeAll { $0.id == id }
    }

    /// Expands snippet triggers in dictated text (single-pass, longest trigger first, case-insensitive,
    /// word-boundary matched). Also matches a whole-utterance trigger with trailing sentence punctuation
    /// ("mfg." → expanded text without leaving a stray trailing period if the snippet ends with punctuation).
    func expand(in text: String) -> String {
        guard !text.isEmpty, !snippets.isEmpty else { return text }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedTrailingPunct = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        if let exact = snippets.first(where: { $0.trigger.caseInsensitiveCompare(strippedTrailingPunct) == .orderedSame }) {
            return exact.text
        }

        let ordered = snippets.sorted { a, b in
            a.trigger.count != b.trigger.count
                ? a.trigger.count > b.trigger.count
                : a.trigger.localizedCaseInsensitiveCompare(b.trigger) == .orderedAscending
        }
        var table: [String: String] = [:]
        var alternatives: [String] = []
        for snippet in ordered {
            let key = Self.normalizedKey(snippet.trigger)
            guard !key.isEmpty, table[key] == nil else { continue }
            table[key] = snippet.text
            let escaped = NSRegularExpression.escapedPattern(for: key)
                .replacingOccurrences(of: " ", with: #"[ \t]+"#)
            alternatives.append(escaped)
        }
        guard !alternatives.isEmpty else { return text }

        let pattern = #"(?<![\p{L}\p{M}\p{N}_])(?:"# + alternatives.joined(separator: "|") + #")(?![\p{L}\p{M}\p{N}_])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }

        let ns = text as NSString
        var out = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let matched = ns.substring(with: match.range)
            guard let expansion = table[Self.normalizedKey(matched)] else { continue }
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            out += expansion
            cursor = match.range.location + match.range.length
        }
        return out + ns.substring(from: cursor)
    }

    private static func normalizedKey(_ value: String) -> String {
        value.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

nonisolated struct TellSnippetStore: Sendable {
    let url: URL

    init(directory: URL = TellAppGroup.containerURL) {
        self.url = directory.appendingPathComponent("snippets.json")
    }

    func load() -> TellSnippetBook {
        guard let data = try? Data(contentsOf: url) else { return TellSnippetBook() }
        return (try? JSONDecoder.tell.decode(TellSnippetBook.self, from: data)) ?? TellSnippetBook()
    }

    func save(_ book: TellSnippetBook) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder.tell.encode(book).write(to: url, options: [.atomic])
    }
}
