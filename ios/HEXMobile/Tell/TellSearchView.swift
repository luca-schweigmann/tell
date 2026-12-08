import SwiftUI

struct TellSearchView: View {
    @Bindable var companion: TellCompanionStore
    @Binding var searchText: String
    let onOpenSettings: () -> Void
    @State private var results = TellSearch.Results()
    @State private var scope = TellSearch.Scope.alle
    @State private var copied: String?
    private var emptyQuery: Bool { searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if emptyQuery {
                        if !companion.history.isEmpty {
                            sectionTitle("Letzte Diktate")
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
                                                .lineLimit(2)
                                            Text("\(entry.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(entry.source.label)")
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
                            sectionTitle("Letzte Meetings")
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
                            ContentUnavailableView(
                                "Suchen",
                                systemImage: "magnifyingglass",
                                description: Text("Suche nach einem Wort, einem Kürzel oder einem Satz aus einem Diktat oder Meeting.")
                            )
                            .padding(.top, 48)
                        }
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 8)], spacing: 8) {
                            ForEach(TellSearch.Scope.allCases, id: \.self) { choice in
                                let selected = scope == choice
                                Button {
                                    scope = choice
                                } label: {
                                    Text(label(choice))
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(selected ? HexTheme.textContrast : HexTheme.textMuted)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.85)
                                        .frame(maxWidth: .infinity, minHeight: 34)
                                        .padding(.horizontal, 10)
                                        .background(
                                            selected ? HexTheme.bgContrast : HexTheme.surfaceMuted,
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                        let filtered = results.hits.filter { scope == .alle || scope == $0.scope }
                        if filtered.isEmpty {
                            ContentUnavailableView.search(text: searchText)
                                .padding(.top, 36)
                        }
                        ForEach(filtered) { hit in
                            SettingsCard {
                                HStack(spacing: 8) {
                                    switch hit.item {
                                    case .meeting(let m):
                                        NavigationLink { TellMeetingDetailView(meeting: m, companion: companion) } label: { row(hit) }
                                    case .history(let entry):
                                        NavigationLink { TellVerlaufDetailView(entry: entry, companion: companion) } label: { row(hit) }
                                        Button { copy(entry.text, id: hit.id) } label: {
                                            Image(systemName: copied == hit.id ? "checkmark" : "doc.on.doc")
                                                .foregroundStyle(copied == hit.id ? HexTheme.success : HexTheme.textMuted)
                                                .frame(width: 44, height: 44)
                                        }
                                        .accessibilityLabel("Diktat kopieren")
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
            .background(HexTheme.bgDeep.ignoresSafeArea())
            .navigationTitle("Suche")
            .navigationBarTitleDisplayMode(.large)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Verlauf, Meetings, Wörter"
            )
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .accessibilityLabel("Einstellungen")
                }
            }
            .task(id: "\(companion.searchRevision):\(searchText)") {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                let found = await Self.search(searchText, companion.history, companion.meetings, companion.words, companion.snippets.snippets)
                if !Task.isCancelled { results = found }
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

    private func label(_ scope: TellSearch.Scope) -> String {
        let count = results.hits.count { scope == .alle || scope == $0.scope }
        return "\(scope.rawValue) (\(count))"
    }

    private func copy(_ text: String, id: String) {
        companion.copyHistoryText(text)
        copied = id
    }

    private func row(_ hit: TellSearch.Hit) -> some View {
        var match = AttributedString(hit.match)
        match.inlinePresentationIntent = .stronglyEmphasized
        match.foregroundColor = HexTheme.textBase
        return VStack(alignment: .leading, spacing: 4) {
            Text(hit.title)
                .font(.body.weight(.semibold))
                .foregroundStyle(HexTheme.textBase)
            Text(AttributedString(hit.context + ": " + hit.before) + match + AttributedString(hit.after))
                .font(.subheadline)
                .foregroundStyle(HexTheme.textMuted)
                .lineLimit(3)
            if copied == hit.id {
                Text("Kopiert")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(HexTheme.success)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
