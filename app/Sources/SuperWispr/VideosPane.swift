import SwiftUI
import TellClips
import TellCore

/// Videos nach Kalendertagen, neueste zuerst
struct VideoDay: Identifiable, Equatable {
    var id: String
    var title: String
    var clips: [ClipPackage]

    static func group(_ clips: [ClipPackage], now: Date = Date(), calendar: Calendar = .current) -> [VideoDay] {
        Dictionary(grouping: clips) { calendar.startOfDay(for: $0.manifest.createdAt) }
            .sorted { $0.key > $1.key }
            .map { day, clips in
                VideoDay(id: "\(Int(day.timeIntervalSince1970))", title: HistoryDay.title(for: day, now: now, calendar: calendar),
                         clips: clips.sorted { $0.manifest.createdAt > $1.manifest.createdAt })
            }
    }
}

/// Wo die Video-Aufnahme gerade steht (für den einen Knopf im Seitenkopf und den Menüpunkt)
enum VideoActivity: Equatable {
    case idle, preparing, recording

    var actionTitle: String { self == .recording ? "Aufnahme stoppen" : "Video aufnehmen" }
}

/// Videos: Bildschirm, Kamera und Stimme aufnehmen, schneiden, teilen. Eigener Bereich, unabhängig von Diktat und App-Shot.
struct VideosPane: View {
    @ObservedObject var state: AppState
    @ObservedObject var settings: Settings
    @State private var clips: [ClipPackage] = []
    @State private var expanded: UUID?
    @State private var loaded = false

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: MainSection.videos.title) {
                PagePrimaryAction(title: state.videoActivity.actionTitle) { state.onVideo() }
                    .fixedSize()
                    .disabled(state.videoActivity == .preparing)
                    .keyboardShortcut("n", modifiers: .command)
                    .help(actionHelp)
            }
            if clips.isEmpty { emptyState } else { list }
        }
        .task { reload(); reveal(state.videoHighlight) }
        .onChange(of: state.clipsRevision) { _, _ in reload(); reveal(state.videoHighlight) }
        .onChange(of: state.videoHighlight) { _, id in reload(); reveal(id) }
    }

    private var actionHelp: String {
        let action = state.videoActivity.actionTitle + " (⌘N)"
        guard let trigger = settings.triggers.video else { return action }
        return "\(action)\n\(trigger.title) startet und stoppt"
    }

    @ViewBuilder private var emptyState: some View {
        if loaded {
            ContentUnavailableView {
                Label("Noch keine Videos", systemImage: "video")
            } description: {
                Text("Nimm Bildschirm, Kamera und Stimme zusammen auf. Alles bleibt auf diesem Mac, bis du es teilst.")
            }
            .frame(maxHeight: .infinity)
        } else {
            Spacer()
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(VideoDay.group(clips).enumerated()), id: \.element.id) { index, day in
                        Text(day.title)
                            .font(DS.Typo.dayHeader)
                            .foregroundStyle(DS.detail)
                            .padding(.leading, DS.Clip.rowHorizontal)
                            .padding(.top, index == 0 ? DS.inlineGap : DS.rowInset)
                            .padding(.bottom, DS.Clip.dayHeaderBottom)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(day.clips) { clip in
                            ClipRow(clip: clip, expanded: expanded == clip.id,
                                    onToggle: { toggle(clip.id) }, onChanged: reload,
                                    onNotice: { Task { @MainActor in withAnimation(DS.Motion.respecting(DS.Motion.gentle)) { proxy.scrollTo(ClipRow.noticeID) } } })
                                .id(clip.id)
                        }
                    }
                }
                .frame(maxWidth: DS.contentMaxWidth)
                .padding(.horizontal, DS.pageHorizontal - DS.Clip.rowHorizontal)
                .padding(.top, DS.Clip.listTop)
                .padding(.bottom, DS.Clip.listBottom)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: expanded) { _, id in if let id { proxy.scrollTo(id, anchor: .top) } }
        }
    }

    private func toggle(_ id: UUID) {
        withAnimation(DS.Motion.respecting(DS.Clip.bubbleMotion)) { expanded = expanded == id ? nil : id }
    }

    /// Frisch aufgenommen oder per Link gerufen: dieses Video aufgeklappt zeigen
    private func reveal(_ id: UUID?) {
        guard let id, clips.contains(where: { $0.id == id }) else { return }
        expanded = id
        state.videoHighlight = nil
    }

    /// Videos liegen lokal als Pakete (TellHome/Clips)
    private func reload() {
        defer { loaded = true }
        if let preview = state.previewClips { clips = preview; expanded = state.previewExpandedClip; return }
        guard state.previewHistory == nil else { clips = []; return }
        clips = ClipStore.standard.list()
    }
}
