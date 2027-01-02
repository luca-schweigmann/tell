import AppKit
import SwiftUI
import TellClips
import TellCore
import TellMeetings

// MARK: - ⌘K: reine Trefferliste über Verlauf, Meetings, Videos und Wörter (T9, D-006)
//
// Unter dem Suchfeld stehen die letzten Diktate und Sprungziele oder gruppierte, wörtliche Treffer.
// Return öffnet den gewählten Eintrag an seiner Stelle.

/// Ein Treffer: wörtlicher Ausschnitt (Suchwort fett), Ort und Zeit, Sprungziel.
struct CommandHit: Identifiable, Equatable {
    enum Group: String, CaseIterable {
        case history, meetings, videos, words
        var title: String {
            switch self {
            case .history: return "Verlauf"
            case .meetings: return "Meetings"
            case .videos: return "Videos"
            case .words: return "Wörter"
            }
        }
    }
    enum Target: Equatable {
        case dictation(Int)
        case meeting(MeetingSearch.Hit)
        case video(UUID)
        case word(String)
        case snippet(String)
    }

    var id: String
    var group: Group
    /// wörtlicher Ausschnitt aus der Quelle (Kürzungen mit „…“)
    var text: String
    /// Zeichenbereich des ersten Suchworts in `text` (fett)
    var match: Range<Int>?
    /// App, Meeting oder Bereich
    var place: String?
    var date: Date?
    /// Ziel-App des Diktats (Icon)
    var bundleID: String?
    /// Symbol, wenn es kein App-Icon gibt
    var symbol: String
    var target: Target
}

/// Durchsuchbarer Stand, einmal beim Öffnen gebaut; `search` ist rein und schnell (Selftest: 1.000 Diktate < 150 ms).
struct CommandSearchIndex {
    struct Doc {
        var id: String
        var group: CommandHit.Group
        var text: String
        var folded: String
        var place: String?
        var date: Date?
        var bundleID: String?
        var symbol: String
        var target: CommandHit.Target
        /// Nur bei Videos: Transkript für Suche und Ausschnitt
        var transcript: String? = nil
    }

    private(set) var docs: [Doc] = []
    var meetings: [Meeting] = []

    static let empty = CommandSearchIndex()

    init() {}

    /// `appName`: Anzeigename je Bundle-ID (in der App `AppNames`, im Test fest)
    init(history: [HistoryItem], meetings: [Meeting], words: [WordEntry], snippets: [Snippet],
         clips: [ClipPackage] = [], appName: (String?) -> String? = { _ in nil }) {
        self.meetings = meetings
        docs.reserveCapacity(history.count + words.count + snippets.count + clips.count)
        for h in history {
            if Task.isCancelled { return }
            let text = h.displayText
            guard !text.isEmpty else { continue }
            docs.append(Doc(id: "h\(h.id)", group: .history, text: text, folded: MeetingSearch.fold(text),
                            place: appName(h.app), date: h.ts.map { Date(timeIntervalSince1970: $0) }, bundleID: h.app,
                            symbol: "text.alignleft", target: .dictation(h.id)))
        }
        for w in words {
            let heard = w.heard.map(\.heard).joined(separator: " ")
            docs.append(Doc(id: "w\(w.id)", group: .words, text: w.term, folded: MeetingSearch.fold(w.term + " " + heard),
                            place: w.heardLine ?? "Wörterbuch", date: nil, bundleID: nil,
                            symbol: "character.book.closed", target: .word(w.id)))
        }
        for s in snippets {
            let line = WordsPane.preview(s.text)
            docs.append(Doc(id: "s\(s.id)", group: .words, text: s.trigger, folded: MeetingSearch.fold(s.trigger + " " + line),
                            place: line, date: nil, bundleID: nil, symbol: "text.quote", target: .snippet(s.id)))
        }
        for c in clips {
            if Task.isCancelled { return }
            let title = c.manifest.displayTitle
            let transcript = c.transcript().map(\.text).joined(separator: " ")
            let folded = MeetingSearch.fold(title + " " + transcript)
            docs.append(Doc(id: "v\(c.id.uuidString)", group: .videos, text: title, folded: folded,
                            place: "Video", date: c.manifest.createdAt, bundleID: nil, symbol: "video",
                            target: .video(c.id), transcript: transcript.isEmpty ? nil : transcript))
        }
    }

    static func terms(_ query: String) -> [String] {
        MeetingSearch.fold(query).split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init).filter { !$0.isEmpty }
    }

    /// Treffer in fester Gruppen-Reihenfolge (Verlauf, Meetings, Videos, Wörter), je Gruppe höchstens `perGroup`.
    /// Mehrere Wörter müssen alle vorkommen. Verlauf in Quell-Reihenfolge (neueste zuerst).
    func search(_ query: String, perGroup: Int = 5) -> [CommandHit] {
        let q = Self.terms(query)
        guard !q.isEmpty else { return [] }
        var buckets: [CommandHit.Group: [CommandHit]] = [:]
        for d in docs {
            if Task.isCancelled { return [] }
            guard (buckets[d.group]?.count ?? 0) < perGroup else { continue }
            guard q.allSatisfy({ d.folded.contains($0) }) else { continue }
            var place = d.place
            var text = d.text
            var match = Self.range(of: q[0], in: d.text)
            switch d.group {
            case .history:
                (text, match) = Self.excerpt(d.text, term: q[0])
            case .videos:
                if match == nil, let transcript = d.transcript, !transcript.isEmpty {
                    (text, match) = Self.excerpt(transcript, term: q[0])
                    place = d.text
                }
            default:
                break
            }
            // Snippet passt nur im Text: den Textausschnitt fett zeigen, der Auslöser wandert nach rechts
            if match == nil, case .snippet = d.target, let line = d.place, Self.range(of: q[0], in: line) != nil {
                (text, match) = Self.excerpt(line, term: q[0], lead: 16, length: 70)
                place = d.text
            }
            let hit = CommandHit(id: d.id, group: d.group, text: text, match: match, place: place, date: d.date,
                                 bundleID: d.bundleID, symbol: d.symbol, target: d.target)
            buckets[d.group, default: []].append(hit)
            if CommandHit.Group.allCases.allSatisfy({ $0 == .meetings || (buckets[$0]?.count ?? 0) >= perGroup }) { break }
        }
        if Task.isCancelled { return [] }
        // Meetings: höchstens 2 Treffer je Meeting, damit ein langes Transkript die Gruppe nicht füllt
        var perMeeting: [String: Int] = [:]
        var meetingHits: [CommandHit] = []
        for h in MeetingSearch.search(query, in: meetings, includeProtected: true, limit: 40).hits where meetingHits.count < perGroup {
            guard perMeeting[h.meetingId, default: 0] < 2 else { continue }
            perMeeting[h.meetingId, default: 0] += 1
            let (text, match) = Self.excerpt(h.snippet.replacingOccurrences(of: "… ", with: "").replacingOccurrences(of: " …", with: ""),
                                             term: q[0])
            meetingHits.append(CommandHit(id: "m\(h.id)", group: .meetings, text: text, match: match ?? h.match,
                                          place: h.field == .title ? "Meeting" : h.meetingTitle,
                                          date: h.startedAt.addingTimeInterval(h.t ?? 0), bundleID: nil,
                                          symbol: h.field == .note ? "note.text" : "person.2", target: .meeting(h)))
        }
        return (buckets[.history] ?? []) + meetingHits + (buckets[.videos] ?? []) + (buckets[.words] ?? [])
    }

    /// Bereich des Suchworts im Originaltext als Zeichen-Offsets (Groß/Klein und Akzente egal)
    static func range(of term: String, in text: String) -> Range<Int>? {
        guard let r = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                 locale: Locale(identifier: "de_DE")) else { return nil }
        let lo = text.distance(from: text.startIndex, to: r.lowerBound)
        return lo..<(lo + text.distance(from: r.lowerBound, to: r.upperBound))
    }

    /// Einzeiliger Ausschnitt mit dem Suchwort früh im Blick (Wortgrenzen bleiben ganz, Kürzungen mit „…“)
    static func excerpt(_ text: String, term: String, lead: Int = 24, length: Int = 110) -> (String, Range<Int>?) {
        let line = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let chars = Array(line)
        guard let m = range(of: term, in: line) else {
            return (chars.count > length ? String(chars.prefix(length)) + " …" : line, nil)
        }
        var lo = max(0, m.lowerBound - lead)
        while lo > 0, !chars[lo - 1].isWhitespace { lo -= 1 }
        var hi = min(chars.count, max(m.upperBound, lo + length))
        while hi < chars.count, !chars[hi].isWhitespace { hi += 1 }
        let prefix = lo > 0 ? "… " : "", suffix = hi < chars.count ? " …" : ""
        let body = String(chars[lo..<hi])
        let start = prefix.count + m.lowerBound - lo
        return (prefix + body + suffix, start..<(start + m.count))
    }
}

/// Zustand der ⌘K-Suche (eine je Hauptfenster, gehört dem `AppState`)
@MainActor
final class CommandSearchModel: ObservableObject {
    static let placeholder = "Verlauf, Meetings, Videos und Wörter durchsuchen"
    static let idleCopy = "Was hast du gesagt? Finde Wörter, Nachrichten und Gesprächsstellen wieder."
    static let noResultsTitle = "Keine Treffer"
    static let noResultsHint = "Prüfe die Schreibweise oder versuche ein anderes Wort. Durchsucht werden Verlauf, Meetings, Videos und Wörter."

    struct Jump: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let shortcut: String
        let route: MainRoute
    }

    private static let destinations = MainSection.primary.map {
        Jump(id: "jump-\($0.id)", title: $0.title, symbol: $0.symbol, shortcut: "⌘\($0.shortcut)", route: .section($0))
    } + [Jump(id: "jump-settings", title: "Einstellungen", symbol: "gearshape", shortcut: "⌘,", route: .settings)]

    var showsSuggestions: Bool { query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var jumps: [Jump] { isPresented && showsSuggestions ? Self.destinations : [] }
    private var rowIDs: [String] { hits.map(\.id) + jumps.map(\.id) }

    weak var state: AppState?
    @Published private(set) var isPresented = false
    @Published private(set) var loadingHistory = false
    @Published private(set) var searching = false
    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            selection = nil
            openFirstResult = false
            refresh()
        }
    }
    @Published private(set) var hits: [CommandHit] = []
    @Published var selection: String?
    private var index = CommandSearchIndex.empty
    private var loadTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var openFirstResult = false

    func present() {
        guard !isPresented, let state else { return }
        isPresented = true
        if let items = state.previewHistory {
            rebuildPreview(items, state: state)
            return
        }
        loadingHistory = true
        loadTask = Task { [weak self] in
            let index = await Self.loadIndex(meetings: state.meetings.archive, clips: state.previewClips)
            guard !Task.isCancelled, let self else { return }
            self.index = index
            loadingHistory = false
            refresh()
        }
    }

    nonisolated private static func loadIndex(meetings: [Meeting], clips: [ClipPackage]?) async -> CommandSearchIndex {
        let history = DictationHistory.shared.search(limit: 1_000).map(HistoryItem.init)
        guard !Task.isCancelled else { return .empty }
        return CommandSearchIndex(history: history, meetings: meetings,
                                  words: WordList.entries(LocalGlossaryStore.shared.load()), snippets: SnippetStore.shared.active,
                                  clips: clips ?? ClipStore.standard.list())
    }

    func dismiss() {
        loadTask?.cancel()
        loadTask = nil
        searchTask?.cancel()
        searchTask = nil
        openFirstResult = false
        isPresented = false
        loadingHistory = false
        searching = false
        query = ""
        hits = []
        index = .empty
        selection = nil
    }

    /// Offscreen-Renderer lesen den fertigen Zustand synchron.
    private func rebuildPreview(_ items: [HistoryItem], state: AppState) {
        let clips = state.previewClips ?? []
        index = CommandSearchIndex(history: items, meetings: state.meetings.archive,
                                   words: state.wordEntries, snippets: state.snippets,
                                   clips: clips, appName: { AppNames.name(for: $0) })
        refresh()
    }

    private func refresh() {
        guard isPresented else { return }
        searchTask?.cancel()
        searching = false
        if showsSuggestions {
            let suggestions = index.docs.prefix(5).filter { $0.group == .history }.map { doc in
                let prefix = doc.text.prefix(110)
                let line = prefix.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                return CommandHit(id: doc.id, group: .history, text: line + (prefix.endIndex == doc.text.endIndex ? "" : "…"),
                                  match: nil, place: doc.place, date: doc.date, bundleID: doc.bundleID,
                                  symbol: doc.symbol, target: doc.target)
            }
            publish(suggestions)
        } else if state?.previewHistory != nil {
            publish(index.search(query))
        } else {
            hits = []
            guard !loadingHistory else { return }
            searching = true
            searchTask = Task { [weak self, index, query] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                let results = await Self.matches(query, in: index)
                guard !Task.isCancelled, let self else { return }
                searching = false
                publish(results)
            }
        }
    }

    nonisolated private static func matches(_ query: String, in index: CommandSearchIndex) async -> [CommandHit] {
        index.search(query)
    }

    private func publish(_ results: [CommandHit]) {
        // Nur die sichtbaren App-Namen brauchen AppKit.
        hits = results.map { hit in
            var hit = hit
            if hit.group == .history, hit.place == nil { hit.place = AppNames.name(for: hit.bundleID) }
            return hit
        }
        let ids = rowIDs
        if let selection, ids.contains(selection) { return }
        selection = loadingHistory && showsSuggestions ? nil : ids.first
        if openFirstResult {
            openFirstResult = false
            activateSelection()
        }
    }

    func move(_ delta: Int) {
        let ids = rowIDs
        guard !ids.isEmpty else { return }
        let i = ids.firstIndex { $0 == selection } ?? -1
        selection = ids[max(0, min(ids.count - 1, i + delta))]
    }

    func activateSelection() {
        if !showsSuggestions, loadingHistory || searching {
            openFirstResult = true
            return
        }
        if let jump = jumps.first(where: { $0.id == selection }) {
            activate(jump)
        } else if let hit = hits.first(where: { $0.id == selection }) ?? hits.first {
            activate(hit)
        }
    }

    func activate(_ jump: Jump) {
        dismiss()
        state?.open(jump.route)
    }

    /// Return: an die Stelle springen (Verlauf hervorheben, Meeting öffnen, Wort zeigen)
    func activate(_ hit: CommandHit) {
        guard let state else { return }
        switch hit.target {
        case .dictation(let id):
            state.section = .history
            state.historyHighlight = id
        case .meeting(let h):
            state.section = .meetings
            state.meetings.open(h)
        case .video(let id):
            state.section = .videos
            state.videoHighlight = id
        case .word(let key):
            state.wordsSegment = .dictionary
            state.section = .words
            state.wordsHighlight = key
        case .snippet(let id):
            state.wordsSegment = .snippets
            state.section = .words
            state.wordsHighlight = id
        }
        dismiss()
    }
}

/// Der Tastaturweg ist sofort bereit, auch bei raschem Öffnen und Schließen.
struct CommandSearchHost: View {
    @ObservedObject var model: CommandSearchModel

    var body: some View {
        ZStack(alignment: .top) {
            if model.isPresented {
                DS.scrim
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { model.dismiss() }
                    .accessibilityHidden(true)
                GeometryReader { area in
                    let top = min(64, max(14, area.size.height * 0.12 - 34))
                    CommandSearchPanel(model: model)
                        .frame(maxWidth: .infinity, maxHeight: area.size.height - top - DS.cardGap, alignment: .top)
                        .padding(.top, top)
                }.zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(model.isPresented)
        .animation(nil, value: model.isPresented)
    }
}

struct CommandSearchPanel: View {
    @ObservedObject var model: CommandSearchModel
    @FocusState private var focused: Bool
    @State private var resultsHeight: CGFloat = 392
    static let width: CGFloat = 560

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: DS.searchInset) {
                Image(systemName: "magnifyingglass").font(DS.Typo.searchGlyph).foregroundStyle(DS.detail)
                TextField("Suchen", text: $model.query, prompt: Text(CommandSearchModel.placeholder).foregroundStyle(DS.detail))
                    .textFieldStyle(.plain)
                    .font(DS.Typo.searchField)
                    .labelsHidden()
                    .focused($focused)
                    .accessibilityLabel(CommandSearchModel.placeholder)
                    .onSubmit { model.activateSelection() }
                    .onKeyPress(.upArrow) { model.move(-1); return .handled }
                    .onKeyPress(.downArrow) { model.move(1); return .handled }
                    .onKeyPress(.escape) { model.dismiss(); return .handled }
                    .onExitCommand { model.dismiss() }
            }
            .padding(.horizontal, DS.cardGap)
            .frame(height: 50)
            Rectangle().fill(DS.hairline).frame(height: 1)
            results
            Rectangle().fill(DS.hairline).frame(height: 1)
            HStack(spacing: DS.cardGap) {
                if model.selection != nil { Text("↵ Öffnen") }
                Spacer()
                if model.showsSuggestions || !model.hits.isEmpty { Text("↑↓ Auswählen") }
                Text("Esc Schließen")
            }
            .font(DS.Typo.rowSubtitle)
            .foregroundStyle(DS.detail)
            .padding(.horizontal, DS.cardGap)
            .frame(height: 32)
            .accessibilityElement(children: .combine)
        }
        .frame(width: Self.width)
        .clipShape(shape)
        .background { shape.fill(DS.popover).shadow(color: .black.opacity(0.28), radius: 28, y: 12) }
        .overlay { shape.strokeBorder(DS.popoverRim, lineWidth: 1) }
        .onAppear { focused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suche")
    }

    @ViewBuilder private var results: some View {
        if !model.showsSuggestions && (model.loadingHistory || model.searching) {
            Text("Suche läuft …")
                .font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                .padding(.vertical, DS.cardGap)
                .frame(maxWidth: .infinity)
        } else if model.hits.isEmpty && !model.showsSuggestions {
            VStack(spacing: DS.Clip.tight) {
                Text(CommandSearchModel.noResultsTitle).font(DS.Typo.rowTitle)
                Text(CommandSearchModel.noResultsHint)
                    .font(DS.Typo.rowSubtitle)
                    .foregroundStyle(DS.detail)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, DS.cardGap)
            .padding(.vertical, DS.cardGap)
            .frame(maxWidth: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if model.showsSuggestions {
                            if model.loadingHistory || !model.hits.isEmpty {
                                heading("Zuletzt")
                                if model.loadingHistory && model.hits.isEmpty {
                                    Text("Verlauf lädt …")
                                        .font(DS.Typo.pageSubtitle).foregroundStyle(DS.detail)
                                        .padding(.horizontal, DS.searchInset)
                                        .frame(height: 34)
                                }
                                hitRows(model.hits)
                            } else {
                                VStack(spacing: DS.textLineGap) {
                                    Image(systemName: "magnifyingglass")
                                        .font(DS.Typo.smallGlyph)
                                        .foregroundStyle(DS.detail)
                                    Text(CommandSearchModel.idleCopy)
                                        .font(DS.Typo.pageSubtitle)
                                        .foregroundStyle(DS.detail)
                                        .multilineTextAlignment(.center)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.horizontal, DS.searchInset)
                                .padding(.vertical, DS.cardGap)
                                .frame(maxWidth: .infinity)
                            }
                            heading("Springen zu")
                            ForEach(model.jumps) { jump in
                                row(id: jump.id, action: { model.activate(jump) }) {
                                    glyph(jump.symbol)
                                    Text(jump.title)
                                    Spacer()
                                    Text(jump.shortcut).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                                }
                            }
                        } else {
                            ForEach(CommandHit.Group.allCases, id: \.self) { group in
                                let rows = model.hits.filter { $0.group == group }
                                if !rows.isEmpty {
                                    heading(group.title)
                                    hitRows(rows)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, DS.inlineGap)
                    .padding(.bottom, DS.inlineGap)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { resultsHeight = $0 }
                }
                .frame(maxHeight: min(392, resultsHeight))
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: model.selection) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(DS.Typo.rowSubtitle.weight(.semibold))
            .foregroundStyle(DS.detail)
            .padding(.horizontal, DS.searchInset)
            .padding(.top, DS.searchHeadingGap)
            .padding(.bottom, DS.textLineGap)
            .accessibilityAddTraits(.isHeader)
    }

    private func glyph(_ symbol: String) -> some View {
        Image(systemName: symbol).font(DS.Typo.smallGlyph).foregroundStyle(DS.detail)
            .frame(width: 16, height: 16).accessibilityHidden(true)
    }

    private func row<Label: View>(id: String, action: @escaping () -> Void,
                                  @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            HStack(spacing: DS.searchInset, content: label)
                .font(DS.Typo.rowTitle)
                .lineLimit(1)
                .padding(.horizontal, DS.searchInset)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: DS.searchRowRadius, style: .continuous)
                    .fill(model.selection == id ? DS.sidebarSelection : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .id(id)
        .onHover { if $0 { model.selection = id } }
        .accessibilityAddTraits(model.selection == id ? .isSelected : [])
    }

    private func hitRows(_ hits: [CommandHit]) -> some View {
        ForEach(hits) { hit in
            row(id: hit.id, action: { model.activate(hit) }) {
                if hit.bundleID != nil { AppIconView(bundleID: hit.bundleID) }
                else { glyph(hit.symbol) }
                Text(Self.styled(hit.text, match: hit.match))
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let place = hit.place {
                    Text(place).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                        .frame(maxWidth: 150, alignment: .trailing)
                        .fixedSize(horizontal: place.count <= 18, vertical: false)
                }
                if let date = hit.date {
                    Text(HistoryRow.when(date)).font(DS.Typo.rowSubtitle).monospacedDigit()
                        .foregroundStyle(DS.detail).fixedSize()
                }
            }
        }
    }

    /// Ausschnitt mit fettem Suchwort
    static func styled(_ text: String, match: Range<Int>?) -> AttributedString {
        var a = AttributedString(text)
        guard let m = match, m.lowerBound >= 0, m.upperBound <= text.count, !m.isEmpty else { return a }
        let lo = a.characters.index(a.startIndex, offsetBy: m.lowerBound)
        let hi = a.characters.index(lo, offsetBy: m.count)
        a[lo..<hi].font = DS.Typo.rowTitle.weight(.bold)
        return a
    }
}
