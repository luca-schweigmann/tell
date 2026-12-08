import Foundation
import TellCore

/// Synthetisches Beispiel-Meeting für Smoke-Runner und Tests (fiktive Personen, keine echten Daten). Enthält gezielt
/// die schweren Fälle: Lautsprecher-Echo, gleichzeitiges „ja“, Zahlenfalle (15 geplant / 50 beschlossen),
/// Tausenderpunkt, späte Notiz mit Beleg außerhalb des Fensters, nicht notiertes Thema, Zusage als To-do.
public enum SyntheticMeeting {
    public static let owner = Attendee(name: "Alex Muster")
    public static let guest = Attendee(name: "Sam Beispiel")

    static func me(_ id: String, _ t0: Double, _ t1: Double, _ text: String) -> TranscriptSegment {
        TranscriptSegment(id: id, source: .microphone,
                          attribution: SpeakerAttribution(speakerId: "owner", label: owner.name, status: .ownerAssumed, evidence: "Mikrofonspur"),
                          t0: t0, t1: t1, text: text, confidence: 0.95)
    }

    static func them(_ id: String, _ t0: Double, _ t1: Double, _ text: String) -> TranscriptSegment {
        TranscriptSegment(id: id, source: .system(process: "us.zoom.xos"),
                          attribution: SpeakerAttribution(speakerId: "system-A", label: guest.name, status: .candidate,
                                                          evidence: "einziger weiterer Kalendergast"),
                          t0: t0, t1: t1, text: text, confidence: 0.93)
    }

    public static let budgetSentence = "Ich hatte für den Kurs ursprünglich 15 Euro pro Stunde geplant, aber wir haben dann 50 Euro pro Stunde beschlossen."

    public static func make(profile: MeetingPrivacyProfile = .privat, start: Date = Date(timeIntervalSince1970: 1_796_400_000)) -> Meeting {
        let segments = [
            me("s01", 10, 18, "Hallo Sam, schön dass es klappt. Heute geht es um das Budget für den Yoga-Kurs."),
            them("s02", 20, 32, budgetSentence),
            // Echo: das Mikrofon hört den Lautsprecher mit (leicht verzögert, fast gleicher Wortlaut)
            me("s03", 20.2, 31.8, "Ich hatte für den Kurs ursprünglich 15 Euro pro Stunde geplant aber wir haben dann 50 Euro pro Stunde beschlossen."),
            // beide sagen gleichzeitig „ja“: zwei Äußerungen, kein Echo
            me("s04", 40, 41, "Ja."),
            them("s05", 40.1, 41.2, "Ja."),
            them("s06", 60, 75, "Starttermin ist der 12. Januar, wir rechnen mit 1.500 Euro Einnahmen im ersten Monat."),
            me("s07", 80, 88, "Ich schicke dir bis Freitag den Entwurf für den Flyer."),
            them("s08", 200, 215, "Noch was zur Halle: Die Hallenmiete steigt nicht, sie bleibt bei 300 Euro im Monat."),
            them("s09", 300, 320, "Übrigens wollen wir im Frühjahr einen Workshop zur Atemtechnik für Anfänger anbieten, vielleicht samstags vormittags."),
        ]
        let notes = [
            MeetingNote(id: "n1", text: "Budget Yoga-Kurs", typedAtOffset: 34),
            MeetingNote(id: "n2", text: "Start 12. Januar, 1.500 € Einnahmen", typedAtOffset: 77),
            MeetingNote(id: "n3", text: "todo Flyer-Entwurf an Sam", typedAtOffset: 90),
            // spät notiert: Beleg liegt Minuten vorher, außerhalb des Fensters
            MeetingNote(id: "n4", text: "Hallenmiete bleibt gleich", typedAtOffset: 600),
        ]
        return Meeting(id: "synthetic-0001", title: "New note", startedAt: start, endedAt: start.addingTimeInterval(610),
                       profile: profile, consent: .memoryOnly, owner: owner, attendees: [owner, guest],
                       calendarEventTitle: "Yoga-Kurs Planung mit Sam", segments: segments, notes: notes)
    }
}
