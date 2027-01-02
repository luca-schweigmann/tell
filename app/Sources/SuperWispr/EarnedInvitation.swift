import AppKit
import SwiftUI

// MARK: - D-013.2: verdiente Einladung zu Generation AI (100 % lokal, genau einmal)

/// Wann Tell einmal leise zu Generation AI einlädt und mit welcher Zahl. Rein und testbar: liest nur den lokalen
/// Verlauf und zwei Werte aus den Einstellungen, schickt nichts ins Netz, zählt nichts mit.
///
/// Regeln:
/// - Erst verdient: ab 7 Tagen seit dem ersten Start (oder dem ältesten Diktat im Verlauf, wenn das früher liegt)
///   oder ab 100 Diktaten.
/// - Genau einmal: `Zeigen` wie `Nein danke` setzen `earnedInviteDismissed`, danach nie wieder.
/// - Nie im Onboarding, nie als Banner oben, nie während des Diktierens; nur unten im Verlauf.
enum EarnedInvitation {
    static let url = URL(string: "https://generation-ai.org/join?from=tell")!
    static let minDays = 7
    static let minDictations = 100
    /// Unter dieser Zahl wäre „rund N Minuten“ kein ehrlicher Satz: dann lieber gar keine Einladung
    static let minMinutes = 5
    static let day: TimeInterval = 86_400
    static let week: TimeInterval = 7 * day

    /// Zeitraum, auf den sich die Minuten beziehen
    enum Period: Equatable { case week, total }

    struct Offer: Equatable {
        var minutes: Int
        var period: Period

        /// Erster Satz: die verdiente Zahl. `bisher` nur, wenn diese Woche zu wenig zusammenkam, die Zahl aber über
        /// alle Diktate stimmt.
        var headline: String {
            "Tell hat dir \(period == .week ? "diese Woche" : "bisher") rund \(minutes) Minuten Tippen gespart."
        }
        static let pitch = "Ich zeig in Generation AI, wie man sich sowas mit dem Agenten baut. Lust?"
        /// D-013 wörtlich (beide Sätze)
        var text: String { "\(headline) \(Self.pitch)" }
    }

    /// Beim Laden einmal zählen. Die Wochenfrist wird weiterhin bei jeder Anzeige geprüft.
    struct Sample: Sendable {
        let ts: Double?
        let words: Int

        init(_ item: HistoryItem) {
            ts = item.ts
            let text = item.corrected ?? item.text ?? ""
            var inWord = false
            var count = 0
            for character in text {
                let space = character.isWhitespace || character.isNewline
                if !space && !inWord { count += 1 }
                inWord = !space
            }
            words = count
        }
    }

    /// Gesparte Tipp-Minuten für `words` Wörter.
    ///
    /// Sprechen ~140 Wörter/min, Tippen ~40 Wörter/min. Je Wort spart Diktieren also
    /// `1/40 − 1/140 = (140 − 40) / (40 · 140) = 100 / 5600 = 1/56` Minuten, insgesamt `words / 56`.
    /// Gerundet auf ganze Minuten (560 Wörter → 10 min, 2800 Wörter → 50 min).
    static func savedMinutes(words: Int) -> Int {
        Int((Double(max(0, words)) / 56.0).rounded())
    }

    /// Erster Start: gespeicherter Zeitpunkt, außer der Verlauf reicht weiter zurück (ältestes Diktat). nil = unbekannt.
    static func firstUse(stored: TimeInterval, items: [Sample]) -> TimeInterval? {
        let earliest = items.compactMap(\.ts).filter { $0 > 0 }.min()
        switch (stored > 0 ? stored : nil, earliest) {
        case let (s?, e?): return min(s, e)
        case let (s?, nil): return s
        case let (nil, e?): return e
        case (nil, nil): return nil
        }
    }

    /// Ob die Einladung jetzt verdient ist (ohne Minuten-Prüfung)
    static func qualifies(items: [Sample], firstUse: TimeInterval, dismissed: Bool, now: Date) -> Bool {
        guard !dismissed else { return false }
        if items.count >= minDictations { return true }
        guard let start = Self.firstUse(stored: firstUse, items: items) else { return false }
        return now.timeIntervalSince1970 - start >= Double(minDays) * day
    }

    /// Die Einladung samt ehrlicher Zahl, oder nil (nicht verdient, schon beantwortet, zu wenig gespart).
    ///
    /// Zahl: Wörter der Diktate aus den letzten 7 Tagen (`now − 7 × 86 400 … now`) → `savedMinutes`. Reicht das nicht
    /// für `minMinutes` (z. B. 100 ältere Diktate, diese Woche kaum gesprochen), zählt der ganze lokale Verlauf und der
    /// Satz sagt `bisher` statt `diese Woche`. Liegt auch das unter `minMinutes`, bleibt die Karte weg: keine
    /// aufgerundete Schönrechnung.
    static func evaluate(items: [Sample], firstUse: TimeInterval, dismissed: Bool, now: Date = Date()) -> Offer? {
        guard qualifies(items: items, firstUse: firstUse, dismissed: dismissed, now: now) else { return nil }
        let t = now.timeIntervalSince1970
        let weekWords = items.lazy.filter { ($0.ts ?? 0) >= t - week && ($0.ts ?? 0) <= t }.reduce(0) { $0 + $1.words }
        let weekMinutes = savedMinutes(words: weekWords)
        if weekMinutes >= minMinutes { return Offer(minutes: weekMinutes, period: .week) }
        let totalMinutes = savedMinutes(words: items.reduce(0) { $0 + $1.words })
        return totalMinutes >= minMinutes ? Offer(minutes: totalMinutes, period: .total) : nil
    }

    /// `Zeigen`: Seite öffnen und für immer beantworten
    @MainActor static func accept(_ settings: Settings, open: (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        settings.earnedInviteDismissed = true
        open(url)
    }

    /// `Nein danke`: für immer beantworten
    @MainActor static func decline(_ settings: Settings) {
        settings.earnedInviteDismissed = true
    }
}

/// Ruhige Karte unten im Verlauf: ein Satz, rechts `Nein danke` (leise) und `Zeigen`. Keine Marke, kein Akzent,
/// kein Banner: dieselbe Karte wie überall im Fenster.
struct EarnedInvitationCard: View {
    let offer: EarnedInvitation.Offer
    var onShow: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        TellCard {
            HStack(alignment: .center, spacing: DS.cardGap) {
                VStack(alignment: .leading, spacing: DS.textLineGap) {
                    Text(offer.headline).foregroundStyle(.primary)
                    Text(EarnedInvitation.Offer.pitch).foregroundStyle(.secondary)
                }
                .font(DS.Typo.rowTitle)
                .lineSpacing(DS.bodyLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                HStack(spacing: DS.buttonGap) {
                    Button("Nein danke", action: onDismiss)
                        .buttonStyle(MeetingQuietButtonStyle(size: DS.secondaryButtonFontSize))
                    Button("Zeigen", action: onShow)
                        .buttonStyle(TellSecondaryButtonStyle())
                        .help("Öffnet generation-ai.org im Browser")
                }
                .fixedSize()
            }
            .padding(.horizontal, DS.rowInset)
            .padding(.vertical, DS.rowInset)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Einladung zu Generation AI")
    }
}
