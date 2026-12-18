import Foundation
import Testing
@testable import TellCore
@testable import TellSync

// Model-Based Tests (Welle T2) für zwei reale TellCore-Zustandsmaschinen:
// 1. `RecordingSpool` (Diktat- und Meeting-Aufnahme auf die interne SSD): Start, Audio, Pause, Marker (Flush),
//    Platte weg/zurück, Stop, Absturz mit Rettung beim nächsten Start, Abbruch, doppelte Signale.
// 2. `SyncReplica` + TSB1-Umschlag als Sync-Warteschlange: Geräte bearbeiten offline, gehen online, laden hoch,
//    holen ab, bekommen Duplikate. Am Ende: alle gleich, keine Änderung verloren, keine hängende Warteschlange.
// Deterministisch: XorShift64 mit festem Seed; jeder Fehlschlag nennt Seed und die Aktionsfolge.

private struct XorShift64 {
    private(set) var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
    mutating func int(_ r: ClosedRange<Int>) -> Int { r.lowerBound + Int(next() % UInt64(r.count)) }
    mutating func chance(_ percent: Int) -> Bool { int(0...99) < percent }
    mutating func pick<T>(_ a: [T]) -> T { a[int(0...(a.count - 1))] }
    static func caseSeed(_ base: UInt64, _ i: Int) -> UInt64 { base &+ UInt64(i) &* 0x9E37_79B9_7F4A_7C15 }
}

private func tempDir(_ tag: String) -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-mbt-\(tag)-\(UUID().uuidString)", isDirectory: true)
}

/// Schalter „Platte voll/weg“, den der Spool-Schreibtakt auf seiner eigenen Queue liest
private final class DiskSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var broken = false
    var isBroken: Bool {
        get { lock.withLock { broken } }
        set { lock.withLock { broken = newValue } }
    }
}

private struct DiskFull: Error {}

private func wavSamples(_ url: URL) throws -> [Int16] {
    let d = try Data(contentsOf: url)
    guard d.count >= 44 else { return [] }
    let body = d.dropFirst(44)
    return stride(from: body.startIndex, to: body.endIndex - 1, by: 2).map { Int16(bitPattern: UInt16(body[$0]) | UInt16(body[$0 + 1]) << 8) }
}

// MARK: - 1. Aufnahme-Spool

@Suite("MBT T2: RecordingSpool – kein verlorenes Diktat/Meeting, kein hängender Zustand", .serialized)
struct RecordingSpoolMBTTests {
    static let seed: UInt64 = 0x7E11_1001

    enum Action: CustomStringConvertible {
        case audio(Int), pause, marker, diskOff, diskOn
        var description: String {
            switch self {
            case .audio(let n): "audio(\(n))"
            case .pause: "pause"
            case .marker: "marker"
            case .diskOff: "platteWeg"
            case .diskOn: "platteDa"
            }
        }
    }
    enum End: String, CaseIterable { case stop, stopTwice, crash, abort }

    // fängt: Audio, das bei Platte voll, Absturz oder Doppel-Stopp still verschwindet oder die Datei verfälscht
    // fängt: eine `.part`, die nach Stopp liegen bleibt, oder ein Abbruch, der Dateien zurücklässt
    @Test("≥ 200 Zufalls-Sequenzen: Spool-Zähler stimmen nach jedem Schritt, jeder Ausgang liefert genau das Gesprochene")
    func randomSequences() throws {
        var endsSeen: [End: Int] = [:]
        for i in 0..<220 {
            let seed = XorShift64.caseSeed(Self.seed, i)
            var g = XorShift64(seed: seed)
            let dir = tempDir("spool"); defer { try? FileManager.default.removeItem(at: dir) }
            let spool = try RecordingSpool(directory: dir)
            let disk = DiskSwitch()
            spool.writeChunk = { h, d in
                if disk.isBroken { throw DiskFull() }
                try h.write(contentsOf: d)
            }
            // jede 5. Folge mit kleinem RAM-Deckel: Verwerfen muss gezählt und gemeldet werden
            let capped = i % 5 == 4
            if capped { spool.pendingCap = 6_000 }

            var spoken: [Int16] = []
            var trace: [String] = []
            var next: Int16 = 1
            func ctx() -> String { "seed=\(seed) fall=\(i) gedeckelt=\(capped) folge=\(trace.joined(separator: " "))" }

            for _ in 0..<g.int(1...40) {
                let a: Action = switch g.int(0...9) {
                case 0...4: .audio(g.pick([0, 1, 160, 1_600, 3_200, 4_000]))
                case 5: .pause
                case 6, 7: .marker
                case 8: .diskOff
                default: .diskOn
                }
                trace.append(a.description)
                switch a {
                case .audio(let n):
                    let chunk = (0..<n).map { _ -> Int16 in defer { next = next == Int16.max ? 1 : next + 1 }; return next }
                    spool.append(chunk)
                    spoken += chunk
                case .pause:
                    break   // Pause: kein Audio, der Spool bleibt offen
                case .marker:
                    let waiting = spool.pendingSamples, writtenBefore = spool.writtenSamples
                    spool.flushNow()
                    if !disk.isBroken {
                        #expect(spool.pendingSamples == 0, "Marker ohne Plattenfehler lässt Audio im RAM: \(ctx())")
                        #expect(!spool.writeFailed || waiting == 0, "\(ctx())")
                    } else if waiting > 0 {
                        // Platte weg: nichts als geschrieben zählen, Audio bleibt vollständig im RAM für den nächsten Takt
                        #expect(spool.writeFailed, "Plattenfehler nicht gemeldet: \(ctx())")
                        #expect(spool.writtenSamples == writtenBefore && spool.pendingSamples == waiting, "\(ctx())")
                    }
                case .diskOff: disk.isBroken = true
                case .diskOn: disk.isBroken = false
                }
                // Buchhaltung nach jedem Schritt: nichts verschwindet ungezählt
                let written = spool.writtenSamples, pending = spool.pendingSamples, dropped = spool.droppedSamples
                #expect(written + pending + dropped == spoken.count, "Zähler: w=\(written) p=\(pending) d=\(dropped) gesprochen=\(spoken.count) \(ctx())")
                #expect(spool.sampleCount == written + pending, "\(ctx())")
                if dropped > 0 { #expect(spool.persistentlyFailing, "Verwerfen ohne Stopp-Signal: \(ctx())") }
            }

            let end = g.pick(End.allCases)
            endsSeen[end, default: 0] += 1
            trace.append("ende:\(end.rawValue)")
            let diskBrokenAtEnd = disk.isBroken
            let droppedBefore = spool.droppedSamples
            switch end {
            case .stop, .stopTwice:
                let r = spool.finish()
                if end == .stopTwice { #expect(spool.finish() == r, "Doppel-Stopp nicht idempotent: \(ctx())") }
                let url = try #require(r.url, "Stopp ohne gesicherte Datei: \(ctx())")
                let file = try wavSamples(url)
                #expect(file.count + r.lostSamples == spoken.count, "Datei + verloren ≠ gesprochen: \(file.count)+\(r.lostSamples) vs \(spoken.count) \(ctx())")
                if droppedBefore == 0 {
                    #expect(file == Array(spoken.prefix(file.count)), "Datei ist kein Präfix des Gesprochenen: \(ctx())")
                }
                if !diskBrokenAtEnd && droppedBefore == 0 {
                    #expect(r.complete && file == spoken, "Platte gesund, trotzdem unvollständig: \(ctx())")
                } else if r.lostSamples > 0 {
                    #expect(!r.complete, "Verlust als vollständig gemeldet: \(ctx())")
                }
                let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
                #expect(!left.contains { $0.hasSuffix(".part") }, "`.part` nach Stopp liegen geblieben: \(left) \(ctx())")
                #expect(RecordingStore.recoverOrphans(in: dir).isEmpty, "\(ctx())")
            case .crash:
                spool.simulateCrash()
                let writtenAtCrash = spool.writtenSamples
                let rescued = RecordingStore.recoverOrphans(in: dir)
                if writtenAtCrash == 0 {
                    #expect(rescued.isEmpty, "\(ctx())")
                    let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
                    #expect(left.isEmpty, "leere `.part` nicht aufgeräumt: \(left) \(ctx())")
                } else {
                    let url = try #require(rescued.first, "Absturz: Aufnahme nicht gerettet \(ctx())")
                    #expect(rescued.count == 1, "\(ctx())")
                    let file = try wavSamples(url)
                    #expect(file.count == writtenAtCrash, "\(ctx())")
                    if droppedBefore == 0 {
                        #expect(file == Array(spoken.prefix(file.count)), "gerettete Datei verfälscht: \(ctx())")
                        if !diskBrokenAtEnd { #expect(file == spoken, "Absturz bei gesunder Platte verliert Audio: \(ctx())") }
                    }
                }
                // ein zweiter Start rettet nichts doppelt
                #expect(RecordingStore.recoverOrphans(in: dir).isEmpty, "\(ctx())")
            case .abort:
                spool.discard()
                let left = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                #expect(left.isEmpty, "Abbruch hinterlässt Dateien: \(left) \(ctx())")
                #expect(spool.pendingSamples == 0, "\(ctx())")
            }
        }
        for e in End.allCases { #expect(endsSeen[e, default: 0] > 10, "Ausgang \(e) zu selten: \(endsSeen)") }
    }
}

// MARK: - 2. Sync-Warteschlange offline/online

@Suite("MBT T2: SyncReplica als Offline/Online-Warteschlange – Konvergenz ohne Verlust")
struct SyncQueueMBTTests {
    static let seed: UInt64 = 0x7E11_1002

    /// Ein Gerät: echtes Replikat, Online-Schalter, Lese-Cursor auf dem Relay
    struct Device {
        var replica: SyncReplica
        var online = true
        var cursor = 0
    }

    static func snippet(_ id: String, _ text: String) throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        return try e.encode(SyncSnippet(id: id, trigger: id, text: text, updated: 0))
    }

    // fängt: eine Offline-Änderung, die nach dem Wiederverbinden fehlt, von einer älteren überschrieben wird oder ewig in `pending` hängt
    // fängt: ein doppelt zugestelltes Bündel, das den Stand ändert (nicht idempotent)
    @Test("≥ 200 Zufalls-Sequenzen aus Bearbeiten/Löschen/Offline/Online/Sync/Duplikat: alle Geräte konvergieren auf den jüngsten Stand")
    func randomSequences() throws {
        let ids = ["sig", "adr", "gruss", "iban", "termin"]
        for i in 0..<240 {
            let seed = XorShift64.caseSeed(Self.seed, i)
            var g = XorShift64(seed: seed)
            let key = try SyncKey(rootData: Data((0..<16).map { _ in UInt8(truncatingIfNeeded: g.next()) }))
            var devices = (0..<g.int(2...3)).map { Device(replica: SyncReplica(device: "dev\($0)")) }
            var relay: [Data] = []   // versiegelte TSB1-Blobs, wie sie Relay/S3/Ordner sehen
            /// jüngster Schreibvorgang je Schlüssel (Version entscheidet, wie im Produkt: LWW nach Lamport-Version)
            var newest: [String: (version: SyncVersion, value: Data?)] = [:]
            var trace: [String] = []
            func ctx() -> String { "seed=\(seed) fall=\(i) folge=\(trace.joined(separator: " "))" }

            func sync(_ d: Int) throws {
                guard devices[d].online else { return }   // offline: Warteschlange bleibt liegen
                if let b = devices[d].replica.takeBundle() {
                    let blob = try SyncEnvelope.seal(b, key: key)
                    #expect(SyncEnvelope.hasSealedShape(blob), "\(ctx())")
                    relay.append(blob)
                }
                while devices[d].cursor < relay.count {
                    let b = try SyncEnvelope.open(relay[devices[d].cursor], key: key)
                    devices[d].replica.apply(b)
                    devices[d].cursor += 1
                }
            }

            for step in 0..<g.int(5...45) {
                let d = g.int(0...(devices.count - 1))
                switch g.int(0...9) {
                case 0...3:
                    let id = g.pick(ids), text = "v\(step)-\(devices[d].replica.device)-\(g.int(0...999))"
                    let rec = try devices[d].replica.put(.snippet, id, try Self.snippet(id, text))
                    if newest[id].map({ rec.version > $0.version }) ?? true { newest[id] = (rec.version, rec.payload) }
                    trace.append("edit(\(d),\(id))")
                case 4:
                    let id = g.pick(ids)
                    guard devices[d].replica.value(.snippet, id) != nil else { trace.append("nop"); continue }
                    let rec = try devices[d].replica.put(.snippet, id, nil)
                    if newest[id].map({ rec.version > $0.version }) ?? true { newest[id] = (rec.version, nil) }
                    trace.append("del(\(d),\(id))")
                case 5:
                    devices[d].online = false; trace.append("offline(\(d))")
                case 6:
                    devices[d].online = true; trace.append("online(\(d))")
                case 7, 8:
                    let wasOffline = !devices[d].online
                    let pendingBefore = devices[d].replica.pending.count
                    try sync(d); trace.append("sync(\(d))")
                    if wasOffline {
                        #expect(devices[d].replica.pending.count == pendingBefore, "offline Warteschlange verändert: \(ctx())")
                    } else {
                        #expect(devices[d].replica.pending.isEmpty, "online Sync lässt Warteschlange hängen: \(ctx())")
                    }
                default:
                    // Duplikat: ein schon gelesener Blob kommt erneut (Relay-Wiederholung, zweiter Transport)
                    guard devices[d].cursor > 0 else { trace.append("nop"); continue }
                    let again = try SyncEnvelope.open(relay[g.int(0...(devices[d].cursor - 1))], key: key)
                    let before = devices[d].replica.digest
                    #expect(devices[d].replica.apply(again) == 0, "Duplikat ändert etwas: \(ctx())")
                    #expect(devices[d].replica.merge(again.records) == 0, "Duplikat-Merge ändert etwas: \(ctx())")
                    #expect(devices[d].replica.digest == before, "\(ctx())")
                    trace.append("dup(\(d))")
                }
            }

            // Alle wieder online, zwei volle Runden: niemand darf etwas zurückhalten
            trace.append("alleOnline")
            for d in devices.indices { devices[d].online = true }
            for _ in 0..<2 { for d in devices.indices { try sync(d) } }
            let digest = devices[0].replica.digest
            for (n, dev) in devices.enumerated() {
                #expect(dev.replica.digest == digest, "Gerät \(n) nicht konvergiert: \(ctx())")
                #expect(dev.replica.pending.isEmpty, "Gerät \(n) hängt mit Warteschlange: \(ctx())")
                #expect(dev.cursor == relay.count, "\(ctx())")
                for id in ids {
                    #expect(dev.replica.value(.snippet, id) == newest[id]?.value, "Gerät \(n) verliert jüngsten Stand von \(id): \(ctx())")
                }
            }
        }
    }
}
