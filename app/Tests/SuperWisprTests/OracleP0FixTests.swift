import AVFoundation
import CoreGraphics
import FluidAudio
import Foundation
import TellCore
import TellMeetings
import XCTest
@testable import SuperWispr

/// Nachweise für die Oracle-macOS-P0-Fixes (Feld/SSD, Meeting-Wechsel, Einfügebeleg, App-Shot, Beenden, Sprache).
@MainActor
final class OracleP0FixTests: XCTestCase {
    private final class Barrier: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func open() {
            lock.lock()
            opened = true
            let waiting = waiters
            waiters = []
            lock.unlock()
            for waiter in waiting { waiter.resume() }
        }

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if opened {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }
    }

    private final class BlockingEnricher: NoteEnricher, @unchecked Sendable {
        let name = "blocking-test"
        let endpoint: URL? = nil
        let started = Barrier()
        let release = Barrier()

        func enrich(note: MeetingNote, evidence: [TranscriptSegment], meeting: Meeting) async throws -> [EvidencedClaim] {
            started.open()
            await release.wait()
            return []
        }
    }

    private final class ShotLog: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [[String]] = []
        func add(_ args: [String]) { lock.withLock { calls.append(args) } }
        var all: [[String]] { lock.withLock { calls } }
    }

    private func tempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-oracle-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: P0 #2 — Passwortfeld nie auf der SSD

    func testAudioStaysInRamUntilSafeFieldCheckAndSecureNeverCreatesSpool() async throws {
        let root = try tempDir("field")
        defer { try? FileManager.default.removeItem(at: root) }

        let safeDir = root.appendingPathComponent("safe", isDirectory: true)
        try FileManager.default.createDirectory(at: safeDir, withIntermediateDirectories: true)
        let cap = AudioCapture(observeDevices: false)
        try cap.begin(spool: nil, usePreRoll: false, startEngine: false)
        let gen = try XCTUnwrap(cap.recordingGeneration)
        var phase = 0.0
        for _ in 0..<5 {
            cap.ingest(CaptureContracts.buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &phase))
        }
        // Vor dem sicheren Feld-Beleg gibt es noch keine Datei auf der SSD.
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: safeDir.path).isEmpty)

        let spool = try RecordingSpool(directory: safeDir)
        XCTAssertFalse(cap.attachSpool(spool, generation: gen + 1), "falsche Generation hängt keinen Spool an")
        XCTAssertTrue(cap.attachSpool(spool, generation: gen))
        cap.ingest(CaptureContracts.buffer(rate: 48_000, channels: 1, frames: 4_800, phase: &phase))
        let samples = await cap.end(tailMs: 0)
        let url = try XCTUnwrap(spool.finalize())
        let file = try WavReader.read16kMono(url.path)
        XCTAssertEqual(file, samples, "RAM-Puffer vor der Feldprüfung landet vollständig im Spool")
        XCTAssertFalse(cap.attachSpool(spool, generation: gen), "nach Aufnahme-Ende kein zweites Anhängen")

        let secureDir = root.appendingPathComponent("secure", isDirectory: true)
        try FileManager.default.createDirectory(at: secureDir, withIntermediateDirectories: true)
        XCTAssertFalse(AppController.shouldCreateDictationSpool(privateStart: false, secure: true))
        XCTAssertFalse(AppController.shouldCreateDictationSpool(privateStart: true, secure: false))
        XCTAssertTrue(AppController.shouldCreateDictationSpool(privateStart: false, secure: false))
        let secureCap = AudioCapture(observeDevices: false)
        try secureCap.begin(spool: nil, usePreRoll: false, startEngine: false)
        secureCap.ingest(CaptureContracts.silence(rate: 48_000, frames: 4_800))
        _ = secureCap.cancel()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: secureDir.path).isEmpty,
                      "geschütztes Feld erzeugt keinen SSD-Spool")
    }

    // MARK: P0 #3 — Meeting-Wechsel während Abschluss + Summary binden

    private func makeMeetingsController(root: URL, suite: String) throws -> MeetingsController {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let c = MeetingsController(defaults: defaults)
        c.archiveStore = MeetingArchive(dir: root.appendingPathComponent("meetings", isDirectory: true), keys: InMemoryJournalKey())
        c.meetingDatabase = MeetingDatabase(directory: root.appendingPathComponent("data", isDirectory: true))
        c.enricher = ExtractiveEnricher()
        c.diskFree = { 50_000_000_000 }
        c.ownerName = "Test"
        c.recognitionReady = { true }
        c.now = { Date(timeIntervalSince1970: 1_234) }
        return c
    }

    func testDeepLinkCannotOpenAnotherMeetingWhileFinishingAndLateBlockStaysInA() async throws {
        let root = try tempDir("finish")
        let suite = "tell.oracle.finish.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        WebhookService.shared = .preview(endpoints: [], delivery: [:])
        let c = try makeMeetingsController(root: root, suite: suite)
        let started = Barrier()
        let release = Barrier()
        c.transcribe = { _ in
            started.open()
            await release.wait()
            return "Letzter Block von A"
        }
        var fake: FakeMeetingCapture?
        c.makeCapture = { mic, system in
            let made = FakeMeetingCapture(mic: mic, system: system)
            fake = made
            return made
        }
        c.newMeeting()
        let idA = try XCTUnwrap(c.meeting?.id)
        XCTAssertTrue(c.start(consentChannel: .chat))
        let capture = try XCTUnwrap(fake)
        capture.mic.append(MeetingsContracts.speech(3) + MeetingsContracts.zeros(0.5), t: 0)

        let other = Meeting(id: "meeting-b-01", title: "B", startedAt: Date(timeIntervalSince1970: 100),
                            endedAt: Date(timeIntervalSince1970: 200), profile: .privat, consent: .memoryOnly,
                            owner: Attendee(name: "Test"))
        XCTAssertTrue(c.archiveStore.save(other))

        let stopping = Task { await c.stop(summarize: false) }
        await started.wait()
        XCTAssertTrue(c.finishing)
        let link = try XCTUnwrap(AgentShareStore.parse(URL(string: "tell://meeting/\(other.id)")!))
        let opened = c.open(link: link)
        XCTAssertFalse(opened, "Deep-Link auf B während Abschluss von A wird abgewiesen")
        XCTAssertEqual(c.meeting?.id, idA)
        XCTAssertEqual(c.problem, MeetingsController.finishingNotice)

        release.open()
        await stopping.value
        XCTAssertFalse(c.finishing)
        let savedA = c.archiveStore.meeting(idA)
        let savedB = try XCTUnwrap(c.archiveStore.meeting(other.id))
        XCTAssertTrue(savedA?.segments.contains { $0.text == "Letzter Block von A" } == true)
        XCTAssertTrue(savedB.segments.isEmpty, "späte Erkennung von A landet nie in B")
    }

    private func finishedMeeting(id: String, note: String, segment: String) -> Meeting {
        let owner = Attendee(name: "Test")
        var m = Meeting(id: id, title: "Titel", startedAt: Date(timeIntervalSince1970: 1_000),
                        endedAt: Date(timeIntervalSince1970: 1_060), profile: .privat, consent: .memoryOnly,
                        owner: owner, attendees: [owner])
        m.segments = [TranscriptSegment(id: "s001", source: .microphone,
                                        attribution: SpeakerAttribution(speakerId: "owner", label: "Test",
                                                                         status: .ownerAssumed, evidence: "Mikrofonspur"),
                                        t0: 0, t1: 5, text: segment)]
        m.notes = [MeetingNote(id: "n1", text: note, typedAtOffset: 0)]
        return m
    }

    func testSummaryIsClearedOnSwitchAndStaleResultNeverOverwritesNewMeeting() async throws {
        let root = try tempDir("summary")
        let suite = "tell.oracle.summary.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let c = try makeMeetingsController(root: root, suite: suite)
        let enricher = BlockingEnricher()
        c.enricher = enricher
        let a = finishedMeeting(id: "meeting-a-01", note: "Budget klären",
                                segment: "Wir müssen das Budget klären und die Zahlen prüfen.")
        let b = finishedMeeting(id: "meeting-b-02", note: "Launch planen",
                                segment: "Wir wollen den Launch planen und die Termine prüfen.")
        XCTAssertTrue(c.archiveStore.save(a))
        XCTAssertTrue(c.archiveStore.save(b))

        c.open(a)
        await enricher.started.wait()
        c.open(b)
        XCTAssertEqual(c.meeting?.id, b.id)
        XCTAssertNil(c.summary, "Summary des alten Meetings wird beim Wechsel sofort geleert")

        enricher.release.open()
        let deadline = Date().addingTimeInterval(2)
        while (c.summary == nil || c.summarizing), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(c.summary?.bullets.first?.original, "Launch planen")
        XCTAssertFalse(c.summary?.bullets.contains { $0.original == "Budget klären" } ?? true)
    }

    // MARK: P0 #4 — Einfügebeleg statt blindem ⇧←

    func testInsertionProofRequiresSameProcessFieldAndTextRange() async {
        let value = "Notiz: Hallo Welt"
        let expectedRange = NSRange(location: 7, length: 10)
        func verifies(app: String? = "com.apple.Notes", pid: pid_t = 42, currentApp: String? = "com.apple.Notes",
                      currentPID: pid_t = 42, sameField: Bool = true, overrideValue: String? = nil,
                      secure: Bool = false, overrideRange: NSRange? = nil) -> Bool {
            InsertionProof.verifies(app: app, pid: pid, inserted: "Hallo Welt",
                                    range: overrideRange ?? expectedRange, valueAfter: value,
                                    currentApp: currentApp, currentPID: currentPID, sameField: sameField,
                                    currentValue: overrideValue ?? value, secure: secure)
        }
        XCTAssertTrue(verifies())
        XCTAssertFalse(verifies(currentApp: "com.apple.Mail"))
        XCTAssertFalse(verifies(currentPID: 43))
        XCTAssertFalse(verifies(sameField: false))
        XCTAssertFalse(verifies(overrideValue: "Notiz: Hallo Welt!"))
        XCTAssertFalse(verifies(secure: true))
        XCTAssertFalse(verifies(overrideRange: NSRange(location: 0, length: 10)))

        var pasted = false
        let replaced = await TextReplacer.replaceJustInserted("Hallo Welt", with: "Hallo", app: "com.apple.Notes",
                                                              proof: nil) { _ in
            pasted = true
            return .pasted
        }
        XCTAssertFalse(replaced)
        XCTAssertFalse(pasted, "ohne positiven Einfügebeleg wird weder ersetzt noch blind eingefügt")
    }

    // MARK: P0 #5 — Fensterfoto nie auf Vollbild vergrößern

    func testWindowShotFailureNeverFallsBackToFullScreen() async throws {
        let dir = try tempDir("shots")
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = ShotLog()
        let failed = await T3Bridge.capture(rect: CGRect(x: 10, y: 10, width: 300, height: 200),
                                            windowID: 4_242, dir: dir, preflight: { true }) { _, args, _ in
            log.add(args)
            return T3Bridge.RunResult(status: 1, stderr: "window not found", timedOut: false)
        }
        XCTAssertEqual(failed, .failed("window not found"))
        let calls = log.all
        XCTAssertEqual(calls.count, 1, "kein zweiter Vollbild-/Bildschirmaufruf")
        XCTAssertEqual(Array(calls[0].prefix(2)), ["-l", "4242"])
        XCTAssertFalse(calls[0].contains("-R"))
        XCTAssertFalse(calls[0].contains("-m"))
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(files.filter { $0.pathExtension == "png" }.isEmpty)

        let success = await T3Bridge.capture(rect: nil, windowID: 4_242, dir: dir, preflight: { true }) { _, args, _ in
            if let path = args.last { try? Data([0x89, 0x50, 0x4E, 0x47]).write(to: URL(fileURLWithPath: path)) }
            return T3Bridge.RunResult(status: 0, stderr: "", timedOut: false)
        }
        if case .saved(let url) = success {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        } else {
            XCTFail("Fensteraufnahme sollte gespeichert werden, war \(success)")
        }
    }

    // MARK: P0 #6 — Beenden wartet auf aktives Diktat / laufende Transkription

    func testTerminationSeesActiveDictationAndPendingTranscription() {
        XCTAssertTrue(AppController.hasDictationTerminationWork(recordingActive: true, captureRecording: false, queuePending: false))
        XCTAssertTrue(AppController.hasDictationTerminationWork(recordingActive: false, captureRecording: true, queuePending: false))
        XCTAssertTrue(AppController.hasDictationTerminationWork(recordingActive: false, captureRecording: false, queuePending: true))
        XCTAssertFalse(AppController.hasDictationTerminationWork(recordingActive: false, captureRecording: false, queuePending: false))
    }

    // MARK: P1 #7 — Parakeet-Fallback nutzt die gewählte Sprache

    func testParakeetFallbackMapsChosenLanguageInsteadOfHardcodedGerman() {
        XCTAssertEqual(LocalSTT.parakeetLanguage(for: .en)?.rawValue, "en")
        XCTAssertEqual(LocalSTT.parakeetLanguage(for: .de)?.rawValue, "de")
        XCTAssertEqual(LocalSTT.parakeetLanguage(for: .fr)?.rawValue, "fr")
        XCTAssertEqual(LocalSTT.parakeetLanguage(for: .es)?.rawValue, "es")
        XCTAssertEqual(LocalSTT.parakeetLanguage(for: .it)?.rawValue, "it")
        XCTAssertEqual(LocalSTT.parakeetLanguage(for: .nl)?.rawValue, "nl")
        XCTAssertEqual(LocalSTT.parakeetLanguage(for: .pl)?.rawValue, "pl")
        XCTAssertEqual(LocalSTT.parakeetLanguage(for: .pt)?.rawValue, "pt")
        XCTAssertEqual(LocalSTT.parakeetLanguage(for: .el)?.rawValue, "el")
        XCTAssertNil(LocalSTT.parakeetLanguage(for: .auto))
        XCTAssertNil(LocalSTT.parakeetLanguage(for: .ja))
        XCTAssertNil(LocalSTT.parakeetLanguage(for: .zh))
    }
}
