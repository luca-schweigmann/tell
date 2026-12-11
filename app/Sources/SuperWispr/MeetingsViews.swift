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
        case .them: "Call"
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
            case .list: MeetingListView(meetings: meetings, calendar: state.calendar, onSearch: { state.search.present() })
            case .document: MeetingDocumentView(state: state, meetings: meetings)
            }
        }
        .animation(DS.Motion.respecting(DS.Motion.gentle), value: meetings.screen)
    }
}

// MARK: - Übersicht

struct MeetingListView: View {
    @ObservedObject var meetings: MeetingsController
    @ObservedObject var calendar: LocalCalendarMonitor
    var onSearch: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: MainSection.meetings.title) {
                HStack(spacing: DS.Clip.gap) {
                    Button(action: onSearch) {
                        HStack(spacing: DS.Clip.tight) {
                            Image(systemName: "magnifyingglass").font(DS.Clip.caption)
                            Text("⌘K").font(DS.Typo.rowSubtitle)
                        }
                    }
                    .buttonStyle(MeetingQuietButtonStyle())
                    .help("Verlauf, Meetings und Wörter durchsuchen (⌘K)")
                    .accessibilityLabel("Meetings durchsuchen")
                    // einmalig, bis entschieden: erst dieser Klick zeigt den Kalender-Dialog von macOS
                    if calendar.access == .undecided {
                        Button { Task { await calendar.requestAccess() } } label: {
                            Image(systemName: "calendar.badge.plus").font(DS.Clip.caption)
                        }
                        .buttonStyle(MeetingQuietButtonStyle())
                        .help("Termine aus deinem Kalender eine Minute vorher vorschlagen. Liest nur auf diesem Mac, startet nie von selbst.")
                        .accessibilityLabel("Termine vorschlagen")
                    }
                    Button(meetings.isRecording ? "Zum Meeting" : "Neues Meeting") { meetings.newMeeting() }
                        .buttonStyle(TellPrimaryButtonStyle())
                        .fixedSize()
                        .keyboardShortcut("n", modifiers: .command)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let s = meetings.suggestion {
                        CallSuggestionCard(suggestion: s, start: meetings.startFromSuggestion, dismiss: meetings.dismissSuggestion)
                    }
                    if !meetings.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                        MeetingSearchResults(meetings: meetings)
                    } else if meetings.archive.isEmpty {
                        MeetingsEmptyState()
                    } else {
                        MeetingListSection(title: "Letzte Meetings") {
                            ForEach(Array(meetings.archive.enumerated()), id: \.element.id) { i, m in
                                if i > 0 { TellDivider() }
                                MeetingRow(meeting: m, open: { meetings.open(m) }, delete: { meetings.delete(m) })
                            }
                        }
                    }
                }
                .frame(maxWidth: DS.contentMaxWidth, alignment: .leading)
                .padding(.horizontal, DS.pageHorizontal)
                .padding(.top, 2)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity)
            }
        }
        .task { meetings.reloadArchive() }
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
                .foregroundStyle(.secondary)
                .padding(.leading, DS.rowInset)
            // lazy: große Archive (keine 30er-Grenze mehr) bauen nur sichtbare Zeilen, auch auf einem 8-GB-Mac
            LazyVStack(spacing: 0) { content }
        }
    }
}

/// Treffer der Suche: Meeting, Stelle (Zeit, Sprecher) und wörtliches Zitat mit hervorgehobenem Suchwort.
struct MeetingSearchResults: View {
    @ObservedObject var meetings: MeetingsController

    var body: some View {
        let r = meetings.searchResult
        if r.hits.isEmpty {
            VStack(spacing: 6) {
                Text("Nichts gefunden").font(.system(size: 14, weight: .semibold))
                Text("Tell sucht in Titeln, Notizen, wichtigen Momenten und Transkripten.")
                    .font(.system(size: 12.5)).foregroundStyle(.secondary)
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
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if hit.field != .title {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: icon).font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                        Self.highlighted(hit)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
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
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "person.2")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 4)
            Text("Noch keine Meetings").font(.system(size: 14, weight: .semibold))
            Text("Klicke oben auf Neues Meeting. Tell schreibt erst mit, wenn du dort Starten klickst.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 90)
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
                .foregroundStyle(.secondary)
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
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: DS.Clip.gap)
                Text(MeetingFormat.duration((meeting.endedAt ?? meeting.startedAt).timeIntervalSince(meeting.startedAt)))
                    .font(DS.Typo.rowSubtitle)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, DS.rowInset)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover ? DS.rowHover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(DS.Motion.respecting(.easeOut(duration: 0.12))) { hover = h } }
        .contextMenu { Button("Löschen", role: .destructive, action: delete) }
        .accessibilityLabel(meeting.title)
    }

    private var profileSuffix: String {
        let base = meeting.profile.shortTitle
        return MeetingArchive.isRecovered(meeting) ? "\(base), wiederhergestellt" : base
    }
}
