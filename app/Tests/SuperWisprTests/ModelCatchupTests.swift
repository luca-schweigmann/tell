import TellCore
import XCTest
@testable import SuperWispr

/// Diktate während des Modellstarts: Jede Aufnahme endet als Text oder wird gemeldet und bleibt im Tell-Menü liegen.
@MainActor
final class ModelCatchupTests: XCTestCase {
    /// Veränderlicher Stand für die Attrappen
    @MainActor
    private final class Rig {
        let catchup = ModelCatchup()
        var ready = true, incognito = false
        var excluded: Set<String> = []
        var tries: [String: Int] = [:]
        var delivered: [String] = []
        /// Ergebnis je Aufnahme und Versuch
        var outcome: @MainActor (String, Int) -> ModelCatchup.Attempt = { name, _ in .text(.init(raw: name, text: name, ms: 1)) }

        func drain() async -> Int {
            await catchup.drain(
                isReady: { self.ready }, isPrivate: { self.incognito },
                allows: { !self.excluded.contains($0.url.lastPathComponent) },
                attempt: { item in
                    let name = item.url.lastPathComponent
                    self.tries[name, default: 0] += 1
                    await Task.yield()
                    return self.outcome(name, self.tries[name] ?? 0)
                },
                deliver: { item, _ in
                    XCTAssertFalse(self.incognito, "Inkognito speichert nichts")
                    self.delivered.append(item.url.lastPathComponent)
                    RecordingStore.markDone(item.url)
                })
        }
    }

    private var dir = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUp() async throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-catchup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func recording(_ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data("aufnahme".utf8).write(to: url)
        return url
    }

    private func isOpen(_ name: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) }

    func testNothingRecognizedStaysOpenAndIsReported() async throws {
        let rig = Rig()
        rig.catchup.enqueue(url: try recording("still.wav"), app: nil, mode: "standard")
        rig.outcome = { _, _ in .nothing }
        let missed = await rig.drain()
        XCTAssertEqual(missed, 1)
        XCTAssertEqual(rig.tries["still.wav"], 1)
        XCTAssertTrue(isOpen("still.wav"), "Ohne Text gilt die Aufnahme nie als erledigt")
    }

    func testFailedRecognitionIsTriedOnceMore() async throws {
        let rig = Rig()
        rig.catchup.enqueue(url: try recording("a.wav"), app: nil, mode: "standard")
        rig.outcome = { name, attempt in attempt == 1 ? .failed : .text(.init(raw: name, text: name, ms: 1)) }
        let first = await rig.drain()
        XCTAssertEqual(first, 0)
        XCTAssertEqual(rig.delivered, ["a.wav"])

        rig.catchup.enqueue(url: try recording("b.wav"), app: nil, mode: "standard")
        rig.outcome = { _, _ in .failed }
        let second = await rig.drain()
        XCTAssertEqual(second, 1)
        XCTAssertEqual(rig.tries["b.wav"], ModelCatchup.maxFailures, "Kein endloser neuer Versuch")
        XCTAssertTrue(isOpen("b.wav") && rig.catchup.isEmpty)
    }

    func testOverflowAndExpiryAreReported() async throws {
        let rig = Rig()
        for i in 0..<7 { rig.catchup.enqueue(url: try recording("r\(i).wav"), app: nil, mode: "standard") }
        let overflow = await rig.drain()
        XCTAssertEqual(overflow, 2)
        XCTAssertEqual(rig.delivered, (2..<7).map { "r\($0).wav" })
        XCTAssertTrue(isOpen("r0.wav") && isOpen("r1.wav"))

        rig.catchup.enqueue(url: try recording("alt.wav"), app: nil, mode: "standard",
                            now: Date().addingTimeInterval(-PendingModelCatchup.maxAge - 5))
        let expired = await rig.drain()
        XCTAssertEqual(expired, 1)
        XCTAssertNil(rig.tries["alt.wav"])
        XCTAssertTrue(isOpen("alt.wav"))
    }

    func testIncognitoOnlyPauses() async throws {
        let rig = Rig()
        rig.catchup.enqueue(url: try recording("a.wav"), app: nil, mode: "standard")
        rig.catchup.enqueue(url: try recording("b.wav"), app: nil, mode: "standard")
        rig.outcome = { name, _ in
            rig.incognito = true   // während der Erkennung eingeschaltet
            return .text(.init(raw: name, text: name, ms: 1))
        }
        let paused = await rig.drain()
        XCTAssertEqual(paused, 0)
        XCTAssertEqual(rig.delivered, [])
        XCTAssertEqual(rig.catchup.queue.items.map(\.url.lastPathComponent), ["a.wav", "b.wav"])

        rig.incognito = false
        rig.outcome = { name, _ in .text(.init(raw: name, text: name, ms: 1)) }
        let resumed = await rig.drain()
        XCTAssertEqual(resumed, 0)
        XCTAssertEqual(rig.delivered, ["a.wav", "b.wav"])
    }

    func testExclusionDuringRecognitionStopsOnlyThatDelivery() async throws {
        let rig = Rig()
        for name in ["private.wav", "open.wav"] {
            rig.catchup.enqueue(url: try recording(name), app: nil, mode: "standard")
        }
        rig.outcome = { [unowned rig] name, _ in
            if name == "private.wav" { rig.excluded.insert(name) }
            return .text(.init(raw: name, text: name, ms: 1))
        }

        let missed = await rig.drain()
        XCTAssertEqual(missed, 1)
        XCTAssertEqual(rig.delivered, ["open.wav"])
        XCTAssertTrue(isOpen("private.wav"))
        XCTAssertTrue(rig.catchup.isEmpty)
    }

    func testConvertedByHandIsNotReported() async throws {
        let rig = Rig()
        let url = try recording("hand.wav")
        rig.catchup.enqueue(url: url, app: nil, mode: "standard")
        rig.outcome = { _, _ in RecordingStore.markDone(url); return .nothing }
        let missed = await rig.drain()
        XCTAssertEqual(missed, 0)
    }

    /// Zufällige Läufe mit Inkognito, entladenem Modell, Ausschluss und Fehlern: Text und Meldung ergeben zusammen genau die
    /// Zahl der Aufnahmen, nichts kommt doppelt.
    func testRandomRunsLoseNothing() async throws {
        var seed: UInt64 = 0xCA7C_4009
        func roll(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33) % n
        }
        let found = ModelCatchup.Attempt.text(.init(raw: "t", text: "t", ms: 1))
        let pool: [ModelCatchup.Attempt] = [found, found, .nothing, .failed]
        var texts = 0, reports = 0
        for round in 0..<200 {
            let rig = Rig()
            let names = (0...roll(7)).map { "lauf\(round)-\($0).wav" }
            for name in names {
                let age = roll(10) == 0 ? PendingModelCatchup.maxAge + 5 : 0
                rig.catchup.enqueue(url: try recording(name), app: nil, mode: "standard", now: Date().addingTimeInterval(-age))
                if roll(12) == 0 { rig.excluded.insert(name) }
            }
            var script: [ModelCatchup.Attempt] = []
            var flips: [Int] = []
            for _ in 0..<64 {
                script.append(pool[roll(pool.count)])
                flips.append(roll(8))
            }
            var step = 0
            rig.outcome = { _, _ in
                defer { step += 1 }
                if flips[step % 64] == 0 { rig.incognito = true }
                if flips[step % 64] == 1 { rig.ready = false }
                return script[step % 64]
            }
            var missed = 0, runs = 0
            repeat {
                rig.ready = true
                rig.incognito = false
                missed += await rig.drain()
                runs += 1
            } while !rig.catchup.isEmpty && runs < 200
            let trace = "Runde \(round)"
            XCTAssertTrue(rig.catchup.isEmpty, "bleibt hängen: \(trace)")
            XCTAssertEqual(Set(rig.delivered).count, rig.delivered.count, "doppelt: \(trace)")
            XCTAssertEqual(rig.delivered.count + missed, names.count, "still verloren: \(trace)")
            for name in names where !rig.delivered.contains(name) { XCTAssertTrue(isOpen(name), "\(name): \(trace)") }
            texts += rig.delivered.count
            reports += missed
        }
        XCTAssertGreaterThan(texts, 100)
        XCTAssertGreaterThan(reports, 100)
    }

    // MARK: Ein Versuch auf der echten Datei

    private struct Broken: Error {}

    func testAttemptTellsSilenceErrorAndTextApart() async throws {
        let spool = try RecordingSpool(directory: dir)
        spool.append([Int16](repeating: 0, count: 32_000))
        let url = try XCTUnwrap(spool.finalize())
        func attempt(_ url: URL, gate: Bool = false,
                     _ transcribe: @escaping @MainActor ([Float]) async throws -> LocalSTT.Output) async -> ModelCatchup.Attempt {
            await ModelCatchup.attempt(url, terms: [], aliases: [:], speechGate: gate, transcribe: transcribe)
        }
        let silent = await attempt(url, gate: true) { _ in XCTFail("Stille braucht kein Modell"); throw Broken() }
        XCTAssertEqual(silent, .nothing)
        let failed = await attempt(url) { _ in throw Broken() }
        XCTAssertEqual(failed, .failed)
        let empty = await attempt(url) { _ in LocalSTT.Output(text: "  ", ms: 1) }
        XCTAssertEqual(empty, .nothing)
        let foreign = await attempt(url) { _ in
            var output = LocalSTT.Output(text: "Привет", ms: 1)
            output.reject(.notUnderstood, "Schrift")
            return output
        }
        XCTAssertEqual(foreign, .nothing)
        let gone = await attempt(dir.appendingPathComponent("fehlt.wav")) { _ in LocalSTT.Output(text: "Probe", ms: 1) }
        XCTAssertEqual(gone, .nothing)
        let good = await attempt(url) { _ in LocalSTT.Output(text: "Das ist eine Probe.", ms: 7) }
        guard case .text(let found) = good else { return XCTFail("kein Text: \(good)") }
        XCTAssertEqual(found.raw, "Das ist eine Probe.")
        XCTAssertFalse(found.text.isEmpty)
        XCTAssertEqual(found.ms, 7)
    }

    func testMissedMessage() {
        XCTAssertNil(ModelCatchup.missedMessage(0))
        XCTAssertEqual(ModelCatchup.missedMessage(1), "Eine Aufnahme nicht nachgeholt. Im Menü gesichert.")
        XCTAssertEqual(ModelCatchup.missedMessage(3), "3 Aufnahmen nicht nachgeholt. Im Menü gesichert.")
    }
}
