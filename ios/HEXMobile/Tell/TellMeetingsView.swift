import SwiftUI
import TellShared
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
    /// „Heute/Gestern“ only change with the day: one value for all headers, renewed at midnight
    /// and on return to the app, instead of a minute timer per header.
    @State private var today = Date()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var meetingZoom

    var body: some View {
        NavigationStack {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 16) {
                    TellMeetingCaptureCard(
                        dictation: dictation,
                        recorder: meetingRecorder,
                        calendar: calendar
                    )

                    // Grouping and the upcoming split happen when the meetings change, never on
                    // every minute tick. Only the relative day headers observe the clock.
                    let split = TellMeetingStore.split(companion.meetings, now: Date())
                    if let next = split.next {
                        VStack(alignment: .leading, spacing: 8) {
                            sectionHeader(String(localized: "Up next"))
                            SettingsCard {
                                NavigationLink(value: next.id) {
                                    TellNextMeetingRow(meeting: next)
                                        .matchedTransitionSource(id: next.id, in: meetingZoom)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if split.past.isEmpty && split.next == nil {
                        if !companion.meetings.isEmpty {
                            TellQuietState(
                                title: String(localized: "No meetings yet"),
                                text: String(localized: "Tap Start above and Tell writes along from now. Meetings from your paired Mac show up here too."),
                                topPadding: 40
                            )
                        }
                    } else {
                        let sections = TellMeetingDaySection.make(split.past)
                        ForEach(sections) { section in
                            VStack(alignment: .leading, spacing: 8) {
                                sectionHeader(TellDayGroup<TellMeeting>.dayTitle(
                                    section.day, now: today, calendar: .current
                                ))
                                SettingsCard {
                                    LazyVStack(alignment: .leading, spacing: 0) {
                                        let firstID = section.items.first?.id
                                        ForEach(section.items) { meeting in
                                            if meeting.id != firstID {
                                                SettingsDivider()
                                            }
                                            NavigationLink(value: meeting.id) {
                                                TellMeetingRow(meeting: meeting)
                                                    .matchedTransitionSource(id: meeting.id, in: meetingZoom)
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityIdentifier("meeting-row-\(meeting.id)")
                                        }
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
            .background(HexTheme.bgDeep.ignoresSafeArea())
            .task(id: CalendarPoll(active: scenePhase == .active, access: calendar.access)) {
                // Without access there is nothing to read; access only changes through the system
                // dialog (`requestAccess` refreshes) or a trip to Settings (the scene changes).
                while scenePhase == .active, !Task.isCancelled {
                    calendar.refresh()
                    guard calendar.polls else { return }
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            .onChange(of: scenePhase) { _, phase in if phase == .active { today = Date() } }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in today = Date() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                today = Date()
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
                    .accessibilityLabel("New meeting")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        onOpenSettings()
                    } label: {
                        Image(systemName: "gearshape")
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .navigationDestination(for: String.self) { id in
                if let meeting = companion.meeting(id: id) {
                    // The row grows into its page. Reduce Motion keeps the system's plain push.
                    if reduceMotion {
                        TellMeetingDetailView(meeting: meeting, companion: companion)
                    } else {
                        TellMeetingDetailView(meeting: meeting, companion: companion)
                            .navigationTransition(.zoom(sourceID: id, in: meetingZoom))
                    }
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

private struct CalendarPoll: Equatable {
    let active: Bool
    let access: TellCalendarMonitor.Access
}

/// Meetings grouped by calendar day without a clock: the relative „Heute/Gestern/Morgen“
/// title comes from the view's `today`, which changes only with the day.
private struct TellMeetingDaySection: Identifiable {
    let day: Date
    let items: [TellMeeting]
    var id: Date { day }

    static func make(_ meetings: [TellMeeting], calendar: Calendar = .current) -> [Self] {
        let byDay = Dictionary(grouping: meetings) { calendar.startOfDay(for: $0.start) }
        return byDay.keys.sorted(by: >).map { Self(day: $0, items: byDay[$0] ?? []) }
    }
}

/// Crisp, minimal Meeting Capture & Move 37 Warm-Buffer card at the top of `TellMeetingsView`.
/// Strictly adaptive Light/Dark with Signal Vermilion reserved for active recording/audio state.
private struct TellMeetingCaptureCard: View {
    @Bindable var dictation: DictationController
    @Bindable var recorder: TellMeetingRecorder
    let calendar: TellCalendarMonitor
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var copiedNotice = false
    @State private var isRetryingUnsaved = false

    /// Side by side; at accessibility sizes the action goes under its text, so no word breaks.
    private var rowLayout: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
    }

    var body: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 12) {
                // Before: everything to prepare. During: only the recording and its controls, nothing else asks.
                if recorder.isMeetingActive {
                    activeCaptureContent
                } else {
                    idleCaptureContent
                    calendarRow
                }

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
                Text(isRetryingUnsaved ? String(localized: "Saving") : String(localized: "Save again"))
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(HexTheme.textContrast)
            .padding(.horizontal, 14)
            .frame(minWidth: 44, minHeight: 44)
            .background(HexTheme.bgContrast, in: Capsule())
            .contentShape(Rectangle())
            .opacity(isRetryingUnsaved ? 0.6 : 1)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .disabled(isRetryingUnsaved)
        .accessibilityIdentifier("retry-unsaved-meetings-button")
    }

    /// Takes title and participants over from the calendar. Never starts a recording.
    @ViewBuilder
    private var calendarRow: some View {
        if let event = calendar.suggestion {
            let isApplied = recorder.prefill?.id == event.id
            rowLayout {
                Image(systemName: "calendar")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(HexTheme.textMuted)
                VStack(alignment: .leading, spacing: 1) {
                    Text(event.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)
                    Text(([event.start.formatted(date: .omitted, time: .shortened), TellMeetingPeople.summary(event.people)].compactMap { $0 }).joined(separator: ", "))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(HexTheme.textMuted)
                }
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 4) }
                calendarButton(isApplied ? String(localized: "Applied") : String(localized: "Use")) {
                    recorder.prefill = isApplied ? nil : event
                }
                .accessibilityIdentifier("meeting-calendar-prefill")
            }
        } else if calendar.access == .undecided, !recorder.isMeetingActive {
            extraRow(
                icon: "calendar",
                text: String(localized: "Titles from your calendar"),
                action: String(localized: "Connect"),
                identifier: "meeting-calendar-connect"
            ) {
                Task { await calendar.requestAccess() }
            }
        }
    }

    /// A quiet capsule at the end of an extra row: clearly a button at every text size, while the
    /// card's one dark action stays „Start“.
    private func calendarButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HexTheme.textBase)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(HexTheme.surfaceMuted, in: Capsule())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
    }

    /// An extra under the card's main action: icon, one line of plain words, a quiet capsule.
    private func extraRow(
        icon: String, text: String, action: String, identifier: String, perform: @escaping () -> Void
    ) -> some View {
        rowLayout {
            if !typeSize.isAccessibilitySize {
                Image(systemName: icon)
                    .font(.subheadline)
                    .foregroundStyle(HexTheme.textMuted)
                    .frame(width: 20)
                    .accessibilityHidden(true)
            }
            // A short line beside its capsule. It wraps to a second line rather than end in „…“;
            // accessibility sizes may take all the lines they need.
            Text(text)
                .font(.subheadline)
                .foregroundStyle(HexTheme.textMuted)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            calendarButton(action, action: perform)
                .accessibilityIdentifier(identifier)
        }
    }

    /// What the Standard/Local choice does, in one line that changes with it. Standard meetings go
    /// into the encrypted device sync (`TellSyncController.syncNow`); Local ones never do and are
    /// kept out of backups (`TellMeetingStore`).
    private var privacyExplanation: String {
        recorder.isLocalOnly
            ? String(localized: "Stays on this iPhone only. No sync, no backup.")
            : String(localized: "Syncs encrypted with your paired devices.")
    }

    private var retentionHours: Int {
        let profile: MeetingPrivacyProfile = recorder.isLocalOnly && recorder.localLabel.lowercased().contains("point") ? .point : .kunde
        return Int(profile.capabilities.audioRetention / 3600)
    }

    private var idleCaptureContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            rowLayout {
                if recorder.isLocalOnly {
                    TextField("Name", text: $recorder.localLabel)
                        .font(.body.weight(.medium))
                        .foregroundStyle(HexTheme.textBase)
                        .submitLabel(.done)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .accessibilityLabel("Name of the local meeting")
                        .accessibilityIdentifier("meeting-local-label")
                } else {
                    Text(recorder.prefill?.title ?? String(localized: "Record meeting"))
                        .font(.body.weight(.medium))
                        .foregroundStyle(HexTheme.textBase)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Button {
                    _ = recorder.startMeeting()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.fill")
                            .font(.footnote.weight(.semibold))
                        Text("Start")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(HexTheme.textContrast)
                    .padding(.horizontal, 16)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(HexTheme.bgContrast, in: Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .accessibilityLabel("Start meeting")
            }

            // 1-Lock Privacy selector: Standard vs. Lokal (POINT / Kunde)
            VStack(alignment: .leading, spacing: 8) {
                Picker("Privacy level", selection: $recorder.isLocalOnly) {
                    Text("Standard").tag(false)
                    Label("Local", systemImage: "lock.fill").tag(true)
                }
                .pickerStyle(.segmented)

                Text(privacyExplanation)
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .accessibilityIdentifier("meeting-privacy-explanation")
                Text("After a complete transcript is saved, Tell deletes the audio when you reopen the app after \(retentionHours) hours. Recordings with unresolved errors stay on this iPhone for recovery.")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if recorder.isLocalOnly {
                extraRow(
                    icon: "lock.fill",
                    text: String(localized: "Tell participants"),
                    action: copiedNotice ? String(localized: "Copied") : String(localized: "Copy notice"),
                    identifier: "meeting-copy-201-notice"
                ) {
                    UIPasteboard.general.string = "Ich würde das Gespräch gern mit diesem iPhone aufnehmen und mitschreiben. Alles bleibt lokal. Nach vollständiger Transkription löscht Tell die Aufnahme nach \(retentionHours) Stunden beim nächsten Öffnen. Bei Aufnahmefehlern bleibt sie zur Wiederherstellung auf diesem iPhone. Ist das für dich in Ordnung?"
                    copiedNotice = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedNotice = false
                    }
                }
            }

            // Move 37 visible Warm-Buffer state (`D-009`): strictly RAM-only until Meeting is tapped.
            // Meetings start "from now" by default. Keeping the minute before is a separate,
            // conscious one-shot choice that names the real buffered duration.
            if recorder.isWarmArmed {
                Toggle(isOn: $recorder.includesPreRoll) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: String(localized: "Lead-in · %lld seconds available"), recorder.bufferedPreRollSeconds))
                            .font(.subheadline)
                            .foregroundStyle(HexTheme.textBase)
                            .monospacedDigit()
                        Text("Off: the recording starts now.")
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .tint(nil)
                .disabled(recorder.bufferedPreRollSeconds == 0)
                .frame(minHeight: 44)
                .accessibilityIdentifier("meeting-preroll-toggle")
            } else if dictation.keyboardSessionEnabled {
                HStack(spacing: 10) {
                    if !typeSize.isAccessibilitySize {
                        Image(systemName: "bolt.fill")
                            .font(.footnote)
                            .frame(width: 20)
                            .accessibilityHidden(true)
                    }
                    Text("Recording starts now. A lead-in becomes available while Tell stays ready.")
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
                .frame(minHeight: 28)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("meeting-preroll-status")
            } else {
                extraRow(
                    icon: "bolt.fill",
                    text: String(localized: "Keep a 60 s lead-in ready"),
                    action: String(localized: "Turn on"),
                    identifier: "meeting-preroll-on"
                ) {
                    dictation.toggleWarmSession()
                }
            }
        }
    }

    private var activeCaptureContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                TellMarkView(
                    size: 12,
                    color: HexTheme.textBase,
                    coreColor: recorder.isPaused ? nil : recorder.isInterrupted ? Color.orange : HexTheme.warmMic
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
                        Label("Local", systemImage: "lock")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(HexTheme.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(HexTheme.surfaceSubtle, in: Capsule())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                }
            }

            HStack(spacing: 6) {
                Text(captureStatus)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(recorder.isInterrupted ? HexTheme.danger : HexTheme.textMuted)

                if recorder.markers.highlightCount > 0 {
                    Text(String(format: String(localized: "· %lld Marker"), Int64(recorder.markers.highlightCount)))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(HexTheme.textMuted)
                }
            }

            captureActions
        }
    }

    private var captureStatus: String {
        if recorder.isPaused { return String(localized: "Paused") }
        return recorder.isInterrupted ? String(localized: "Recording paused") : String(localized: "Recording in progress")
    }

    @ViewBuilder
    private var captureActions: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        let buttons = layout {
            if recorder.isRecording {
                CaptureButton(title: String(localized: "Marker"), symbol: "bookmark.fill") { recorder.addMarker() }
                    .accessibilityIdentifier("meeting-marker-button")
                CaptureButton(title: String(localized: "Pause"), symbol: "pause.fill") { recorder.pauseMeeting() }
                    .accessibilityIdentifier("meeting-pause-button")
            } else {
                CaptureButton(
                    title: recorder.isPaused ? String(localized: "Resume") : String(localized: "Continue"),
                    symbol: "play.fill",
                    fill: HexTheme.bgContrast,
                    text: HexTheme.textContrast
                ) { recorder.resumeMeeting() }
                    .accessibilityIdentifier("meeting-resume-button")
            }

            // Signal Vermilion belongs to the running recording.
            CaptureButton(
                title: String(localized: "Stop"),
                fill: recorder.isRecording ? HexTheme.signalVermilionFill : nil,
                text: recorder.isRecording ? .white : HexTheme.textBase
            ) { Task { await recorder.stopMeeting() } }
                .accessibilityIdentifier("meeting-stop-button")
        }
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: 8) { buttons }
        } else {
            buttons
        }
    }
}

/// A control of the running meeting in native Liquid Glass, filled only for the action that matters now.
private struct CaptureButton: View {
    let title: String
    var symbol: String?
    var fill: Color?
    var text = HexTheme.textBase
    let action: () -> Void

    var body: some View {
        let button = Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title)
            }
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(text)
            .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonBorderShape(.capsule)
        if #available(iOS 26, *) {
            if let fill {
                button.buttonStyle(.glassProminent).tint(fill)
            } else {
                button.buttonStyle(.glass)
            }
        } else if let fill {
            button.buttonStyle(.borderedProminent).tint(fill)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}

private struct TellNextMeetingRow: View {
    let meeting: TellMeeting

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(meeting.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(HexTheme.textBase)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    Text(meeting.start.formatted(date: .omitted, time: .shortened))
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(HexTheme.textBase)
                        .fixedSize()
                    TellPrivacyBadge(meeting: meeting)
                        .fixedSize()
                    if !meeting.subtitle.isEmpty {
                        Text(meeting.subtitle)
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(HexTheme.textFaint)
                .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }
}

struct TellMeetingRow: View {
    let meeting: TellMeeting

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(meeting.title)
                .font(.body.weight(.medium))
                .foregroundStyle(HexTheme.textBase)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                TellPrivacyBadge(meeting: meeting)
                    .fixedSize()
                let markers = meeting.markers.highlightCount
                let meta = [
                    meeting.start.formatted(date: .omitted, time: .shortened),
                    markers == 0 ? nil : (
                        markers == 1
                            ? String(localized: "1 marker")
                            : String(format: String(localized: "%lld markers"), Int64(markers))
                    ),
                    meeting.subtitle.isEmpty ? nil : meeting.subtitle,
                ]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                Text(meta)
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                if let duration = meeting.durationText {
                    Text(duration)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(HexTheme.textMuted)
                        .fixedSize()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }
}

/// Only the exception gets a mark: a lock and the label for a `Lokal` meeting. Standard is the normal case.
struct TellPrivacyBadge: View {
    let meeting: TellMeeting

    var body: some View {
        if meeting.isLocalOnly {
            HStack(spacing: 3) {
                Image(systemName: "lock.fill")
                    .font(.caption2.weight(.semibold))
                Text(TellMeeting.plainLocalLabel(meeting.localLabel) ?? String(localized: "Local"))
                    .font(.footnote.weight(.medium))
            }
            .foregroundStyle(HexTheme.textBase)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(meeting.privacyDisplayLabel)
        }
    }
}

struct TellMeetingDetailView: View {
    enum SectionTab: String, CaseIterable, Identifiable, Equatable {
        case notes = "notizen"
        case transcript = "transkript"
        var id: Self { self }

        var title: String {
            switch self {
            case .notes: String(localized: "Notes")
            case .transcript: String(localized: "Transcript")
            }
        }
    }

    let meeting: TellMeeting
    let companion: TellCompanionStore
    /// The transcript turn a search hit landed on, scrolled to and highlighted on arrival.
    let focusTurnID: String?
    @State private var tab: SectionTab
    /// The transcript turn a search hit or a tapped time marker points at.
    @State private var highlightedTurnID: String?
    @State private var showLockAlert = false
    @State private var customLockLabel = ""
    @State private var summaryFoundNothing = false
    @State private var confirmsRelease = false
    @State private var releaseFailed = false
    @State private var lockFailed = false
    @State private var confirmsDelete = false
    @State private var deleteFailed = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(meeting: TellMeeting, companion: TellCompanionStore, focusTurnID: String? = nil) {
        self.meeting = meeting
        self.companion = companion
        self.focusTurnID = focusTurnID
        _tab = State(initialValue: Self.initialTab(focusTurnID: focusTurnID, meeting: meeting))
        _highlightedTurnID = State(initialValue: focusTurnID)
    }

    /// A search hit opens the transcript. A recorded meeting without notes or summary opens its
    /// transcript too, so nobody lands on an empty notes page in front of the actual words.
    static func initialTab(focusTurnID: String?, meeting: TellMeeting? = nil) -> SectionTab {
        if focusTurnID != nil { return .transcript }
        if let meeting, !meeting.transcript.isEmpty, meeting.notes.isEmpty, meeting.summary == nil {
            return .transcript
        }
        return .notes
    }

    /// The transcript turn a time marker jumps to: the last turn that starts at or before the marker.
    static func turnID(for marker: TellMeetingMarker, in transcript: [TellTranscriptTurn]) -> String? {
        var best: TellTranscriptTurn?
        for turn in transcript {
            if TellMeetingMarker.seconds(fromTimestamp: turn.timestamp) <= marker.offsetSeconds + 0.5 {
                best = turn
            } else {
                break
            }
        }
        return (best ?? transcript.first)?.id
    }

    private var current: TellMeeting {
        companion.meeting(id: meeting.id) ?? meeting
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(current.title)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(HexTheme.textBase)

                    if current.isLocalOnly || current.includedPreRollSeconds > 0 {
                        HStack(spacing: 8) {
                            TellPrivacyBadge(meeting: current)
                            if current.includedPreRollSeconds > 0 {
                                Text(String(
                                    format: String(localized: "Includes %lld s before the start"),
                                    Int64(current.includedPreRollSeconds)
                                ))
                                .font(.footnote)
                                .foregroundStyle(HexTheme.textMuted)
                            }
                        }
                    }

                    Text(metaLine)
                        .font(.subheadline)
                        .foregroundStyle(HexTheme.textMuted)

                    if current.isLocalOnly {
                        Text("Stays only on this iPhone, without sync or network.")
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                    }

                    if companion.canReleaseRecoveredLock(current) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Tell locked this meeting locally after a crash as a precaution. If it wasn't confidential, you can make it available for sync again.")
                                .font(.footnote)
                                .foregroundStyle(HexTheme.textMuted)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                confirmsRelease = true
                            } label: {
                                Text("Make available for sync")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(HexTheme.textBase)
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                    .background(HexTheme.surfaceMuted, in: Capsule())
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contentShape(Rectangle())
                            .accessibilityIdentifier("meeting-release-recovered")
                        }
                        .padding(.top, 4)
                    }
                }

                if !current.transcript.isEmpty {
                    Picker("View", selection: $tab) {
                        ForEach(SectionTab.allCases) { item in
                            Text(item.title).tag(item)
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
        .task(id: highlightedTurnID) {
            guard let highlightedTurnID else { return }
            if tab != .transcript { tab = .transcript }
            // Let the transcript rows lay out before scrolling to the matched turn.
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                proxy.scrollTo(highlightedTurnID, anchor: .center)
            }
        }
        }
        .background(HexTheme.bgDeep.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !current.isLocalOnly {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showLockAlert = true
                    } label: {
                        Label("Lock as Local", systemImage: "lock")
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) {
                    confirmsDelete = true
                } label: {
                    Label("Delete meeting", systemImage: "trash")
                }
                .accessibilityIdentifier("meeting-delete")
            }
        }
        .alert("Delete meeting?", isPresented: $confirmsDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                if companion.deleteMeeting(id: meeting.id) { dismiss() } else { deleteFailed = true }
            }
        } message: {
            Text("The recording, transcript and notes will be deleted. This can't be undone.")
        }
        .alert("Couldn't delete the recording. Try again.", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert("Make available for sync?", isPresented: $confirmsRelease) {
            Button("Cancel", role: .cancel) {}
            Button("Make available") {
                releaseFailed = !companion.releaseRecoveredLock(id: current.id)
            }
        } message: {
            Text("The meeting will then sync encrypted with your paired devices.")
        }
        .alert("Couldn't save the release. The meeting stays local.", isPresented: $releaseFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert("Lock as Local", isPresented: $showLockAlert) {
            TextField("Label (e.g. Customer, Internal)", text: $customLockLabel)
            Button("Cancel", role: .cancel) {}
            Button("Lock") {
                lockFailed = !companion.lockMeeting(id: current.id, label: customLockLabel)
            }
        } message: {
            Text("Once marked Local, this meeting never leaves the iPhone.")
        }
        .alert("Couldn't save the lock. The meeting is unchanged, please try again.", isPresented: $lockFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private var metaLine: String {
        [
            current.start.formatted(date: .abbreviated, time: .shortened),
            current.durationText,
            TellMeetingPeople.summary(current.people),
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
                    summaryGroup(String(localized: "Decisions"), summary.decisions)
                    summaryGroup(String(localized: "Open"), summary.todos)
                    summaryGroup(String(localized: "Discussed"), summary.points)
                    SettingsDivider(leading: 0)
                    HStack(spacing: 10) {
                        Text("Created locally on this iPhone")
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                        Spacer(minLength: 8)
                        Button {
                            Task { summaryFoundNothing = await companion.summarize(id: current.id) == .tooShort }
                        } label: {
                            Text(companion.summarizingMeetingIDs.contains(current.id) ? String(localized: "Creating…") : String(localized: "Create again"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(HexTheme.textBase)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(HexTheme.surfaceMuted, in: Capsule())
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contentShape(Rectangle())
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
                        Text(isRunning ? String(localized: "Summarizing") : String(localized: "Summarize"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(HexTheme.textBase)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
                    .background(HexTheme.surfaceMuted, in: Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .disabled(isRunning)
                .accessibilityIdentifier("meeting-summarize")

                if let error = companion.summaryErrors[current.id], !isRunning {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(HexTheme.danger)
                        .padding(.leading, 4)
                        .accessibilityIdentifier("meeting-summary-error")
                } else if summaryFoundNothing, !isRunning {
                    Text("The transcript is too short for a summary.")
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
                            .meetingSelection(allowed: companion.meeting(id: current.id)?.isLocalOnly == false)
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
                    Text("No notes yet.")
                        .font(.body)
                        .foregroundStyle(HexTheme.textMuted)
                } else {
                    ForEach(Array(current.notes.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            TellMarkView(size: 8, color: HexTheme.textMuted)
                            Text(line)
                                .font(.body)
                                .foregroundStyle(HexTheme.textBase)
                                .meetingSelection(allowed: companion.meeting(id: current.id)?.isLocalOnly == false)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }

        if !current.markers.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Time markers")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(HexTheme.textMuted)
                    .padding(.leading, 4)

                SettingsCard {
                    ForEach(Array(current.markers.enumerated()), id: \.element.id) { index, marker in
                        if index > 0 { SettingsDivider() }
                        let target = Self.turnID(for: marker, in: current.transcript)
                        Button {
                            highlightedTurnID = target
                        } label: {
                        HStack(spacing: 10) {
                            Image(systemName: markerIcon(for: marker))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(marker.timelineMarker.kind == .gap ? HexTheme.danger : HexTheme.textMuted)
                                .frame(width: 18)
                            Text(marker.formattedTimestamp)
                                .font(.footnote.weight(.semibold).monospacedDigit())
                                .foregroundStyle(HexTheme.textMuted)
                                .frame(minWidth: 44, alignment: .leading)
                            Text(marker.label)
                                .font(.body)
                                .foregroundStyle(HexTheme.textBase)
                            Spacer(minLength: 4)
                            if target != nil {
                                Image(systemName: "text.line.first.and.arrowtriangle.forward")
                                    .font(.footnote)
                                    .foregroundStyle(HexTheme.textMuted)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(target == nil)
                        .accessibilityHint(target == nil ? "" : String(localized: "Jumps to this point in the transcript"))
                        .accessibilityIdentifier("meeting-marker-\(marker.id)")
                    }
                }
            }
        }

        if !current.quotes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Quote evidence")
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
                                .meetingSelection(allowed: companion.meeting(id: current.id)?.isLocalOnly == false)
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

    private func markerIcon(for marker: TellMeetingMarker) -> String {
        switch marker.kind {
        case .highlight: "bookmark.fill"
        case .interrupted: marker.timelineMarker.isPause ? "pause.fill" : "phone.down.fill"
        case .resumed: "play.fill"
        }
    }

    /// What follows a pause reads as a new part of the same meeting.
    private func pauseRow(_ pause: String) -> some View {
        Label {
            Text("Paused") + Text(verbatim: " \(pause)")
        } icon: {
            Image(systemName: "pause.fill")
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(HexTheme.textMuted)
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("meeting-pause-row")
    }

    private var transcriptContent: some View {
        SettingsCard {
            LazyVStack(alignment: .leading, spacing: 0) {
                let firstID = current.transcript.first?.id
                let pauses = current.pausesBeforeTurns
                ForEach(current.transcript) { turn in
                    if turn.id != firstID { SettingsDivider() }
                    if let pause = pauses[turn.id] { pauseRow(pause) }
                    let focused = turn.id == highlightedTurnID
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
                        // Only the focused turn builds a selection view; every turn offers a
                        // compact Copy action without a text-selection view per transcript row.
                        if focused {
                            Text(turn.text)
                                .font(.body)
                                .foregroundStyle(HexTheme.textBase)
                                .meetingSelection(allowed: companion.meeting(id: current.id)?.isLocalOnly == false)
                        } else {
                            Text(turn.text)
                                .font(.body)
                                .foregroundStyle(HexTheme.textBase)
                        }
                    }
                    .padding(16)
                    .background(
                        focused ? HexTheme.warmMic.opacity(0.16) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(focused ? HexTheme.warmMic.opacity(0.45) : Color.clear, lineWidth: 1)
                    )
                    .contextMenu {
                        if !current.isLocalOnly {
                            Button("Copy", systemImage: "doc.on.doc") {
                                guard let text = companion.clipboardText(meetingID: meeting.id, turn: turn) else { return }
                                UIPasteboard.general.string = text
                                KeyboardClipboardTracker().markOwnedCopy()
                            }
                        }
                    }
                    .id(turn.id)
                    .accessibilityIdentifier("meeting-turn-\(turn.id)")
                }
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
                    TextField("Title", text: $title)
                }
                Section("Privacy level") {
                    Picker("Mode", selection: $isLocalOnly) {
                        Text("Standard").tag(false)
                        Label("Local", systemImage: "lock.fill").tag(true)
                    }
                    .pickerStyle(.segmented)

                    if isLocalOnly {
                        TextField("Label (e.g. Customer, Internal)", text: $localLabel)
                        Text("Stays on this iPhone without device sync.")
                            .font(.footnote)
                            .foregroundStyle(HexTheme.textMuted)
                    }
                }
                Section("Notes") {
                    TextEditor(text: $notesText)
                        .frame(minHeight: 110)
                }
            }
            .navigationTitle("New meeting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let lines = notesText
                            .split(whereSeparator: \.isNewline)
                            .map { String($0).trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        let meeting = TellMeeting(
                            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                            start: Date(),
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

private extension View {
    @ViewBuilder func meetingSelection(allowed: Bool) -> some View {
        if allowed { textSelection(.enabled) } else { textSelection(.disabled) }
    }
}

/// A meeting's people for one line: a calendar invite with 30 names stays a line, not a paragraph.
enum TellMeetingPeople {
    static let shown = 3

    /// „Anna, Ben, Carla +4“, or nil without anyone. Names only: addresses never show here.
    static func summary(_ people: [String]) -> String? {
        let names = people.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.contains("@") }
        guard !names.isEmpty else { return nil }
        let head = names.prefix(shown).joined(separator: ", ")
        return names.count > shown ? "\(head) +\(names.count - shown)" : head
    }
}
