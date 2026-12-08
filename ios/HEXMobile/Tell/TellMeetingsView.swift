import SwiftUI
import TellMeetings
import UIKit

/// Tab 2 (`Meetings`): Clean Tell meetings archive with the 1-lock privacy system (`D-017` U5):
/// `Standard` vs. `Lokal` (freely nameable labels like `POINT` / `Kunde`; `Lokal` never leaves this iPhone).
struct TellMeetingsView: View {
    @Bindable var dictation: DictationController = DictationController.shared
    @Bindable var companion: TellCompanionStore
    @Bindable var meetingRecorder: TellMeetingRecorder = TellMeetingRecorder.shared
    let onOpenSettings: () -> Void

    @State private var showNewMeeting = false
    @State private var calendar = TellCalendarMonitor()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            TimelineView(.everyMinute) { context in
                let split = TellMeetingStore.split(companion.meetings, now: context.date)
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 16) {
                        TellMeetingCaptureCard(
                            dictation: dictation,
                            recorder: meetingRecorder,
                            calendar: calendar
                        )

                        if let next = split.next {
                            VStack(alignment: .leading, spacing: 8) {
                                sectionHeader("Als Nächstes")
                                SettingsCard {
                                    NavigationLink(value: next.id) {
                                        TellNextMeetingRow(meeting: next)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if split.past.isEmpty && split.next == nil {
                            VStack(spacing: 12) {
                                Image(systemName: "person.2")
                                    .font(.title2)
                                    .foregroundStyle(HexTheme.textMuted)
                                Text("Meetings vom Mac oder lokale Notizen erscheinen hier.")
                                    .font(.subheadline)
                                    .foregroundStyle(HexTheme.textMuted)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 52)
                        } else {
                            ForEach(TellDayGroup.make(split.past, date: \.start, now: context.date)) { group in
                                VStack(alignment: .leading, spacing: 8) {
                                    sectionHeader(group.title)
                                    SettingsCard {
                                        ForEach(Array(group.items.enumerated()), id: \.element.id) { index, meeting in
                                            if index > 0 {
                                                SettingsDivider()
                                            }
                                            NavigationLink(value: meeting.id) {
                                                TellMeetingRow(meeting: meeting)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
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
            }
            .background(HexTheme.bgDeep.ignoresSafeArea())
            .task(id: scenePhase) {
                while scenePhase == .active, !Task.isCancelled {
                    calendar.refresh()
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            .navigationTitle("Meetings")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showNewMeeting = true
                    } label: {
                        Image(systemName: "plus")
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .accessibilityLabel("Neues Meeting")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        onOpenSettings()
                    } label: {
                        Image(systemName: "gearshape")
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .accessibilityLabel("Einstellungen")
                }
            }
            .navigationDestination(for: String.self) { id in
                if let meeting = companion.meetings.first(where: { $0.id == id }) {
                    TellMeetingDetailView(meeting: meeting, companion: companion)
                }
            }
            .sheet(isPresented: $showNewMeeting) {
                TellNewMeetingSheet(companion: companion)
            }
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(HexTheme.textMuted)
            .padding(.leading, 4)
            .padding(.top, 4)
    }
}

/// Crisp, minimal Meeting Capture & Move 37 Warm-Buffer card at the top of `TellMeetingsView`.
/// Strictly adaptive Light/Dark with Signal Vermilion reserved for active recording/audio state.
private struct TellMeetingCaptureCard: View {
    @Bindable var dictation: DictationController
    @Bindable var recorder: TellMeetingRecorder
    let calendar: TellCalendarMonitor
    @State private var copiedNotice = false
    @State private var isRetryingUnsaved = false

    var body: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 12) {
                if recorder.isMeetingActive {
                    activeCaptureContent
                } else {
                    idleCaptureContent
                }

                calendarRow

                if let error = recorder.lastError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(HexTheme.danger)
                }

                if recorder.hasUnsavedMeeting {
                    retryUnsavedButton
                }
            }
            .padding(16)
        }
    }

    /// Saves a stopped meeting's last audio once there is space again. One tap at a time.
    private var retryUnsavedButton: some View {
        Button {
            isRetryingUnsaved = true
            Task {
                await recorder.retryUnsavedMeetings()
                isRetryingUnsaved = false
            }
        } label: {
            HStack(spacing: 6) {
                if isRetryingUnsaved {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(HexTheme.textContrast)
                }
                Text(isRetryingUnsaved ? TellMeetingRecorder.savingStatus : "Erneut sichern")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(HexTheme.textContrast)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(HexTheme.bgContrast, in: Capsule())
            .opacity(isRetryingUnsaved ? 0.6 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isRetryingUnsaved)
        .accessibilityIdentifier("retry-unsaved-meetings-button")
    }

    /// Takes title and participants over from the calendar. Never starts a recording.
    @ViewBuilder
    private var calendarRow: some View {
        if let event = calendar.suggestion {
            let isApplied = recorder.prefill?.id == event.id
            HStack(spacing: 8) {
                Image(systemName: "calendar")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(HexTheme.textMuted)
                VStack(alignment: .leading, spacing: 1) {
                    Text(event.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                    Text(([event.start.formatted(date: .omitted, time: .shortened)] + event.people).joined(separator: ", "))
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                calendarButton(isApplied ? "Übernommen" : "Übernehmen") {
                    recorder.prefill = isApplied ? nil : event
                }
                .accessibilityIdentifier("meeting-calendar-prefill")
            }
        } else if calendar.access == .undecided, !recorder.isMeetingActive {
            HStack(spacing: 8) {
                Image(systemName: "calendar")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(HexTheme.textMuted)
                Text("Titel aus dem Kalender")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                Spacer(minLength: 4)
                calendarButton("Verbinden") {
                    Task { await calendar.requestAccess() }
                }
                .accessibilityIdentifier("meeting-calendar-connect")
            }
        }
    }

    private func calendarButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.caption.weight(.semibold))
            .foregroundStyle(HexTheme.textBase)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(HexTheme.surfaceMuted, in: Capsule())
            .buttonStyle(.plain)
    }

    private var idleCaptureContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Meeting aufnehmen")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                    Text(recorder.isLocalOnly ? "Nur auf diesem iPhone" : "Lokal gesichert")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                }

                Spacer(minLength: 8)

                Button {
                    _ = recorder.startMeeting()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.fill")
                            .font(.footnote.weight(.semibold))
                        Text("Starten")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(HexTheme.textContrast)
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(HexTheme.bgContrast, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Meeting starten")
            }

            // 1-Lock Privacy selector: Standard vs. Lokal (POINT / Kunde)
            HStack(spacing: 8) {
                Picker("Schutzstufe", selection: $recorder.isLocalOnly) {
                    Text("Standard").tag(false)
                    Label("Lokal", systemImage: "lock.fill").tag(true)
                }
                .pickerStyle(.segmented)

                if recorder.isLocalOnly {
                    TextField("Kunde", text: $recorder.localLabel)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(HexTheme.textBase)
                        .padding(.horizontal, 10)
                        .frame(width: 96, height: 32)
                        .background(HexTheme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }

            if recorder.isLocalOnly {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(HexTheme.textMuted)
                    Text("Teilnehmende informieren")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                    Spacer(minLength: 4)
                    Button {
                        let text = ConsentNotice.chatText(mode: .consentAudio, profile: .point)
                        UIPasteboard.general.string = text
                        copiedNotice = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedNotice = false
                        }
                    } label: {
                        Label(copiedNotice ? "Kopiert" : "Hinweis kopieren", systemImage: copiedNotice ? "checkmark" : "doc.on.doc")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(HexTheme.textBase)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(HexTheme.surfaceSubtle, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("meeting-copy-201-notice")
                }
            }

            // Move 37 visible Warm-Buffer state (`D-009`): strictly RAM-only until Meeting is tapped.
            HStack(spacing: 8) {
                if dictation.keyboardSessionEnabled || recorder.isWarmArmed {
                    HexStatusDot(color: HexTheme.warmMic, size: 6.5)
                    Text("Sofort startklar")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                    Text("· \(dictation.keyboardSessionDisplayRemaining)")
                        .font(.footnote.weight(.medium).monospacedDigit())
                        .foregroundStyle(HexTheme.textMuted)
                    Spacer(minLength: 4)
                    Button("Aus") {
                        dictation.endWarmSession()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(HexTheme.textMuted)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(HexTheme.surfaceSubtle, in: Capsule())
                    .buttonStyle(.plain)
                } else {
                    Image(systemName: "waveform")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(HexTheme.textMuted)
                    Text("60 s Vorlauf aus")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                    Spacer(minLength: 4)
                    Button("Bereit") {
                        dictation.toggleWarmSession()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(HexTheme.textBase)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(HexTheme.surfaceMuted, in: Capsule())
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 2)
        }
    }

    private var activeCaptureContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                HexStatusDot(
                    color: recorder.isInterrupted ? Color.orange : HexTheme.warmMic,
                    size: 8
                )

                Text(HexTheme.formatClock(recorder.elapsedSeconds))
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(HexTheme.textBase)

                if recorder.includedPreRollSeconds > 0 {
                    Text("+\(recorder.includedPreRollSeconds)s")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(HexTheme.textBase)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(HexTheme.surfaceMuted, in: Capsule())
                }

                Spacer(minLength: 4)

                if recorder.isLocalOnly {
                    Label(recorder.activePrivacyDisplayLabel, systemImage: "lock.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(HexTheme.surfaceMuted, in: Capsule())
                } else {
                    Button {
                        recorder.lockActiveMeeting()
                    } label: {
                        Label("Lokal", systemImage: "lock")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(HexTheme.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(HexTheme.surfaceSubtle, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 6) {
                Text(recorder.isInterrupted ? TellMeetingRecorder.pausedMarker : "Aufnahme läuft")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(recorder.isInterrupted ? HexTheme.danger : HexTheme.textMuted)

                if !recorder.markers.isEmpty {
                    Text("· \(recorder.markers.count) Marker")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(HexTheme.textMuted)
                }
            }

            HStack(spacing: 8) {
                Button {
                    _ = recorder.addMarker()
                } label: {
                    Label("Marker", systemImage: "bookmark.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(HexTheme.surfaceMuted, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("meeting-marker")

                if recorder.isInterrupted {
                    Button {
                        _ = recorder.resumeAfterInterruption()
                    } label: {
                        Label("Weiter", systemImage: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(HexTheme.textContrast)
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                            .background(HexTheme.bgContrast, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    Task { await recorder.stopMeeting() }
                } label: {
                    Text("Stopp")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(HexTheme.warmMic, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("meeting-stop")
            }
        }
    }
}

private struct TellNextMeetingRow: View {
    let meeting: TellMeeting

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(meeting.start.formatted(date: .omitted, time: .shortened))
                .font(.body.weight(.semibold).monospacedDigit())
                .foregroundStyle(HexTheme.textBase)
                .frame(minWidth: 52, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                Text(meeting.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(HexTheme.textBase)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    TellPrivacyBadge(meeting: meeting)
                    if !meeting.subtitle.isEmpty {
                        Text(meeting.subtitle)
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(HexTheme.textFaint)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }
}

struct TellMeetingRow: View {
    let meeting: TellMeeting

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(meeting.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(HexTheme.textBase)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    TellPrivacyBadge(meeting: meeting)
                    if meeting.includedPreRollSeconds > 0 {
                        Text("+\(meeting.includedPreRollSeconds)s")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(HexTheme.textMuted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(HexTheme.surfaceSubtle, in: Capsule())
                    }
                    let meta = [
                        meeting.start.formatted(date: .omitted, time: .shortened),
                        meeting.markers.isEmpty ? nil : (meeting.markers.count == 1 ? "1 Marker" : "\(meeting.markers.count) Marker"),
                        meeting.subtitle.isEmpty ? nil : meeting.subtitle,
                    ]
                        .compactMap { $0 }
                        .joined(separator: " · ")
                    Text(meta)
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let duration = meeting.durationText {
                Text(duration)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(HexTheme.textMuted)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }
}

struct TellPrivacyBadge: View {
    let meeting: TellMeeting

    var body: some View {
        if meeting.isLocalOnly {
            HStack(spacing: 4) {
                Image(systemName: "lock.fill")
                    .font(.caption2.weight(.semibold))
                Text(meeting.privacyDisplayLabel)
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(HexTheme.textBase)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(HexTheme.surfaceMuted, in: Capsule())
            .accessibilityLabel(meeting.privacyDisplayLabel)
        } else {
            Text("Standard")
                .font(.caption2.weight(.medium))
                .foregroundStyle(HexTheme.textMuted)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(HexTheme.surfaceSubtle, in: Capsule())
        }
    }
}

struct TellMeetingDetailView: View {
    enum SectionTab: String, CaseIterable, Identifiable {
        case notes = "Notizen"
        case transcript = "Transkript"
        var id: Self { self }
    }

    let meeting: TellMeeting
    @Bindable var companion: TellCompanionStore
    @State private var tab = SectionTab.notes
    @State private var showLockAlert = false
    @State private var customLockLabel = ""
    @State private var summaryFoundNothing = false
    @State private var confirmsRelease = false
    @State private var releaseFailed = false
    @State private var lockFailed = false
    @State private var confirmsDelete = false
    @State private var deleteFailed = false
    @Environment(\.dismiss) private var dismiss

    private var current: TellMeeting {
        companion.meetings.first(where: { $0.id == meeting.id }) ?? meeting
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(current.title)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)

                    HStack(spacing: 8) {
                        TellPrivacyBadge(meeting: current)
                        if current.includedPreRollSeconds > 0 {
                            Text("+\(current.includedPreRollSeconds)s Vorlauf")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(HexTheme.textMuted)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(HexTheme.surfaceSubtle, in: Capsule())
                        }
                    }

                    Text(metaLine)
                        .font(.subheadline)
                        .foregroundStyle(HexTheme.textMuted)

                    if current.isLocalOnly {
                        Text("Bleibt ausschließlich auf diesem iPhone, ohne Sync und ohne Netz.")
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                    }

                    if companion.canReleaseLocalRecording(current) {
                        Button {
                            confirmsRelease = true
                        } label: {
                            Label("Auf Standard umstellen", systemImage: "lock.open")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(HexTheme.textBase)
                                .padding(.horizontal, 14)
                                .frame(height: 36)
                                .background(HexTheme.surfaceMuted, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("meeting-release-local")
                        .padding(.top, 2)
                    } else if companion.canReleaseRecoveredLock(current) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Tell hat dieses Meeting nach einem Absturz vorsichtshalber lokal gesperrt. Wenn es kein vertrauliches Meeting war, kannst du es wieder abgleichen.")
                                .font(.footnote)
                                .foregroundStyle(HexTheme.textMuted)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                confirmsRelease = true
                            } label: {
                                Text("Für Abgleich freigeben")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(HexTheme.textBase)
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                    .background(HexTheme.surfaceMuted, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("meeting-release-recovered")
                        }
                        .padding(.top, 4)
                    }
                }

                if !current.transcript.isEmpty {
                    Picker("Ansicht", selection: $tab) {
                        ForEach(SectionTab.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                switch tab {
                case .notes:
                    notesContent
                case .transcript:
                    transcriptContent
                }
            }
            .frame(maxWidth: 540, alignment: .leading)
            .padding(20)
            .containerRelativeFrame(.horizontal)
        }
        .background(HexTheme.bgDeep.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !current.isLocalOnly {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showLockAlert = true
                    } label: {
                        Label("Als Lokal sperren", systemImage: "lock")
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) {
                    confirmsDelete = true
                } label: {
                    Label("Meeting löschen", systemImage: "trash")
                }
                .accessibilityIdentifier("meeting-delete")
            }
        }
        .alert("Meeting löschen?", isPresented: $confirmsDelete) {
            Button("Abbrechen", role: .cancel) {}
            Button("Löschen", role: .destructive) {
                if companion.deleteMeeting(id: meeting.id) { dismiss() } else { deleteFailed = true }
            }
        } message: {
            Text("Aufnahme, Transkript und Notizen werden gelöscht. Das lässt sich nicht rückgängig machen.")
        }
        .alert("Die Aufnahme ließ sich nicht löschen. Versuch es noch einmal.", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert("Für Abgleich freigeben?", isPresented: $confirmsRelease) {
            Button("Abbrechen", role: .cancel) {}
            Button("Freigeben") {
                releaseFailed = companion.canReleaseLocalRecording(current)
                    ? !companion.releaseLocalRecording(id: current.id)
                    : !companion.releaseRecoveredLock(id: current.id)
            }
        } message: {
            Text("Das Meeting wird danach verschlüsselt mit deinen gekoppelten Geräten abgeglichen.")
        }
        .alert("Die Freigabe ließ sich nicht sichern. Das Meeting bleibt lokal.", isPresented: $releaseFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert("Als Lokal sperren", isPresented: $showLockAlert) {
            TextField("Etikett (z. B. Kunde, Intern)", text: $customLockLabel)
            Button("Abbrechen", role: .cancel) {}
            Button("Sperren") {
                lockFailed = !companion.lockMeeting(id: current.id, label: customLockLabel)
            }
        } message: {
            Text("Einmal als Lokal markiert, verlässt dieses Meeting das iPhone niemals.")
        }
        .alert("Die Sperre ließ sich nicht sichern. Das Meeting ist unverändert, bitte noch einmal versuchen.", isPresented: $lockFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private var metaLine: String {
        [
            current.start.formatted(date: .abbreviated, time: .shortened),
            current.durationText,
            current.people.joined(separator: ", "),
        ]
        .compactMap { $0 }
        .filter { !$0.isEmpty }
        .joined(separator: " · ")
    }

    @ViewBuilder
    private var summaryContent: some View {
        if let summary = current.summary {
            SettingsCard {
                VStack(alignment: .leading, spacing: 18) {
                    summaryGroup("Beschlüsse", summary.decisions)
                    summaryGroup("Offen", summary.todos)
                    summaryGroup("Besprochen", summary.points)
                    SettingsDivider(leading: 0)
                    HStack(spacing: 10) {
                        Text("Lokal auf diesem iPhone erstellt")
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                        Spacer(minLength: 8)
                        Button {
                            Task { summaryFoundNothing = await companion.summarize(id: current.id) == .tooShort }
                        } label: {
                            Text(companion.summarizingMeetingIDs.contains(current.id) ? "Erstellt…" : "Neu erstellen")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(HexTheme.textBase)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(HexTheme.surfaceMuted, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(companion.summarizingMeetingIDs.contains(current.id))
                    }
                    if let message = companion.summaryErrors[current.id] {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(HexTheme.danger)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .accessibilityIdentifier("meeting-summary")
        } else if !current.transcript.isEmpty {
            let isRunning = companion.summarizingMeetingIDs.contains(current.id)
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    Task { summaryFoundNothing = await companion.summarize(id: current.id) == .tooShort }
                } label: {
                    HStack(spacing: 8) {
                        if isRunning { ProgressView() }
                        Text(isRunning ? "Fasst zusammen" : "Zusammenfassen")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(HexTheme.surfaceMuted, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isRunning)
                .accessibilityIdentifier("meeting-summarize")

                if let error = companion.summaryErrors[current.id], !isRunning {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(HexTheme.danger)
                        .padding(.leading, 4)
                        .accessibilityIdentifier("meeting-summary-error")
                } else if summaryFoundNothing, !isRunning {
                    Text("Das Transkript ist zu kurz für eine Zusammenfassung.")
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .padding(.leading, 4)
                }
            }
        }
    }

    @ViewBuilder
    private func summaryGroup(_ title: String, _ lines: [TellMeetingSummary.Line]) -> some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(HexTheme.textMuted)
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(line.text)
                            .font(.body)
                            .foregroundStyle(HexTheme.textBase)
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                        if let timestamp = line.timestamp {
                            Text(timestamp)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(HexTheme.textMuted)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var notesContent: some View {
        summaryContent

        SettingsCard {
            VStack(alignment: .leading, spacing: 10) {
                if current.notes.isEmpty {
                    Text("Noch keine Notizen.")
                        .font(.body)
                        .foregroundStyle(HexTheme.textMuted)
                } else {
                    ForEach(Array(current.notes.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Circle()
                                .fill(HexTheme.textMuted)
                                .frame(width: 5, height: 5)
                            Text(line)
                                .font(.body)
                                .foregroundStyle(HexTheme.textBase)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }

        if !current.markers.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Zeitmarken")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(HexTheme.textMuted)
                    .padding(.leading, 4)

                SettingsCard {
                    ForEach(Array(current.markers.enumerated()), id: \.element.id) { index, marker in
                        if index > 0 { SettingsDivider() }
                        HStack(spacing: 10) {
                            Image(systemName: markerIcon(for: marker.kind))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(marker.kind == .interrupted ? HexTheme.danger : HexTheme.textMuted)
                                .frame(width: 18)
                            Text(marker.formattedTimestamp)
                                .font(.footnote.weight(.semibold).monospacedDigit())
                                .foregroundStyle(HexTheme.textMuted)
                                .frame(minWidth: 44, alignment: .leading)
                            Text(marker.label)
                                .font(.body)
                                .foregroundStyle(HexTheme.textBase)
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                }
            }
        }

        if !current.quotes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Zitat-Belege")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(HexTheme.textMuted)
                    .padding(.leading, 4)

                SettingsCard {
                    ForEach(Array(current.quotes.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { SettingsDivider() }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("„\(item.quote)“")
                                .font(.callout)
                                .foregroundStyle(HexTheme.textBase)
                                .textSelection(.enabled)
                            Text("\(item.speaker) · \(item.timestamp)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(HexTheme.textMuted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                    }
                }
            }
        }
    }

    private func markerIcon(for kind: TellMeetingMarker.Kind) -> String {
        switch kind {
        case .highlight: "bookmark.fill"
        case .interrupted: "phone.down.fill"
        case .resumed: "play.fill"
        }
    }

    private var transcriptContent: some View {
        SettingsCard {
            ForEach(Array(current.transcript.enumerated()), id: \.element.id) { index, turn in
                if index > 0 { SettingsDivider() }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(turn.speaker)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(HexTheme.textBase)
                        Spacer()
                        Text(turn.timestamp)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(HexTheme.textMuted)
                    }
                    Text(turn.text)
                        .font(.body)
                        .foregroundStyle(HexTheme.textBase)
                        .textSelection(.enabled)
                }
                .padding(16)
            }
        }
    }
}

private struct TellNewMeetingSheet: View {
    @Bindable var companion: TellCompanionStore
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var isLocalOnly = false
    @State private var localLabel = ""
    @State private var notesText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Meeting") {
                    TextField("Titel", text: $title)
                }
                Section("Schutzstufe") {
                    Picker("Modus", selection: $isLocalOnly) {
                        Text("Standard").tag(false)
                        Label("Lokal", systemImage: "lock.fill").tag(true)
                    }
                    .pickerStyle(.segmented)

                    if isLocalOnly {
                        TextField("Etikett (z. B. Kunde, Intern)", text: $localLabel)
                        Text("Verlässt dieses iPhone nicht, ohne Geräte-Sync.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Notizen") {
                    TextEditor(text: $notesText)
                        .frame(minHeight: 110)
                }
            }
            .navigationTitle("Neues Meeting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sichern") {
                        let lines = notesText
                            .split(whereSeparator: \.isNewline)
                            .map { String($0).trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        let meeting = TellMeeting(
                            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                            start: Date(),
                            duration: 900,
                            isLocalOnly: isLocalOnly,
                            localLabel: isLocalOnly ? localLabel : nil,
                            notes: lines
                        )
                        companion.addMeeting(meeting)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
