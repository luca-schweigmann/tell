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

    @Test("A local meeting cannot be unlocked after it ends", arguments: [MeetingPrivacyProfile.kunde, .point])
    func oneWayLock(profile: MeetingPrivacyProfile) throws {
        var meeting = Meeting(
            id: "m-local",
            title: "Test",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: nil,
            profile: profile,
            consent: ConsentRecord(mode: .memoryOnlyTranscript, givenAt: nil, by: .none, noticeText: ""),
            owner: owner
        )
        let changedActive = meeting.changeProfile(to: .privat)
        #expect(!changedActive)
        meeting.endedAt = Date(timeIntervalSince1970: 1_700_000_600)
        let changedFinished = meeting.changeProfile(to: .privat)
        #expect(!changedFinished)
        #expect(meeting.profile == profile)
        #expect(!AgentShareStore.canShare(meeting))
    }
}
