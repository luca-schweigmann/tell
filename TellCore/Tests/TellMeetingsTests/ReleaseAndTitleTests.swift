import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

@Suite("Meeting Release & Auto-Title")
struct ReleaseAndTitleTests {
    private let owner = Attendee(name: "Luca")

    @Test("Timestamp placeholder titles are replaced by topic title")
    func timestampPlaceholdersReplaced() {
        #expect(MeetingTitle.isPlaceholder("Meeting 07:50 Uhr"))
        #expect(MeetingTitle.isPlaceholder("Meeting 7.50 Uhr"))
        #expect(MeetingTitle.isPlaceholder("Meeting 07:50"))
        #expect(MeetingTitle.isPlaceholder("Gespräch 14:20 Uhr"))
        #expect(!MeetingTitle.isPlaceholder("Roadmap Q4 mit Max"))

        let segments = [
            TranscriptSegment(id: "s1", source: .microphone,
                              attribution: SpeakerAttribution(speakerId: "owner", label: "owner", status: .candidate, evidence: "test"),
                              t0: 0, t1: 5,
                              text: "Wir besprechen heute den Zeitplan für die Produktplanung und den Produktstart."),
            TranscriptSegment(id: "s2", source: .system(process: nil),
                              attribution: SpeakerAttribution(speakerId: "system-A", label: "system-A", status: .candidate, evidence: "test"),
                              t0: 5, t1: 10,
                              text: "Genau, der Zeitplan für die Produktplanung steht bis Freitag.")
        ]
        let titled = MeetingTitle.make(
            current: "Meeting 07:50 Uhr",
            calendarTitle: nil,
            attendees: [owner],
            owner: owner,
            segments: segments
        )
        #expect(!MeetingTitle.isPlaceholder(titled))
        #expect(titled != "Meeting 07:50 Uhr")
        #expect(titled.contains("Produktplanung") || titled.contains("Zeitplan"))

        // Explicit custom title is preserved untouched
        let kept = MeetingTitle.make(
            current: "Wochenplanung Team",
            calendarTitle: "Andere Überschrift",
            attendees: [owner],
            owner: owner,
            segments: segments
        )
        #expect(kept == "Wochenplanung Team")
    }

    @Test("Explicit releaseToStandard only unlocks finished local meetings while changeProfile stays one-way")
    func explicitReleasePreservesOneWayInvariant() throws {
        var activeLocal = Meeting(
            id: "m-active",
            title: "Vertraulich",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: nil,
            profile: .kunde,
            consent: ConsentRecord(mode: .memoryOnlyTranscript, givenAt: nil, by: .none, noticeText: ""),
            owner: owner
        )
        // Strict one-way changeProfile still blocks Lokal -> Standard (.privat)
        let changedActive = activeLocal.changeProfile(to: .privat)
        #expect(!changedActive)
        #expect(activeLocal.profile == MeetingPrivacyProfile.kunde)
        // Active recording cannot be released
        let releasedActive = activeLocal.releaseToStandard()
        #expect(!releasedActive)
        #expect(activeLocal.profile == MeetingPrivacyProfile.kunde)

        // Finished local meeting can be explicitly released to standard (.privat)
        activeLocal.endedAt = Date(timeIntervalSince1970: 1_700_000_600)
        let changedFinished = activeLocal.changeProfile(to: .privat)
        #expect(!changedFinished)
        let releasedFinished = activeLocal.releaseToStandard()
        #expect(releasedFinished)
        #expect(activeLocal.profile == MeetingPrivacyProfile.privat)

        // Cleanup moves record from tell-protected.db to tell.db and scrubs protected copy
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tell-release-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let archive = MeetingArchive(dir: tmp.appendingPathComponent("journal", isDirectory: true), keys: InMemoryJournalKey())
        let db = MeetingDatabase(directory: tmp.appendingPathComponent("db", isDirectory: true))
        let shares = AgentShareStore(url: tmp.appendingPathComponent("shares.json"))
        let cleanup = MeetingCleanup(archive: archive, database: db, shares: shares, audioRoot: tmp.appendingPathComponent("audio", isDirectory: true))

        var localFinished = Meeting(
            id: "m-local-done",
            title: "Meeting 07:50 Uhr",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: Date(timeIntervalSince1970: 1_700_000_600),
            profile: .kunde,
            consent: ConsentRecord(mode: .memoryOnlyTranscript, givenAt: nil, by: .none, noticeText: ""),
            owner: owner
        )
        #expect(archive.save(localFinished))
        _ = try db.save(localFinished)
        #expect(try !db.hasStandardCopy(localFinished.id))

        let releasedDone = localFinished.releaseToStandard()
        #expect(releasedDone)
        let outcome = cleanup.releaseToStandard(localFinished)
        #expect(outcome.ok)
        #expect(outcome.standardChanged)
        #expect(try db.hasStandardCopy(localFinished.id))
        let reloaded = try archive.authoritativeMeeting(localFinished.id)
        #expect(reloaded?.profile == MeetingPrivacyProfile.privat)
    }
}
