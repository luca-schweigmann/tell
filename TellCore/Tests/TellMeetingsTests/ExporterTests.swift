import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

@Suite("Granola-kompatibler Export")
struct ExporterTests {
    static func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tm-export-\(UUID().uuidString)", isDirectory: true)
    }

    static func prepared(_ profile: MeetingPrivacyProfile = .privat) async throws -> (Meeting, MeetingSummary) {
        var m = SyntheticMeeting.make(profile: profile)
        m.title = MeetingTitle.make(current: m.title, calendarTitle: m.calendarEventTitle, attendees: m.attendees, owner: m.owner, segments: m.segments)
        return (m, try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m))
    }

    /// Erwartungswerte aus `granola_api_sync.slugify` (Python, 29.11.2026)
    @Test("slugify identisch zu granola_api_sync.py", arguments: [
        ("Kaffee mit Janna: Q1-Planung", "kaffee-mit-janna-q1-planung"),
        ("  Fitness/Teammeeting #12 [Entwurf]  ", "fitness-teammeeting-12-entwurf"),
        ("Über Ärger & Öl — 50 € Budget?", "über-ärger-&-öl-—-50-€-budget"),
        ("", "untitled"),
        ("...---", "untitled"),
        (String(repeating: "a", count: 90), String(repeating: "a", count: 80)),
        ("Jour Fixe: Team | Musterstadt", "jour-fixe-team-musterstadt"),
        ("Café-Brainstorm.  Mit   Leerzeichen", "café-brainstorm.-mit-leerzeichen"),
    ])
    func slugify(_ input: String, _ expected: String) {
        #expect(GranolaBundleExporter.slugify(input) == expected)
    }

    @Test("Schreibt nie in echte Granola-Ordner")
    func refusesGranola() async throws {
        let (m, s) = try await Self.prepared()
        let root = Self.tempRoot().appendingPathComponent("02_reference/sources/granola/api_raw")
        #expect(throws: GranolaBundleExporter.ExportError.refusingGranolaFolder(root.path)) {
            try GranolaBundleExporter.export(m, summary: s, to: root)
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("Bundle: Dateien, Ordnername, Keys und Werte wie Granola")
    func format() async throws {
        let (m, s) = try await Self.prepared()
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let out = try GranolaBundleExporter.export(m, summary: s, to: root, exportedAt: m.startedAt.addingTimeInterval(700))
        guard case .written(let dir) = out else { Issue.record("\(out)"); return }
        #expect(dir.lastPathComponent == "2026-12-04 - yoga-kurs-planung-mit-sam -- tm_synthetic-0001")
        let files = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        #expect(files == ["note.json", "metadata.md", "summary.md", "transcript.json", "transcript.md", "notes.md"])
        let note = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("note.json"))) as? [String: Any])
        let granolaKeys: Set<String> = ["attendees", "calendar_event", "created_at", "folder_membership", "id", "object", "owner",
                                        "space_membership", "summary_markdown", "summary_text", "title", "transcript", "updated_at", "web_url"]
        #expect(granolaKeys.isSubset(of: Set(note.keys)))
        #expect(note["id"] as? String == "tm_synthetic-0001" && note["object"] as? String == "note")
        #expect((note["folder_membership"] as? [[String: Any]])?.first?["name"] as? String == "Personal")
        let tm = try #require(note["tell_meetings"] as? [String: Any])
        #expect(tm["profile"] as? String == "privat" && tm["audio_exported"] as? Bool == false && tm["suspected_echo_segments"] as? Int == 1)
        let transcript = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("transcript.json"))) as? [[String: Any]])
        #expect(transcript.count == m.segments.count)
        let sources = Set(transcript.compactMap { ($0["speaker"] as? [String: Any])?["source"] as? String })
        #expect(sources == ["microphone", "speaker"])
        #expect(transcript.allSatisfy { ($0["start_time"] as? String)?.range(of: #"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$"#, options: .regularExpression) != nil })
        let md = try String(contentsOf: dir.appendingPathComponent("transcript.md"), encoding: .utf8)
        #expect(md.contains("source: tell-meetings\n") && md.contains("speaker_map:\n  \"Mikrofon\": \"Alex Muster\"") && md.contains("speaker_map_review: needs-review"))
        #expect(md.contains("**Mikrofon (Echo?)**"))
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("note.json").path)
        #expect((attrs[.posixPermissions] as? Int) == 0o600)
    }

    @Test("Idempotent, Revision ersetzt atomar, Titelwechsel hinterlässt genau ein Bundle")
    func dedupe() async throws {
        let (m, s) = try await Self.prepared()
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try GranolaBundleExporter.export(m, summary: s, to: root)
        #expect(try GranolaBundleExporter.export(m, summary: s, to: root) == .unchanged(first.url))

        var m2 = m
        m2.notes.append(MeetingNote(id: "n5", text: "Workshop Atemtechnik", typedAtOffset: 330))
        let s2 = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m2)
        let r2 = try GranolaBundleExporter.export(m2, summary: s2, to: root)
        #expect(r2 == .replaced(first.url))

        var m3 = m2
        m3.title = "Yoga-Kurs: Budget & Start"
        let r3 = try GranolaBundleExporter.export(m3, summary: s2, to: root)
        guard case .replaced(let dir3) = r3 else { Issue.record("\(r3)"); return }
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(entries == [dir3.lastPathComponent], "\(entries)")   // keine Reste, keine .tmp/.old-Ordner
    }

    @Test(arguments: [MeetingPrivacyProfile.point, .kunde])
    func localExportDenied(_ profile: MeetingPrivacyProfile) async throws {
        let (m, summary) = try await Self.prepared(profile)
        let root = Self.tempRoot().appendingPathComponent("export")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: GranolaBundleExporter.ExportError.protectedMeeting) {
            try GranolaBundleExporter.export(m, summary: summary, to: root)
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("Export enthält nie Audio, auch bei Einwilligungs-Modus")
    func noAudio() async throws {
        var (m, s) = try await Self.prepared(.privat)
        m.consent = ConsentRecord(mode: .consentAudio, givenAt: m.startedAt, by: .chat)
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try GranolaBundleExporter.export(m, summary: s, to: root).url
        let all = try FileManager.default.subpathsOfDirectory(atPath: dir.path)
        #expect(!all.contains { $0.hasSuffix(".wav") || $0.hasSuffix(".part") || $0.hasSuffix(".m4a") })
        let note = try String(contentsOf: dir.appendingPathComponent("note.json"), encoding: .utf8)
        #expect(note.contains("\"mode\" : \"consentAudio\"") && note.contains("\"name\" : \"\(m.profile.folderName)\""))
    }

    @Test("Meeting-JSON ist versioniert und rund-trip-fähig")
    func codable() throws {
        let m = SyntheticMeeting.make()
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let back = try dec.decode(Meeting.self, from: enc.encode(m))
        #expect(back.schemaVersion == Meeting.schemaVersion && back.segments == m.segments && back.notes == m.notes && back.profile == m.profile)
    }
}
