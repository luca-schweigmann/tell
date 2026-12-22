import AppKit
import SwiftUI
import TellCore
import TellMeetings

// Meetings: Übersicht und Einstieg. Das offene Meeting ist ein ruhiges Dokument in einer Spalte (MeetingDocument.swift),
// Belege und ergänzte Notizen in MeetingEvidence.swift, Transkript und Follow-up in der Schublade (MeetingDrawer.swift).

extension MeetingPrivacyProfile {
    /// Name im Profil-Menü (einheitliche Datenschutz-Sprache: Standard vs. Lokal)
    var menuTitle: String { unifiedTitle }
    /// kurz, in Zeilen und Metadaten (kein Generation AI im öffentlichen UI)
    var shortTitle: String { unifiedTitle }
}

extension SpeakerRole {
    var label: String {
        switch self {
        case .me: "Du"
        case .them: "Gegenüber"
        case .room: "Raum"
        }
    }
}

@MainActor
enum MeetingFormat {
    static func duration(_ seconds: Double) -> String {
        let m = Int((seconds / 60).rounded())
        if m < 60 { return "\(max(1, m)) min" }
        return "\(m / 60) h \(m % 60) min"
    }

    static func when(_ d: Date) -> String { HistoryRow.when(d) }

    static func role(of speakerId: String?) -> String {
        switch speakerId {
        case "owner": SpeakerRole.me.label
        case "room": SpeakerRole.room.label
        case nil: "Notiz"
        default: SpeakerRole.them.label
        }
    }
}

struct MeetingsPane: View {
    @ObservedObject var state: AppState
    @ObservedObject var meetings: MeetingsController

    var body: some View {
        Group {
            switch meetings.screen {
            case .list: MeetingListView(meetings: meetings, calendar: state.calendar)
            case .document: MeetingDocumentView(state: state, meetings: meetings)
            }
        }
        .onAppear { if meetings.isFinished { meetings.refreshWriteback() } }
        .onReceive(DistributedNotificationCenter.default().publisher(for: .init("app.usetell.Tell.meetingsChanged"))) { _ in
            meetings.refreshWriteback()
        }
        .animation(DS.Motion.respecting(DS.Motion.gentle), value: meetings.screen)
    }
}

// MARK: - Übersicht

struct MeetingListView: View {
    @ObservedObject var meetings: MeetingsController
    @ObservedObject var calendar: LocalCalendarMonitor
    @State private var folder: String?
    @State private var tag: String?
    static let resetFilter = "Filter zurücksetzen"
    static let filterEmptyTitle = "Kein Meeting passt"
    static let filterEmptyHint = "Kein Meeting hat diesen Ordner und diesen Tag zugleich."

    private var filtered: [Meeting] {
        meetings.archive.filter { m in
            (folder.map { m.folders.contains($0) } ?? true) && (tag.map { m.tags.contains($0) } ?? true)
        }
    }

    private func filterMenu(_ label: String, values: [String], selection: Binding<String?>) -> some View {
        Picker(label, selection: selection) {
            Text("Alle").tag(String?.none)
            ForEach(Set(values).sorted(), id: \.self) { value in Text(value).tag(Optional(value)) }
        }
        .fixedSize()
    }

    @ViewBuilder private var calendarButton: some View {
        let button = Button { Task { await calendar.requestAccess() } } label: {
            Image(systemName: "calendar.badge.plus")
        }
        if #available(macOS 26, *) {
            button.buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.extraLarge)
        } else {
            button.font(DS.Clip.caption).buttonStyle(MeetingQuietButtonStyle())
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: MainSection.meetings.title) {
                HStack(spacing: DS.Clip.gap) {
                    // einmalig, bis entschieden: erst dieser Klick zeigt den Kalender-Dialog von macOS
                    if calendar.access == .undecided {
                        calendarButton
                            .help("Termine aus deinem Kalender eine Minute vorher vorschlagen. Liest nur auf diesem Mac, startet nie von selbst.")
                            .accessibilityLabel("Termine vorschlagen")
                    }
                    PagePrimaryAction(title: meetings.isRecording ? "Zum Meeting" : "Neues Meeting") {
                        meetings.newMeetingOrDraft()
                    }
                    .fixedSize()
                    .keyboardShortcut("n", modifiers: .command)
                }
            }
            let searching = !meetings.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty
            if !searching && meetings.archive.isEmpty && meetings.suggestion == nil {
                MeetingsEmptyState()
            } else {
                TellScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let s = meetings.suggestion {
                            CallSuggestionCard(suggestion: s, start: meetings.startFromSuggestion, dismiss: meetings.dismissSuggestion)
                        }
                        if searching {
                            MeetingSearchResults(meetings: meetings)
                        } else if meetings.archive.isEmpty {
                            MeetingsEmptyState()
                        } else {
                            if meetings.archive.contains(where: { !$0.folders.isEmpty || !$0.tags.isEmpty }) {
                                HStack(spacing: DS.Clip.section) {
                                    filterMenu("Ordner", values: meetings.archive.flatMap(\.folders), selection: $folder)
                                    filterMenu("Tags", values: meetings.archive.flatMap(\.tags), selection: $tag)
                                    if folder != nil || tag != nil {
                                        Button(Self.resetFilter) { folder = nil; tag = nil }
                                            .buttonStyle(MeetingQuietButtonStyle())
                                    }
                                }
                                .padding(.leading, DS.rowInset)
                            }
                            if filtered.isEmpty {
                                VStack(spacing: DS.Clip.tight) {
                                    Text(Self.filterEmptyTitle).font(.system(size: 14, weight: .semibold))
                                    Text(Self.filterEmptyHint)
                                        .font(.system(size: 12.5)).foregroundStyle(DS.detail)
                                        .multilineTextAlignment(.center)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.top, 50)
                            } else {
                                MeetingListSection(title: "Letzte Meetings") {
                                    ForEach(Array(filtered.enumerated()), id: \.element.id) { i, m in
                                        if i > 0 { TellDivider() }
                                        MeetingRow(meeting: m, open: { meetings.open(m) }, delete: { meetings.delete(m) })
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: DS.contentMaxWidth + 2 * DS.rowInset, alignment: .leading)
                    .padding(.horizontal, DS.pageHorizontal - DS.rowInset)   // Text steht unter dem Titel, nur die Hinterlegung ragt hinaus
                    .padding(.top, 2)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .task { meetings.refreshWriteback() }
        .onChange(of: meetings.archive.flatMap(\.folders)) { _, values in
            if let folder, !values.contains(folder) { self.folder = nil }
        }
        .onChange(of: meetings.archive.flatMap(\.tags)) { _, values in
            if let tag, !values.contains(tag) { self.tag = nil }
        }
    }
}

/// Abschnitt ohne Kasten: Überschrift, dann Zeilen mit feinen Trennlinien
struct MeetingListSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(DS.Typo.sectionLabel)
                .foregroundStyle(DS.detail)
                .padding(.leading, DS.rowInset)
            // lazy: große Archive (keine 30er-Grenze mehr) bauen nur sichtbare Zeilen, auch auf einem 8-GB-Mac
            LazyVStack(spacing: 0) { content }
        }
    }
}

/// Treffer der Suche: Meeting, Stelle (Zeit, Sprecher) und wörtliches Zitat mit hervorgehobenem Suchwort.
struct MeetingSearchResults: View {
    @ObservedObject var meetings: MeetingsController
    static let emptyTitle = "Keine Treffer"
    static let emptyHint = "Prüfe die Schreibweise oder versuche ein anderes Wort. Tell sucht in Titeln, Notizen, wichtigen Momenten und Transkripten."

    var body: some View {
        let r = meetings.searchResult
        if r.hits.isEmpty {
            VStack(spacing: DS.Clip.tight) {
                Text(Self.emptyTitle).font(.system(size: 14, weight: .semibold))
                Text(Self.emptyHint)
                    .font(.system(size: 12.5)).foregroundStyle(DS.detail)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 70)
        } else {
            MeetingListSection(title: r.hits.count == 1 ? "1 Treffer" : "\(r.hits.count) Treffer") {
                ForEach(Array(r.hits.enumerated()), id: \.element.id) { i, h in
                    if i > 0 { TellDivider() }
                    SearchHitRow(hit: h) { meetings.open(h) }
                }
            }
        }
    }
}

struct SearchHitRow: View {
    let hit: MeetingSearch.Hit
    let open: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(hit.meetingTitle.isEmpty ? "Ohne Titel" : hit.meetingTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(meta)
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.detail)
                        .lineLimit(1)
                }
                if hit.field != .title {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: icon).font(.system(size: 10, weight: .semibold)).foregroundStyle(DS.detail)
                        Self.highlighted(hit)
                            .font(.system(size: 12.5))
                            .foregroundStyle(DS.detail)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, DS.rowInset)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? DS.rowHover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(DS.Motion.respecting(.easeOut(duration: 0.12))) { hover = h } }
        .help(hit.field == .transcript ? "Meeting öffnen und Stelle im Transkript zeigen" : "Meeting öffnen")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(hit.meetingTitle), \(meta), \(hit.snippet)")
    }

    private var icon: String {
        switch hit.field {
        case .title: "textformat"
        case .note: "pencil"
        case .highlight: "star"
        case .transcript: "text.quote"
        }
    }

    private var meta: String {
        var parts = [MeetingFormat.when(hit.startedAt), hit.profile.shortTitle]
        if let t = hit.t, let s = hit.speaker { parts.insert("\(MeetingTime.label(t)) \(s)", at: 0) }
        return parts.joined(separator: ", ")
    }

    /// Snippet mit fettem Suchwort
    static func highlighted(_ h: MeetingSearch.Hit) -> Text {
        let chars = Array(h.snippet)
        guard h.match.lowerBound >= 0, h.match.upperBound <= chars.count else { return Text(h.snippet) }
        return Text(String(chars[..<h.match.lowerBound]))
            + Text(String(chars[h.match])).fontWeight(.semibold).foregroundColor(.primary)
            + Text(String(chars[h.match.upperBound...]))
    }
}

struct MeetingsEmptyState: View {
    static let copy = "Dein erstes Meeting. Nimm ein Gespräch auf und finde später jede wichtige Stelle wieder."

    var body: some View {
        ContentUnavailableView {
            Label("Noch keine Meetings", systemImage: "person.2")
        } description: {
            Text(Self.copy)
        }
        .frame(maxHeight: .infinity)
    }
}

/// Call läuft oder Termin steht an: ruhiger Hinweis in der Übersicht. Startet nichts von selbst.
struct CallSuggestionCard: View {
    let suggestion: MeetingSuggestion
    let start: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: suggestion.bundleID.isEmpty ? "calendar" : "phone")
                .font(.system(size: 14))
                .foregroundStyle(DS.detail)
                .frame(width: 20)
            TellRowLabel(title: suggestion.headline, subtitle: "Mitschreiben startet erst mit deinem Klick.")
            Spacer(minLength: 8)
            Button("Notizen starten", action: start).buttonStyle(TellSecondaryButtonStyle())
            IconButton(systemImage: "xmark", label: "Hinweis ausblenden", action: dismiss)
                .padding(.trailing, -6)
        }
        .padding(.leading, DS.rowInset)
        .padding(.trailing, DS.rowInset)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous).fill(DS.inset))
    }
}

struct MeetingRow: View {
    let meeting: Meeting
    let open: () -> Void
    let delete: () -> Void
    @State private var hover = false
    @State private var asksDelete = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: DS.cardGap) {
                VStack(alignment: .leading, spacing: DS.Clip.hair * 2) {
                    Text(meeting.title.isEmpty ? "Ohne Titel" : meeting.title)
                        .font(DS.Typo.rowTitle)
                    HStack(spacing: DS.Clip.tight) {
                        Text("\(MeetingFormat.when(meeting.startedAt)),")
                        if meeting.profile.isLocalOnly {
                            Image(systemName: "lock.fill").imageScale(.small)
                        }
                        Text(profileSuffix)
                    }
                    .font(DS.Typo.rowSubtitle)
                    .foregroundStyle(DS.detail)
                    .lineLimit(1)
                }
                Spacer(minLength: DS.Clip.gap)
                Text(MeetingFormat.duration((meeting.endedAt ?? meeting.startedAt).timeIntervalSince(meeting.startedAt)))
                    .font(DS.Typo.rowSubtitle)
                    .monospacedDigit()
                    .foregroundStyle(DS.detail)
            }
            .padding(.horizontal, DS.rowInset)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? DS.rowHover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(DS.Motion.respecting(.easeOut(duration: 0.12))) { hover = h } }
        .contextMenu { Button("Löschen …", role: .destructive) { asksDelete = true } }
        .confirmationDialog("„\(meeting.title.isEmpty ? "Ohne Titel" : meeting.title)“ löschen?", isPresented: $asksDelete) {
            Button("Löschen", role: .destructive, action: delete)
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Notizen, Transkript und Aufnahme sind danach weg.")
        }
        .accessibilityLabel(meeting.title)
    }

    private var profileSuffix: String {
        let base = meeting.profile.shortTitle
        return MeetingArchive.isRecovered(meeting) ? "\(base), wiederhergestellt" : base
    }
}
