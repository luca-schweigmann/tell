import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

@Suite("AgentShareStore: Freigabe je Meeting, Widerruf, Revision, tell://-Adresse")
struct AgentSharesTests {
    static func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tell-shares-\(UUID().uuidString)/agent-shares.json")
    }

    static func meeting(_ profile: MeetingPrivacyProfile = .privat, id: String = "m-1") -> Meeting {
        var m = SyntheticMeeting.make(profile: profile); m.id = id; return m
    }

    @Test("share und revoke: sichtbar nur solange aktiv, Zustand wird frisch von der Platte gelesen")
    func shareAndRevoke() throws {
        let url = Self.tempFile()
        let store = AgentShareStore(url: url), other = AgentShareStore(url: url)   // „anderer Prozess“
        let m = Self.meeting()
        #expect(store.state(m.id) == .never && !store.isVisible(m, includeProtected: false))
        let s = try store.share(m).get()
        #expect(s.revision == 1 && s.isActive)
        #expect(other.isShared(m.id) && other.isVisible(m, includeProtected: false))
        #expect(other.revoke(m.id))
        #expect(!store.isShared(m.id) && !store.isVisible(m, includeProtected: false))
        guard case .revoked = store.state(m.id) else { Issue.record("erwartet widerrufen"); return }
        #expect(store.revision(for: m) == nil)
        // erneut freigeben: gleicher Inhalt, gleiche Revision
        #expect(try store.share(m).get().revision == 1)
        #expect(other.isVisible(m, includeProtected: false))
        // nie Freigegebenes widerrufen ist ein No-op
        #expect(store.revoke("unbekannt") && store.state("unbekannt") == .never)
    }

    @Test("Revision steigt bei Inhaltsänderung (Notiz, Segment, Titel), nicht ohne")
    func revisionBumps() throws {
        let store = AgentShareStore(url: Self.tempFile())
        var m = Self.meeting()
        _ = store.share(m)
        #expect(store.revision(for: m) == 1 && store.revision(for: m) == 1)
        m.notes.append(MeetingNote(id: "n9", text: "neu", typedAtOffset: 5))
        #expect(store.revision(for: m) == 2)
        m.segments[0].text += " Korrigiert."
        #expect(store.revision(for: m) == 3)
        m.title = "Anderer Titel"
        #expect(store.revision(for: m) == 4)
        #expect(store.revision(for: m) == 4, "stabil, solange nichts ändert")
        // die gesicherte Revision gilt auch für eine zweite Instanz
        #expect(AgentShareStore(url: store.url).revision(for: m) == 4)
        // Änderung während der Freigabe-Pause: erneutes Freigeben zählt hoch
        store.revoke(m.id)
        m.title = "Wieder anders"
        #expect(try store.share(m).get().revision == 5)
    }

    @Test("POINT und Kunde sind nicht freigebbar; ein von Hand eingetragener Eintrag greift nur mit --include-protected")
    func protectedProfiles() throws {
        let store = AgentShareStore(url: Self.tempFile())
        for p in [MeetingPrivacyProfile.point, .kunde] {
            let m = Self.meeting(p, id: "geschuetzt-\(p.rawValue)")
            #expect(!AgentShareStore.canShare(m))
            #expect(store.share(m) == .failure(.protectedProfile))
            #expect(store.state(m.id) == .never)
        }
        #expect(!FileManager.default.fileExists(atPath: store.url.path), "verweigerte Freigabe schreibt nichts")
        for p in [MeetingPrivacyProfile.privat, .genai] { #expect(AgentShareStore.canShare(Self.meeting(p))) }
        // manipulierte Datei mit Eintrag für ein POINT-Meeting
        let point = Self.meeting(.point, id: "point-hand")
        let hand = AgentShare(meetingID: point.id, sharedAt: Date(), revokedAt: nil, revision: 1, fingerprint: AgentShareStore.fingerprint(point))
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try MeetingArchive.encoder.encode(AgentShareStore.File(shares: [hand])).write(to: store.url)
        #expect(store.isShared(point.id))
        #expect(!store.isVisible(point, includeProtected: false))
        #expect(store.isVisible(point, includeProtected: true))
    }

    @Test("Datei: 0600, Ordner 0700, nur IDs, Zeiten, Revision, Prüfsumme – kein Titel, keine Notiz, kein Transkript")
    func fileHasNoContent() throws {
        let store = AgentShareStore(url: Self.tempFile())
        var m = Self.meeting()
        m.title = "Streng geheimer Titel"
        _ = store.share(m)
        _ = store.share(Self.meeting(id: "m-2"))
        store.revoke(m.id)                                   // mehrere Schreibvorgänge: Rechte bleiben
        m.notes.append(MeetingNote(id: "n7", text: "Zusatz", typedAtOffset: 1))
        _ = store.revision(for: Self.meeting(id: "m-2"))
        let fm = FileManager.default
        let mode = try #require(fm.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int)
        #expect(mode == 0o600)
        let dirMode = try #require(fm.attributesOfItem(atPath: store.url.deletingLastPathComponent().path)[.posixPermissions] as? Int)
        #expect(dirMode == 0o700)
        let text = try String(contentsOf: store.url, encoding: .utf8)
        for secret in ["Streng geheimer Titel", "Budget", "Euro", "Yoga", "Flyer", "Sam"] { #expect(!text.contains(secret), "\(secret) in der Freigabe-Datei") }
        #expect(text.contains("m-1") && text.contains("m-2") && text.contains("fingerprint"))
        #expect(store.all().count == 2)
        // keine Reste; die stabile Lock-Datei (flock, 0600) bleibt bewusst liegen
        #expect(Set(try fm.contentsOfDirectory(atPath: store.url.deletingLastPathComponent().path)) == ["agent-shares.json", ".agent-shares.lock"],
                "keine Reste")
        #expect(try #require(fm.attributesOfItem(atPath: store.lockURL.path)[.posixPermissions] as? Int) == 0o600)
    }

    static func url(_ s: String) throws -> URL { try #require(URL(string: s)) }

    @Test("quoteLink und parse: Rundweg, auch mit Sonderzeichen in IDs")
    func linkRoundTrip() throws {
        let plain = AgentShareStore.quoteLink(meeting: "synthetic-0001", segment: "s02", revision: 3)
        #expect(plain == "tell://meeting/synthetic-0001/s02?rev=3")
        let p = try #require(AgentShareStore.parse(try Self.url(plain)))
        #expect(p == AgentShareStore.Link(meeting: "synthetic-0001", segment: "s02", revision: 3))
        for (m, s) in [("Team Jour fixe", "seg 1"), ("a/b", "c?d"), ("x#y", "z%20"), ("Übung ä", "s–1"), ("a&b=c", "s+1")] {
            let link = AgentShareStore.quoteLink(meeting: m, segment: s, revision: 12)
            let url = try Self.url(link)
            let back = try #require(AgentShareStore.parse(url), Comment(rawValue: link))
            #expect(back == AgentShareStore.Link(meeting: m, segment: s, revision: 12), "\(link)")
        }
        let onlyMeeting = try #require(AgentShareStore.parse(try Self.url("tell://meeting/abc")))
        #expect(onlyMeeting == AgentShareStore.Link(meeting: "abc", segment: nil, revision: nil))
        #expect(AgentShareStore.parse(try Self.url("https://example.org/meeting/abc")) == nil)
        #expect(AgentShareStore.parse(try Self.url("tell://settings/abc")) == nil)
    }

    @Test("Zitat-Antwort im Astra-Vertrag meeting.quote")
    func quoteShape() throws {
        let m = Self.meeting()
        let seg = try #require(m.segment("s02"))
        let q = MeetingAgentJSON.quote(m, segment: seg, revision: 2)
        #expect(q["schema"] as? Int == 1 && q["kind"] as? String == "meeting.quote" && q["source"] as? String == "transcript")
        #expect(q["meeting"] as? String == m.id && q["segment"] as? String == "s02" && q["revision"] as? Int == 2)
        #expect(q["start_ms"] as? Int == 20_000 && q["end_ms"] as? Int == 32_000)
        #expect(q["channel"] as? String == "system" && q["speaker_label"] as? String == "Gegenüber")
        #expect(q["text"] as? String == SyntheticMeeting.budgetSentence)
        #expect(q["playback"] as? String == "tell://meeting/synthetic-0001/s02?rev=2" || q["playback"] as? String == "tell://meeting/\(m.id)/s02?rev=2")
        #expect(MeetingAgentJSON.channel(try #require(m.segment("s01"))) == "mic")
    }

    // MARK: deepsec P1 · AgentShares.swift:137 – prozessübergreifendes flock

    @Test("flock auf stabiler Lock-Datei (0600): Widerruf wartet auf fremde Sperre, ein gleichzeitiger MCP-Abruf überschreibt ihn nie")
    func crossProcessLockKeepsRevoke() throws {
        let url = Self.tempFile()
        let app = AgentShareStore(url: url), mcp = AgentShareStore(url: url)   // getrennte Instanzen = getrennte Prozesse
        let m = Self.meeting()
        _ = try app.share(m).get()
        let mode = try #require(FileManager.default.attributesOfItem(atPath: app.lockURL.path)[.posixPermissions] as? Int)
        #expect(mode == 0o600)

        // 1. Ein anderer Prozess hält die Sperre (eigener Dateideskriptor, wie `tell-mcp`): der Widerruf wartet
        let fd = open(app.lockURL.path, O_RDWR)
        #expect(fd >= 0 && flock(fd, LOCK_EX) == 0)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { _ = app.revoke(m.id); done.signal() }
        #expect(done.wait(timeout: .now() + 0.3) == .timedOut, "Widerruf schreibt nicht an der fremden Sperre vorbei")
        #expect(mcp.isShared(m.id))
        flock(fd, LOCK_UN)
        close(fd)
        #expect(done.wait(timeout: .now() + 5) == .success)
        #expect(!mcp.isShared(m.id))

        // 2. Wettlauf: MCP-Abrufe mit geändertem Inhalt (schreiben Revisionen) gegen einen Widerruf aus der App
        for round in 0..<25 {
            var changing = Self.meeting(id: "race-\(round)")
            _ = try app.share(changing).get()
            let group = DispatchGroup()
            DispatchQueue.global().async(group: group) {
                for i in 0..<40 {
                    changing.title = "Revision \(i)"
                    _ = mcp.revision(for: changing)
                }
            }
            DispatchQueue.global().async(group: group) {
                usleep(useconds_t.random(in: 0...3000))
                #expect(app.revoke("race-\(round)"))
            }
            #expect(group.wait(timeout: .now() + 20) == .success)
            guard case .revoked = AgentShareStore(url: url).state("race-\(round)") else {
                Issue.record("Runde \(round): Widerruf durch MCP-Abruf überschrieben")
                continue
            }
            #expect(mcp.revision(for: changing) == nil)
        }
    }
}
