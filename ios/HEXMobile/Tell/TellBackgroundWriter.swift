import Foundation

/// Serial background writer for Tell's JSON archives. Encoding and atomic file writes run on
/// one utility queue, never on the main actor; `perform` is the durability barrier for writes
/// that must report success/failure, `submit` coalesces repeated updates (transcript turns,
/// compaction) per key to the newest state, and `flush()` waits for all queued work before a
/// read.
nonisolated final class TellBackgroundWriter: @unchecked Sendable {
    static let shared = TellBackgroundWriter()

    private final class ResultBox: @unchecked Sendable {
        var result: Result<Void, any Error>?
    }

    private let queue = DispatchQueue(label: "app.usetell.tell.background-writer", qos: .utility)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let lock = NSLock()
    private var pending: [String: @Sendable () throws -> Void] = [:]
    private var drainScheduled = false

    private init() {
        queue.setSpecific(key: queueKey, value: true)
    }

    private var isOnWriterQueue: Bool {
        DispatchQueue.getSpecific(key: queueKey) == true
    }

    /// Runs `work` on the writer queue and waits for it, propagating errors (durability barrier).
    /// Re-entrant calls from the writer queue itself run inline.
    func perform(_ work: @escaping @Sendable () throws -> Void) throws {
        if isOnWriterQueue {
            try work()
            return
        }
        let box = ResultBox()
        queue.sync {
            box.result = Result { try work() }
        }
        guard let result = box.result else { throw CocoaError(.fileWriteUnknown) }
        try result.get()
    }

    /// Queues `work` without blocking the caller. A newer submit for the same `key` replaces
    /// an older pending write that has not started yet, so bursts of edits write once.
    func submit(key: String, _ work: @escaping @Sendable () throws -> Void) {
        let shouldSchedule: Bool = lock.withLock {
            pending[key] = work
            guard !drainScheduled else { return false }
            drainScheduled = true
            return true
        }
        if shouldSchedule {
            queue.async { [weak self] in self?.drain() }
        }
    }

    private func drain() {
        while true {
            let next: (@Sendable () throws -> Void)? = lock.withLock {
                guard let key = pending.keys.first, let work = pending.removeValue(forKey: key) else {
                    drainScheduled = false
                    return nil
                }
                return work
            }
            guard let work = next else { return }
            try? work()
        }
    }

    /// Barrier for reads: waits until everything submitted before it has run. A call from the
    /// writer queue itself returns immediately (the write in progress is already ordered).
    func flush() {
        if isOnWriterQueue { return }
        queue.sync {}
    }
}
