import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

@Suite("Meeting-Video: Einwilligung, Frist, Sperre")
struct MeetingVideoTests {
    private func meeting(_ id: String, profile: MeetingPrivacyProfile = .privat, video: Bool = false, ended: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> Meeting {
        var m = Meeting(id: id, title: "Gespräch", startedAt: ended.addingTimeInterval(-600), endedAt: ended, profile: profile,
                        consent: ConsentRecord(mode: .consentVideo, givenAt: ended, by: .chat), owner: Attendee(name: "Ich"),
                        segments: [TranscriptSegment(id: "s1", source: .microphone,
                                                     attribution: SpeakerAttribution(speakerId: "owner", label: "Ich", status: .ownerAssumed, evidence: "Mikrofon"),
                                                     t0: 0, t1: 2, text: "Hallo zusammen")],
                        notes: [MeetingNote(id: "n1", text: "Wichtig", typedAtOffset: 3)])
        if video { m.attachVideo(finishedAt: ended) }
        return m
    }

    @Test("consentVideo: gültig nur mit Zeitpunkt und Kanal; Hinweis sagt Bild, Ton, lokal, Frist")
    func consentAndNotice() {
        #expect(!ConsentRecord(mode: .consentVideo).isValid)
        #expect(!ConsentRecord(mode: .consentVideo, givenAt: Date(), by: .none).isValid)
        #expect(ConsentRecord(mode: .consentVideo, givenAt: Date(), by: .verbal).isValid)
        #expect(RecordingMode.consentVideo.keepsAudio && RecordingMode.consentVideo.recordsVideo && !RecordingMode.consentAudio.recordsVideo)
        for p in MeetingPrivacyProfile.allCases {
            let t = ConsentNotice.chatText(mode: .consentVideo, profile: p, videoRetentionDays: 14)
            #expect(t.contains("lokal mit Bild und Ton") && t.contains("nichts geht in eine Cloud") && t.contains("14 Tagen"))
        }
    }

    @Test("Sperre ist fail-closed aus der Netz-Allowlist: POINT und Kunde nie, Standard ja")
    func profileGate() {
        for p in MeetingPrivacyProfile.allCases {
            #expect(p.canExportVideoToClips == !p.capabilities.networkAllowlist.isEmpty)
            #expect(p.allowsMeetingVideo == p.canExportVideoToClips)
        }
        #expect(!MeetingPrivacyProfile.point.canExportVideoToClips && !MeetingPrivacyProfile.kunde.canExportVideoToClips)
        #expect(meeting("a", video: true).canExportVideoToClips)
        #expect(!meeting("b", profile: .point, video: true).canExportVideoToClips)
    }

    @Test("Altes Journal ohne Videofelder bleibt lesbar; Videofelder überleben Kodieren; Strenger kürzt die Frist")
    func modelCompat() throws {
        let old = try MeetingArchive.encoder.encode(meeting("c"))
        #expect(!String(decoding: old, as: UTF8.self).contains("videoFileName"))
        var m = meeting("c", video: true)
        let back = try MeetingArchive.decoder.decode(Meeting.self, from: MeetingArchive.encoder.encode(m))
        #expect(back.videoFileName == "video.mp4" && back.videoExpiresAt == m.videoExpiresAt)
        let ended = m.endedAt!
        #expect(abs(m.videoExpiresAt!.timeIntervalSince(ended) - 30 * 86_400) < 1)
        let tightened = m.changeProfile(to: .point)
        #expect(tightened)
        #expect(m.videoExpiresAt!.timeIntervalSince(ended) <= 2 * 3_600 + 1)
    }

    @Test("Frist löscht nur das Video, nie Transkript oder Notizen; Absturz-Rest verschwindet; laufendes Meeting bleibt")
    func sweep() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tell-video-sweep-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let archive = MeetingArchive(dir: tmp.appendingPathComponent("journal", isDirectory: true), keys: InMemoryJournalKey())
        let c = MeetingCleanup(archive: archive, database: MeetingDatabase(directory: tmp.appendingPathComponent("db", isDirectory: true)),
                               shares: AgentShareStore(url: tmp.appendingPathComponent("shares.json")), audioRoot: tmp.appendingPathComponent("audio", isDirectory: true))
        let due = meeting("due", video: true), running = meeting("run", video: true)
        for m in [due, running] {
            #expect(archive.save(m))
            let u = try #require(c.videoURL(profile: m.profile, meetingID: m.id))
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("video".utf8).write(to: u)
        }
        let part = try #require(c.videoURL(profile: .privat, meetingID: "due", partial: true))
        try Data("x".utf8).write(to: part)

        let early = c.sweepExpiredVideos(now: due.endedAt!.addingTimeInterval(29 * 86_400), except: "run")
        #expect(early.removed.isEmpty && early.partialsRemoved == 1)
        #expect(FileManager.default.fileExists(atPath: c.videoURL(profile: .privat, meetingID: "due")!.path))

        let late = c.sweepExpiredVideos(now: due.endedAt!.addingTimeInterval(31 * 86_400), except: "run")
        #expect(late.removed == ["due"])
        #expect(!FileManager.default.fileExists(atPath: c.videoURL(profile: .privat, meetingID: "due")!.path))
        #expect(FileManager.default.fileExists(atPath: c.videoURL(profile: .privat, meetingID: "run")!.path))   // läuft: unberührt
        let kept = try #require(archive.meeting("due"))
        #expect(kept.videoFileName == nil && kept.segments.count == 1 && kept.notes.count == 1)
    }

    @Test("Fensterwahl: ein Call-Fenster direkt, mehrdeutig oder leer nie still; nie ein Display")
    func windowPolicy() {
        func w(_ id: UInt32, _ b: String, _ app: String, _ title: String, _ size: Double = 800) -> CallWindowCandidate {
            CallWindowCandidate(windowID: id, bundleID: b, appName: app, title: title, width: size, height: size)
        }
        let zoom = w(1, "us.zoom.xos", "Zoom", "Zoom Meeting"), term = w(2, "com.apple.Terminal", "Terminal", "zsh")
        #expect(CallWindowPolicy.pick(from: [zoom, term], preferredBundleID: nil) == .window(zoom))
        // Zoom mit Hauptfenster und Meetingfenster: das Meetingfenster
        let hub = w(3, "us.zoom.xos", "Zoom", "Zoom Workplace")
        #expect(CallWindowPolicy.pick(from: [hub, zoom], preferredBundleID: "us.zoom.xos") == .window(zoom))
        let c1 = w(4, "com.google.Chrome", "Chrome", "Posteingang"), c2 = w(5, "com.google.Chrome", "Chrome", "Docs")
        if case .choose(let list) = CallWindowPolicy.pick(from: [c1, c2, term], preferredBundleID: nil) { #expect(list.count == 3) } else { Issue.record("keine Auswahl") }
        let meet = w(6, "com.google.Chrome", "Chrome", "Meet - abc-defg-hij")
        #expect(CallWindowPolicy.pick(from: [c1, meet], preferredBundleID: nil) == .window(meet))
        #expect(CallWindowPolicy.pick(from: [], preferredBundleID: nil) == .none)
        #expect(CallWindowPolicy.pick(from: [w(7, "us.zoom.xos", "Zoom", "klein", 100)], preferredBundleID: nil) == .none)   // zu klein
    }
}
