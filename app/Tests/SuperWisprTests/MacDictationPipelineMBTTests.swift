import AppKit
import CoreGraphics
import Foundation
import TellCore
import XCTest
@testable import SuperWispr

/// Welle T4: Model-Based Tests über die echten macOS-Typen der Diktat-Pipeline (`DictationPipeline`, `RescueBuffer`,
/// `PillPhaseGate`, `DeliveryGate`, `TriggerEngine`, `VoiceEditTarget`, `PasteResult` inkl. `.sentUnconfirmed`).
/// Deterministisch: XorShift64 mit festem Seed; bei Fehlschlag stehen Seed und Ereignisfolge in der Meldung.

private struct MacXorShift64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }
    mutating func chance(_ p: Double) -> Bool { Double(next() % 10_000) / 10_000 < p }
    mutating func pick<T>(_ xs: [T]) -> T { xs[int(0...(xs.count - 1))] }
    mutating func seconds(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * Double(next() % 10_000) / 10_000 }
    static func caseSeed(_ base: UInt64, _ i: Int) -> UInt64 { base &+ UInt64(i) &* 0x9E37_79B9_7F4A_7C15 }
}

/// Ein einzelnes Diktat innerhalb einer Zufallsfolge.
private enum DictationEvent: CustomStringConvertible {
    /// Hotkey-Down → langes oder kurzes Diktat → Hotkey-Up → Paster liefert `result` (optional Shift = Return).
    case delivered(PasteResult, sendEnter: Bool)
    /// Fokuswechsel vor dem Einfügen (anderes Feld, neue Aufnahme läuft).
    case focusChanged
    /// Nach dem Loslassen in eine andere App gewechselt.
    case appSwitched
    /// Erkennung überschreitet ihre Frist.
    case timeout
    /// Erkennung wirft.
    case sttThrows
    /// Sprachmodell lädt noch (erstes Diktat nach dem Start).
    case modelLoading
    /// Kurzes Tippen ohne Sprache.
    case shortTap
    /// Quit/Absturz mitten im Diktat: Spool bleibt als `.part` liegen, der nächste Start rettet ihn.
    case quitMidDictation(flushes: Int)

    var description: String {
        switch self {
        case .delivered(let r, let e): "delivered(\(r)\(e ? ",enter" : ""))"
        case .focusChanged: "focusChanged"
        case .appSwitched: "appSwitched"
        case .timeout: "timeout"
        case .sttThrows: "sttThrows"
        case .modelLoading: "modelLoading"
        case .shortTap: "shortTap"
        case .quitMidDictation(let f): "quit(flushes:\(f))"
        }
    }
}

/// Erwartetes Spiegelbild des `RescueBuffer` (nur beobachtbares Verhalten).
private struct RescueModel {
    struct Item { let id: UUID; let text: String; let isPrivate: Bool; var reason: RescueReason; let at: Date }
    var items: [Item] = []
    /// `.saved(id)` als ID, sonst nil (`lastPublic`/`unavailable` sind für `current()` gleichwertig).
    var shortcut: UUID?

    mutating func prune(_ now: Date) {
        items.removeAll { $0.isPrivate && now.timeIntervalSince($0.at) >= RescueBuffer.privateLifetime }
        if let s = shortcut, !items.contains(where: { $0.id == s }) { shortcut = nil }
    }
    mutating func keep(_ item: Item) {
        let position = items.firstIndex(where: { $0.at > item.at }) ?? items.endIndex
        items.insert(item, at: position)
        shortcut = item.id
        if items.lazy.filter({ !$0.isPrivate }).count > PendingModelCatchup.maxItems,   // = `RescueBuffer.historyLimit`
           let oldest = items.firstIndex(where: { !$0.isPrivate }) {
            items.remove(at: oldest)
        }
    }
    mutating func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        if shortcut == id { shortcut = nil }
    }
}

@MainActor
final class MacDictationPipelineMBTTests: XCTestCase {
    private static let words = ["Projekt", "Termin", "Bericht", "Kunde", "Angebot", "Entwurf", "Planung", "Rechnung",
                                "Woche", "Freitag", "Team", "Notiz", "Ablauf", "Version", "Liste", "Vorlage", "Mappe",
                                "Grafik", "Folie", "Antwort", "Rückfrage", "Übergabe", "Straße", "Größe"]
    private static let deliverResults: [PasteResult] = [.pasted, .pasted, .pasted, .sentUnconfirmed, .sentUnconfirmed,
                                                        .sentUnconfirmed, .clipboardOnly, .clipboardChanged, .notDelivered,
                                                        .privateCopyRequired]

    /// Marker nur aus Buchstaben (keine Zahlwörter, keine Füllwörter): „qz“ + Index in a…j + „x“.
    private static func marker(_ tag: String, _ n: Int) -> String {
        let letters = Array("abcdefghij")
        return "qz" + tag + String(String(n).map { letters[Int(String($0))!] }) + "x"   // „x“ beendet: kein Präfix-Treffer
    }

    /// Text ohne direkte Wortwiederholung (sonst greift der Schleifen-Kollaps der Erkennung legitim ein).
    private static func spokenText(_ g: inout MacXorShift64, words count: Int, head: String, tail: String) -> String {
        var out = [head], last = head
        for _ in 0..<count {
            var w = g.pick(words)
            while w == last { w = g.pick(words) }
            out.append(w); last = w
        }
        out.append(tail)
        return out.joined(separator: " ")
    }

    /// Spiegelt die Pillen-Kaskade aus `AppController.present` (aktuelle Sitzung, Modell ggf. noch nicht bereit).
    private static func pill(_ out: DictationOutcome, sttReady: Bool) -> HUDPhase {
        if case .rescued(let r) = out.kind { return .rescued(r) }
        if case .sttFailed = out.kind, !sttReady, out.privacy == nil, out.recordingKept {
            return .message("Sprachmodell lädt noch. Aufnahme gesichert, wird automatisch nachgeholt.")
        }
        if let msg = out.hudMessage { return .message(msg) }
        return out.sent ? .sent(ms: 0) : .done(ms: 0)
    }

    private static func isWarning(_ p: HUDPhase) -> Bool {
        switch p {
        case .message, .rescued: true
        default: false
        }
    }

    private static func samples(_ g: inout MacXorShift64, count: Int) -> [Int16] {
        (0..<count).map { _ in Int16(truncatingIfNeeded: Int(g.next() % 20_000) - 10_000) }
    }

    // fängt: `.sentUnconfirmed` erzeugt eine gelbe Warn-Pille oder fehlt im 10-Min-Rettungspuffer; ein Diktat geht bei
    // Fokuswechsel, App-Wechsel, Timeout, Modell-Laden, Quit oder Paster-Fehler verloren; der Rettungs-Puffer
    // weicht vom Modell ab (Reihenfolge, Kurzbefehl, Ablauf nach 600 s, Limit 5); die Paste-Sperre bleibt hängen.
    func testRandomDictationSequencesNeverLoseText() async throws {
        let base: UInt64 = 0x7E11_4001
        let sequences = 220
        XCTAssertEqual(RescueBuffer.historyLimit, PendingModelCatchup.maxItems, "Modell nimmt Limit 5 an")
        var sentUnconfirmedSeen = 0, privateSentUnconfirmedSeen = 0, lossCasesSeen = 0
        for i in 0..<sequences {
            let seed = MacXorShift64.caseSeed(base, i)
            var g = MacXorShift64(seed: seed)
            let rig = PipelineContracts.Rig()
            let buffer = RescueBuffer()
            let gate = DeliveryGate()
            var model = RescueModel()
            var catchup = PendingModelCatchup()
            var clock = Date()
            var trace: [String] = []
            var publicTexts: [String] = []
            var loadingQueue: [(url: URL, samples: [Int16], at: Date)] = []
            func ctx() -> String { "seed=0x\(String(seed, radix: 16)) folge=\(i) schritte=\(trace)" }

            for step in 0..<g.int(2...5) {
                clock = clock.addingTimeInterval(g.seconds(1, 240))
                let incognito = g.chance(0.25)
                let long = g.chance(0.2)
                let head = Self.marker("h", i * 10 + step), tail = Self.marker("t", i * 10 + step)
                let spoken = Self.spokenText(&g, words: long ? 300 : g.int(1...12), head: head, tail: tail)
                let event: DictationEvent = {
                    switch g.int(0...19) {
                    case 0...8: return .delivered(g.pick(Self.deliverResults), sendEnter: g.chance(0.15))
                    case 9...10: return .focusChanged
                    case 11...12: return .appSwitched
                    case 13: return .timeout
                    case 14: return .sttThrows
                    case 15: return .modelLoading
                    case 16: return .shortTap
                    default: return .quitMidDictation(flushes: g.int(0...3))
                    }
                }()
                trace.append("\(event)\(incognito ? "+inkognito" : "")\(long ? "+lang" : "")")

                // Aufnahme: entweder normale WAV oder ein abgestürzter Spool, den der nächste Start rettet.
                let audio = Self.samples(&g, count: g.int(1_600...8_000))
                var recording = rig.dir.appendingPathComponent("rec-\(i)-\(step).wav")
                var keepRecording = false
                if case .quitMidDictation(let flushes) = event {
                    let spoolDir = rig.dir.appendingPathComponent("spool-\(step)", isDirectory: true)
                    try FileManager.default.createDirectory(at: spoolDir, withIntermediateDirectories: true)
                    let spool = try RecordingSpool(directory: spoolDir)
                    let chunk = max(1, audio.count / (flushes + 1))
                    var offset = 0
                    while offset < audio.count {
                        spool.append(Array(audio[offset..<min(audio.count, offset + chunk)]))
                        offset += chunk
                        spool.flushNow()
                    }
                    spool.simulateCrash()   // Quit/Absturz: kein `finish()`
                    let rescued = RecordingStore.recoverOrphans(in: spoolDir)
                    XCTAssertEqual(rescued.count, 1, "Quit verlor die Aufnahme: \(ctx())")
                    guard let url = rescued.first else { continue }
                    let back = try WavReader.read16kMono(url.path)
                    XCTAssertEqual(back, audio, "gerettete Aufnahme weicht ab: \(ctx())")
                    XCTAssertTrue(RecordingStore.recoverOrphans(in: spoolDir).isEmpty, "Doppelte Rettung: \(ctx())")
                    recording = url
                    keepRecording = true   // „Erneut umwandeln“ auf der geretteten Aufnahme
                } else {
                    _ = try WavWriter.write(samples: audio, to: recording)
                }

                var p = rig.pipeline(local: PipelineContracts.text(spoken))
                let pasteResult: PasteResult
                if case .delivered(let r, _) = event { pasteResult = r } else { pasteResult = .pasted }
                let pasteCountBefore = rig.pasted.count
                p.paste = { t in rig.pasted.append(t); return pasteResult }
                let at = clock
                p.rescue = { text, isPrivate, reason in buffer.keep(text, isPrivate: isPrivate, reason: reason, now: at) }
                let ticket = gate.reserve()
                p.waitForPasteTurn = { await gate.wait(ticket) }
                p.finishPasteTurn = { gate.release(ticket) }
                var req = rig.req("com.example.editor", enter: { if case .delivered(_, let e) = event { return e }; return false }())
                req.recording = recording
                req.incognito = incognito
                req.keepRecording = keepRecording
                switch event {
                case .focusChanged:
                    p.stillCurrent = { false }
                    p.originalFieldFocused = { false }
                case .appSwitched:
                    req.appAtKeyUp = "com.example.editor"
                    p.frontApp = { "com.example.other" }
                case .timeout:
                    p.local = { _, _ in try await Task.sleep(for: .seconds(2)); return LocalSTT.Output(text: spoken, ms: 2_000) }
                    p.localBudget = { _ in 0.03 }
                case .sttThrows:
                    p.local = { _, _ in throw FakeError() }
                case .modelLoading:
                    p.local = nil
                    p.waitForLocal = { _ in nil }
                case .shortTap:
                    p.local = PipelineContracts.text(g.chance(0.5) ? "" : "   ")
                default: break
                }

                let out = await p.run(samples: audio, req)
                gate.release(ticket)   // wie `finishPendingDictation`: zweites Release ist idempotent
                XCTAssertTrue(gate.isIdle, "Paste-Sperre hängt nach \(event): \(ctx())")
                let privacy = out.privacy
                XCTAssertEqual(privacy != nil, incognito, "Privatheit falsch: \(ctx())")

                // Pille wie in `present()`; `.pasted`-Fälle melden die Zustellung an den Puffer.
                let pill = Self.pill(out, sttReady: !(event.isModelLoading))
                if case .pasted = out.kind { buffer.didDeliver(isPrivate: privacy != nil, now: clock) }

                // Erwartung je Ereignis
                let recognized: Bool
                switch event {
                case .timeout, .sttThrows, .modelLoading:
                    recognized = false
                    guard case .sttFailed = out.kind else { XCTFail("erwartet sttFailed, war \(out.kind): \(ctx())"); continue }
                    XCTAssertNotNil(out.hudMessage, "\(ctx())")
                    if incognito {
                        XCTAssertFalse(out.recordingKept, "privat darf keine Aufnahme behalten: \(ctx())")
                    } else {
                        lossCasesSeen += 1
                        XCTAssertTrue(out.recordingKept, "Aufnahme bei \(event) verloren: \(ctx())")
                        XCTAssertEqual(try WavReader.read16kMono(recording.path), audio, "Aufnahme beschädigt: \(ctx())")
                        if event.isModelLoading {
                            catchup.enqueue(url: recording, app: req.app, mode: req.mode.rawValue, now: clock)
                            loadingQueue.append((recording, audio, clock))
                        }
                    }
                case .shortTap:
                    recognized = false
                    XCTAssertEqual(out.kind, .nothingRecognized, "\(ctx())")
                    XCTAssertEqual(rig.pasted.count, pasteCountBefore, "leeres Diktat eingefügt: \(ctx())")
                    if !incognito { XCTAssertTrue(out.recordingKept, "\(ctx())") }
                default:
                    recognized = true
                }
                guard recognized else {
                    verifyBuffer(buffer, model: &model, now: clock, ctx: ctx())
                    continue
                }

                let final = out.text
                XCTAssertFalse(final.isEmpty, "erkannter Text leer: \(ctx())")
                XCTAssertTrue(final.lowercased().contains(head) && final.lowercased().contains(tail),
                              "Text still gekürzt (\(final.prefix(60))…): \(ctx())")
                if !incognito { publicTexts.append(final) }

                let expected: DictationOutcome.Kind
                var rescueReason: RescueReason?
                var pastes = 1
                switch event {
                case .focusChanged:
                    expected = .rescued(.focusChanged); rescueReason = .focusChanged; pastes = 0
                case .appSwitched:
                    expected = .rescued(.appSwitched); rescueReason = .appSwitched; pastes = 0
                case .delivered(.pasted, true):
                    expected = .rescued(.sendUnconfirmed); rescueReason = .sendUnconfirmed
                case .delivered(.sentUnconfirmed, _):
                    expected = .pasted(.sentUnconfirmed); rescueReason = .notDelivered
                case .delivered(let r, _):
                    if let reason = r.rescueReason { expected = .rescued(reason); rescueReason = reason } else { expected = .pasted(r) }
                case .quitMidDictation:
                    expected = .pasted(.pasted)
                    XCTAssertTrue(out.recordingKept && FileManager.default.fileExists(atPath: recording.path),
                                  "gerettete Aufnahme beim erneuten Umwandeln gelöscht: \(ctx())")
                default:
                    XCTFail("unerwartet: \(ctx())"); continue
                }
                XCTAssertEqual(out.kind, expected, "\(ctx())")
                XCTAssertEqual(rig.pasted.count - pasteCountBefore, pastes, "Paste-Anzahl falsch: \(ctx())")
                if pastes == 1 { XCTAssertEqual(rig.pasted.last, final, "\(ctx())") }
                XCTAssertEqual(rig.enters, 0, "Return ohne Bestätigung gesendet: \(ctx())")

                if let reason = rescueReason {
                    let item = buffer.latest(now: clock)
                    XCTAssertEqual(item?.text, final, "Text fehlt im Rettungs-Puffer: \(ctx())")
                    XCTAssertEqual(item?.reason, reason, "\(ctx())")
                    XCTAssertEqual(item?.isPrivate, incognito, "\(ctx())")
                    if let item {
                        model.prune(clock)
                        model.keep(.init(id: item.id, text: final, isPrivate: incognito, reason: reason, at: clock))
                    }
                }
                if case .pasted = out.kind { model.shortcut = nil }

                if case .delivered(.sentUnconfirmed, _) = event {
                    sentUnconfirmedSeen += 1
                    if incognito { privateSentUnconfirmedSeen += 1 }
                    XCTAssertEqual(out.kind, .pasted(.sentUnconfirmed), "\(ctx())")
                    XCTAssertNil(out.hudMessage, "`.sentUnconfirmed` meldet Warnung: \(ctx())")
                    XCTAssertFalse(Self.isWarning(pill), "`.sentUnconfirmed` zeigt Warn-Pille \(pill): \(ctx())")
                    XCTAssertEqual(PasteResult.sentUnconfirmed.outcome, .sentUnconfirmed)
                } else if case .rescued = out.kind {
                    XCTAssertEqual(pill, .rescued(rescueReason ?? .focusChanged), "\(ctx())")
                }
                verifyBuffer(buffer, model: &model, now: clock, ctx: ctx())

                // Rettung durch den Nutzer: Kurzbefehl/Menü; kopiert oder fügt genau den gespeicherten Text ein.
                if g.chance(0.3), let current = buffer.current(now: clock) {
                    trace.append("rescue")
                    XCTAssertEqual(current.id, model.shortcut, "\(ctx())")
                    var copied: [String] = []
                    switch buffer.recover(buttonID: nil, copy: { t, _ in copied.append(t); return true }) {
                    case .insert(let item):
                        XCTAssertFalse(item.reason.copyOnly, "\(ctx())")
                        XCTAssertEqual(buffer.take(now: clock)?.id, item.id, "\(ctx())")
                        model.remove(item.id)
                    case .offerCopy:
                        XCTAssertTrue(current.reason.copyOnly, "\(ctx())")
                        XCTAssertEqual(buffer.recover(buttonID: current.id, copy: { t, _ in copied.append(t); return true }),
                                       .copied(isPrivate: current.isPrivate), "\(ctx())")
                        XCTAssertEqual(copied, [current.text], "\(ctx())")
                        if current.reason.mayAlreadyBeInserted, g.chance(0.5) {
                            trace.append("steht-schon-da")
                            XCTAssertTrue(buffer.dismiss(id: current.id), "\(ctx())")
                            if current.isPrivate { model.shortcut = nil } else { model.remove(current.id) }
                        }
                    default:
                        XCTFail("Rettung ohne Ergebnis: \(ctx())")
                    }
                    verifyBuffer(buffer, model: &model, now: clock, ctx: ctx())
                }
            }

            // Kein öffentliches Diktat geht verloren: jeder erkannte Text steht vor dem Einfügen in der Textdatei.
            let stored = Set(rig.store.all().map(\.text))
            for t in publicTexts { XCTAssertTrue(stored.contains(t), "öffentliches Diktat fehlt im Speicher: \(ctx())") }

            // Modell lädt: nachholbar, solange jünger als `maxAge`; die WAV bleibt in jedem Fall unverändert liegen.
            let eligible = catchup.takeEligible(now: clock)
            for q in loadingQueue {
                XCTAssertEqual(try WavReader.read16kMono(q.url.path), q.samples, "Aufnahme beim Modell-Laden verloren: \(ctx())")
                let young = clock.timeIntervalSince(q.at) <= PendingModelCatchup.maxAge
                XCTAssertEqual(eligible.contains { $0.url == q.url.standardizedFileURL }, young, "Nachholen falsch: \(ctx())")
            }

            // Privat: genau 10 Minuten erreichbar, dann weg (auch ohne weiteren Aufruf).
            for item in model.items.filter(\.isPrivate).sorted(by: { $0.at < $1.at }) {
                XCTAssertNotNil(buffer.item(id: item.id, now: item.at.addingTimeInterval(RescueBuffer.privateLifetime - 1)),
                                "privates Diktat vor Ablauf weg: \(ctx())")
                XCTAssertNil(buffer.item(id: item.id, now: item.at.addingTimeInterval(RescueBuffer.privateLifetime)),
                             "privates Diktat nach 10 min noch da: \(ctx())")
            }
        }
        XCTAssertGreaterThanOrEqual(sentUnconfirmedSeen, 60, "zu wenige `.sentUnconfirmed`-Fälle")
        XCTAssertGreaterThanOrEqual(privateSentUnconfirmedSeen, 10, "zu wenige private `.sentUnconfirmed`-Fälle")
        XCTAssertGreaterThanOrEqual(lossCasesSeen, 40, "zu wenige Timeout/Fehler/Modell-Laden-Fälle")
    }

    private func verifyBuffer(_ buffer: RescueBuffer, model: inout RescueModel, now: Date, ctx: @autoclosure () -> String) {
        model.prune(now)
        let entries = buffer.menuEntries(now: now)
        XCTAssertEqual(entries.map(\.id), model.items.reversed().map(\.id), "Rettungs-Puffer weicht vom Modell ab: \(ctx())")
        XCTAssertEqual(buffer.current(now: now)?.id, model.shortcut, "Kurzbefehl weicht vom Modell ab: \(ctx())")
        XCTAssertEqual(buffer.latest(now: now)?.id, model.items.last?.id, "\(ctx())")
        for item in model.items { XCTAssertEqual(buffer.item(id: item.id, now: now)?.text, item.text, "\(ctx())") }
        XCTAssertFalse(entries.contains { entry in model.items.contains { entry.title.contains($0.text) } },
                       "Menü zeigt Diktattext: \(ctx())")
    }

    // fängt: Überlappende Diktate (B losgelassen, während A noch erkennt) fügen in falscher Reihenfolge ein, ein früher
    // Ausgang (Fehler, leer, Rettung) blockiert die Sperre für alle folgenden Diktate oder ein Text geht verloren.
    func testOverlappingDictationsKeepKeyUpOrderAndNeverDeadlock() async throws {
        let base: UInt64 = 0x7E11_4002
        for i in 0..<200 {
            let seed = MacXorShift64.caseSeed(base, i)
            var g = MacXorShift64(seed: seed)
            let rig = PipelineContracts.Rig()
            let gate = DeliveryGate()
            let buffer = RescueBuffer()
            let n = g.int(2...4)
            var plan: [String] = []
            var tasks: [Task<DictationOutcome, Never>] = []
            var markers: [String] = []
            for k in 0..<n {
                let mark = Self.marker("o", i * 10 + k)
                let text = "\(mark) \(g.pick(Self.words)) \(g.pick(Self.words))"
                markers.append(mark)
                let delayMs = g.int(0...25)
                let kind = g.int(0...9)
                plan.append("d\(k):\(delayMs)ms:\(kind)")
                let ticket = gate.reserve()   // Ticket in Loslass-Reihenfolge
                var p = rig.pipeline(local: { _, _ in
                    if delayMs > 0 { try await Task.sleep(for: .milliseconds(delayMs)) }
                    switch kind {
                    case 0: throw FakeError()
                    case 1: return LocalSTT.Output(text: "", ms: 1)
                    default: return LocalSTT.Output(text: text, ms: Double(delayMs))
                    }
                })
                let result: PasteResult = kind == 2 ? .sentUnconfirmed : kind == 3 ? .clipboardChanged : .pasted
                p.paste = { t in rig.pasted.append(t); return result }
                p.rescue = { t, priv, reason in buffer.keep(t, isPrivate: priv, reason: reason) }
                p.waitForPasteTurn = { await gate.wait(ticket) }
                p.finishPasteTurn = { gate.release(ticket) }
                if kind == 4 { p.stillCurrent = { false }; p.originalFieldFocused = { false } }
                var req = rig.req("com.example.editor")
                req.recording = nil
                let pipeline = p, request = req
                tasks.append(Task { @MainActor in
                    let out = await pipeline.run(samples: [Int16](repeating: 0, count: 1_600), request)
                    gate.release(ticket)
                    return out
                })
            }
            var outs: [DictationOutcome] = []
            for t in tasks { outs.append(await t.value) }
            let ctx = "seed=0x\(String(seed, radix: 16)) folge=\(i) plan=\(plan) pasted=\(rig.pasted)"
            XCTAssertTrue(gate.isIdle, "Sperre hängt: \(ctx)")
            // Reihenfolge der Einfügungen = Loslass-Reihenfolge
            let pastedOrder = rig.pasted.compactMap { p in markers.firstIndex { p.lowercased().contains($0) } }
            XCTAssertEqual(pastedOrder.count, rig.pasted.count, "\(ctx)")
            XCTAssertEqual(pastedOrder, pastedOrder.sorted(), "Einfüge-Reihenfolge verletzt: \(ctx)")
            let buffered = Set(buffer.menuEntries().compactMap { buffer.item(id: $0.id)?.text })
            // Nichts verloren: jedes erkannte Diktat steht im Speicher; gerettete zusätzlich im Puffer.
            let stored = rig.store.all().map(\.text)
            for (k, out) in outs.enumerated() {
                switch out.kind {
                case .sttFailed, .nothingRecognized: continue
                case .rescued:
                    XCTAssertTrue(buffered.contains(out.text) && stored.contains(out.text), "Rettung verloren d\(k): \(ctx)")
                default:
                    XCTAssertTrue(stored.contains(out.text), "Diktat d\(k) fehlt im Speicher: \(ctx)")
                }
            }
        }
    }

    // fängt: PillPhaseGate klemmt in „Wandle um …“ fest, zeigt nach dem Endzustand noch eine veraltete Verarbeitungs-Pille,
    // setzt den Timer bei wiederholten Statusmeldungen zurück (Pille erscheint nie) oder feuert doppelt.
    func testPillPhaseGateAlwaysReturnsToIdle() {
        let base: UInt64 = 0x7E11_4003
        let deferred: [HUDPhase] = [.processing(mode: .default), .sendingT3(target: "T3")]
        let immediate: [HUDPhase] = [.recording(mode: .default, locked: false), .recording(mode: .default, locked: true),
                                     .done(ms: 120), .sent(ms: 90), .message("Nichts erkannt"), .rescued(.notDelivered),
                                     .rescued(.focusChanged), .working("Erkennung lädt"), .hidden, .clipboard]
        let finals: [HUDPhase] = [.done(ms: 80), .sent(ms: 70), .rescued(.notDelivered), .message("Feld prüfen."), .hidden]
        for i in 0..<300 {
            let seed = MacXorShift64.caseSeed(base, i)
            var g = MacXorShift64(seed: seed)
            var gate = PillPhaseGate()
            var t: TimeInterval = g.seconds(0, 1000)
            var expected: (phase: HUDPhase, since: TimeInterval)?
            var trace: [String] = []
            func ctx() -> String { "seed=0x\(String(seed, radix: 16)) folge=\(i) schritte=\(trace)" }

            XCTAssertEqual(gate.request(.recording(mode: .default, locked: false), at: t), .recording(mode: .default, locked: false))
            for _ in 0..<g.int(1...25) {
                t += g.chance(0.5) ? g.seconds(0, 0.2) : g.seconds(0.2, 1.5)
                switch g.int(0...9) {
                case 0...3:
                    let p = g.pick(deferred)
                    trace.append("req(\(p))@\(t)")
                    XCTAssertNil(gate.request(p, at: t), "aufgeschobene Phase sofort gezeigt: \(ctx())")
                    if expected?.phase != p { expected = (p, t) }
                case 4...5:
                    let p = g.pick(immediate)
                    trace.append("req(\(p))@\(t)")
                    XCTAssertEqual(gate.request(p, at: t), p, "\(ctx())")
                    expected = nil
                case 6...8:
                    trace.append("fire@\(t)")
                    let fired = gate.fire(at: t)
                    if let e = expected, t - e.since >= PillPhaseGate.delay - 0.001 {
                        XCTAssertEqual(fired, e.phase, "fällige Phase nicht gezeigt: \(ctx())")
                        expected = nil
                        XCTAssertNil(gate.fire(at: t + 10), "doppelt gefeuert: \(ctx())")
                    } else {
                        XCTAssertNil(fired, "zu früh/ohne Grund gefeuert: \(ctx())")
                    }
                default:
                    trace.append("cancel")
                    gate.cancel(); expected = nil
                }
                XCTAssertEqual(gate.pending?.phase, expected?.phase, "\(ctx())")
                XCTAssertEqual(gate.pending?.since, expected?.since, "Timer zurückgesetzt: \(ctx())")
            }
            // Jede Folge endet in einem Endzustand (oder Abbruch): danach nichts mehr fällig, nie festgeklemmt.
            t += g.seconds(0, 0.3)
            if g.chance(0.2) { gate.cancel(); trace.append("ende:cancel") } else {
                let f = g.pick(finals)
                trace.append("ende:\(f)")
                XCTAssertEqual(gate.request(f, at: t), f, "\(ctx())")
            }
            XCTAssertNil(gate.pending, "Pille klemmt: \(ctx())")
            XCTAssertNil(gate.fire(at: t + 3600), "veraltete Phase nach Endzustand: \(ctx())")
        }
    }

    // fängt: DeliveryGate lässt zwei Diktate gleichzeitig einfügen, überspringt die FIFO-Reihenfolge, lässt ein
    // `wait` ewig hängen (frühes oder doppeltes Release) oder bleibt nach allen Releases belegt.
    func testDeliveryGateRandomReserveReleaseIsFIFOAndNeverHangs() async {
        let base: UInt64 = 0x7E11_4004
        for i in 0..<250 {
            let seed = MacXorShift64.caseSeed(base, i)
            var g = MacXorShift64(seed: seed)
            let gate = DeliveryGate()
            let log = GateLog()
            var tickets: [DeliveryTicket] = []
            var released = Set<Int>(), everGranted = Set<Int>()
            var trace: [String] = []
            func ctx() -> String { "seed=0x\(String(seed, radix: 16)) folge=\(i) schritte=\(trace)" }
            func oldestOpen() -> Int? { tickets.indices.first { !released.contains($0) } }
            func noteGrant() {
                if let a = oldestOpen() { everGranted.insert(a) }
            }
            func settle(_ want: Set<Int>) async {
                for _ in 0..<500 where Set(log.returned) != want { await Task.yield() }
            }

            for _ in 0..<g.int(4...30) {
                if tickets.isEmpty || g.chance(0.45) {
                    let k = tickets.count
                    let ticket = gate.reserve()
                    tickets.append(ticket)
                    trace.append("reserve\(k)")
                    Task { @MainActor in
                        log.entered.insert(k)
                        await gate.wait(ticket)
                        log.returned.append(k)
                    }
                    for _ in 0..<200 where !log.entered.contains(k) { await Task.yield() }
                    XCTAssertTrue(log.entered.contains(k), "\(ctx())")
                    noteGrant()
                } else {
                    let k = g.int(0...(tickets.count - 1))
                    trace.append("release\(k)\(released.contains(k) ? "(doppelt)" : "")")
                    gate.release(tickets[k])
                    if g.chance(0.2) { gate.release(tickets[k]); trace.append("release\(k)(sofort doppelt)") }
                    released.insert(k)
                    noteGrant()
                }
                let want = everGranted.union(released)
                await settle(want)
                XCTAssertEqual(Set(log.returned), want, "`wait` falsch zurückgekehrt: \(ctx())")
                XCTAssertEqual(gate.isIdle, oldestOpen() == nil, "\(ctx())")
                // FIFO: zugeteilte Tickets kehren in Reservierungs-Reihenfolge aus `wait` zurück. Zwei gleichzeitig
                // zugeteilte Tickets fielen oben auf (`wait` zurück, obwohl nicht im Modell).
                let grantOrder = log.returned.filter(everGranted.contains)
                XCTAssertEqual(grantOrder, grantOrder.sorted(), "FIFO verletzt: \(ctx())")
            }
            for (k, t) in tickets.enumerated() where !released.contains(k) || g.chance(0.3) {
                gate.release(t); released.insert(k); noteGrant()
            }
            await settle(Set(tickets.indices))
            XCTAssertTrue(gate.isIdle, "Sperre bleibt belegt: \(ctx())")
            XCTAssertEqual(Set(log.returned), Set(tickets.indices), "`wait` hängt: \(ctx())")
            // Bereits zugeteiltes Ticket: erneutes `wait` kehrt sofort zurück.
            if let first = tickets.first { await gate.wait(first) }
        }
    }

    // fängt: Hotkey-Folgen (kurzes Tippen, langes Halten, Doppeltipp-Lock, Shift, Esc, Fremdtaste, Quit/forceIdle)
    // lassen die TriggerEngine in „nimmt auf“ hängen, starten doppelt oder stoppen ein nie gestartetes Diktat.
    func testTriggerEngineHotkeySequencesNeverStick() {
        let base: UInt64 = 0x7E11_4005
        let ropt: UInt64 = 0x40 | CGEventFlags.maskAlternate.rawValue
        let shift = CGEventFlags.maskShift.rawValue | 0x02
        for i in 0..<300 {
            let seed = MacXorShift64.caseSeed(base, i)
            var g = MacXorShift64(seed: seed)
            var engine = TriggerEngine()
            var recording = false, down = false, starts = 0, ends = 0
            var t: TimeInterval = 0
            var trace: [String] = []
            func ctx() -> String { "seed=0x\(String(seed, radix: 16)) folge=\(i) schritte=\(trace)" }
            func feed(_ e: TriggerEngine.Event, _ label: String) {
                trace.append(label)
                for a in engine.handle(e).actions {
                    switch a {
                    case .start, .startT3:
                        XCTAssertFalse(recording, "Doppelstart: \(ctx())"); recording = true; starts += 1
                    case .stop, .discard, .cancel:
                        XCTAssertTrue(recording, "Stopp ohne Aufnahme: \(ctx())"); recording = false; ends += 1
                    case .lock:
                        XCTAssertTrue(recording, "\(ctx())")
                    default: break
                    }
                }
                XCTAssertEqual(engine.isRecording, recording, "Engine und Aktionen uneins nach \(label): \(ctx())")
            }

            for _ in 0..<g.int(2...24) {
                switch g.int(0...9) {
                case 0...5:
                    // Hotkey-Down/Up: kurzes Tippen (< 0,2 s), Doppeltipp-Fenster oder langes Diktat
                    t += g.chance(0.4) ? g.seconds(0.05, 0.35) : g.seconds(0.4, 4)
                    if down {
                        let withShift = g.chance(0.2)
                        feed(.flags(keyCode: 61, flags: withShift ? shift : 0, t: t), "up\(withShift ? "+shift" : "")@\(t)")
                    } else {
                        feed(.flags(keyCode: 61, flags: ropt, t: t), "down@\(t)")
                    }
                    down.toggle()
                case 6:
                    t += g.seconds(0.01, 1)
                    feed(.keyDown(keyCode: TriggerEngine.escape, flags: down ? ropt : 0, isRepeat: false, t: t), "esc@\(t)")
                    feed(.keyUp(keyCode: TriggerEngine.escape, flags: down ? ropt : 0, t: t + 0.05), "escUp")
                case 7:
                    t += g.seconds(0.01, 1)
                    feed(.keyDown(keyCode: 0, flags: down ? ropt : 0, isRepeat: false, t: t), "taste-a@\(t)")
                    feed(.keyUp(keyCode: 0, flags: down ? ropt : 0, t: t + 0.05), "taste-aUp")
                case 8:
                    // Quit/Menüleiste/Eingang weg: Aufnahme wird von außen beendet
                    trace.append("forceIdle")
                    engine.forceIdle()
                    if recording { recording = false; ends += 1 }
                    XCTAssertFalse(engine.isRecording, "\(ctx())")
                    if down { t += 0.1; feed(.flags(keyCode: 61, flags: 0, t: t), "up-nach-force@\(t)"); down = false }
                default:
                    t += g.seconds(0.01, 0.5)
                    feed(.flags(keyCode: 56, flags: (down ? ropt : 0) | shift, t: t), "shift@\(t)")
                    feed(.flags(keyCode: 56, flags: down ? ropt : 0, t: t + 0.02), "shiftUp")
                }
            }
            // Aufräumen wie ein Nutzer: Taste los, dann Esc. Danach darf nichts mehr laufen.
            if down { t += 0.5; feed(.flags(keyCode: 61, flags: 0, t: t), "ende:up@\(t)") }
            if engine.isRecording { t += 0.5; feed(.keyDown(keyCode: TriggerEngine.escape, flags: 0, isRepeat: false, t: t), "ende:esc") }
            XCTAssertFalse(engine.isRecording, "Engine hängt in Aufnahme: \(ctx())")
            XCTAssertFalse(recording, "\(ctx())")
            XCTAssertEqual(starts, ends, "Start/Ende unausgeglichen: \(ctx())")
            // Danach funktioniert ein normales langes Diktat wieder.
            t += 2
            feed(.flags(keyCode: 61, flags: ropt, t: t), "probe-down")
            feed(.flags(keyCode: 61, flags: 0, t: t + 1.5), "probe-up")
            XCTAssertEqual(starts, ends, "Probe-Diktat nicht sauber: \(ctx())")
            XCTAssertGreaterThan(starts, 0, "\(ctx())")
        }
    }

    // fängt: Voice-Edit ersetzt Text, obwohl App, PID, Feld, Auswahlbereich, Ausgangstext oder Secure-Status nach dem
    // Lesen abweichen (jede einzelne Abweichung muss fail-closed `false` liefern), oder verwirft ein exakt passendes Ziel.
    func testVoiceEditTargetVerifiesOnlyExactMatch() {
        let base: UInt64 = 0x7E11_4006
        let pool = ["Hallo Welt", "Straße und Größe", "👋 Emoji 😀 hier", "a", "Zeile eins\nZeile zwei", "Tab\tgetrennt",
                    "Projekt Termin Bericht", "ÄÖÜ äöü ß", "naïve café", "日本語テキスト"]
        for i in 0..<400 {
            let seed = MacXorShift64.caseSeed(base, i)
            var g = MacXorShift64(seed: seed)
            let value = (0..<g.int(1...4)).map { _ in g.pick(pool) }.joined(separator: " ")
            let ns = value as NSString
            let loc = g.int(0...(ns.length - 1))
            var len = g.int(1...(ns.length - loc))
            // Auswahl nie mitten in einem Surrogatpaar
            var range = ns.rangeOfComposedCharacterSequences(for: NSRange(location: loc, length: len))
            if range.length == 0 { range = NSRange(location: loc, length: 1) }
            len = range.length
            let selected = ns.substring(with: range)
            let app: String? = g.chance(0.2) ? nil : "com.example.notes"
            let pid = pid_t(g.int(100...60_000))
            func check(app cApp: String? = "com.example.notes", pid cPID: pid_t?? = nil, sameField: Bool = true,
                       value cValue: String?? = nil, loc cLoc: Int?? = nil, len cLen: Int?? = nil, secure: Bool = false,
                       selected sel: String? = nil, valueBefore: String?? = nil) -> Bool {
                VoiceEditTarget.verifies(app: app, pid: pid, selectedText: sel ?? selected, rangeLocation: range.location,
                                         rangeLength: len, valueBefore: valueBefore ?? value,
                                         currentApp: cApp, currentPID: cPID ?? pid, sameField: sameField,
                                         currentValue: cValue ?? value, currentRangeLocation: cLoc ?? range.location,
                                         currentRangeLength: cLen ?? len, secure: secure)
            }
            let ctx = "seed=0x\(String(seed, radix: 16)) fall=\(i) value=\(value.debugDescription) range=\(range)"
            XCTAssertTrue(check(app: app ?? "com.any"), "exaktes Ziel verworfen: \(ctx)")
            let mutation = g.int(0...9)
            let mutated: Bool
            switch mutation {
            case 0: mutated = check(app: "com.example.other")
            case 1: mutated = check(pid: .some(pid + 1))
            case 2: mutated = check(sameField: false)
            case 3: mutated = check(value: .some(value + "x"))
            case 4: mutated = check(loc: .some(range.location + 1))
            case 5: mutated = check(len: .some(len + 1))
            case 6: mutated = check(secure: true)
            case 7: mutated = check(value: .some(nil))
            case 8: mutated = check(pid: .some(nil))
            default: mutated = check(selected: selected + "!")
            }
            if mutation == 0, app == nil {
                XCTAssertTrue(mutated, "ohne gebundene App zählt nur die PID: \(ctx)")
            } else {
                XCTAssertFalse(mutated, "Abweichung \(mutation) nicht erkannt: \(ctx)")
            }
        }
    }
}

@MainActor
private final class GateLog {
    var returned: [Int] = []
    var entered: Set<Int> = []
}

private extension DictationEvent {
    var isModelLoading: Bool { if case .modelLoading = self { true } else { false } }
}
