import AppKit
import SwiftUI
import TellCore
import TellMeetings

// Ergänzte Notizen (T5): Lucas Zeile primär (15 pt medium), darunter verdichtete Ergänzungen (14 pt, 72 %).
// Belege ohne Pillen: die Zeit steht am Zeilenende, Überfahren hebt die Zeile, Klick öffnet eine kleine Karte mit
// dem Originalsatz. Jede Zahl ist klickbar und öffnet genau ihren Beleg.

/// Was das Dokument nach dem Call zeigt, als reines Modell (im Selftest ohne Fenster prüfbar).
struct MeetingNotesModel: Equatable {
    struct Row: Identifiable, Equatable {
        enum Kind: Equatable { case note, claim, decision, todo, gap }
        var id: String
        var kind: Kind
        var text: String
        /// Zeitanker links (Lucas Zeile, Lücke)
        var stamp: Double?
        /// Zeit am Zeilenende (Beleg)
        var time: Double?
        var evidence: [Evidence]
        var links: [NumberLink]
        /// offener Punkt: Besitzer (`Du`, Vorname) und Frist
        var owner: String?
        var due: String?
        /// `OpenItem.key`, nur bei offenen Punkten
        var doneKey: String? = nil
    }

    struct Block: Identifiable, Equatable {
        var id: String
        /// Abschnitt beginnt hier („Offene Punkte“, „Nicht notiert“)
        var title: String?
        var rows: [Row]
    }

    var blocks: [Block]
    var omitted: Int

    var rows: [Row] { blocks.flatMap(\.rows) }

    static func make(_ s: MeetingSummary, meeting: Meeting?) -> MeetingNotesModel {
        let items = OpenItem.make(s)
        let guests = (meeting?.attendees ?? []).filter { $0.name != meeting?.owner.name && !$0.name.isEmpty }
        func owner(_ id: String?) -> String? {
            guard let id else { return nil }
            if id == "owner" { return "Du" }
            if guests.count == 1, let first = guests[0].name.split(separator: " ").first { return String(first) }
            return id == "room" ? "Raum" : "Gegenüber"
        }
        func claimRow(_ c: EvidencedClaim, id: String, text: String? = nil) -> Row {
            let t = text ?? c.text
            return Row(id: id, kind: c.kind == .decision ? .decision : .claim, text: t, time: c.evidence.first?.t0,
                       evidence: c.evidence, links: HybridSynthesizer.numberLinks(in: t, evidence: c.evidence))
        }

        var blocks: [Block] = []
        for (i, b) in s.bullets.enumerated() {
            var rows: [Row] = []
            let sources = b.sources ?? []
            if let item = items.first(where: { $0.noteId == b.noteId }) {
                rows.append(Row(id: "b\(i)", kind: .todo, text: item.text, stamp: b.typedAtOffset, time: item.evidence?.t0,
                                evidence: item.evidence.map { [$0] } ?? sources,
                                links: HybridSynthesizer.numberLinks(in: item.text, evidence: sources + (item.evidence.map { [$0] } ?? [])),
                                owner: owner(item.ownerId), due: item.due, doneKey: item.key))
                // die Zusage selbst als Ergänzung, ohne die Frist (steht schon beim Kästchen)
                for (j, c) in b.claims.enumerated() {
                    rows.append(claimRow(c, id: "b\(i)c\(j)", text: c.kind == .todo ? HybridSynthesizer.splitDue(c.text).task : nil))
                }
            } else {
                rows.append(Row(id: "b\(i)", kind: .note, text: b.original, stamp: b.typedAtOffset, time: nil,
                                evidence: sources, links: HybridSynthesizer.numberLinks(in: b.original, evidence: sources)))
                for (j, c) in b.claims.enumerated() { rows.append(claimRow(c, id: "b\(i)c\(j)")) }
            }
            blocks.append(Block(id: "b\(i)", rows: rows))
        }
        for (kind, title) in [(EvidencedClaim.Kind.decision, "Entscheidungen"), (.fact, "Überblick")] {
            let rows = s.overview.filter { $0.kind == kind }.enumerated().map { i, c in
                claimRow(c, id: "\(kind.rawValue)\(i)")
            }
            if !rows.isEmpty { blocks.append(Block(id: kind.rawValue, title: title, rows: rows)) }
        }
        let loose = items.filter { $0.noteId == nil }
        for (i, item) in loose.enumerated() {
            let ev = item.evidence.map { [$0] } ?? []
            blocks.append(Block(id: "o\(i)", title: i == 0 ? "Offene Punkte" : nil, rows: [
                Row(id: "o\(i)", kind: .todo, text: item.text, time: item.evidence?.t0, evidence: ev,
                    links: HybridSynthesizer.numberLinks(in: item.text, evidence: ev), owner: owner(item.ownerId), due: item.due, doneKey: item.key),
            ]))
        }
        for (i, g) in s.gaps.enumerated() where !s.bullets.isEmpty || s.overview.isEmpty {
            let text = g.line ?? g.keywords.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: ", ")
            blocks.append(Block(id: "g\(i)", title: i == 0 ? "Nicht notiert" : nil, rows: [
                Row(id: "g\(i)", kind: .gap, text: text, stamp: g.t0, time: g.excerpt.t0, evidence: [g.excerpt],
                    links: HybridSynthesizer.numberLinks(in: text, evidence: [g.excerpt])),
            ]))
        }
        return MeetingNotesModel(blocks: blocks, omitted: s.unsure.count)
    }

    /// `tellbeleg://n/<zeile>/<k>`: Zahl k in Zeile, öffnet deren Beleg
    static let linkScheme = "tellbeleg"
    static func linkURL(row: String, index: Int) -> URL { URL(string: "\(linkScheme)://n/\(row)/\(index)")! }
    func link(for url: URL) -> (row: Row, link: NumberLink)? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard url.scheme == Self.linkScheme, parts.count == 2, let k = Int(parts[1]),
              let row = rows.first(where: { $0.id == parts[0] }), row.links.indices.contains(k) else { return nil }
        return (row, row.links[k])
    }
}

/// Erhöhte Fläche für die Beleg-Karte (ohne Rahmen, Kante kommt vom Schatten)
enum MeetingSurface {
    static let raised = DS.adaptive(light: .white, dark: NSColor(srgbRed: 0.165, green: 0.168, blue: 0.18, alpha: 1))
}

struct MeetingRowAnchors: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

struct MeetingEnhancedView: View {
    @ObservedObject var meetings: MeetingsController
    @State private var linkTapped = Date.distantPast

    var body: some View {
        if let s = meetings.summary {
            let model = MeetingNotesModel.make(s, meeting: meetings.meeting)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(model.blocks.enumerated()), id: \.element.id) { i, block in
                        if let t = block.title {
                            Text(t)
                                .font(DS.Typo.sectionLabel)
                                .foregroundStyle(DS.detail)
                                .padding(.leading, MeetingLayout.gutter)
                                .padding(.top, i == 0 ? 0 : 30)
                                .padding(.bottom, 10)
                        }
                        VStack(alignment: .leading, spacing: DS.MeetingText.inBlock) {
                            ForEach(block.rows) { row in rowView(row, model: model) }
                        }
                        .padding(.top, i == 0 || block.title != nil ? 0 : DS.MeetingText.betweenBlocks)
                    }

                    summarySourceFooter(enricher: s.enricher)
                }
                .padding(.top, 4)
                .padding(.bottom, 180)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { meetings.closeEvidence() }
                .overlayPreferenceValue(MeetingRowAnchors.self) { anchors in
                    GeometryReader { geo in
                        if let f = meetings.evidenceFocus, let a = anchors[f.anchor] {
                            let r = geo[a]
                            MeetingEvidenceCard(meetings: meetings, focus: f)
                                .frame(width: min(340, geo.size.width - MeetingLayout.gutter))
                                .offset(x: MeetingLayout.gutter - 4, y: r.maxY + 6)
                                .transition(.opacity.combined(with: .offset(y: -3)))
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .environment(\.openURL, OpenURLAction { url in
                guard let hit = model.link(for: url) else { return .systemAction }
                linkTapped = Date()
                meetings.showEvidence(hit.link.evidence, anchor: hit.row.id, number: hit.link.text)
                return .handled
            })
            .animation(DS.Motion.respecting(.easeOut(duration: 0.14)), value: meetings.evidenceFocus)
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, 60)
        }
    }

    private func rowView(_ row: MeetingNotesModel.Row, model: MeetingNotesModel) -> some View {
        MeetingNoteRow(meetings: meetings, row: row, selected: meetings.evidenceFocus?.anchor == row.id,
                       done: row.doneKey.map { meetings.meeting?.doneItems?.contains($0) == true } ?? false,
                       toggle: { if let k = row.doneKey { meetings.toggleDone(k) } }) {
            // Klick auf die Zeile: erster Beleg. Ein Klick auf eine Zahl kommt als Link und hat Vorrang.
            guard let e = row.evidence.first else { return }
            DispatchQueue.main.async {
                guard Date().timeIntervalSince(linkTapped) > 0.3 else { return }
                meetings.showEvidence(e, anchor: row.id)
            }
        }
        .anchorPreference(key: MeetingRowAnchors.self, value: .bounds) { [row.id: $0] }
    }

    /// Ruhige Quellen-Zeile unter der Zusammenfassung: zeigt, wie zusammengefasst wurde, und erlaubt erneutes Erstellen.
    private func summarySourceFooter(enricher: String) -> some View {
        HStack(spacing: DS.pillSpacing) {
            Text(Self.enricherLabel(enricher))
                .font(DS.MeetingText.meta)
                .foregroundStyle(DS.detail)
            Spacer(minLength: DS.pillSpacing)
            Button {
                Task { await meetings.refreshSummary() }
            } label: {
                HStack(spacing: DS.MeetingText.inBlock) {
                    if meetings.summarizing {
                        ProgressView().controlSize(.mini)
                    }
                    Text(meetings.summarizing ? "Fasst zusammen…" : "Neu zusammenfassen")
                }
            }
            .buttonStyle(MeetingQuietButtonStyle())
            .disabled(meetings.summarizing)
            .help("Zusammenfassung und Titel lokal neu erstellen")
        }
        .padding(.leading, MeetingLayout.gutter)
        .padding(.trailing, DS.pillSpacing)
        .padding(.top, DS.MeetingText.betweenBlocks)
    }

    static func enricherLabel(_ name: String) -> String {
        switch name.lowercased() {
        case let s where s.contains("foundation"):
            return "Lokal zusammengefasst (Apple Intelligence, ohne Netz)"
        case let s where s == "extractive" || s.hasPrefix("extractive-"):
            return "Lokal aus dem Transkript zusammengefasst"
        default:
            return "Lokal zusammengefasst (\(name))"
        }
    }
}

/// Eine Zeile im ergänzten Dokument. Stempel links in der 56-pt-Spalte, Zeit am Ende, Hover hebt die ganze Zeile.
struct MeetingNoteRow: View {
    @ObservedObject var meetings: MeetingsController
    let row: MeetingNotesModel.Row
    var selected = false
    var done = false
    var toggle: () -> Void = {}
    let open: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(row.stamp.map(MeetingTime.label) ?? "")
                .font(Font(DS.MeetingText.stampNS))
                .foregroundStyle(DS.detail)
                .frame(width: MeetingLayout.gutter - 16, alignment: .trailing)
                .padding(.trailing, 16)
                .accessibilityHidden(row.stamp == nil)
            if row.kind == .todo {
                Button(action: toggle) {
                    Image(systemName: done ? "checkmark.square" : "square")
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(done ? DS.detail : Color.primary.opacity(0.55))
                }
                .buttonStyle(.plain)
                .padding(.trailing, 9)
                .accessibilityLabel(done ? "Erledigt" : "Offen")
            }
            text
                .frame(maxWidth: .infinity, alignment: .leading)
            if let trailing {
                Text(trailing)
                    .font(Font(DS.MeetingText.stampNS))
                    .foregroundStyle(hover || selected ? Color.primary : DS.detail)
                    .padding(.leading, 14)
                    .fixedSize()
            }
        }
        .padding(.vertical, 3)
        .padding(.trailing, 8)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected ? DS.sidebarSelection : hover && !row.evidence.isEmpty ? DS.rowHover : .clear)
                .padding(.leading, MeetingLayout.gutter - 8)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .contextMenu {
            Button("Kopieren") {
                guard meetings.mayExportCurrentMeeting() else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.text, forType: .string)
            }
            .disabled(!meetings.canExport)
        }
        .onHover { h in withAnimation(DS.Motion.respecting(.easeOut(duration: 0.1))) { hover = h } }
        .help(row.evidence.isEmpty ? "" : "Beleg zeigen")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(row.evidence.isEmpty ? [] : .isButton)
        .accessibilityHint(row.evidence.isEmpty ? "" : "Zeigt den Originalsatz")
    }

    /// Zeit am Zeilenende; offene Punkte zeigen davor Besitzer und Frist
    private var trailing: String? {
        let time = row.time.map(MeetingTime.label)
        if row.kind == .todo {
            let parts = [row.owner, row.due, time].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
        return time
    }

    private var isLuca: Bool { row.kind == .note || (row.kind == .todo && row.stamp != nil) }

    private var text: some View {
        let ns = isLuca ? DS.MeetingText.noteNS : DS.MeetingText.claimNS
        let lh = isLuca ? DS.MeetingText.noteLineHeight : DS.MeetingText.claimLineHeight
        return Text(Self.attributed(row, done: done))
            .font(Font(ns))
            .foregroundStyle(isLuca ? Color.primary.opacity(done ? 0.45 : 1) : Color.primary.opacity(DS.MeetingText.claimOpacity))
            .lineSpacing(DS.MeetingText.lineSpacing(ns, lineHeight: lh))
            .tint(Color.primary)   // ohne Textauswahl: die fing den Klick ab, nur der leere Rand öffnete den Beleg
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Zahlen als Links mit gepunkteter Unterstreichung, „Beschluss:“ halbfett
    static func attributed(_ row: MeetingNotesModel.Row, done: Bool = false) -> AttributedString {
        var a = AttributedString(MeetingLayout.keepUnits(row.text))
        if row.kind == .decision, row.text.hasPrefix(NoteStyle.decisionPrefix),
           let r = a.range(of: NoteStyle.decisionPrefix) {
            a[r].font = .system(size: 14, weight: .semibold)
        }
        for (k, l) in row.links.enumerated() {
            let shown = MeetingLayout.keepUnits(row.text)
            guard let sr = Range(NSRange(location: l.location, length: l.length), in: shown),
                  let r = Range(sr, in: a) else { continue }
            a[r].link = MeetingNotesModel.linkURL(row: row.id, index: k)
            a[r].underlineStyle = Text.LineStyle(pattern: .dot, color: Color.primary.opacity(0.45))
        }
        if done { a.strikethroughStyle = Text.LineStyle(pattern: .solid, color: DS.detail.opacity(0.6)) }
        return a
    }
}

/// Kleine Karte unter der Zeile: Originalsatz, Sprecherwort, Zeit. `Abspielen ab` nur, wenn Audio da ist.
struct MeetingEvidenceCard: View {
    @ObservedObject var meetings: MeetingsController
    let focus: MeetingsController.EvidenceFocus

    var body: some View {
        let e = focus.evidence
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(MeetingFormat.role(of: e.speakerId)).font(.system(size: 11, weight: .semibold)).foregroundStyle(DS.detail)
                Text(MeetingTime.label(e.t0)).font(Font(DS.MeetingText.stampNS)).foregroundStyle(DS.detail)
            }
            Text(quote)
                .font(.system(size: 13))
                .lineSpacing(3)
                .foregroundStyle(.primary)
                .meetingSelection(allowed: meetings.canExport)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                if meetings.hasAudio() {
                    Button { meetings.play(e) } label: {
                        Label(meetings.playingFrom == e.t0 ? "Spielt ab \(MeetingTime.label(e.t0))" : "Abspielen ab \(MeetingTime.label(e.t0))",
                              systemImage: "play.fill")
                            .monospacedDigit()
                    }
                    .buttonStyle(MeetingQuietButtonStyle())
                }
                Button("Im Transkript zeigen") { meetings.reveal(e.segmentId) }
                    .buttonStyle(MeetingQuietButtonStyle())
                Spacer(minLength: 0)
                Button("") { meetings.closeEvidence() }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(MeetingSurface.raised)
                .shadow(color: .black.opacity(0.10), radius: 0.5, y: 0.5)
                .shadow(color: .black.opacity(0.16), radius: 16, y: 8)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Beleg, \(MeetingFormat.role(of: e.speakerId)) bei \(MeetingTime.label(e.t0))")
    }

    /// Originalsatz, die angeklickte Zahl halbfett
    private var quote: AttributedString {
        let q = focus.evidence.quote
        var a = AttributedString("„\(q)“")
        guard let n = focus.number, let value = NumberGuard.numberSpans(n).first?.value else { return a }
        for span in NumberGuard.numberSpans(q) where span.value == value {
            guard let sr = Range(NSRange(location: span.location + 1, length: span.length), in: "„\(q)“"),
                  let r = Range(sr, in: a) else { continue }
            a[r].font = .system(size: 13, weight: .semibold)
        }
        return a
    }
}
