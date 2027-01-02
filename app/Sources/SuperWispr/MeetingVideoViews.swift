import AppKit
import SwiftUI
import TellCore
import TellMeetings

// Meeting-Video (opt-in): Schalter vor dem Start, permanente rote Anzeige während der Aufnahme, Karte im fertigen Meeting.

/// Rote Anzeige „REC VIDEO“ im Kopf. Steht, solange ein Video läuft, und lässt sich nicht ausblenden.
struct RecVideoBadge: View {
    var body: some View {
        Text("REC VIDEO")
            .font(.caption.weight(.bold))
            .tracking(0.6)
        .foregroundStyle(.white)
        .padding(.horizontal, DS.Clip.gap)
        .frame(height: 22)
        .fixedSize()
        .layoutPriority(2)
        // Signal-Vermilion-Füllung unter kleiner weißer Schrift: #D63A24 hält ≥ 4,5:1 in hell und dunkel.
        .background(Capsule(style: .continuous).fill(DS.vermilionFill))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Video-Aufnahme läuft")
    }
}

/// Eine Zeile unter dem Kopf: vor dem Start der Opt-in-Schalter (Standard aus), im Meeting der Video-Zustand.
struct MeetingVideoRow: View {
    @ObservedObject var meetings: MeetingsController
    @State private var copied = false

    var body: some View {
        if meetings.isRecording {
            if meetings.videoOptIn || meetings.videoState != .off { running }
        } else if !meetings.isActive, !meetings.isFinished {
            optIn
        }
    }

    private var optIn: some View {
        HStack(spacing: DS.Clip.gap) {
            Toggle(isOn: Binding(get: { meetings.videoOptIn }, set: meetings.setVideoOptIn)) {
                Text("Video lokal mitaufnehmen").font(DS.MeetingText.meta.weight(.medium)).fixedSize()
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(!meetings.canRecordVideo)
            .accessibilityLabel("Video lokal mitaufnehmen")
            if !meetings.canRecordVideo {
                Image(systemName: "lock.fill").font(DS.Clip.smallGlyph)
                Text("\(meetings.profile.shortTitle) bleibt ohne Bild").font(DS.MeetingText.meta).fixedSize()
            } else if meetings.videoOptIn {
                Button {
                    meetings.copyVideoNotice()
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                } label: {
                    Label(copied ? "Hinweis kopiert" : "Einwilligungs-Hinweis kopieren", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(MeetingQuietButtonStyle(size: 12))
                .fixedSize()
                .help("Nur das Call-Fenster, bleibt auf diesem Mac, wird nach 30 Tagen gelöscht.\n\(meetings.videoNoticeText)")
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(meetings.canRecordVideo ? Color.primary : DS.detail)
        .padding(.leading, MeetingLayout.gutter)
        .frame(height: 26)
        .padding(.bottom, DS.Clip.tight)
    }

    @ViewBuilder private var running: some View {
        HStack(spacing: DS.Clip.gap) {
            switch meetings.videoState {
            case .off:
                Text("Video wird nicht aufgenommen").foregroundStyle(DS.detail)
            case .starting:
                Text("Video startet …").foregroundStyle(DS.detail)
            case .needsWindow:
                Image(systemName: "macwindow").font(DS.Clip.smallGlyph)
                Text("Welches Fenster soll aufgenommen werden?")
                Menu("Fenster wählen") {
                    ForEach(meetings.videoChoices) { w in Button(w.label) { meetings.chooseVideoWindow(w) } }
                    Divider()
                    Button("Neu suchen") { meetings.beginVideo() }
                }
                .menuStyle(.button).buttonStyle(MeetingQuietButtonStyle(size: 12)).fixedSize()
            case .recording(let window):
                Image(systemName: "macwindow").font(DS.Clip.smallGlyph)
                Text("Nimmt auf: \(window)").lineLimit(1).truncationMode(.middle)
                Button("Video beenden") { meetings.stopVideo() }.buttonStyle(MeetingQuietButtonStyle(size: 12))
            case .failed(let why):
                Image(systemName: "exclamationmark.circle").font(DS.Clip.smallGlyph)
                Text(why).lineLimit(1)
                Button("Erneut versuchen") { meetings.beginVideo() }.buttonStyle(MeetingQuietButtonStyle(size: 12))
            }
            Spacer(minLength: 0)
        }
        .font(DS.MeetingText.meta)
        .foregroundStyle(isFailed ? DS.warning : DS.detail)
        .padding(.leading, MeetingLayout.gutter)
        .frame(height: 26)
        .padding(.bottom, DS.Clip.tight)
    }

    private var isFailed: Bool { if case .failed = meetings.videoState { true } else { false } }
}

/// Karte im fertigen Meeting, wenn `video.mp4` lokal liegt: Größe, Löschfrist, In Videos öffnen, jetzt löschen.
struct MeetingVideoCard: View {
    @ObservedObject var state: AppState
    @ObservedObject var meetings: MeetingsController
    @State private var askDelete = false
    @State private var opening = false

    var body: some View {
        if let info = meetings.videoInfo, meetings.isFinished {
            HStack(spacing: DS.Clip.section) {
                Image(systemName: "video.fill").font(.body).foregroundStyle(DS.detail).frame(width: 20)
                TellRowLabel(title: "Video lokal gespeichert", subtitle: Self.subtitle(info))
                Spacer(minLength: 8)
                Button(opening ? "Öffnet …" : "In Videos öffnen") {
                    guard let id = meetings.meeting?.id else { return }
                    opening = true
                    Task {
                        if let clip = await meetings.openMeetingVideoInClips(meetingID: id) {
                            state.clipsRevision += 1
                            state.videoHighlight = clip.id
                            state.mainSection = .videos
                        }
                        opening = false
                    }
                }
                .buttonStyle(TellSecondaryButtonStyle())
                .disabled(!info.canExportToClips || opening)
                .help(info.lockReason ?? "Legt eine Kopie unter Videos ab, dort kannst du schneiden")
                Button("Video jetzt löschen") { askDelete = true }
                    .buttonStyle(MeetingQuietButtonStyle(size: 12))
            }
            .padding(.leading, DS.rowInset)
            .padding(.trailing, DS.rowInset)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: DS.cardRadius, style: .continuous).fill(DS.inset))
            .padding(.bottom, DS.Clip.gap)
            .confirmationDialog("Video jetzt löschen?", isPresented: $askDelete, titleVisibility: .visible) {
                Button("Video löschen", role: .destructive) { meetings.deleteVideo() }
                Button("Abbrechen", role: .cancel) {}
            } message: {
                Text("Transkript, Notizen und Audio bleiben. Eine Kopie unter Videos bleibt ebenfalls.")
            }
        }
    }

    static func subtitle(_ i: MeetingsController.VideoInfo) -> String {
        var parts = [ByteCountFormatter.string(fromByteCount: i.bytes, countStyle: .file)]
        if let e = i.expiresAt {
            let f = DateFormatter(); f.locale = Locale(identifier: "de_DE"); f.dateStyle = .long; f.timeStyle = .none
            parts.append("wird am \(f.string(from: e)) gelöscht")
        }
        if let r = i.lockReason { parts.append(r) }
        return parts.joined(separator: ", ")
    }
}
