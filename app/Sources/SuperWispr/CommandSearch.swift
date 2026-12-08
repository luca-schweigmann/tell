import AppKit
import SwiftUI
import TellCore
import TellMeetings

// MARK: - ⌘K: reine Trefferliste über Verlauf, Meetings und Wörter (T9, D-006)
//
// Ein Feld, darunter gruppierte Treffer. Kein Chat, keine generierten Antworten: jeder Treffer ist ein wörtlicher
// Ausschnitt aus Diktat, Meeting oder Wörterbuch und springt mit Return an seine Stelle.

/// Ein Treffer: wörtlicher Ausschnitt (Suchwort fett), Ort und Zeit, Sprungziel.
struct CommandHit: Identifiable, Equatable {
    enum Group: String, CaseIterable {
        case history, meetings, words
        var title: String {
            switch self {
            case .history: return "Verlauf"
            case .meetings: return "Meetings"
            case .words: return "Wörter"
            }
        }
    }
    enum Target: Equatable {
        case dictation(Int)
        case meeting(MeetingSearch.Hit)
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
    }

    private(set) var docs: [Doc] = []
    var meetings: [Meeting] = []

    static let empty = CommandSearchIndex()

    init() {}

    /// `appName`: Anzeigename je Bundle-ID (in der App `AppNames`, im Test fest)
    init(history: [HistoryItem], meetings: [Meeting], words: [WordEntry], snippets: [Snippet],
         appName: (String?) -> String? = { _ in nil }) {
        self.meetings = meetings
        docs.reserveCapacity(history.count + words.count + snippets.count)
        for h in history {
            let text = h.corrected ?? h.text ?? ""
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
    }

    static func terms(_ query: String) -> [String] {
        MeetingSearch.fold(query).split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init).filter { !$0.isEmpty }
    }

    /// Treffer in fester Gruppen-Reihenfolge (Verlauf, Meetings, Wörter), je Gruppe höchstens `perGroup`.
    /// Mehrere Wörter müssen alle vorkommen. Verlauf in Quell-Reihenfolge (neueste zuerst).
    func search(_ query: String, perGroup: Int = 5) -> [CommandHit] {
        let q = Self.terms(query)
        guard !q.isEmpty else { return [] }
        var history: [CommandHit] = [], words: [CommandHit] = []
        for d in docs {
            if d.group == .history ? history.count >= perGroup : words.count >= perGroup { continue }
            guard q.allSatisfy({ d.folded.contains($0) }) else { continue }
            var place = d.place
            var (text, match) = d.group == .history ? Self.excerpt(d.text, term: q[0]) : (d.text, Self.range(of: q[0], in: d.text))
            // Snippet passt nur im Text: den Textausschnitt fett zeigen, der Auslöser wandert nach rechts
            if match == nil, case .snippet = d.target, let line = d.place, Self.range(of: q[0], in: line) != nil {
                (text, match) = Self.excerpt(line, term: q[0], lead: 16, length: 70)
                place = d.text
            }
            let hit = CommandHit(id: d.id, group: d.group, text: text, match: match, place: place, date: d.date,
                                 bundleID: d.bundleID, symbol: d.symbol, target: d.target)
            if d.group == .history { history.append(hit) } else { words.append(hit) }
            if history.count >= perGroup && words.count >= perGroup { break }
        }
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
        return history + meetingHits + words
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
    static let placeholder = "Verlauf, Meetings und Wörter durchsuchen"

    weak var state: AppState?
    @Published private(set) var isPresented = false
    @Published var query = "" { didSet { if query != oldValue { refresh() } } }
    @Published private(set) var hits: [CommandHit] = []
    @Published var selection: String?
    private var index = CommandSearchIndex.empty
    private var loadTask: Task<Void, Never>?

    /// Öffnen (⌘K, Sidebar-Feld): Stand einmal einsammeln, dann sucht jeder Tastendruck lokal
    func present() {
        isPresented = true
        rebuild()
        guard let state, state.previewHistory == nil else { return }
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await state.reloadLocalGlossary()
            state.reloadSnippets()
            let history = await Task.detached(priority: .userInitiated) {
                DictationHistory.shared.search(limit: 1_000).map(HistoryItem.init)
            }.value
            guard !Task.isCancelled else { return }
            self?.rebuild(history: history)
        }
    }

    func dismiss() {
        loadTask?.cancel()
        isPresented = false
        query = ""
        hits = []
        selection = nil
    }

    private func rebuild(history: [HistoryItem]? = nil) {
        guard let state else { return }
        let items = history ?? state.previewHistory ?? []
        index = CommandSearchIndex(history: items, meetings: state.meetings.archive,
                                   words: WordList.entries(state.localGlossary), snippets: state.snippets,
                                   appName: { AppNames.name(for: $0) })
        refresh()
    }

    private func refresh() {
        hits = index.search(query)
        if selection == nil || !hits.contains(where: { $0.id == selection }) { selection = hits.first?.id }
    }

    func move(_ delta: Int) {
        guard !hits.isEmpty else { return }
        let i = hits.firstIndex { $0.id == selection } ?? 0
        selection = hits[max(0, min(hits.count - 1, i + delta))].id
    }

    func activateSelection() {
        guard let hit = hits.first(where: { $0.id == selection }) ?? hits.first else { return }
        activate(hit)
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

/// Liegt über dem ganzen Hauptfenster; ohne offene Suche unsichtbar. Erscheint ohne Animation (Tastatur-Aktion).
struct CommandSearchHost: View {
    @ObservedObject var state: AppState
    @ObservedObject var model: CommandSearchModel

    var body: some View {
        if model.isPresented {
            ZStack(alignment: .top) {
                DS.scrim
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { model.dismiss() }
                    .accessibilityHidden(true)
                CommandSearchPanel(model: model)
                    .padding(.top, 64)
            }
        }
    }
}

struct CommandSearchPanel: View {
    @ObservedObject var model: CommandSearchModel
    @FocusState private var focused: Bool
    static let width: CGFloat = 560

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                TextField("Suchen", text: $model.query, prompt: Text(CommandSearchModel.placeholder))
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .labelsHidden()
                    .focused($focused)
                    .onSubmit { model.activateSelection() }
                    .onKeyPress(.upArrow) { model.move(-1); return .handled }
                    .onKeyPress(.downArrow) { model.move(1); return .handled }
                    .onKeyPress(.escape) { model.dismiss(); return .handled }
                    .onExitCommand { model.dismiss() }
                Text("esc").font(.system(size: 11, weight: .medium)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .frame(height: 50)
            if !model.query.trimmingCharacters(in: .whitespaces).isEmpty {
                Rectangle().fill(DS.hairline).frame(height: 1)
                results
            }
        }
        .frame(width: Self.width)
        .background { shape.fill(DS.popover).shadow(color: .black.opacity(0.28), radius: 28, y: 12) }
        .overlay { shape.strokeBorder(DS.popoverRim, lineWidth: 1) }
        .clipShape(shape)
        .onAppear { focused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suche")
    }

    @ViewBuilder private var results: some View {
        if model.hits.isEmpty {
            Text("Keine Treffer")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 56)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(CommandHit.Group.allCases, id: \.self) { group in
                            let rows = model.hits.filter { $0.group == group }
                            if !rows.isEmpty {
                                Text(group.title)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.top, 8)
                                    .padding(.bottom, 3)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(rows) { hit in
                                    CommandHitRow(hit: hit, selected: model.selection == hit.id)
                                        .id(hit.id)
                                        .onHover { if $0 { model.selection = hit.id } }
                                        .onTapGesture { model.activate(hit) }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
                .frame(maxHeight: 392)
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: model.selection) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }
    }
}

/// Trefferzeile wie bei Raycast: Icon, Ausschnitt mit fettem Suchwort, rechts Ort und Zeit.
struct CommandHitRow: View {
    let hit: CommandHit
    let selected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if hit.bundleID != nil { AppIconView(bundleID: hit.bundleID) }
                else { Image(systemName: hit.symbol).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 16, height: 16) }
            }
            Text(Self.styled(hit.text, match: hit.match))
                .font(.system(size: 13))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let place = hit.place {
                Text(place).font(DS.Typo.rowSubtitle).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: 150, alignment: .trailing)
                    .fixedSize(horizontal: hit.place.map { $0.count <= 18 } ?? true, vertical: false)
            }
            if let date = hit.date {
                Text(HistoryRow.when(date)).font(DS.Typo.rowSubtitle).monospacedDigit().foregroundStyle(.tertiary)
                    .lineLimit(1).fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(selected ? DS.sidebarSelection : Color.clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    /// Ausschnitt mit fettem Suchwort
    static func styled(_ text: String, match: Range<Int>?) -> AttributedString {
        var a = AttributedString(text)
        guard let m = match, m.lowerBound >= 0, m.upperBound <= text.count, !m.isEmpty else { return a }
        let lo = a.characters.index(a.startIndex, offsetBy: m.lowerBound)
        let hi = a.characters.index(lo, offsetBy: m.count)
        a[lo..<hi].font = .system(size: 13, weight: .bold)
        return a
    }
}
