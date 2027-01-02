import AppKit
import SwiftUI
import TellCore
import TellMeetings
import TellMCP

// Meeting-Dokument (T4): eine zentrierte Spalte (höchstens 600 pt), oben genau eine Kopfzeile und eine Metazeile,
// unten der zuletzt gehörte Satz. Das Transkript liegt auf Abruf in der rechten Schublade (300 pt). Derselbe Kopf
// vor, während und nach dem Call: der Titel steht immer an derselben Stelle (Zurück-Pfeil außerhalb der Spalte).

/// Maße des Meeting-Dokuments. Eigene Tokens, bis sie nach `DesignTokens` wandern.
enum MeetingLayout {
    /// Fenster-Inhalt, mit dem das Dokument rechnet
    static let window = CGSize(width: 980, height: 640)
    static let columnMax: CGFloat = 600
    static let drawerWidth: CGFloat = 300
    /// Zeitspalte links in der Spalte
    static let gutter: CGFloat = 56
    static let margin: CGFloat = 40
    /// Kopf unter der transparenten Titelleiste (Ampel-Knöpfe)
    static let headerTop: CGFloat = 34
    static let titleRow: CGFloat = 32
    static let metaRow: CGFloat = 20
    static let footerHeight: CGFloat = 28
    /// Zurück-Pfeil: feste Breite links außerhalb der Spalte
    static let backSlot: CGFloat = 28

    static func columnWidth(available: CGFloat) -> CGFloat { max(300, min(columnMax, available - 2 * margin)) }

    /// Zahl und Einheit bleiben zusammen („15 €“ bricht nie um). Gleiche Länge, Link-Bereiche bleiben gültig.
    static func keepUnits(_ s: String) -> String {
        s.replacingOccurrences(of: #"(\d) (€|%|Uhr|Euro|Prozent|Minuten|Stunden|Wochen|Tage)"#, with: "$1\u{00A0}$2", options: .regularExpression)
    }
}

extension DS {
    /// Schrift und Rhythmus im Meeting-Dokument
    enum MeetingText {
            static let meta = Font.system(size: 12)
        static var noteNS: NSFont { NSFont.systemFont(ofSize: 15, weight: .medium) }
        static var claimNS: NSFont { NSFont.systemFont(ofSize: 14) }
        static var stampNS: NSFont { NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular) }
        static let noteLineHeight: CGFloat = 22
        static let claimLineHeight: CGFloat = 21
        /// Ergänzung: Primärfarbe bei 72 % (Lesetext, nicht abgedimmt)
        static let claimOpacity = 0.72
        static let inBlock: CGFloat = 6
        static let betweenBlocks: CGFloat = 20

        /// SwiftUI-Zeilenabstand für eine feste Zeilenhöhe
        static func lineSpacing(_ font: NSFont, lineHeight: CGFloat) -> CGFloat {
            max(0, lineHeight - NSLayoutManager().defaultLineHeight(for: font))
        }
    }
}

struct MeetingDocumentView: View {
    @ObservedObject var state: AppState
    @ObservedObject var meetings: MeetingsController
    @State private var askConsent = false

    var body: some View {
        GeometryReader { geo in
            // In der Hauptansicht kostet die Seitenleiste bereits 200 pt. Beide Dokumente
            // brauchen Platz, und Stoppen muss auch bei offenem Transkript erreichbar bleiben.
            let sideBySide = geo.size.width >= MeetingLayout.drawerWidth + MainWindowController.minSize.width - DS.sidebarWidth
            let reserved = sideBySide && meetings.drawer != nil ? MeetingLayout.drawerWidth + 1 : 0
            let available = geo.size.width - reserved
            let layout = sideBySide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                document(column: MeetingLayout.columnWidth(available: available))
                    .frame(width: available)
                    .frame(maxHeight: .infinity)
                if let kind = meetings.drawer {
                    Rectangle().fill(DS.hairline)
                        .frame(width: sideBySide ? 1 : nil, height: sideBySide ? nil : 1)
                    MeetingDrawerView(meetings: meetings, kind: kind, below: !sideBySide)
                        .frame(width: sideBySide ? MeetingLayout.drawerWidth : nil,
                               height: sideBySide ? nil : geo.size.height * 0.43)
                        .transition(DS.reducedMotion ? .opacity : .move(edge: sideBySide ? .trailing : .bottom).combined(with: .opacity))
                }
            }
        }
        .background(DS.card)
        .background(DS.canvas)
        .animation(DS.Motion.respecting(DS.Motion.gentle), value: meetings.drawer)
        .confirmationDialog("Haben alle zugestimmt?", isPresented: $askConsent, titleVisibility: .visible) {
            Button("Ja, im Chat") { meetings.start(consentChannel: .chat) }
            Button("Ja, mündlich") { meetings.start(consentChannel: .verbal) }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text(meetings.mode.recordsVideo
                 ? "Mit Bild und Ton liegt das Video \(meetings.meeting?.videoRetentionDays ?? MeetingVideo.defaultRetentionDays) Tage auf diesem Mac, dann löscht Tell es. Es geht nie in eine Cloud."
                 : "Mit Audio liegt der Ton bis zur Löschfrist des Profils auf diesem Mac.")
        }
    }

    private func document(column: CGFloat) -> some View {
        VStack(spacing: 0) {
            MeetingHeaderView(state: state, meetings: meetings, askConsent: $askConsent)
                .frame(width: column)
            MeetingNoticeArea(state: state, meetings: meetings)
                .frame(width: column)
            MeetingVideoRow(meetings: meetings)
                .frame(width: column)
            MeetingVideoCard(state: state, meetings: meetings)
                .frame(width: column)
            if meetings.isFinished, let meeting = meetings.meeting {
                MeetingDetailsView(meetings: meetings, meeting: meeting)
                    .frame(width: column)
                    .id(meeting.id)
            }
            content
                .frame(width: column)
                .frame(maxHeight: .infinity)
            MeetingFooter(meetings: meetings)
                .frame(width: column)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var content: some View {
        if meetings.isFinished && meetings.tab == .enhanced {
            MeetingEnhancedView(meetings: meetings)
        } else {
            MeetingNotesEditor(meetings: meetings, showStamps: meetings.isActive || meetings.isFinished,
                               stampsOnHover: meetings.isActive)
        }
    }
}

// MARK: - Kopf

/// Genau eine Kopfzeile (Titel, zwei Mini-Pegel, Signet, Uhr, ein Primär-Knopf) und eine Metazeile.
struct MeetingHeaderView: View {
    @ObservedObject var state: AppState
    @ObservedObject var meetings: MeetingsController
    @Binding var askConsent: Bool
    @FocusState private var editingTitle: Bool

    static let rowGap: CGFloat = 2
    static let bottom: CGFloat = 16
    /// Höhe des ganzen Kopfs: Kopfzeile, Metazeile, sonst nichts
    static let height = MeetingLayout.headerTop + MeetingLayout.titleRow + rowGap + MeetingLayout.metaRow + bottom

    var body: some View {
        VStack(alignment: .leading, spacing: Self.rowGap) {
            titleRow.frame(height: MeetingLayout.titleRow)
            MeetingMetaRow(meetings: meetings).frame(height: MeetingLayout.metaRow)
        }
        .padding(.top, MeetingLayout.headerTop)
        .padding(.bottom, Self.bottom)
    }

    private var titleRow: some View {
        let title = meetings.meeting?.title ?? ""
        return HStack(spacing: DS.searchInset) {
            if meetings.profile.isLocalOnly {
                Text(title.isEmpty ? "Ohne Titel" : title)
                    .font(DS.Typo.pageTitle).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // NSTextField schneidet sonst mitten im Buchstaben ab. Zum Bearbeiten bleibt
                // das native Feld mit unverändertem Fokus, Auswahl und vollem Text erhalten.
                TextField("", text: Binding(get: { meetings.meeting?.title ?? "" }, set: meetings.setTitle))
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .focused($editingTitle)
                    .foregroundStyle(editingTitle ? Color.primary : Color.clear)
                    .overlay(alignment: .leading) {
                        if !editingTitle {
                            Text(title.isEmpty ? "Ohne Titel" : title)
                                .foregroundStyle(title.isEmpty ? DS.detail : Color.primary)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .font(DS.Typo.pageTitle)
                    .tracking(-0.2)
                    .lineLimit(1)
                    .help(title.isEmpty ? "Meeting benennen" : title)
                    .accessibilityLabel("Meeting-Titel")
            }
            if meetings.isActive {
                live
                pauseButton
            }
            primary
        }
        // außerhalb der Spalte und ohne eigene Breite: der Titel springt nie
        .overlay(alignment: .leading) {
            if !meetings.isActive {
                IconButton(systemImage: "chevron.left", label: "Alle Meetings", help: "Alle Meetings") { meetings.showList() }
                    .frame(width: MeetingLayout.backSlot)
                    .offset(x: -(MeetingLayout.backSlot + 10))
            }
        }
    }

    /// Zwei Spuren, Signet und Uhr. In der Pause „Pausiert“ und die stehende Uhr.
    private var live: some View {
        HStack(spacing: 14) {
            if meetings.videoState.isRecording { RecVideoBadge() }
            if meetings.isRecording {
                HStack(spacing: 12) {
                    MeetingLevelMeter(label: "Du", level: meetings.micLevel, warn: meetings.micHealth.isProblem, now: meetings.monotonic)
                    MeetingLevelMeter(label: "Gegenüber", level: meetings.systemLevel, warn: meetings.systemLevelWarning, now: meetings.monotonic)
                }
            }
            HStack(spacing: 6) {
                if meetings.isPaused {
                    Text("Pausiert").fixedSize().accessibilityHidden(true)
                } else {
                    let live = meetings.liveSignal && !meetings.finishing
                    TimelineView(.animation(minimumInterval: 1 / MeetingLevelMeter.fps, paused: !live)) { _ in
                        let t = meetings.monotonic()
                        MeetingHeaderMark(isLive: live, level: max(meetings.micLevel.perceptual(now: t), meetings.systemLevel.perceptual(now: t)))
                    }
                }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(MeetingTime.label(meetings.recorded))
                        .monospacedDigit()
                        .fixedSize()
                        .foregroundStyle(DS.detail)
                        .contentTransition(.identity)   // s. `PillContent.timerText`
                        .accessibilityLabel("Aufnahme \(meetings.isPaused ? "pausiert" : "läuft"), \(MeetingTime.label(meetings.recorded))")
                }
            }
            .font(.system(size: 12.5, weight: .medium))
        }
        .transition(.opacity)
    }

    private var pauseButton: some View {
        Button(meetings.isPaused ? "Fortsetzen" : "Pausieren") {
            if meetings.isPaused { meetings.resume() } else { Task { await meetings.pause() } }
        }
        .buttonStyle(TellSecondaryButtonStyle(height: 30))
        .frame(minWidth: 88)
        .disabled(meetings.pausing || meetings.finishing)
        .help(meetings.isPaused ? "Im selben Meeting weiter mitschreiben" : "Mikrofon und Systemton ausschalten, das Meeting bleibt offen")
        .accessibilityIdentifier(meetings.isPaused ? "tell.meetings.resume" : "tell.meetings.pause")
    }

    @ViewBuilder private var primary: some View {
        // offene Follow-up-Schublade: dort ist `In Mail öffnen` der einzige Primär-Knopf
        if meetings.drawer == .followUp {
            primaryButton.buttonStyle(TellSecondaryButtonStyle(height: 30))
        } else {
            primaryButton.buttonStyle(TellPrimaryButtonStyle())
        }
    }

    private var primaryButton: some View {
        Button(meetings.primaryTitle) {
            if meetings.isActive {
                Task { await meetings.stop() }
            } else if meetings.isFinished {
                if meetings.drawer == .followUp { meetings.drawer = nil } else { Task { await meetings.showFollowUp() } }
            } else if meetings.mode.keepsAudio {
                askConsent = true
            } else {
                meetings.start()
            }
        }
        .frame(minWidth: 96)
        .disabled(meetings.finishing || (!meetings.isActive && !meetings.isFinished && !state.sttReady && !state.preparingLocalSpeechModel && !state.previewMeetings)
                  || (meetings.isFinished && (!meetings.canExport || (meetings.summary == nil && meetings.summarizing))))
        .help(help)
    }

    private var help: String {
        if meetings.isActive { return "Aufnahme beenden, Tell ergänzt danach deine Notizen" }
        if meetings.isFinished { return "Mail-Entwurf mit Beschlüssen und Zusagen, Tell sendet nichts" }
        return state.sttReady || state.preparingLocalSpeechModel || state.previewMeetings ? "Mitschreiben starten" : "Das Sprachmodell fehlt noch."
    }
}

/// Metazeile: eine Zeile Wörter (Dauer, Profil mit Menü, Zustand nur wenn es einen gibt), rechts eine ruhige Aktion.
struct MeetingMetaRow: View {
    @ObservedObject var meetings: MeetingsController
    @State private var copied = false
    @State private var marked = false
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let meta = meetings.meta
            HStack(spacing: 0) {
                if let d = meta.duration { Text("\(d), ").monospacedDigit() }
                profileMenu(meta.profile)
                if let s = meta.status {
                    Text(", ")
                    Text(s).foregroundStyle(meta.warns ? DS.warning : DS.detail)
                }
                Spacer(minLength: 16)
                trailing
            }
            .font(DS.MeetingText.meta)
            .foregroundStyle(DS.detail)
            .lineLimit(1)
        }
    }

    private func profileMenu(_ words: String) -> some View {
        Menu {
            Section("Datenschutz") {
                ForEach(MeetingPrivacyProfile.publicCases(including: meetings.profile), id: \.self) { p in
                    Toggle(p.menuTitle, isOn: Binding(get: { meetings.profile.publicNormalized == p }, set: { if $0 { meetings.setProfile(p) } }))
                        .disabled(!meetings.canChoose(p))
                }
            }
            Toggle("Audio behalten", isOn: Binding(get: { meetings.mode.keepsAudio },
                                                    set: { meetings.mode = $0 ? (meetings.mode.recordsVideo ? .consentVideo : .consentAudio) : .memoryOnlyTranscript }))
                .disabled(meetings.isActive || meetings.isFinished)
            Button(copied ? "Hinweis kopiert" : "Hinweis kopieren") {
                meetings.copyNotice()
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            }
            if meetings.agentsOn {
                Divider()
                if meetings.canShareWithAgent {
                    Button(meetings.shareMenuTitle) {
                        if meetings.isSharedWithAgent { meetings.revokeAgentShare() } else { meetings.shareWithAgent() }
                    }
                    .disabled(!meetings.isActive && !meetings.isFinished)
                } else {
                    Text(meetings.shareMenuTitle)
                }
            }
        } label: {
            HStack(spacing: DS.Clip.tight) {
                if meetings.profile.isLocalOnly {
                    Image(systemName: "lock.fill").font(DS.Clip.smallGlyph)
                }
                Text(words)
                Image(systemName: "chevron.down").font(DS.Clip.smallGlyph)
            }
            .foregroundStyle(DS.detail)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(meetings.isActive ? "Datenschutz während der Aufnahme nur strenger" : "Datenschutz, Audio und Freigabe")
        .accessibilityLabel("Datenschutz: \(words)")
    }

    @ViewBuilder private var trailing: some View {
        if meetings.isRecording {
            Button {
                if meetings.markMoment() != nil {
                    marked = true
                    Task { try? await Task.sleep(for: .seconds(1.6)); marked = false }
                }
            } label: {
                Label(marked ? "Markiert \(MeetingTime.label(meetings.lastMoment ?? 0))" : "Marker",
                      systemImage: marked ? "star.fill" : "star")
                    .monospacedDigit()
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(MeetingQuietButtonStyle())
            .help("Markiert diese Stelle im Transkript, für dich und für deinen Agenten")
            .accessibilityLabel("Marker setzen")
        } else if meetings.isFinished {
            HStack(spacing: 14) {
                Button(meetings.tab == .enhanced ? "Meine Notizen" : "Ergänzt") {
                    meetings.selectTab(meetings.tab == .enhanced ? .notes : .enhanced)
                }
                .buttonStyle(MeetingQuietButtonStyle())
                Button {
                    if case .done = meetings.exportState { meetings.revealExport() } else { Task { await meetings.exportWithSummary() } }
                } label: {
                    if case .done = meetings.exportState { Text("Im Finder zeigen") } else { Text("Exportieren") }
                }
                .buttonStyle(MeetingQuietButtonStyle())
                .disabled(!meetings.canExport || (meetings.summary == nil && meetings.summarizing))
                .help("Legt Notizen und Transkript als Dateien in deinen Dokumenten ab")
            }
        } else if !meetings.isPaused {
            Button {
                meetings.copyNotice()
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            } label: {
                Label(copied ? "Hinweis kopiert" : "Hinweis kopieren",
                      systemImage: copied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(MeetingQuietButtonStyle())
            .help("§ 201 StGB Hinweis zum Kopieren oder Vorlesen:\n\(meetings.noticeText)")
            .accessibilityLabel("Aufnahme-Hinweis kopieren")
        }
    }
}

/// Ruhige Text-Aktion: sekundär, beim Überfahren primär mit leiser Fläche. Kein Rahmen.
struct MeetingQuietButtonStyle: ButtonStyle {
    var size: CGFloat = 12
    func makeBody(configuration: Configuration) -> some View { QuietBody(configuration: configuration, size: size) }

    private struct QuietBody: View {
        let configuration: Configuration
        let size: CGFloat
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(hover || configuration.isPressed ? Color.primary : DS.detail)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hover ? DS.rowHover : .clear))
                .padding(.horizontal, -6)
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.45)
                .onHover { h in withAnimation(DS.Motion.respecting(.easeOut(duration: 0.12))) { hover = h } }
        }
    }
}

// MARK: - Hinweise im Dokument

/// Echte Zustände als ruhige Zeile im Dokument (kein Kasten): Mikrofon stumm, Gerätewechsel, Speicher, Probleme.
struct MeetingNoticeArea: View {
    @ObservedObject var state: AppState
    @ObservedObject var meetings: MeetingsController

    var body: some View {
        if let n = meetings.trackNotice {
            MeetingNoticeLine(icon: n.role == .me ? "mic.slash" : "speaker.slash", text: n.text, urgent: n.urgent,
                              action: n.role == .me ? "Mikrofon wählen" : "Tonausgabe prüfen") {
                if n.role == .me { state.mainSection = .dictation } else { Self.openSoundSettings() }
            }
        } else if let p = meetings.problem {
            let settingsAction = Self.settingsAction(for: p)
            MeetingNoticeLine(icon: "exclamationmark.circle", text: p, urgent: true,
                              action: settingsAction?.title, perform: settingsAction?.open ?? {})
        } else if meetings.isFinished, !meetings.finishing, !meetings.saveFailed,
                  let notice = meetings.meeting?.resultNotice, !notice.acknowledged {
            let time = Date(timeIntervalSince1970: Double(notice.changedAtMS) / 1000)
            let label = switch notice.phase {
            case .ready: "Transkript fertig"
            case .partialRecovery: "Transkript unvollständig. Lücken im Transkript prüfen"
            case .failedRetryable: "Kein Transkript. Aufnahme prüfen"
            }
            MeetingNoticeLine(icon: notice.phase == .ready ? "checkmark.circle" : "exclamationmark.circle",
                              text: label + ", " + time.formatted(date: .abbreviated, time: .standard),
                              urgent: notice.phase != .ready, action: "Gelesen", perform: meetings.acknowledgeResult)
        } else if !meetings.isFinished && !state.sttReady && !state.previewMeetings {
            if state.preparingLocalSpeechModel {
                MeetingNoticeLine(icon: "waveform", text: "Sprachmodell lädt. Tell puffert beim Start bis zu zwei Minuten lokal.", urgent: false)
            } else if state.sttLoading {
                MeetingNoticeLine(icon: "arrow.down.circle", text: "Tell lädt das Sprachmodell herunter. Danach kannst du starten.", urgent: false)
            } else {
                MeetingNoticeLine(icon: "exclamationmark.circle", text: "Das Sprachmodell fehlt noch.", urgent: true,
                                  action: OnboardingCopy.retryLoad) { state.onWarmModel() }
            }
        } else if let d = meetings.diskNotice {
            MeetingNoticeLine(icon: "internaldrive", text: d.text, urgent: d.urgent)
        } else if case .failed(let e) = meetings.exportState {
            MeetingNoticeLine(icon: "exclamationmark.circle", text: e, urgent: true)
        }
    }

    static func openSoundSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") { NSWorkspace.shared.open(u) }
    }

    private static func settingsAction(for problem: String) -> (title: String, open: () -> Void)? {
        if problem.contains("Systemaudio") {
            return ("Systemeinstellungen", {
                if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(u)
                }
            })
        }
        if problem.contains("Mikrofon") {
            return ("Systemeinstellungen", {
                if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(u)
                }
            })
        }
        return nil
    }
}

struct MeetingNoticeLine: View {
    let icon: String
    let text: String
    var urgent = false
    var action: String?
    var perform: () -> Void = {}

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon).font(.system(size: 11.5, weight: .medium))
            Text(text).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
            if let action {
                Button(action, action: perform).buttonStyle(MeetingQuietButtonStyle(size: 12.5)).fixedSize().padding(.leading, 6)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(urgent ? DS.warning : DS.detail)
        .padding(.leading, MeetingLayout.gutter)
        .frame(minHeight: 26)
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Letzte Zeile

/// Ganz unten, einzeilig: der zuletzt gehörte Satz mit Sprecherwort, rechts `Transkript`. Beweist, dass Tell hört.
struct MeetingFooter: View {
    @ObservedObject var meetings: MeetingsController

    var body: some View {
        HStack(spacing: 8) {
            if meetings.isRecording {
                if let s = meetings.lastHeard {
                    Text(MeetingFormat.role(of: s.attribution.speakerId))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DS.detail)
                    Text("„\(s.text)“")
                        .font(.system(size: 12.5))
                        .foregroundStyle(DS.detail)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .contentTransition(.opacity)
                } else {
                    Text("Tell hört zu").font(.system(size: 12.5)).foregroundStyle(DS.detail)
                }
            } else if meetings.isFinished, let n = meetings.summary?.unsure.count, n > 0 {
                Text(n == 1 ? "1 Aussage ohne sicheren Beleg weggelassen" : "\(n) Aussagen ohne sicheren Beleg weggelassen")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DS.detail)
            } else if meetings.isPaused {
                Text("Mikrofon und Systemton sind aus").font(.system(size: 12.5)).foregroundStyle(DS.detail)
            } else if !meetings.isFinished {
                Text(meetings.mode == .memoryOnlyTranscript ? "Nur Text, kein Audio auf Platte"
                     : meetings.mode.recordsVideo ? "Mit Bild und Ton, nur nach Zustimmung aller" : "Mit Audio, nur nach Zustimmung aller")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DS.detail)
            }
            Spacer(minLength: 12)
            if meetings.isActive || meetings.isFinished {
                Button { meetings.toggleTranscript() } label: {
                    Label("Transkript", systemImage: "sidebar.right")
                        .foregroundStyle(meetings.drawer == .transcript ? Color.primary : DS.detail)
                }
                .buttonStyle(MeetingQuietButtonStyle(size: 12))
                .help(meetings.drawer == .transcript ? "Transkript schließen" : "Transkript öffnen")
            }
        }
        .padding(.leading, MeetingLayout.gutter)
        .frame(height: MeetingLayout.footerHeight)
        .padding(.bottom, 12)
        .animation(DS.Motion.respecting(.easeOut(duration: 0.18)), value: meetings.lastHeard?.id)
    }
}

/// Texte der Meeting-Details, einzeln prüfbar
enum MeetingDetailsCopy {
    static let localLock = "Nur auf diesem Mac. Kein Agent liest mit oder schreibt zurück."
    static let agentNotes = "Agent-Notizen"
    static let agentNotesHint = "Von deinen Agents. „Meine Notizen“ bleiben unberührt."
    static let myNotes = "Meine Notizen"
    static let organizeEmpty = "Ordner und Tags"
    static let organizeHint = "Mehrere mit Komma trennen. Leer lassen entfernt alle."

    /// Gäste in einer Zeile (`Name (Firma)`), im Tooltip zusätzlich mit E-Mail. nil = keine Gäste, dann keine Zeile.
    static func attendees(_ guests: [Attendee]) -> (line: String, help: String)? {
        guard !guests.isEmpty else { return nil }
        let line = guests.map(attendeeLabel)
        let help = guests.map { g in
            attendeeLabel(g) + (g.email.map { $0.isEmpty ? "" : " <\($0)>" } ?? "")
        }
        return (line.joined(separator: ", "), help.joined(separator: "\n"))
    }

    private static func attendeeLabel(_ g: Attendee) -> String {
        let company = g.company.flatMap { $0.isEmpty ? nil : $0 }
        if !g.name.isEmpty, let company { return "\(g.name) (\(company))" }
        return g.name.isEmpty ? (company ?? "") : g.name
    }

    /// Ordner und #Tags, höchstens drei sichtbar, der Rest als „+N“
    static func organization(folders: [String], tags: [String]) -> String {
        let labels = folders + tags.map { "#" + $0 }
        guard !labels.isEmpty else { return organizeEmpty }
        return labels.prefix(3).joined(separator: ", ") + (labels.count > 3 ? " +\(labels.count - 3)" : "")
    }

    /// Tooltip: alle Ordner und Tags ungekürzt
    static func organizationHelp(folders: [String], tags: [String]) -> String {
        let labels = folders + tags.map { "#" + $0 }
        return labels.isEmpty ? "Ordner und Tags vergeben" : labels.joined(separator: ", ")
    }

    /// Herkunft einer Agent-Notiz: wer, wann
    static func origin(_ note: AgentNote, now: Date = Date()) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "de_DE")
        formatter.unitsStyle = .short
        return "von \(note.agentId), \(formatter.localizedString(for: note.updatedAt, relativeTo: now))"
    }
}

private struct MeetingDetailsView: View {
    @ObservedObject var meetings: MeetingsController
    let meeting: Meeting
    @State private var editing = false
    @State private var folders = ""
    @State private var tags = ""
    @State private var showNotes = true

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Clip.gap) {
            HStack(spacing: DS.Clip.gap) {
                if let guests = MeetingDetailsCopy.attendees(meeting.attendees.filter { $0 != meeting.owner }) {
                    Label(guests.line, systemImage: "person.2")
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(guests.help)
                }
                Spacer(minLength: DS.Clip.gap)
                Button {
                    folders = meeting.folders.joined(separator: ", ")
                    tags = meeting.tags.joined(separator: ", ")
                    editing = true
                } label: {
                    Label(MeetingDetailsCopy.organization(folders: meeting.folders, tags: meeting.tags), systemImage: "folder")
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .buttonStyle(MeetingQuietButtonStyle())
                .help(MeetingDetailsCopy.organizationHelp(folders: meeting.folders, tags: meeting.tags))
                .popover(isPresented: $editing, arrowEdge: .bottom) { organizer }
            }
            .font(DS.MeetingText.meta)
            .foregroundStyle(DS.detail)
            if meeting.profile.isLocalOnly {
                Label(MeetingDetailsCopy.localLock, systemImage: "lock.fill")
                    .font(DS.MeetingText.meta)
                    .foregroundStyle(DS.detail)
            } else if !meeting.agentNotes.isEmpty {
                DisclosureGroup(isExpanded: $showNotes) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: DS.MeetingDetail.noteGap) {
                            ForEach(meeting.agentNotes) { note in noteView(note) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, DS.inlineGap)
                    }
                    .frame(maxHeight: 180)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: DS.inlineGap) {
                        Text(MeetingDetailsCopy.agentNotes).font(DS.Typo.sectionLabel)
                        Text(MeetingDetailsCopy.agentNotesHint).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                            .lineLimit(1)
                    }
                }
                Divider()
                if meetings.tab == .notes {
                    Text(MeetingDetailsCopy.myNotes).font(DS.Typo.sectionLabel).foregroundStyle(DS.detail)
                }
            }
        }
        .padding(.bottom, DS.Clip.gap)
    }

    private func noteView(_ note: AgentNote) -> some View {
        VStack(alignment: .leading, spacing: DS.Clip.tight) {
            HStack(alignment: .firstTextBaseline, spacing: DS.inlineGap) {
                Text(verbatim: note.title).font(DS.Typo.rowTitle.weight(.semibold))
                Text(MeetingDetailsCopy.origin(note)).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                    .lineLimit(1)
            }
            Text(verbatim: note.markdown)
                .font(DS.Typo.rowTitle)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if note.segmentRefs.contains(where: { meeting.segment($0) != nil }) {
                FlowLayout(spacing: DS.inlineGap) {
                    ForEach(note.segmentRefs, id: \.self) { ref in
                        if let segment = meeting.segment(ref) {
                            Button { meetings.reveal(ref) } label: {
                                Label(MeetingTime.label(segment.t0), systemImage: "text.quote").monospacedDigit()
                            }
                            .buttonStyle(MeetingQuietButtonStyle())
                            .help("Im Transkript zeigen: „\(segment.text)“")
                            .accessibilityLabel("Beleg bei \(MeetingTime.label(segment.t0)) im Transkript zeigen")
                        }
                    }
                }
            }
        }
    }

    private var organizer: some View {
        VStack(alignment: .leading, spacing: DS.MeetingDetail.fieldGap) {
            Text(MeetingDetailsCopy.organizeEmpty).font(DS.Typo.rowTitle.weight(.semibold))
            VStack(alignment: .leading, spacing: DS.Clip.tight) {
                Text("Ordner").font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                TextField("Ordner", text: $folders, prompt: Text("z. B. Kunden, Team"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
            }
            VStack(alignment: .leading, spacing: DS.Clip.tight) {
                Text("Tags").font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                TextField("Tags", text: $tags, prompt: Text("z. B. Q1, Angebot"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
            }
            Text(MeetingDetailsCopy.organizeHint).font(DS.Typo.rowSubtitle).foregroundStyle(DS.detail)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Abbrechen") { editing = false }
                    .keyboardShortcut(.cancelAction)
                Button("Sichern") {
                    meetings.setOrganization(folders: folders, tags: tags)
                    editing = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DS.MeetingDetail.popoverPadding)
        .frame(width: 320)
    }
}
