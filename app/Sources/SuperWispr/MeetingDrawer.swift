import AppKit
import SwiftUI
import TellCore
import TellMeetings

// Rechte Schublade (300 pt, DS.canvas): das Transkript auf Abruf oder der Follow-up-Entwurf nach dem Call.

/// Transkript in Absätzen je Sprecher. Kurze Antworten (unter 3 Wörtern) hängen am vorigen Absatz, damit ein
/// „Ja, genau.“ keinen eigenen Block aufmacht. Rein, im Selftest prüfbar.
enum MeetingTranscriptGroups {
    struct Part: Equatable {
        var id: String
        var role: SpeakerRole
        var text: String
    }

    struct Group: Identifiable, Equatable {
        var id: String
        var role: SpeakerRole
        var t0: Double
        var t1: Double
        var parts: [Part]
        var ids: [String] { parts.map(\.id) }
    }

    static let shortReplyWords = 3
    static let mergeGap = 3.0
    /// so lange nach dem vorigen Absatz hängt eine kurze Antwort noch daran
    static let shortReplyGap = 15.0

    /// Was nach einer Pause kommt, beginnt immer einen neuen Absatz, sonst stünde es über „Pausiert“.
    static func make(_ segments: [TranscriptSegment], markers: [TimelineMarker]) -> [Group] {
        let pauses = markers.filter { $0.isPause || $0.isResume }.map(\.t)
        var out: [Group] = []
        for s in segments {
            let part = Part(id: s.id, role: s.role, text: s.text)
            if let last = out.last, !pauses.contains(where: { last.t0 < $0 && $0 <= s.t0 }) {
                let short = NoteStyle.wordCount(s.text) < shortReplyWords
                if (last.role == s.role && s.t0 - last.t1 <= mergeGap) || (short && s.t0 - last.t1 <= shortReplyGap) {
                    out[out.count - 1].parts.append(part)
                    out[out.count - 1].t1 = max(last.t1, s.t1)
                    continue
                }
            }
            out.append(Group(id: s.id, role: s.role, t0: s.t0, t1: s.t1, parts: [part]))
        }
        return out
    }
}

struct MeetingDrawerView: View {
    @ObservedObject var meetings: MeetingsController
    let kind: MeetingsController.Drawer
    var below = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(kind == .transcript ? "Transkript" : "Follow-up")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                IconButton(systemImage: "xmark", label: "Schließen", help: "Schließen") { meetings.drawer = nil }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.leading, 18)
            .padding(.trailing, 10)
            .padding(.top, below ? DS.inlineGap : MeetingLayout.headerTop + 4)
            .padding(.bottom, 10)
            switch kind {
            case .transcript: MeetingTranscriptView(meetings: meetings)
            case .followUp: MeetingFollowUpView(meetings: meetings)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.canvas.ignoresSafeArea())
    }
}

struct MeetingTranscriptView: View {
    @ObservedObject var meetings: MeetingsController
    @State private var tail = Tail()

    /// Folgt die Ansicht dem Ende? Klasse statt Wert: Scrollen darf das Transkript nicht bei jedem Bild neu aufbauen.
    @MainActor
    final class Tail {
        nonisolated struct Position: Equatable {
            var offset: CGFloat, below: CGFloat

            /// nil ohne echte Messung: Vor dem ersten Layout und beim Umbau fehlt der sichtbare Bereich oder er ist leer.
            init?(viewport: CGRect?, content: CGSize) {
                guard let viewport, viewport.height > 0, content.height > 0 else { return nil }
                (offset, below) = (viewport.minY, content.height - viewport.maxY)
            }
        }
        private(set) var following = true
        private var offset: CGFloat = 0

        /// Nur wer selbst hochscrollt, löst sich vom Ende. Neuer Text vergrößert `below`, ohne `offset` zu verringern.
        func moved(to position: Position?) {
            guard let position else { return }
            following = position.below <= 40 || (following && position.offset >= offset)
            offset = position.offset
        }
    }

    enum Item: Identifiable {
        case group(MeetingTranscriptGroups.Group)
        case marker(TimelineMarker, Int)
        var id: String {
            switch self {
            case .group(let g): g.id
            case .marker(let m, let i): "marker-\(i)-\(m.t)"
            }
        }
        var t: Double {
            switch self {
            case .group(let g): g.t0
            case .marker(let m, _): m.t
            }
        }
        /// Reihenfolge bei gleicher Zeit: Der erste Satz nach der Pause beginnt genau bei „Fortgesetzt“.
        var rank: Int {
            switch self {
            case .group: 1
            case .marker(let m, _): m.isResume ? 0 : 2
            }
        }
    }

    /// Ändert sich bei jedem neuen Absatz und wenn der letzte weiterwächst
    struct End: Equatable {
        var count: Int, id: String?, length = 0

        init(_ items: [Item]) {
            (count, id) = (items.count, items.last?.id)
            if case .group(let group) = items.last { length = group.parts.reduce(0) { $0 + $1.text.utf8.count } }
        }
    }

    var body: some View {
        let groups = MeetingTranscriptGroups.make(meetings.visibleSegments, markers: meetings.timelineMarkers)
        let items = Self.items(groups, markers: meetings.timelineMarkers)
        if meetings.retranscribing {
            HStack(spacing: DS.pillSpacing) {
                ProgressView(value: meetings.retranscribeProgress)
                    .progressViewStyle(.linear)
                    .accessibilityLabel("Wird aus Audio nachgetragen")
                Text("\(Int((meetings.retranscribeProgress * 100).rounded())) %")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(DS.detail)
                Button("Abbrechen") { meetings.cancelRetranscribe() }
                    .buttonStyle(TellSecondaryButtonStyle(height: 28))
            }
            .padding(.horizontal, DS.rowInset)
            .padding(.bottom, DS.pillSpacing)
        } else if meetings.canRetranscribe {
            Button("Fehlenden Text aus Audio nachtragen") {
                Task { await meetings.retranscribeFromAudio() }
            }
            .buttonStyle(TellSecondaryButtonStyle(height: 28))
            .help("Erkennt die Lücken im gesicherten Audio neu, nur auf diesem Mac")
            .padding(.horizontal, DS.rowInset)
            .padding(.bottom, DS.pillSpacing)
        }
        if meetings.saveFailed, meetings.isFinished {
            Button("Erneut sichern") { meetings.retrySave() }
                .buttonStyle(TellSecondaryButtonStyle(height: 28))
                .padding(.horizontal, DS.rowInset)
                .padding(.bottom, DS.pillSpacing)
        }
        if items.isEmpty {
            Text(meetings.isRecording ? "Sobald jemand spricht, steht es hier." : "Noch kein Transkript.")
                .font(.system(size: 12.5))
                .foregroundStyle(DS.detail)
                .padding(.horizontal, 18)
            Spacer(minLength: 0)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(items) { item in
                            switch item {
                            case .group(let g):
                                MeetingTranscriptBlock(canExport: meetings.canExportMeeting, group: g, focused: meetings.focusedSegment, names: names)
                            case .marker(let m, _):
                                MeetingMarkerLine(marker: m)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 18)
                    .onGeometryChange(for: Tail.Position?.self) { geometry in
                        Tail.Position(viewport: geometry.bounds(of: .scrollView(axis: .vertical)), content: geometry.size)
                    } action: { tail.moved(to: $0) }
                }
                .scrollIndicators(.never)
                .onChange(of: End(items)) { _, _ in
                    guard tail.following, meetings.focusedSegment == nil, let last = items.last?.id else { return }
                    withAnimation(DS.Motion.respecting(.easeOut(duration: 0.2))) { proxy.scrollTo(last, anchor: .bottom) }
                }
                .onChange(of: meetings.focusedSegment) { _, id in
                    guard let id, let g = groups.first(where: { $0.ids.contains(id) }) else { return }
                    withAnimation(DS.Motion.respecting(.easeOut(duration: 0.25))) { proxy.scrollTo(g.id, anchor: .center) }
                }
                .onAppear {
                    if let id = meetings.focusedSegment, let g = groups.first(where: { $0.ids.contains(id) }) {
                        proxy.scrollTo(g.id, anchor: .center)
                    } else if let last = items.last?.id { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
        }
    }

    /// Sprecherwort: `Du`, bei genau einem Gast dessen Vorname, sonst `Gegenüber`
    private var names: [SpeakerRole: String] {
        var n: [SpeakerRole: String] = [.me: "Du", .them: "Gegenüber", .room: "Raum"]
        if let m = meetings.meeting {
            let guests = m.attendees.filter { $0.name != m.owner.name && !$0.name.isEmpty }
            if guests.count == 1, let f = guests[0].name.split(separator: " ").first { n[.them] = String(f) }
        }
        return n
    }

    static func items(_ groups: [MeetingTranscriptGroups.Group], markers: [TimelineMarker]) -> [Item] {
        let ms = markers.enumerated().map { Item.marker($0.element, $0.offset) }
        return (groups.map(Item.group) + ms).enumerated()
            .sorted { ($0.element.t, $0.element.rank, $0.offset) < ($1.element.t, $1.element.rank, $1.offset) }
            .map(\.element)
    }
}

struct MeetingTranscriptBlock: View {
    let canExport: Bool
    let group: MeetingTranscriptGroups.Group
    var focused: String?
    let names: [SpeakerRole: String]

    var body: some View {
        let isFocused = focused.map(group.ids.contains) ?? false
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(names[group.role] ?? group.role.label).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(DS.detail)
                Text(MeetingTime.label(group.t0)).font(Font(DS.MeetingText.stampNS)).foregroundStyle(DS.detail)
            }
            Text(text)
                .font(.system(size: 12.5))
                .lineSpacing(3)
                .meetingSelection(allowed: canExport)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(isFocused ? DS.sidebarSelection : .clear))
        .animation(DS.Motion.respecting(.easeOut(duration: 0.2)), value: isFocused)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isFocused ? .isSelected : [])
    }

    /// Fremde kurze Antworten stehen mit Sprecherwort im Absatz, der markierte Satz ist voll deckend
    private var text: AttributedString {
        var out = AttributedString()
        for (i, p) in group.parts.enumerated() {
            if i > 0 { out += AttributedString(" ") }
            if p.role != group.role {
                var who = AttributedString("\(names[p.role] ?? p.role.label): ")
                who.foregroundColor = .secondary
                who.font = .system(size: 12.5, weight: .medium)
                out += who
            }
            var t = AttributedString(p.text)
            if focused == p.id { t.font = .system(size: 12.5, weight: .medium) }
            out += t
        }
        return out
    }
}

/// Lücke, Gerätewechsel, Pause, Marker: eine ruhige Zeile, kein Kasten
struct MeetingMarkerLine: View {
    let marker: TimelineMarker

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(marker.kind == .highlight ? Color.accentColor : DS.detail)
            Text(text)
                .font(.system(size: 11.5, weight: marker.kind == .highlight ? .medium : .regular))
                .monospacedDigit()
                .foregroundStyle(DS.detail)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        if marker.kind == .highlight { return "star.fill" }
        if marker.isPause { return "pause.fill" }
        return marker.isResume ? "play.fill" : "waveform.path.badge.minus"
    }

    private var text: String {
        if marker.isPause || marker.isResume { return "\(marker.detail) \(MeetingTime.label(marker.t))" }
        if marker.kind == .highlight {
            return marker.detail.isEmpty ? "Marker \(MeetingTime.label(marker.t))" : "Marker \(MeetingTime.label(marker.t)): \(marker.detail)"
        }
        if marker.detail == MeetingArchive.recoveredMarker { return "Aufnahme endet hier (wiederhergestellt)" }
        if marker.detail == MeetingArchive.recoveredMarker + MeetingAudioRecovery.recoveredSuffix {
            return "Absturz hier, Rest aus Audio nachgetragen"
        }
        return marker.detail
    }
}

// MARK: - Follow-up (T8)

/// Mail-Entwurf: An, Betreff, 3 bis 6 Zeilen mit Beleg-Zeit. `In Mail öffnen` übergibt nur einen Entwurf.
struct MeetingFollowUpView: View {
    @ObservedObject var meetings: MeetingsController
    @State private var copied = false

    var body: some View {
        if let d = meetings.followUp {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 5) {
                            field("An", d.to.isEmpty ? "in der Mail ergänzen" : d.to.map(\.name).joined(separator: ", "),
                                  quiet: d.to.isEmpty)
                            field("Betreff", d.subject)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            Text(d.greeting)
                            Text(d.intro).fixedSize(horizontal: false, vertical: true)
                            VStack(alignment: .leading, spacing: 7) {
                                ForEach(Array(d.lines.enumerated()), id: \.offset) { _, l in line(l) }
                            }
                            Text(d.closing).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(size: 13))
                        .lineSpacing(2.5)
                        .meetingSelection(allowed: meetings.canExportMeeting)
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
                }
                .scrollIndicators(.never)
                HStack(spacing: 10) {
                    Button("In Mail öffnen") { meetings.openFollowUpInMail() }
                        .buttonStyle(TellPrimaryButtonStyle())
                        .help("Öffnet einen Entwurf in Mail. Tell sendet nichts.")
                    Button(copied ? "Kopiert" : "Kopieren") {
                        meetings.copyFollowUp()
                        copied = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                    }
                    .buttonStyle(TellSecondaryButtonStyle(height: 30))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .disabled(!meetings.canExportMeeting)
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, 40)
        }
    }

    private func field(_ label: String, _ value: String, quiet: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.system(size: 11.5)).foregroundStyle(DS.detail).frame(width: 50, alignment: .leading)
            Text(value).font(.system(size: 12.5, weight: .medium)).foregroundStyle(quiet ? DS.detail : Color.primary)
                .lineLimit(2)
        }
    }

    /// Spiegelstrich, Text, Beleg-Zeit; Klick auf die Zeit zeigt die Stelle im Transkript
    private func line(_ l: FollowUpDraft.Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text("-").foregroundStyle(DS.detail)
            Text(MeetingLayout.keepUnits(l.text)).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if let e = l.evidence.first {
                Button(MeetingTime.label(e.t0)) { meetings.reveal(e.segmentId) }
                    .buttonStyle(.plain)
                    .font(Font(DS.MeetingText.stampNS))
                    .foregroundStyle(DS.detail)
                    .help("Beleg im Transkript zeigen")
            }
        }
    }
}

extension View {
    @ViewBuilder func meetingSelection(allowed: Bool) -> some View {
        if allowed { textSelection(.enabled) } else { textSelection(.disabled) }
    }
}
