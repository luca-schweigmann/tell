import Foundation
import SwiftUI
import TellShared

enum TellTab: Hashable {
    case verlauf
    case meetings
    case woerter
    case suche
}

/// Simulator `--snap-state` fixtures for Tell iOS Build 13:
/// - `build13-verlauf-light`: Verlauf + Metal `DotScope`-Stage-Bar + Demo-Diktate + 3-Tab-Bar (Light)
/// - `build13-verlauf-dark`: Verlauf + Metal `DotScope`-Stage-Bar + Demo-Diktate + 3-Tab-Bar (Dark)
/// - `build13-meetings`: Meetings mit `Standard` vs. `Lokal · Kunde` Schloss
/// - `build13-woerter`: Wörterbuch (Begriffe + „gehört als“) + Snippets
/// - `build13-sync`: Geräte-Sync-Sheet mit 12 Sync-Wörtern + QR-Pairing + Relay/WLAN, 0 iCloud
enum TellBuild13Fixture: String {
    case verlaufLight = "build13-verlauf-light"
    case verlaufDark = "build13-verlauf-dark"
    case meetings = "build13-meetings"
    case woerter = "build13-woerter"
    case sync = "build13-sync"

    static let current: TellBuild13Fixture? = {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "--snap-state"), idx + 1 < args.count else { return nil }
        if args[idx + 1] == "recording", args.contains("--snap-history") { return .verlaufDark }
        return TellBuild13Fixture(rawValue: args[idx + 1])
        #else
        return nil
        #endif
    }()

    /// Simulator proof: `--snap-tab search` opens on Search (with any or no `--snap-state`).
    static let snapTab: TellTab? = {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "--snap-tab"), idx + 1 < args.count else { return nil }
        switch args[idx + 1] {
        case "search": return .suche
        case "words": return .woerter
        case "meetings": return .meetings
        case "history": return .verlauf
        default: return nil
        }
        #else
        return nil
        #endif
    }()

    var initialTab: TellTab {
        switch self {
        case .verlaufLight, .verlaufDark, .sync: .verlauf
        case .meetings: .meetings
        case .woerter: .woerter
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .verlaufLight: .light
        case .verlaufDark: .dark
        case .meetings, .woerter, .sync: nil
        }
    }

    var opensSyncSheet: Bool {
        self == .sync
    }

    #if DEBUG
    /// Deterministic valid 12-word SyncKey for simulator screenshots (never compiled into Release).
    static var demoSyncKey: SyncKey {
        let bytes = Data([
            0x2A, 0x4F, 0x91, 0x0C, 0x73, 0xB8, 0x55, 0xE1,
            0x19, 0x6D, 0xC4, 0x82, 0x37, 0xA0, 0x4E, 0xF6,
        ])
        return try! SyncKey(rootData: bytes)
    }
    #endif

    @MainActor
    static func applyIfPresent(to companion: TellCompanionStore) {
        #if DEBUG
        guard current != nil else { return }
        let now = Date()
        let cal = Calendar.current
        let yesterday = cal.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)

        let demoHistory: [TellHistoryEntry] = [
            TellHistoryEntry(
                id: "demo-1",
                text: "Wir treffen uns morgen um 10:00 Uhr und gehen den Zeitplan für das nächste Quartal in Ruhe durch.",
                createdAt: now.addingTimeInterval(-12 * 60),
                source: .keyboard,
                language: "de-DE",
                durationSeconds: 7.4
            ),
            TellHistoryEntry(
                id: "demo-2",
                text: "Bitte die neuen Fachbegriffe für Supabase, Kubernetes und SwiftUI direkt im Wörterbuch abgleichen.",
                createdAt: now.addingTimeInterval(-95 * 60),
                source: .app,
                language: "de-DE",
                durationSeconds: 6.1
            ),
            TellHistoryEntry(
                id: "demo-3",
                text: "Viele Grüße und bis Donnerstag!",
                createdAt: now.addingTimeInterval(-3 * 3600),
                source: .keyboard,
                language: "de-DE",
                durationSeconds: 1.8
            ),
            TellHistoryEntry(
                id: "demo-4",
                text: "Kurze Zusammenfassung fürs Team: Vertrauliche Notizen bleiben lokal auf diesem iPhone.",
                createdAt: yesterday,
                source: .mac,
                language: "de-DE",
                durationSeconds: 9.2
            ),
        ]

        let demoMeetings: [TellMeeting] = [
            TellMeeting(
                id: "demo-next",
                title: "Produkt-Check · Wochenstart",
                start: now.addingTimeInterval(45 * 60),
                duration: nil,
                people: ["Anna", "Jonas"],
                openItems: 2,
                isLocalOnly: false,
                notes: ["Offene Punkte aus dem Feedback sortieren", "Release-Checkliste durchgehen"]
            ),
            TellMeeting(
                id: "demo-local-team",
                title: "Vertrauliches Beratungsgespräch",
                start: now.addingTimeInterval(-2 * 3600),
                duration: 2100,
                people: ["Kunde"],
                openItems: 3,
                isLocalOnly: true,
                localLabel: "Kunde",
                notes: [
                    "Anforderungen für den Projektstart im nächsten Monat abgestimmt.",
                    "Vertragsdetails bleiben strikt lokal auf diesem Gerät.",
                ],
                quotes: [
                    TellMeetingQuote(
                        speaker: "Anna",
                        timestamp: "11:14",
                        quote: "Den finalen Entwurf besprechen wir am Dienstag direkt im kleinen Kreis."
                    ),
                ],
                transcript: [
                    TellTranscriptTurn(
                        speaker: "Anna",
                        timestamp: "11:14",
                        text: "Den finalen Entwurf besprechen wir am Dienstag direkt im kleinen Kreis."
                    ),
                ]
            ),
            TellMeeting(
                id: "demo-standard",
                title: "Design-Review · App-Update",
                start: now.addingTimeInterval(-5 * 3600),
                duration: 1800,
                people: ["Miriam", "Tom"],
                openItems: 1,
                isLocalOnly: false,
                notes: [
                    "Neue Typografie und Kontraste für die Startansicht bestätigt.",
                    "Kurzes Handbuch bis Mittwoch 16:00 Uhr fertigstellen.",
                ],
                quotes: [
                    TellMeetingQuote(
                        speaker: "Miriam",
                        timestamp: "09:22",
                        quote: "Donnerstag früh passt gut für die gemeinsame Abnahme."
                    ),
                ]
            ),
            TellMeeting(
                id: "demo-kunde",
                title: "Kundengespräch · Onboarding",
                start: yesterday,
                duration: 2700,
                people: ["Kunde"],
                openItems: 0,
                isLocalOnly: true,
                localLabel: "Intern",
                notes: [
                    "Vertrauliche Anforderungen lokal dokumentiert, verlässt das iPhone nie.",
                ]
            ),
        ]

        var demoGlossary = TellGlossary()
        _ = demoGlossary.addTerm("Supabase")
        _ = demoGlossary.setAlias(heard: "super base", written: "Supabase")
        _ = demoGlossary.addTerm("Kubernetes")
        _ = demoGlossary.setAlias(heard: "kuber netes", written: "Kubernetes")
        _ = demoGlossary.addTerm("SwiftUI")
        _ = demoGlossary.addTerm("TellSync")
        _ = demoGlossary.setAlias(heard: "tel sink", written: "TellSync")
        _ = demoGlossary.addTerm("Markdown")
        demoGlossary.lastSync = now.addingTimeInterval(-180)

        var demoSnippets = TellSnippetBook()
        _ = demoSnippets.add(trigger: "mfg", text: "Viele Grüße")
        _ = demoSnippets.add(trigger: "termin", text: "Schick mir gern zwei passende Zeitfenster für diese Woche.")
        _ = demoSnippets.add(trigger: "stand", text: "Kurzer Zwischenstand: Die Aufgaben laufen planmäßig.")

        companion.loadSnapshotFixture(
            history: demoHistory,
            meetings: demoMeetings,
            glossary: demoGlossary,
            snippets: demoSnippets,
            syncKey: demoSyncKey
        )
        #endif
    }
}
