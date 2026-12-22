import Foundation
import TellCore
import TellMCP
import TellMeetings
import XCTest
@testable import SuperWispr

/// Welle 1 auf dem Mac: alles Neue ist per ⌘F auffindbar, Texte sind klar und deutsch,
/// Verlauf und Meetings zeigen Zustand, Herkunft und Schutz ohne Fachjargon.
@MainActor
final class Wave1PolishTests: XCTestCase {
    // MARK: ⌘F findet jede neue Einstellung, deutsch und englisch

    func testNewSettingsAreFoundBySynonyms() {
        let examples: [(String, SettingsTarget)] = [
            ("Profil", .profiles), ("Profile", .profiles), ("Diktierprofil", .profiles),
            ("Modus", .profiles), ("Mode", .profiles), ("Superwhisper", .profiles), ("Auto-Switch", .profiles),
            ("Kurztaste", .profiles),
            ("Datei", .fileTranscription), ("MP3", .fileTranscription), ("Datei transkribieren", .fileTranscription),
            ("Profil Sync", .profileSync), ("Profil-Sync", .profileSync),
            ("Diktat-Sync", .dictationSync), ("Diktate Sync", .dictationSync), ("Diktat iPhone", .dictationSync),
            ("Sync", .sync), ("Handy", .sync),
            ("Webhook", .advanced(.developer)), ("MCP", .advanced(.developer)), ("HTTP", .advanced(.developer)),
            ("Token", .advanced(.developer)), ("Scopes", .advanced(.developer)), ("CLI", .advanced(.developer)),
            ("REST", .advanced(.developer)), ("API", .agents),
        ]
        for (query, target) in examples {
            XCTAssertEqual(SettingsSearchIndex.search(query).first?.id, target, query)
        }
        // „API“ führt auch zur HTTP-API unter „Für Entwickler“
        XCTAssertTrue(SettingsSearchIndex.search("API").map(\.id).contains(.advanced(.developer)))
        // Sync zeigt alle drei Abgleiche, das Gerät zuerst
        XCTAssertEqual(SettingsSearchIndex.search("Sync").map(\.id).prefix(3), [.sync, .dictationSync, .profileSync])
    }

    func testNewTargetsLandOnTheirTab() {
        XCTAssertEqual(SettingsTarget.profiles.tab, .dictation)
        XCTAssertEqual(SettingsTarget.profileSync.tab, .dictation)
        XCTAssertEqual(SettingsTarget.fileTranscription.tab, .dictation)
        XCTAssertEqual(SettingsTarget.dictationSync.tab, .general)
        // Der Diktat-Abgleich steht im Geräte-Sync-Blatt: die Suche markiert die Zeile, die es öffnet
        XCTAssertEqual(SettingsTarget.dictationSync.anchor, .sync)
        XCTAssertEqual(SettingsTarget.profiles.anchor, .profiles)
    }

    /// Suchtreffer und Schalter heißen gleich, sonst sucht man nach dem Sprung vergeblich
    func testHitTitlesMatchTheControls() {
        let titles = Dictionary(SettingsSearchIndex.entries.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(titles[.dictationSync], DeviceSyncSection.dictationTitle)
        XCTAssertEqual(titles[.profiles], ProfileSettings.title)
        XCTAssertEqual(titles[.fileTranscription], ProfileSettings.fileTitle)
    }

    // MARK: Profile

    func testDeliveryActionsArePlainAndDistinct() {
        let titles = DeliveryAction.allCases.map(\.title)
        XCTAssertEqual(Set(titles).count, titles.count)
        for action in DeliveryAction.allCases {
            XCTAssertFalse(action.title.isEmpty)
            XCTAssertFalse(action.explanation.isEmpty)
            XCTAssertFalse(action.title.localizedCaseInsensitiveContains("signiert"), action.title)
        }
        // Der Programm-Hook warnt, Webhooks nennen die Rettung, wenn die Zustellung scheitert
        XCTAssertTrue(DeliveryAction.localCommand.explanation.localizedCaseInsensitiveContains("vertrau"))
        XCTAssertTrue(DeliveryAction.webhookEvent.explanation.contains("Rettung"))
    }

    func testProfileSummaryIsCalm() {
        var plain = DictationProfile(name: "Normal")
        XCTAssertNil(ProfileSettings.summary(plain))
        plain.hotkey = 2
        XCTAssertEqual(ProfileSettings.summary(plain), "⌃⌥2")

        var web = DictationProfile(name: "Web")
        web.domains = ["github.com", "linear.app", "notion.so", "figma.com"]
        web.delivery = .clipboardOnly
        XCTAssertEqual(ProfileSettings.summary(web),
                       "Automatisch in github.com, linear.app, notion.so und 1 weiteren, \(DeliveryAction.clipboardOnly.title)")
    }

    func testTakenNamesWhatCollides() {
        var a = DictationProfile(name: "Code")
        a.hotkey = 3
        var b = DictationProfile(name: "code")
        XCTAssertEqual(ProfileSettings.taken(b, in: [a]), "Es gibt schon ein Profil „Code“.")
        b.name = "Mail"
        b.hotkey = 3
        XCTAssertEqual(ProfileSettings.taken(b, in: [a]), "⌃⌥3 gehört schon zu „Code“.")
        b.name = ""
        XCTAssertEqual(ProfileSettings.taken(b, in: [a]), "Gib dem Profil einen Namen.")
        // Das Profil kollidiert nie mit sich selbst
        XCTAssertEqual(ProfileSettings.taken(a, in: [a]), "Name oder Kurztaste ist schon vergeben.")
    }

    // MARK: Verlauf: Datei, Fortschritt, Player

    func testFileStatusAndFailureNameTheFile() {
        XCTAssertEqual(HistoryAudio.status(file: "Call.mp3", index: 0, count: 1), "„Call.mp3“ wird transkribiert …")
        XCTAssertEqual(HistoryAudio.status(file: "b.m4a", index: 1, count: 3), "2 von 3: „b.m4a“ wird transkribiert …")
        let error = NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "Datei ist leer."])
        XCTAssertEqual(HistoryAudio.failure(file: "a.wav", error), "„a.wav“: Datei ist leer.")
        XCTAssertEqual(HistoryImport.alertTitle, "Datei nicht transkribiert")
    }

    func testDropRefusalExplainsWhy() {
        let mp3 = URL(fileURLWithPath: "/tmp/a.MP3"), pdf = URL(fileURLWithPath: "/tmp/a.pdf")
        XCTAssertNil(HistoryPane.dropRefusal([mp3], busy: false))
        XCTAssertEqual(HistoryPane.dropRefusal([mp3], busy: true), "Eine Datei wird bereits verarbeitet.")
        XCTAssertEqual(HistoryPane.dropRefusal([mp3, pdf], busy: false), FileTranscription.Failure.unsupported.localizedDescription)
        XCTAssertNotNil(HistoryPane.dropRefusal([], busy: false))
        XCTAssertNotNil(HistoryPane.dropRefusal([URL(string: "https://example.com/a.mp3")!], busy: false))
    }

    func testPlayerTimeNeverShowsGarbage() {
        XCTAssertEqual(HistoryAudioControls.time(0), "0:00")
        XCTAssertEqual(HistoryAudioControls.time(83.9), "1:23")
        XCTAssertEqual(HistoryAudioControls.time(-4), "0:00")
        XCTAssertEqual(HistoryAudioControls.time(.nan), "0:00")
        XCTAssertEqual(HistoryAudioControls.time(.infinity), "0:00")
    }

    // MARK: Agents: lokale HTTP-API

    func testHTTPCommandsAreReadOnlyAndRevocable() {
        let text = AgentConnect.httpCommands(helper: "/Applications/Tell.app/Contents/MacOS/tell-mcp", port: 48671)
        XCTAssertTrue(text.contains("token create --scopes read:meetings,read:dictations,mcp"))
        XCTAssertFalse(text.contains("write:"))
        XCTAssertTrue(text.contains("serve --http --port 48671"))
        XCTAssertTrue(text.contains(MCPClientSetup.httpEndpoint(port: 48671)))
        XCTAssertTrue(text.contains("token revoke"))
        XCTAssertFalse(text.contains("0.0.0.0"))
        // Jede Zeile ist Kommentar oder ein Befehl, der mit dem Programm beginnt
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            XCTAssertTrue(line.hasPrefix("export TELL_TOKEN=") || line.hasPrefix("/Applications/"), String(line))
        }
    }

    func testHTTPCommandsQuoteAwkwardPaths() {
        let text = AgentConnect.httpCommands(helper: "/Users/x/My Apps/Tell's.app/tell-mcp")
        XCTAssertTrue(text.contains("'/Users/x/My Apps/Tell'\\''s.app/tell-mcp' serve --http"))
    }

    // MARK: Meetings: Herkunft, Belege, Schutz

    func testAttendeesShowCompanyAndMailOnlyInHelp() throws {
        XCTAssertNil(MeetingDetailsCopy.attendees([]))
        let guests = [Attendee(name: "Ada", email: "ada@example.com", company: "Acme"), Attendee(name: "Bo", company: "")]
        let shown = try XCTUnwrap(MeetingDetailsCopy.attendees(guests))
        XCTAssertEqual(shown.line, "Ada (Acme), Bo")
        XCTAssertEqual(shown.help, "Ada (Acme) <ada@example.com>\nBo")
    }

    func testOrganizationLabelNeverOverflows() {
        XCTAssertEqual(MeetingDetailsCopy.organization(folders: [], tags: []), MeetingDetailsCopy.organizeEmpty)
        XCTAssertEqual(MeetingDetailsCopy.organization(folders: ["Kunden"], tags: ["q1"]), "Kunden, #q1")
        XCTAssertEqual(MeetingDetailsCopy.organization(folders: ["A", "B"], tags: ["x", "y", "z"]), "A, B, #x +2")
        XCTAssertEqual(MeetingDetailsCopy.organizationHelp(folders: ["A", "B"], tags: ["x", "y", "z"]), "A, B, #x, #y, #z")
    }

    func testAgentNoteNamesItsAuthor() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let note = AgentNote(id: "n", agentId: "codex", templateId: nil, title: "Aufgaben", markdown: "- a",
                             segmentRefs: [], updatedAt: now.addingTimeInterval(-7200))
        let origin = MeetingDetailsCopy.origin(note, now: now)
        XCTAssertTrue(origin.hasPrefix("von codex, "), origin)
        XCTAssertTrue(origin.contains("2"), origin)
    }

    func testLocalOnlyMeetingsAreClosedToAgents() {
        // Was die Zeile verspricht, muss der Zugriff halten: lokale Profile sind für Agents gesperrt
        for profile in MeetingPrivacyProfile.allCases where profile.isLocalOnly {
            XCTAssertFalse(AgentShareStore.canShare(SyntheticMeeting.make(profile: profile)), "\(profile)")
        }
        XCTAssertTrue(MeetingDetailsCopy.localLock.contains("Kein Agent"))
        XCTAssertTrue(MeetingDetailsCopy.agentNotesHint.contains(MeetingDetailsCopy.myNotes))
    }
}
