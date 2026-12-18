import SwiftUI

/// Pure, testable snippet-extraction and `AttributedString` highlighting helper for `TellSearchView`.
nonisolated enum TellSearchPreview {
    struct Snippet: Equatable, Sendable {
        let text: String
        let matchRange: Range<String.Index>?
        let hasLeadingEllipsis: Bool
        let hasTrailingEllipsis: Bool

        var matchedText: String? {
            matchRange.map { String(text[$0]) }
        }
    }

    /// Extracts a centered context snippet around the first match of `query` in `source`,
    /// snapped to word boundaries with leading/trailing ellipses when truncated.
    static func snippet(
        in source: String,
        query: String,
        maxLength: Int = 140,
        leadingContext: Int = 45
    ) -> Snippet {
        let cleaned = collapseWhitespace(source)
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return Snippet(text: "", matchRange: nil, hasLeadingEllipsis: false, hasTrailingEllipsis: false)
        }

        let effectiveMax = max(16, maxLength)
        let match = firstMatchRange(in: cleaned, query: trimmedQuery)

        guard let match else {
            if cleaned.count <= effectiveMax {
                return Snippet(text: cleaned, matchRange: nil, hasLeadingEllipsis: false, hasTrailingEllipsis: false)
            }
            let cut = snapEndToWordBoundary(in: cleaned, targetOffset: effectiveMax, minOffset: 1)
            let prefix = String(cleaned[..<cut]).trimmingCharacters(in: .whitespaces)
            return Snippet(
                text: prefix + "…",
                matchRange: nil,
                hasLeadingEllipsis: false,
                hasTrailingEllipsis: true
            )
        }

        if cleaned.count <= effectiveMax {
            return Snippet(
                text: cleaned,
                matchRange: match,
                hasLeadingEllipsis: false,
                hasTrailingEllipsis: false
            )
        }

        let totalCount = cleaned.count
        let matchStart = cleaned.distance(from: cleaned.startIndex, to: match.lowerBound)
        let matchEnd = cleaned.distance(from: cleaned.startIndex, to: match.upperBound)
        let matchLength = max(1, matchEnd - matchStart)

        let desiredLeading = min(leadingContext, max(0, (effectiveMax - matchLength) / 2))
        var startOffset = max(0, matchStart - desiredLeading)
        var endOffset = min(totalCount, startOffset + effectiveMax)
        if endOffset < matchEnd {
            endOffset = min(totalCount, matchEnd)
            startOffset = max(0, endOffset - effectiveMax)
        }
        if endOffset - startOffset < effectiveMax, endOffset == totalCount {
            startOffset = max(0, totalCount - effectiveMax)
        }

        let startIndex: String.Index
        let hasLeading: Bool
        if startOffset > 0 {
            startIndex = snapStartToWordBoundary(in: cleaned, targetOffset: startOffset, maxOffset: matchStart)
            hasLeading = startIndex > cleaned.startIndex
        } else {
            startIndex = cleaned.startIndex
            hasLeading = false
        }

        let endIndex: String.Index
        let hasTrailing: Bool
        if endOffset < totalCount {
            endIndex = snapEndToWordBoundary(in: cleaned, targetOffset: endOffset, minOffset: matchEnd)
            hasTrailing = endIndex < cleaned.endIndex
        } else {
            endIndex = cleaned.endIndex
            hasTrailing = false
        }

        let rawSlice = cleaned[startIndex..<endIndex]
        let leadingTrim = rawSlice.prefix { $0.isWhitespace }.count
        let trailingTrim = rawSlice.reversed().prefix { $0.isWhitespace }.count
        let trimmedStart = cleaned.index(startIndex, offsetBy: leadingTrim)
        let trimmedEnd = cleaned.index(endIndex, offsetBy: -trailingTrim)
        let core = trimmedStart <= trimmedEnd ? String(cleaned[trimmedStart..<trimmedEnd]) : ""

        let prefix = hasLeading ? "…" : ""
        let suffix = hasTrailing ? "…" : ""
        let result = prefix + core + suffix

        let localMatchRange: Range<String.Index>?
        if trimmedStart <= match.lowerBound && match.upperBound <= trimmedEnd {
            let offsetFromCoreStart = cleaned.distance(from: trimmedStart, to: match.lowerBound)
            let finalStart = result.index(result.startIndex, offsetBy: prefix.count + offsetFromCoreStart)
            let finalEnd = result.index(finalStart, offsetBy: matchLength)
            localMatchRange = finalStart..<finalEnd
        } else {
            localMatchRange = firstMatchRange(in: result, query: trimmedQuery)
        }

        return Snippet(
            text: result,
            matchRange: localMatchRange,
            hasLeadingEllipsis: hasLeading,
            hasTrailingEllipsis: hasTrailing
        )
    }

    /// Builds a highlighted `AttributedString` snippet with an optional context prefix (e.g. `"Im Diktat"`).
    static func attributedSnippet(
        in source: String,
        query: String,
        prefix: String? = nil,
        highlightColor: Color = HexTheme.warmMic,
        maxLength: Int = 140,
        leadingContext: Int = 45
    ) -> AttributedString {
        let extracted = snippet(
            in: source,
            query: query,
            maxLength: maxLength,
            leadingContext: leadingContext
        )
        var body = AttributedString(extracted.text)
        let ranges = highlightRanges(in: extracted.text, query: query, primary: extracted.matchRange)
        for range in ranges {
            let attrRange = attributedRange(for: range, in: extracted.text, attributed: body)
            body[attrRange].inlinePresentationIntent = .stronglyEmphasized
            body[attrRange].foregroundColor = highlightColor
            body[attrRange].backgroundColor = highlightColor.opacity(0.14)
        }

        guard let prefix, !prefix.isEmpty else {
            return body
        }
        return AttributedString("\(prefix): ") + body
    }

    /// Highlights matching query terms inside a result title without truncating it.
    static func attributedTitle(
        _ title: String,
        query: String,
        highlightColor: Color = HexTheme.warmMic
    ) -> AttributedString {
        var attributed = AttributedString(title)
        let ranges = highlightRanges(in: title, query: query, primary: firstMatchRange(in: title, query: query))
        for range in ranges {
            let attrRange = attributedRange(for: range, in: title, attributed: attributed)
            attributed[attrRange].inlinePresentationIntent = .stronglyEmphasized
            attributed[attrRange].foregroundColor = highlightColor
        }
        return attributed
    }

    private static func attributedRange(
        for range: Range<String.Index>,
        in source: String,
        attributed: AttributedString
    ) -> Range<AttributedString.Index> {
        let lowerOffset = source.distance(from: source.startIndex, to: range.lowerBound)
        let upperOffset = source.distance(from: source.startIndex, to: range.upperBound)
        let start = attributed.characters.index(attributed.startIndex, offsetBy: lowerOffset)
        let end = attributed.characters.index(attributed.startIndex, offsetBy: upperOffset)
        return start..<end
    }

    // MARK: - Helpers

    private static func collapseWhitespace(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstMatchRange(in text: String, query: String) -> Range<String.Index>? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !text.isEmpty else { return nil }

        if let direct = text.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) {
            return direct
        }
        let umlaut = umlautPattern(for: trimmed)
        if !umlaut.isEmpty, let match = text.range(of: umlaut, options: [.regularExpression, .caseInsensitive]) {
            return match
        }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        for token in tokens {
            if let hit = text.range(of: token, options: [.caseInsensitive, .diacriticInsensitive]) {
                return hit
            }
            let tokenPattern = umlautPattern(for: token)
            if !tokenPattern.isEmpty, let hit = text.range(of: tokenPattern, options: [.regularExpression, .caseInsensitive]) {
                return hit
            }
        }
        return nil
    }

    private static func highlightRanges(
        in text: String,
        query: String,
        primary: Range<String.Index>?
    ) -> [Range<String.Index>] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !text.isEmpty else { return [] }

        var ranges: [Range<String.Index>] = []
        if let primary {
            ranges.append(primary)
        }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        let candidates = tokens.count > 1 ? [trimmed] + tokens : [trimmed]
        for candidate in candidates {
            let pattern = umlautPattern(for: candidate)
            guard !pattern.isEmpty else { continue }
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(
                      of: pattern,
                      options: [.regularExpression, .caseInsensitive],
                      range: searchStart..<text.endIndex
                  ),
                  !found.isEmpty
            {
                if !ranges.contains(where: { $0.overlaps(found) }) {
                    ranges.append(found)
                }
                searchStart = found.upperBound
            }
        }
        return ranges.sorted { $0.lowerBound < $1.lowerBound }
    }

    private static func umlautPattern(for raw: String) -> String {
        let normalized = TellSearch.normalize(raw)
        var rest = normalized[...]
        var result = ""
        while let first = rest.first {
            if rest.hasPrefix("ss") {
                result += "(?:ss|ß)"
                rest = rest.dropFirst(2)
                continue
            }
            switch first {
            case "a": result += "(?:ae|ä|a)"
            case "o": result += "(?:oe|ö|o)"
            case "u": result += "(?:ue|ü|u)"
            default: result += NSRegularExpression.escapedPattern(for: String(first))
            }
            rest = rest.dropFirst()
        }
        return result
    }

    private static func snapStartToWordBoundary(
        in text: String,
        targetOffset: Int,
        maxOffset: Int
    ) -> String.Index {
        let target = text.index(text.startIndex, offsetBy: min(targetOffset, text.count))
        guard target > text.startIndex else { return text.startIndex }
        let prev = text.index(before: target)
        if text[prev].isWhitespace {
            return target
        }
        let maxIdx = text.index(text.startIndex, offsetBy: min(maxOffset, text.count))
        var cursor = target
        while cursor < maxIdx && !text[cursor].isWhitespace {
            cursor = text.index(after: cursor)
        }
        while cursor < maxIdx && text[cursor].isWhitespace {
            cursor = text.index(after: cursor)
        }
        return cursor < maxIdx ? cursor : target
    }

    private static func snapEndToWordBoundary(
        in text: String,
        targetOffset: Int,
        minOffset: Int
    ) -> String.Index {
        let target = text.index(text.startIndex, offsetBy: min(targetOffset, text.count))
        guard target < text.endIndex else { return text.endIndex }
        if text[target].isWhitespace {
            return target
        }
        let minIdx = text.index(text.startIndex, offsetBy: min(minOffset, text.count))
        var cursor = target
        while cursor > minIdx {
            let prev = text.index(before: cursor)
            if text[prev].isWhitespace {
                return prev
            }
            cursor = prev
        }
        return target
    }
}

/// What the search shows when there is nothing to list. Pure, so the states are tested without a view.
nonisolated enum TellSearchEmptyState: Equatable, Sendable {
    case results
    /// The debounce still runs for this query: show nothing rather than a false „no results“.
    case pending
    case none
    /// Nothing in the chosen area, but hits in the others.
    case elsewhere(Int)

    enum Idle: Equatable, Sendable { case nothingYet, wordsAndSnippetsOnly }

    static func idle(hasWords: Bool, hasSnippets: Bool) -> Idle {
        hasWords || hasSnippets ? .wordsAndSnippetsOnly : .nothingYet
    }

    static func afterSearch(isCurrent: Bool, scopeHits: Int, allHits: Int) -> TellSearchEmptyState {
        guard isCurrent else { return scopeHits > 0 ? .results : .pending }
        if scopeHits > 0 { return .results }
        return allHits > 0 ? .elsewhere(allHits) : .none
    }
}

struct TellSearchView: View {
    @Bindable var companion: TellCompanionStore
    @Binding var searchText: String
    let onOpenSettings: () -> Void
    @State private var results = TellSearch.Results()
    /// The query `results` belong to. While the 80 ms debounce runs they belong to an older one: no „no results“ then.
    @State private var resultsQuery: String?
    @State private var scope = TellSearch.Scope.alle
    @State private var copied: String?
    /// While the field has the keyboard, the tab bar steps aside: on iOS 26+ it otherwise
    /// shows through the keyboard's glass (Astra audit, Build 47). It returns once the
    /// keyboard goes (Cancel, scrolling, Search on the keyboard).
    @FocusState private var searchFocused: Bool
    private var trimmedQuery: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var emptyQuery: Bool { trimmedQuery.isEmpty }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if emptyQuery {
                        if !companion.history.isEmpty {
                            sectionTitle(String(localized: "Recent dictations"))
                            SettingsCard {
                                ForEach(Array(companion.history.prefix(5).enumerated()), id: \.element.id) { index, entry in
                                    if index > 0 { SettingsDivider() }
                                    NavigationLink {
                                        TellVerlaufDetailView(entry: entry, companion: companion)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(entry.text)
                                                .font(.body)
                                                .foregroundStyle(HexTheme.textBase)
                                                .lineLimit(3)
                                                .fixedSize(horizontal: false, vertical: true)
                                            Text("\(entry.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(entry.source.localizedLabel)")
                                                .font(.footnote)
                                                .foregroundStyle(HexTheme.textMuted)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 12)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        if !companion.meetings.isEmpty {
                            sectionTitle(String(localized: "Recent meetings"))
                            SettingsCard {
                                ForEach(Array(companion.meetings.prefix(3).enumerated()), id: \.element.id) { index, meeting in
                                    if index > 0 { SettingsDivider() }
                                    NavigationLink {
                                        TellMeetingDetailView(meeting: meeting, companion: companion)
                                    } label: {
                                        TellMeetingRow(meeting: meeting)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        if companion.history.isEmpty && companion.meetings.isEmpty {
                            switch TellSearchEmptyState.idle(
                                hasWords: !companion.words.isEmpty,
                                hasSnippets: !companion.snippets.snippets.isEmpty
                            ) {
                            case .nothingYet:
                                TellQuietState(
                                    title: String(localized: "Nothing to search yet"),
                                    text: String(localized: "Once you dictate or record a meeting, you can find every word here."),
                                    topPadding: 56
                                )
                            case .wordsAndSnippetsOnly:
                                TellQuietState(
                                    title: String(localized: "Search your words and snippets"),
                                    text: String(localized: "Type a name or a word. Dictations and meetings show up here too once you have some."),
                                    topPadding: 56
                                )
                            }
                        }
                    } else {
                        // No hit anywhere: no filters to choose. Otherwise only filters that find something.
                        if !results.hits.isEmpty {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 8)], spacing: 8) {
                                ForEach(visibleScopes, id: \.self) { choice in
                                    let selected = scope == choice
                                    Button {
                                        scope = choice
                                    } label: {
                                        Text(label(choice))
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(selected ? HexTheme.textContrast : HexTheme.textMuted)
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.85)
                                            .frame(maxWidth: .infinity, minHeight: 44)
                                            .padding(.horizontal, 10)
                                            .background(
                                                selected ? HexTheme.bgContrast : HexTheme.surfaceMuted,
                                                in: Capsule()
                                            )
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .contentShape(Rectangle())
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                }
                            }
                        }
                        let filtered = results.hits.filter { scope == .alle || scope == $0.scope }
                        switch TellSearchEmptyState.afterSearch(
                            isCurrent: resultsQuery == trimmedQuery,
                            scopeHits: filtered.count,
                            allHits: results.hits.count
                        ) {
                        case .results, .pending:
                            EmptyView()
                        case .none:
                            TellQuietState(
                                title: String(format: String(localized: "No results for “%@”"), trimmedQuery),
                                text: String(localized: "Check the spelling or try another word."),
                                topPadding: 56
                            )
                            .accessibilityIdentifier("search-no-results")
                        case .elsewhere(let count):
                            Button {
                                scope = .alle
                            } label: {
                                Text(String(
                                    format: String(localized: "No results in %@ · Show %lld results in other areas"),
                                    scopeTitle(scope),
                                    Int64(count)
                                ))
                                .font(.subheadline)
                                .foregroundStyle(HexTheme.textBase)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .padding(.horizontal, 16)
                                .background(HexTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("search-elsewhere")
                        }
                        ForEach(filtered) { hit in
                            SettingsCard {
                                HStack(spacing: 8) {
                                    switch hit.item {
                                    case .meeting(let m):
                                        NavigationLink {
                                            TellMeetingDetailView(
                                                meeting: m,
                                                companion: companion,
                                                focusTurnID: TellSearchNavigation.focusTurnID(for: hit)
                                            )
                                        } label: { row(hit) }
                                    case .history(let entry):
                                        NavigationLink { TellVerlaufDetailView(entry: entry, companion: companion) } label: { row(hit) }
                                        Button { copy(entry.text, id: hit.id) } label: {
                                            Image(systemName: copied == hit.id ? "checkmark" : "doc.on.doc")
                                                .contentTransition(.symbolEffect(.replace))
                                                .foregroundStyle(copied == hit.id ? HexTheme.success : HexTheme.textMuted)
                                                .frame(width: 44, height: 44)
                                                .contentShape(Rectangle())
                                        }
                                        .contentShape(Rectangle())
                                        .accessibilityLabel("Copy dictation")
                                    case .word(let word):
                                        Button { copy(word.written, id: hit.id) } label: { row(hit) }
                                    case .snippet(let snippet):
                                        Button { copy(snippet.text, id: hit.id) } label: { row(hit) }
                                    }
                                }
                                .buttonStyle(.plain)
                                .padding(14)
                            }
                        }
                    }
                }
                .frame(maxWidth: 540)
                .padding(.horizontal, HexTheme.pageMargin)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .containerRelativeFrame(.horizontal)
            }
            .scrollDismissesKeyboard(.interactively)
            .animation(.smooth(duration: 0.2), value: copied)
            .tellCopiedFeedback(copied) { $0 != nil }
            .background(HexTheme.bgDeep.ignoresSafeArea())
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.large)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "History, meetings, words"
            )
            .searchFocused($searchFocused)
            .toolbar(searchFocused ? .hidden : .visible, for: .tabBar)
            .animation(.smooth(duration: 0.2), value: searchFocused)
            .task {
                #if DEBUG
                // Simulator proof: Search with the keyboard up (`--snap-search-focused`).
                if ProcessInfo.processInfo.arguments.contains("--snap-search-focused") {
                    try? await Task.sleep(for: .milliseconds(600))
                    searchFocused = true
                }
                #endif
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .task(id: "\(companion.searchRevision):\(searchText)") {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                let query = trimmedQuery
                let found = await Self.search(searchText, companion.history, companion.meetings, companion.words, companion.snippets.snippets)
                if !Task.isCancelled {
                    results = found
                    resultsQuery = query
                }
            }
            .task(id: copied) {
                guard copied != nil else { return }
                do { try await Task.sleep(for: .seconds(2)); copied = nil } catch {}
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(HexTheme.textMuted)
            .padding(.leading, 4)
            .padding(.top, 4)
    }

    @concurrent private static func search(_ query: String, _ history: [TellHistoryEntry], _ meetings: [TellMeeting],
                                           _ words: [TellWordEntry], _ snippets: [TellSnippet]) async -> TellSearch.Results {
        TellSearch.run(query, history: history, meetings: meetings, words: words, snippets: snippets)
    }

    private func scopeTitle(_ scope: TellSearch.Scope) -> String {
        switch scope {
        case .alle: String(localized: "All")
        case .history: String(localized: "History")
        case .meetings: String(localized: "Meetings")
        case .words: String(localized: "Words")
        }
    }

    private var visibleScopes: [TellSearch.Scope] {
        TellSearch.Scope.allCases.filter { choice in
            choice == .alle || choice == scope || results.hits.contains { $0.scope == choice }
        }
    }

    private func label(_ scope: TellSearch.Scope) -> String {
        let count = results.hits.count { scope == .alle || scope == $0.scope }
        return "\(scopeTitle(scope)) (\(count))"
    }

    private func copy(_ text: String, id: String) {
        companion.copyHistoryText(text)
        copied = id
    }

    private static func previewSource(for hit: TellSearch.Hit) -> String {
        switch hit.item {
        case .history(let entry):
            return entry.text
        case .snippet(let snippet):
            return snippet.text
        default:
            return hit.before + hit.match + hit.after
        }
    }

    private func row(_ hit: TellSearch.Hit) -> some View {
        let source = Self.previewSource(for: hit)
        return VStack(alignment: .leading, spacing: 4) {
            Text(TellSearchPreview.attributedTitle(hit.title, query: searchText))
                .font(.body.weight(.semibold))
                .foregroundStyle(HexTheme.textBase)
                .lineLimit(2)
            Text(TellSearchPreview.attributedSnippet(in: source, query: searchText, prefix: hit.context))
                .font(.subheadline)
                .foregroundStyle(HexTheme.textMuted)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            if copied == hit.id {
                Text("Copied")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(HexTheme.success)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
}
