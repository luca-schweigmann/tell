import CoreGraphics
import Foundation
import Testing
@testable import TellClips
import TellCore

@Suite("Clip-Datenmodell, Trim, Marker, Datenschutz")
struct ClipModelTests {
    static func manifest(_ profile: MeetingPrivacyProfile, duration: Double = 10) -> ClipManifest {
        var m = ClipManifest(createdAt: Date(timeIntervalSince1970: 1_796_400_000), duration: duration, pixelWidth: 1920, pixelHeight: 1080,
                             source: .region(displayID: 2, rect: CGRect(x: 100, y: 80, width: 960, height: 540)),
                             audio: ClipAudio(microphone: true, systemAudio: true),
                             camera: ClipCameraTrack(initial: CameraBoxLayout()), profile: profile, state: .ready)
        m.trim = ClipTrim(duration: duration)
        return m
    }

    @Test("Manifest übersteht JSON verlustfrei")
    func manifestRoundTrip() throws {
        var m = Self.manifest(.privat)
        m.markers = [FrameMarker(time: 2.5, kind: .arrow, point: CGPoint(x: 0.4, y: 0.6), quote: "Hier springt der Preis zurück")]
        m.clicks = [ClickEvent(time: 2.4, point: CGPoint(x: 0.41, y: 0.61))]
        m.cursor = [CursorSample(time: 0, point: CGPoint(x: 0.5, y: 0.5))]
        var d = ClipDrawingTrack()
        d.record([.arrow(start: .zero, end: CGPoint(x: 0.4, y: 0.6))], at: 2.5)
        m.drawing = d
        m.trim = ClipTrim(start: 1, end: 8, duration: 10)
        let data = try ClipStore.encoder.encode(m)
        let back = try ClipStore.decoder.decode(ClipManifest.self, from: data)
        #expect(back == m)
        #expect(String(decoding: data, as: UTF8.self).contains("\"allowCloudUpload\" : true"))
    }

    @Test("POINT und Kunde: allowCloudUpload = false, auch wenn jemand das JSON umschreibt", arguments: [MeetingPrivacyProfile.point, .kunde])
    func strictProfilesStayOffline(_ p: MeetingPrivacyProfile) throws {
        let m = Self.manifest(p)
        #expect(m.allowCloudUpload == false)
        let json = String(decoding: try ClipStore.encoder.encode(m), as: UTF8.self)
        #expect(json.contains("\"allowCloudUpload\" : false"))
        let tampered = json.replacingOccurrences(of: "\"allowCloudUpload\" : false", with: "\"allowCloudUpload\" : true")
        let back = try ClipStore.decoder.decode(ClipManifest.self, from: Data(tampered.utf8))
        #expect(back.allowCloudUpload == false)
        #expect(back.policy.uploadPermit(to: URL(string: "https://usetell.app/c/upload")!) == nil)
    }

    @Test("POINT und Kunde: jeder Weg nach draußen gesperrt, nur Abspielen und Finder bleiben", arguments: [MeetingPrivacyProfile.point, .kunde])
    func strictDestinations(_ p: MeetingPrivacyProfile) {
        let policy = ClipSharePolicy(profile: p)
        for d in ClipSharePolicy.Destination.allCases {
            let allowed = policy.allows(d)
            #expect(allowed == (d == .localPlayback || d == .revealInFinder), "\(p) \(d)")
        }
        for host in ["https://usetell.app/c/x", "https://my-bucket.r2.cloudflarestorage.com/x", "https://s3.eu-central-1.amazonaws.com/x",
                     "https://p01-content.icloud.com/x"] {
            #expect(policy.uploadPermit(to: URL(string: host)!) == nil)
        }
        #expect(policy.lockReason != nil)
    }

    @Test("Privat und GenAI: Upload nur über HTTPS mit Beleg für genau den Host", arguments: [MeetingPrivacyProfile.privat, .genai])
    func openProfiles(_ p: MeetingPrivacyProfile) {
        let policy = ClipSharePolicy(profile: p)
        #expect(policy.allowCloudUpload)
        #expect(ClipSharePolicy.Destination.allCases.allSatisfy(policy.allows))
        #expect(policy.uploadPermit(to: URL(string: "https://usetell.app/c/up")!)?.host == "usetell.app")
        #expect(policy.uploadPermit(to: URL(string: "http://usetell.app/c/up")!) == nil)
        #expect(policy.lockReason == nil)
    }

    @Test("Trim: Griffe kreuzen sich nie, Mindestlänge, Klemmen an Anfang und Ende")
    func trimHandles() {
        var t = ClipTrim(duration: 10)
        #expect(t.isFull && t.length == 10)
        t.setStart(3)
        t.setEnd(7)
        #expect(t.start == 3 && t.end == 7 && !t.isFull)
        t.setStart(9)   // über das Ende hinaus: bleibt 0,5 s davor
        #expect(t.start == 6.5)
        t.setEnd(1)     // vor den Start: bleibt 0,5 s dahinter
        #expect(t.end == 7)
        t.setStart(-4)
        t.setEnd(40)
        #expect(t.start == 0 && t.end == 10)
        t.setStart(.nan)
        #expect(t.start == 0)
        let short = ClipTrim(start: 0.2, end: 0.1, duration: 0.3)
        #expect(short.end - short.start >= 0 && short.end <= 0.3)
    }

    @Test("Trim: halboffenes Intervall, Zeiten neu bezogen, nächster Griff")
    func trimRetime() {
        let t = ClipTrim(start: 2, end: 6, duration: 10)
        #expect(t.retime(1.99) == nil)
        #expect(t.retime(2) == 0)
        #expect(t.retime(5.5) == 3.5)
        #expect(t.retime(6) == nil)
        #expect(t.nearestHandle(toFraction: 0.1) == .start)
        #expect(t.nearestHandle(toFraction: 0.9) == .end)
        #expect(t.time(atFraction: 0.5) == 5)
        #expect(t.fraction(of: 2.5) == 0.25)
    }

    @Test("Marker, Klicks und Cursor wandern mit dem Trim, Herausgeschnittenes fehlt")
    func markersFollowTrim() {
        var m = Self.manifest(.privat)
        m.markers = [FrameMarker(time: 0.5, kind: .pen, point: .zero), FrameMarker(time: 3, kind: .arrow, point: CGPoint(x: 0.2, y: 0.3)),
                     FrameMarker(time: 9.5, kind: .pin, point: .zero)]
        m.clicks = [ClickEvent(time: 2.9, point: CGPoint(x: 0.2, y: 0.3)), ClickEvent(time: 8.1, point: .zero)]
        m.cursor = (0..<100).map { CursorSample(time: Double($0) / 10, point: .zero) }
        m.trim = ClipTrim(start: 2, end: 8, duration: 10)
        let share = m.trimmedForShare()
        #expect(share.duration == 6)
        #expect(share.markers.map(\.time) == [1])
        #expect(share.markers.first?.kind == .arrow)
        #expect(share.clicks.count == 1 && abs(share.clicks[0].time - 0.9) < 1e-9)
        #expect(share.cursor.allSatisfy { $0.time >= 0 && $0.time < 6 })
        #expect(share.trim.isFull && share.trim.duration == 6)
    }

    @Test("Zeichnung: jeder sichtbare Zustand mit Zeit, Frame-Marker je neuer Markierung")
    func drawingTrack() {
        var d = ClipDrawingTrack()
        let arrow = ClipMark.arrow(start: CGPoint(x: 0.6, y: 0.5), end: CGPoint(x: 0.4, y: 0.7))
        let circle = ClipMark.stroke([CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.3, y: 0.1), CGPoint(x: 0.3, y: 0.3)])
        d.record([], at: 0)                 // leerer Anfang wird nicht gespeichert
        d.record([arrow], at: 1.2)
        d.record([arrow], at: 1.5)          // gleicher Zustand: kein neuer Schnappschuss
        d.record([arrow, circle], at: 2)
        d.record([], at: 4)                 // Rechtsklick leert
        d.record([arrow], at: 4.5)
        #expect(d.snapshots.count == 4)
        #expect(d.marks(at: 1.0).isEmpty)
        #expect(d.marks(at: 1.2) == [arrow])
        #expect(d.marks(at: 3.9) == [arrow, circle])
        #expect(d.marks(at: 4.0).isEmpty)
        #expect(d.marks(at: 4.6) == [arrow])
        // Zeit läuft nie rückwärts: ein verspäteter Zustand gilt ab dem letzten Zeitpunkt
        var late = ClipDrawingTrack()
        late.record([arrow], at: 2)
        late.record([circle], at: 1)
        #expect(late.snapshots.count == 1 && late.marks(at: 2) == [circle] && late.marks(at: 1.5).isEmpty)
        let markers = d.markers
        #expect(markers.map(\.kind) == [.arrow, .pen, .arrow])
        #expect(markers[0].time == 1.2 && markers[0].point == CGPoint(x: 0.4, y: 0.7))
        #expect(markers[1].point == CGPoint(x: 0.2, y: 0.2))
        let trimmed = d.trimmed(to: ClipTrim(start: 1.5, end: 3.5, duration: 5))
        #expect(trimmed.marks(at: 0) == [arrow])
        #expect(trimmed.marks(at: 0.5) == [arrow, circle])
    }

    @Test("Transkript: Trim schneidet Abschnitte, Zitat zum Marker")
    func transcriptQuotes() {
        let segs = [ClipTranscriptSegment(start: 0, end: 2, text: "Ich öffne den Warenkorb."),
                    ClipTranscriptSegment(start: 2.2, end: 5, text: "Hier springt der Preis zurück."),
                    ClipTranscriptSegment(start: 8, end: 9, text: "Danke.")]
        #expect(ClipTranscript.quote(at: 3, in: segs) == "Hier springt der Preis zurück.")
        #expect(ClipTranscript.quote(at: 6.5, in: segs) == "Hier springt der Preis zurück.")
        #expect(ClipTranscript.quote(at: 7.5, in: segs) == "Danke.")
        #expect(ClipTranscript.quote(at: 20, in: segs) == nil)
        let cut = ClipTranscript.trimmed(segs, to: ClipTrim(start: 1, end: 4, duration: 10))
        #expect(cut.count == 2)
        #expect(cut[0].start == 0 && cut[0].end == 1)
        #expect(abs(cut[1].start - 1.2) < 1e-9)
        #expect(cut[1].end == 3)
        let annotated = ClipTranscript.annotate([FrameMarker(time: 3, kind: .arrow, point: .zero)], with: segs)
        #expect(annotated[0].quote == "Hier springt der Preis zurück.")
    }

    @Test("Bildtakt: streng steigend, verworfene Slots werden gezählt")
    func frameGate() {
        var g = ClipFrameGate(fps: 30)
        #expect(g.admit(0) == 0)
        #expect(g.admit(0.01) == nil)
        #expect(g.admit(1.0 / 30) == 1)
        #expect(g.admit(0.2) == 6)
        #expect(g.dropped == 4)
        #expect(g.admit(-1) == nil && g.admit(.nan) == nil)
        var c = ClipClock()
        #expect(c.time(forHost: 5) == nil)
        c.start(at: 100)
        c.start(at: 200)   // zweiter Start ändert nichts
        #expect(c.time(forHost: 99) == nil)
        #expect(c.time(forHost: 101.5) == 1.5)
    }

    @Test("Speicher: POINT/Kunde nie in synchronisierten Ordnern, Abschluss atomar, Teilaufnahme wird gerettet")
    func storeLifecycle() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tellclips-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let synced = ClipStore(root: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Clips"), keys: InMemoryJournalKey())
        #expect(throws: ClipStore.StoreError.self) { try synced.makePartial(id: UUID(), profile: .point) }
        #expect(ClipStore.isSyncedLocation(URL(fileURLWithPath: "/Users/x/Library/CloudStorage/Dropbox/Clips")))
        #expect(!ClipStore.isSyncedLocation(ClipStore.standard.root) || ProcessInfo.processInfo.environment["SUPERWISPR_HOME"] != nil)

        let store = ClipStore(root: tmp, keys: InMemoryJournalKey())
        let m = Self.manifest(.point)
        let partial = try store.makePartial(id: m.id, profile: .point)
        #expect(store.list().isEmpty)   // in Arbeit: unsichtbar
        try Data("x".utf8).write(to: partial.appendingPathComponent(ClipPackage.videoName))
        let pkg = try store.finalize(partial: partial, manifest: m)
        #expect(store.list().map(\.id) == [m.id])
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        var changed = pkg
        changed.manifest.trim = ClipTrim(start: 1, end: 5, duration: 10)
        try store.update(changed)
        #expect(store.package(id: m.id)?.manifest.trim.start == 1)

        // Absturz mitten in einer Aufnahme: Paket in .partial mit Video wird als Teilaufnahme sichtbar
        let crashed = Self.manifest(.privat)
        let dir = try store.makePartial(id: crashed.id, profile: .privat)
        try store.writeManifest(crashed, in: dir)
        try Data("y".utf8).write(to: dir.appendingPathComponent(ClipPackage.videoName))
        let recovered = store.recoverPartials()
        #expect(recovered.count == 1)
        if case .partial = recovered.first?.manifest.state {} else { Issue.record("Teilaufnahme erwartet") }
        #expect(store.list().count == 2)
    }
}
