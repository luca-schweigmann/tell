import Observation
import SwiftUI

/// The four things a new user should discover after onboarding. Each station opens the real feature.
enum TellIntroStation: String, CaseIterable, Identifiable, Sendable {
    case words
    case meetings
    case style
    case devices

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .words: "character.book.closed"
        case .meetings: "person.2"
        case .style: "textformat"
        case .devices: "arrow.triangle.2.circlepath"
        }
    }

    var titleKey: String {
        switch self {
        case .words: TellIntroCopy.wordsTitleKey
        case .meetings: TellIntroCopy.meetingsTitleKey
        case .style: TellIntroCopy.styleTitleKey
        case .devices: TellIntroCopy.devicesTitleKey
        }
    }

    var detailKey: String {
        switch self {
        case .words: TellIntroCopy.wordsDetailKey
        case .meetings: TellIntroCopy.meetingsDetailKey
        case .style: TellIntroCopy.styleDetailKey
        case .devices: TellIntroCopy.devicesDetailKey
        }
    }
}

/// „Tell kennenlernen“: a closable start card in History. It stays until every station was opened
/// or the user closed it, and Settings › Help brings it back. Stored in `UserDefaults`.
@MainActor
@Observable
final class TellIntroChecklist {
    static let doneKey = "tell.intro.done"
    static let dismissedKey = "tell.intro.dismissed"

    @ObservationIgnored private let defaults: UserDefaults
    private(set) var done: Set<TellIntroStation>
    private(set) var dismissed: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.stringArray(forKey: Self.doneKey) ?? []
        self.done = Set(saved.compactMap(TellIntroStation.init(rawValue:)))
        self.dismissed = defaults.bool(forKey: Self.dismissedKey)
    }

    var total: Int { TellIntroStation.allCases.count }
    var completedCount: Int { done.count }
    var isComplete: Bool { done.count >= total }
    var isVisible: Bool { !dismissed && !isComplete }

    func isDone(_ station: TellIntroStation) -> Bool { done.contains(station) }

    /// Ticks a station off. Returns true only the first time, for one calm haptic.
    @discardableResult
    func complete(_ station: TellIntroStation) -> Bool {
        guard done.insert(station).inserted else { return false }
        save()
        return true
    }

    func dismiss() {
        dismissed = true
        save()
    }

    /// From Settings › Help: the card comes back with every station open again.
    func reopen() {
        dismissed = false
        done = []
        save()
    }

    private func save() {
        defaults.set(TellIntroStation.allCases.filter(done.contains).map(\.rawValue), forKey: Self.doneKey)
        defaults.set(dismissed, forKey: Self.dismissedKey)
    }
}

/// Localization keys for the in-app introduction. Source language English, every key with DE + EN.
enum TellIntroCopy {
    static let cardTitleKey = "Get to know Tell"
    static let progressKey = "%lld of %lld"
    static let hideKey = "Hide Get to know Tell"
    static let showAgainKey = "Show Get to know Tell"
    static let wordsTitleKey = "Fix and remember a word"
    static let wordsDetailKey = "Tap a word in History. Tell learns how you spell it."
    static let meetingsTitleKey = "Record meetings"
    static let meetingsDetailKey = "Unlimited and on this iPhone, with a summary and the Local lock."
    static let styleTitleKey = "Style, languages and Ready now"
    static let styleDetailKey = "Polished or word for word. Pick keyboard and instant start."
    static let devicesTitleKey = "Pair with Mac, Windows or Linux"
    static let devicesDetailKey = "Sync end-to-end encrypted by QR code, no account."
    static let readyNowOffKey = "Off · Turn on to keep music playing & start instantly"
    static let meetingsIntroTitleKey = "How meetings work"
    static let meetingsLocalTitleKey = "Unlimited and local"
    static let meetingsLocalDetailKey = "Tell records right on this iPhone, as long as the meeting lasts."
    static let meetingsSummaryTitleKey = "Summary and tasks"
    static let meetingsSummaryDetailKey = "Afterwards Tell sums up the key points and to-dos for you."
    static let meetingsLockTitleKey = "Local for confidential talks"
    static let meetingsLockDetailKey = "With Local, the meeting never leaves this iPhone."
    static let wordsEmptyTitleKey = "Names, terms and abbreviations: Tell writes them right from now on."
    static let wordsEmptyDetailKey = "You can also tap a word in History at any time."
    static let wordsEmptyActionKey = "Add your first word"

    static let allLocalizationKeys = [
        cardTitleKey, progressKey, hideKey, showAgainKey,
        wordsTitleKey, wordsDetailKey, meetingsTitleKey, meetingsDetailKey,
        styleTitleKey, styleDetailKey, devicesTitleKey, devicesDetailKey,
        readyNowOffKey,
        meetingsIntroTitleKey, meetingsLocalTitleKey, meetingsLocalDetailKey,
        meetingsSummaryTitleKey, meetingsSummaryDetailKey, meetingsLockTitleKey, meetingsLockDetailKey,
        wordsEmptyTitleKey, wordsEmptyDetailKey, wordsEmptyActionKey,
    ]

    static let expectedGermanCopy: [String: String] = [
        cardTitleKey: "Tell kennenlernen",
        progressKey: "%1$lld von %2$lld",
        hideKey: "„Tell kennenlernen“ ausblenden",
        showAgainKey: "„Tell kennenlernen“ einblenden",
        wordsTitleKey: "Wort korrigieren & merken",
        wordsDetailKey: "Tippe im Verlauf auf ein Wort. Tell lernt deine Schreibweise.",
        meetingsTitleKey: "Meetings mitschreiben",
        meetingsDetailKey: "Unbegrenzt lokal aufnehmen, mit Zusammenfassung und „Lokal“-Schutz.",
        styleTitleKey: "Stil, Sprachen & „Jetzt bereit“",
        styleDetailKey: "Ausformuliert oder wortwörtlich. Tastatur und Sofortstart wählen.",
        devicesTitleKey: "Mit Mac, Windows oder Linux koppeln",
        devicesDetailKey: "Ende-zu-Ende verschlüsselt per QR-Code synchronisieren, ohne Konto.",
        readyNowOffKey: "Aus · Einschalten, damit Musik durchläuft & Sofortstart klappt",
        meetingsIntroTitleKey: "So funktionieren Meetings",
        meetingsLocalTitleKey: "Unbegrenzt & lokal",
        meetingsLocalDetailKey: "Tell nimmt direkt auf diesem iPhone auf, so lange das Meeting dauert.",
        meetingsSummaryTitleKey: "Zusammenfassung & Aufgaben",
        meetingsSummaryDetailKey: "Danach fasst Tell Kernpunkte und Aufgaben für dich zusammen.",
        meetingsLockTitleKey: "„Lokal“ für Vertrauliches",
        meetingsLockDetailKey: "Mit „Lokal“ verlässt das Meeting nie dieses iPhone.",
        wordsEmptyTitleKey: "Namen, Fachbegriffe und Kürzel: Tell schreibt sie künftig direkt richtig.",
        wordsEmptyDetailKey: "Du kannst auch jederzeit im Verlauf auf ein Wort tippen.",
        wordsEmptyActionKey: "Erstes Wort hinzufügen",
    ]
}

// MARK: - History start card

/// The calm start card in History: progress, four stations, a quiet close. No banner, no confetti.
struct TellIntroCard: View {
    let checklist: TellIntroChecklist
    let onOpen: (TellIntroStation) -> Void
    @State private var ticks = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(LocalizedStringKey(TellIntroCopy.cardTitleKey))
                    .font(.headline)
                    .foregroundStyle(HexTheme.textBase)
                Text(String(format: String(localized: String.LocalizationValue(TellIntroCopy.progressKey)),
                            Int64(checklist.completedCount), Int64(checklist.total)))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(HexTheme.textMuted)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .accessibilityIdentifier("intro-progress")
                Spacer(minLength: 8)
                Button {
                    withAnimation(HexMotion.settleAnimation(reduceMotion: reduceMotion)) { checklist.dismiss() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(HexTheme.textMuted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(LocalizedStringKey(TellIntroCopy.hideKey)))
                .accessibilityIdentifier("intro-close")
            }
            .padding(.leading, 16)
            .padding(.trailing, 4)

            ForEach(Array(TellIntroStation.allCases.enumerated()), id: \.element) { index, station in
                if index > 0 { SettingsDivider(leading: 52) }
                stationRow(station)
            }
        }
        .padding(.bottom, 4)
        .sensoryFeedback(trigger: ticks) { _, _ in
            FullKeyboardSettings().haptics ? .impact(weight: .light, intensity: 0.6) : nil
        }
        .accessibilityIdentifier("intro-card")
    }

    private func stationRow(_ station: TellIntroStation) -> some View {
        let done = checklist.isDone(station)
        return Button {
            if checklist.complete(station) { ticks += 1 }
            onOpen(station)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    if done {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(HexTheme.warmMic)
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    } else {
                        Image(systemName: station.icon)
                            .foregroundStyle(HexTheme.textMuted)
                    }
                }
                .font(.body)
                .frame(width: 24)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(station.titleKey))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(done ? HexTheme.textMuted : HexTheme.textBase)
                    Text(LocalizedStringKey(station.detailKey))
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(HexTheme.textFaint)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(done ? .isSelected : [])
        .accessibilityIdentifier("intro-station-\(station.rawValue)")
    }
}

// MARK: - Meetings first visit

/// What a meeting does, in three lines, above the card's „Start“ and „Connect calendar“.
struct TellMeetingsIntro: View {
    private struct Point: Identifiable {
        let icon: String
        let title: String
        let detail: String
        var id: String { title }
    }

    private let points = [
        Point(icon: "infinity", title: TellIntroCopy.meetingsLocalTitleKey, detail: TellIntroCopy.meetingsLocalDetailKey),
        Point(icon: "list.bullet.rectangle", title: TellIntroCopy.meetingsSummaryTitleKey, detail: TellIntroCopy.meetingsSummaryDetailKey),
        Point(icon: "lock.fill", title: TellIntroCopy.meetingsLockTitleKey, detail: TellIntroCopy.meetingsLockDetailKey),
    ]

    var body: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 14) {
                Text(LocalizedStringKey(TellIntroCopy.meetingsIntroTitleKey))
                    .font(.headline)
                    .foregroundStyle(HexTheme.textBase)
                ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                    HStack(alignment: .top, spacing: 12) {
                        Text(verbatim: String(index + 1))
                            .font(.footnote.bold().monospacedDigit())
                            .foregroundStyle(HexTheme.textMuted)
                            .frame(width: 24, height: 24)
                            .overlay(Circle().strokeBorder(HexTheme.textMuted.opacity(0.45), lineWidth: 1))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LocalizedStringKey(point.title))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(HexTheme.textBase)
                            Text(LocalizedStringKey(point.detail))
                                .font(.footnote)
                                .foregroundStyle(HexTheme.textMuted)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(16)
        }
        .accessibilityIdentifier("meetings-intro")
    }
}
