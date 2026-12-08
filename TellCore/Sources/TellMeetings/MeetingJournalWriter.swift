import Foundation
import TellCore

/// Schreibt das Meeting-Journal (`MeetingArchive.save`: JSON, AES-GCM, fsync, rename) im Hintergrund, damit Tippen in
/// den Notizen auch bei 4-Stunden-Meetings nie auf die Platte wartet (D-022, schwache Macs).
///
/// - Koaleszieren: je Meeting zählt nur der neueste Schnappschuss. Kommt ein neuer, bevor der alte geschrieben ist,
///   ersetzt er ihn (der alte bekommt `.superseded`).
/// - Eine Schreibsperre (`io`) ordnet alles, was das Journal anfasst: Hintergrund-Schreiben, `saveNow`, `fence` und
///   `exclusive`. Was danach kommt, sieht nie einen halb fertigen oder späteren Hintergrund-Write.
/// - `fence(id)` (vor dem Löschen): verwirft den wartenden Stand, wartet auf einen laufenden Write und sperrt die ID.
///   Ein gelöschtes Meeting kann so nie aus einem alten Schnappschuss zurückkommen. Gesperrt bleiben die neuesten
///   `maxTombstones` IDs (späte Writes kommen höchstens einen Journal-Takt nach dem Löschen, IDs sind zufällig).
/// - `saveNow` (Stopp, Schützen, Titel): schreibt synchron nach allen älteren Writes und verwirft den wartenden Stand.
///   Nach dem Schützen zu POINT/Kunde überschreibt also kein älterer Privat-Schnappschuss das Journal.
public final class MeetingJournalWriter: @unchecked Sendable {
    public enum Result: Sendable, Equatable {
        case written
        case failed
        /// durch einen neueren Schnappschuss ersetzt, bevor er geschrieben wurde
        case superseded
        /// Meeting gelöscht (`fence`) oder von `saveNow` überholt: nie geschrieben
        case fenced
    }

    public struct Stats: Sendable, Equatable {
        public var enqueued = 0
        public var written = 0
        public var failed = 0
        public var superseded = 0
        public var fenced = 0
        public var syncWrites = 0
    }

    private struct Job {
        var meeting: Meeting
        var archive: MeetingArchive
        var completion: @Sendable (Result) -> Void
    }

    private let queue = DispatchQueue(label: "tell.meetings.journal", qos: .utility)
    /// Reihenfolge der Sperren: immer erst `io`, dann `state`
    private let io = NSRecursiveLock()
    private let state = NSLock()
    private var pending: [String: Job] = [:]
    private var order: [String] = []
    private var scheduled = false
    private var tombstones: Set<String> = []
    /// Reihenfolge der Sperren, älteste zuerst (Deckel `maxTombstones`)
    private var tombstoneOrder: [String] = []
    public static let maxTombstones = 512
    private var counters = Stats()
    /// Test-Haken: läuft im Hintergrund direkt vor dem Schreiben (unter der Schreibsperre)
    var beforeWrite: (@Sendable (String) -> Void)?

    public init() {}

    public var stats: Stats { state.withLock { counters } }

    /// Neuesten Stand zum Schreiben vormerken (kehrt sofort zurück). Gelöschte IDs werden ignoriert (`.fenced`).
    public func enqueue(_ m: Meeting, archive: MeetingArchive, completion: @escaping @Sendable (Result) -> Void = { _ in }) {
        var replaced: Job?
        var refused = false
        var schedule = false
        state.withLock {
            counters.enqueued += 1
            if tombstones.contains(m.id) { refused = true; counters.fenced += 1; return }
            replaced = pending[m.id]
            if replaced != nil { counters.superseded += 1 } else { order.append(m.id) }
            pending[m.id] = Job(meeting: m, archive: archive, completion: completion)
            if !scheduled { scheduled = true; schedule = true }
        }
        replaced?.completion(.superseded)
        if refused { completion(.fenced); return }
        if schedule { queue.async { [self] in drain() } }
    }

    private func drain() {
        while true {
            io.lock()
            let job: Job? = state.withLock {
                guard let id = order.first else { scheduled = false; return nil }
                order.removeFirst()
                return pending.removeValue(forKey: id)
            }
            guard let job else { io.unlock(); return }
            beforeWrite?(job.meeting.id)
            // unter der Schreibsperre erneut prüfen: ein `fence` dazwischen hätte den Stand schon verworfen
            let fenced = state.withLock { tombstones.contains(job.meeting.id) }
            let ok = fenced ? false : job.archive.save(job.meeting)
            state.withLock {
                if fenced { counters.fenced += 1 } else if ok { counters.written += 1 } else { counters.failed += 1 }
            }
            io.unlock()
            job.completion(fenced ? .fenced : (ok ? .written : .failed))
        }
    }

    /// Synchron schreiben, nach allen bereits laufenden Writes. Ein wartender älterer Stand derselben ID wird verworfen.
    /// false = nicht geschrieben (Fehler oder ID gelöscht).
    @discardableResult
    public func saveNow(_ m: Meeting, archive: MeetingArchive) -> Bool {
        io.lock(); defer { io.unlock() }
        let (dropped, fenced): (Job?, Bool) = state.withLock {
            let d = pending.removeValue(forKey: m.id)
            if d != nil { order.removeAll { $0 == m.id } }
            counters.syncWrites += 1
            return (d, tombstones.contains(m.id))
        }
        dropped?.completion(.fenced)
        guard !fenced else { return false }
        return archive.save(m)
    }

    /// Vor dem Löschen: wartenden Stand verwerfen, laufenden Write abwarten, ID dauerhaft sperren.
    public func fence(_ id: String) {
        io.lock(); defer { io.unlock() }
        let dropped: Job? = state.withLock {
            if tombstones.insert(id).inserted {
                tombstoneOrder.append(id)
                if tombstoneOrder.count > Self.maxTombstones { tombstones.remove(tombstoneOrder.removeFirst()) }
            }
            let d = pending.removeValue(forKey: id)
            if d != nil { order.removeAll { $0 == id }; counters.fenced += 1 }
            return d
        }
        dropped?.completion(.fenced)
    }

    public func isFenced(_ id: String) -> Bool { state.withLock { tombstones.contains(id) } }
    public var fencedCount: Int { state.withLock { tombstones.count } }

    /// Alle vorgemerkten Writes jetzt schreiben (synchron, z. B. vor dem Beenden).
    public func flush() {
        while true {
            io.lock()
            let job: Job? = state.withLock {
                guard let id = order.first else { return nil }
                order.removeFirst()
                return pending.removeValue(forKey: id)
            }
            guard let job else { io.unlock(); return }
            let ok = job.archive.save(job.meeting)
            state.withLock { if ok { counters.written += 1 } else { counters.failed += 1 } }
            io.unlock()
            job.completion(ok ? .written : .failed)
        }
    }

    /// Journal-Arbeit außerhalb des Writers (Schützen, Aufräumen), ohne dass ein Hintergrund-Write dazwischenkommt.
    public func exclusive<T>(_ body: () throws -> T) rethrows -> T {
        io.lock(); defer { io.unlock() }
        return try body()
    }

    /// Wartet, bis nichts mehr vorgemerkt ist und kein Write läuft (Tests, Selftest).
    public func waitIdle(timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let idle: Bool = io.withLock { state.withLock { pending.isEmpty } }
            if idle { return true }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return false
    }
}
