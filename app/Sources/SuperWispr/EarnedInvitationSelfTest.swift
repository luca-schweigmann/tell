import Foundation

/// D-013.2: verdiente Einladung zu Generation AI. Headless, eigene Defaults-Suite, kein Netz, kein Browser.
@MainActor
enum EarnedInvitationSelfTest {
    static func run(report: (String, Bool, String) -> Void) {
        let now = Date(timeIntervalSince1970: 1_796_400_000)
        let t = now.timeIntervalSince1970
        let day = EarnedInvitation.day
        /// `n` Diktate mit je `words` Wörtern, gleichmäßig über die letzten `spanDays` Tage verteilt
        func items(_ n: Int, words: Int = 20, spanDays: Double = 1, endAgo: Double = 60) -> [HistoryItem] {
            let text = Array(repeating: "wort", count: words).joined(separator: " ")
            return (0..<n).map { i in
                let ago = endAgo + (n > 1 ? Double(i) / Double(n - 1) : 0) * spanDays * day
                return HistoryItem(id: i + 1, ts: t - ago, app: nil, mode: "default", raw: nil, text: text)
            }
        }

        // 1) Mathe: Sprechen 140 WPM gegen Tippen 40 WPM spart words / 56 Minuten
        let math = [(560, 10), (2_800, 50), (0, 0), (28, 1), (27, 0)]
        let mathOK = math.allSatisfy { EarnedInvitation.savedMinutes(words: $0.0) == $0.1 }
        let wordsOK = EarnedInvitation.words("Hallo  Alex,\nwie\tgeht's?") == 4 && EarnedInvitation.words("   ") == 0
        report("Einladung D-013: Wörter → Minuten (560 → 10, 2800 → 50, words / 56), Wortzählung über Leerraum und Zeilen",
               mathOK && wordsOK, math.map { "\($0.0)→\(EarnedInvitation.savedMinutes(words: $0.0))" }.joined(separator: ", "))

        // 2) Verdient: < 7 Tage und < 100 Diktate → nichts; ≥ 7 Tage (wenig Diktate) → ja; ≥ 100 Diktate (Tag 1) → ja
        let early = items(40, words: 30)
        let hiddenEarly = EarnedInvitation.evaluate(items: early, firstUse: t - 3 * day, dismissed: false, now: now)
        let weekOld = items(30, words: 30, spanDays: 5)
        let shownByDays = EarnedInvitation.evaluate(items: weekOld, firstUse: t - 7 * day, dismissed: false, now: now)
        let many = items(100, words: 6)
        let shownByCount = EarnedInvitation.evaluate(items: many, firstUse: t - 3_600, dismissed: false, now: now)
        // ältestes Diktat liegt vor dem gespeicherten ersten Start (z. B. Verlauf aus der Zeit vor D-013) → zählt
        let oldHistory = items(10, words: 40, spanDays: 9)
        let byHistory = EarnedInvitation.evaluate(items: oldHistory, firstUse: t - day, dismissed: false, now: now)
        report("Einladung D-013: verborgen unter 7 Tagen und unter 100 Diktaten, sichtbar ab 7 Tagen (30 Diktate) oder ab 100 Diktaten (Tag 1), ältestes Diktat zählt als erster Start",
               hiddenEarly == nil && shownByDays == .init(minutes: 16, period: .week)
               && shownByCount == .init(minutes: 11, period: .week) && byHistory == .init(minutes: 5, period: .week)
               && EarnedInvitation.firstUse(stored: 0, items: []) == nil,
               "früh \(String(describing: hiddenEarly)) · 7 Tage \(String(describing: shownByDays)) · 100 \(String(describing: shownByCount)) · Verlauf \(String(describing: byHistory))")

        // 3) Ehrliche Zahl: nur Diktate der letzten 7 Tage; reicht die Woche nicht, zählt alles mit `bisher`; sonst keine Karte
        let oldOnly = items(100, words: 20, spanDays: 20, endAgo: 8 * day)
        let total = EarnedInvitation.evaluate(items: oldOnly, firstUse: t - 30 * day, dismissed: false, now: now)
        let tiny = EarnedInvitation.evaluate(items: items(3, words: 10), firstUse: t - 10 * day, dismissed: false, now: now)
        let mixed = items(10, words: 56) + items(50, words: 100, spanDays: 5, endAgo: 9 * day)
        let weekOnly = EarnedInvitation.evaluate(items: mixed, firstUse: t - 20 * day, dismissed: false, now: now)
        report("Einladung D-013: Zahl nur aus den letzten 7 Tagen, sonst ehrlich `bisher` über alle Diktate, unter 5 Minuten keine Karte",
               total == .init(minutes: 36, period: .total) && total?.headline.contains("bisher") == true
               && tiny == nil && weekOnly == .init(minutes: 10, period: .week),
               "alt \(String(describing: total)) · winzig \(String(describing: tiny)) · gemischt \(String(describing: weekOnly))")

        // 4) Text D-013 wörtlich, ohne Gedankenstrich, Link exakt
        let offer = EarnedInvitation.Offer(minutes: 50, period: .week)
        let expected = "Tell hat dir diese Woche rund 50 Minuten Tippen gespart. Ich zeig in Generation AI, wie man sich sowas mit dem Agenten baut. Lust?"
        let dashes = ["\u{2014}", "\u{2013}"].filter { offer.text.contains($0) || EarnedInvitation.Offer(minutes: 9, period: .total).text.contains($0) }
        report("Einladung D-013: Text wörtlich, kein Gedankenstrich, Ziel https://generation-ai.org/join?from=tell",
               offer.text == expected && dashes.isEmpty && EarnedInvitation.url.absoluteString == "https://generation-ai.org/join?from=tell",
               offer.text)

        // 5) Genau einmal: `Zeigen` und `Nein danke` beantworten für immer (übersteht einen Neustart = neue Settings)
        func once(_ answer: (Settings) -> Void) -> (before: Bool, after: Bool, reloaded: Bool) {
            let suite = "tell.earned-invite.selftest.\(UUID().uuidString)"
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
            guard let d = UserDefaults(suiteName: suite) else { return (false, true, true) }
            let s = Settings(defaults: d)
            let before = EarnedInvitation.evaluate(items: many, firstUse: s.firstUseTimestamp, dismissed: s.earnedInviteDismissed, now: now) != nil
            answer(s)
            let after = EarnedInvitation.evaluate(items: many, firstUse: s.firstUseTimestamp, dismissed: s.earnedInviteDismissed, now: now) != nil
            let r = Settings(defaults: d)
            let reloaded = EarnedInvitation.evaluate(items: many + items(400, words: 50, spanDays: 60), firstUse: 1,
                                                     dismissed: r.earnedInviteDismissed, now: now) != nil
            return (before, after, reloaded)
        }
        var opened: [URL] = []
        let shown = once { s in EarnedInvitation.accept(s) { url in opened.append(url) } }
        let declined = once { EarnedInvitation.decline($0) }
        report("Einladung D-013: nach `Zeigen` (öffnet genau den Link) und nach `Nein danke` nie wieder, auch nach Neustart",
               shown == (true, false, false) && declined == (true, false, false) && opened == [EarnedInvitation.url],
               "Zeigen \(shown) · Nein danke \(declined) · geöffnet \(opened.map(\.absoluteString))")

        // 6) Erster Start wird einmal gemerkt und nie überschrieben
        let suite = "tell.earned-invite.first.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        if let d = UserDefaults(suiteName: suite) {
            let s = Settings(defaults: d)
            let fresh = s.firstUseTimestamp == 0 && !s.earnedInviteDismissed
            s.recordFirstUseIfNeeded(now: Date(timeIntervalSince1970: 1_000))
            s.recordFirstUseIfNeeded(now: Date(timeIntervalSince1970: 9_000))
            report("Einladung D-013: erster Start wird lokal einmal gemerkt (Standard 0, nie überschrieben, übersteht Neustart)",
                   fresh && s.firstUseTimestamp == 1_000 && Settings(defaults: d).firstUseTimestamp == 1_000,
                   "\(s.firstUseTimestamp)")
        }

        // 7) Quelltext: nie im Onboarding, nie als Banner, kein Netz, keine Telemetrie
        if let dir = Tell40SelfTest.sourceDirectory {
            let read = { (name: String) in (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? "" }
            let onboarding = read("Permissions.swift") + read("OnboardingView.swift") + read("Onboarding.swift"), engine = read("EarnedInvitation.swift"), history = read("HistoryList.swift")
            let inOnboarding = ["EarnedInvitation", "generation-ai", "Generation AI"].filter { onboarding.contains($0) }
            let network = ["URLSession", "URLRequest", "dataTask", "Telemetry", "analytics"].filter { engine.contains($0) }
            let banner = history.components(separatedBy: "\n").contains { $0.contains("AttentionBanner") && $0.contains("EarnedInvitation") }
            report("Einladung D-013: nicht im Onboarding (Permissions.swift, OnboardingView.swift), kein Banner, kein Netz und keine Telemetrie in der Berechnung",
                   !onboarding.isEmpty && !engine.isEmpty && inOnboarding.isEmpty && network.isEmpty && !banner
                   && history.contains("EarnedInvitationCard("),
                   inOnboarding.isEmpty && network.isEmpty ? "sauber" : (inOnboarding + network).joined(separator: ", "))
        } else {
            report("Einladung D-013: Quelltext-Prüfung übersprungen (keine Quellen neben dem Build)", true, "")
        }
    }
}
