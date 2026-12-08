import Foundation

/// Ein schweres Modell-Laden zur Zeit (CoreML auf einem 8-GB-Mac), mit Frist und Generation.
///
/// - Die Arbeit läuft abseits jedes Actors (`Task.detached`): blockiert CoreML synchron, greift die Frist trotzdem.
/// - Nie zwei Ladevorgänge gleichzeitig: ein Aufruf während eines laufenden (auch nach dessen Frist) wartet auf denselben
///   Lauf; nach `invalidate()` startet der neue erst, wenn der alte zu Ende ist.
/// - Ein veralteter Lauf (ältere Generation) überschreibt nie ein neueres Ergebnis.
public actor ModelLoadGate<Value: Sendable> {
    public enum Failure: Error, Equatable { case timedOut, superseded }

    public private(set) var generation = 0
    public private(set) var value: Value?
    /// gestartete Ladevorgänge und höchste Zahl gleichzeitig laufender (nie mehr als 1)
    public private(set) var started = 0
    public private(set) var peakConcurrent = 0
    private var active = 0
    private var running: (gen: Int, task: Task<Value, Error>)?

    public init() {}

    /// Laden (oder laufenden Lauf mitbenutzen) und höchstens `timeout` Sekunden warten. `.timedOut`: der Lauf geht weiter
    /// und wird vom nächsten Aufruf übernommen, statt einen zweiten zu starten.
    public func load(timeout: TimeInterval, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        if let value { return value }
        let gen: Int
        let task: Task<Value, Error>
        if let r = running, r.gen == generation {
            (gen, task) = r
        } else {
            generation += 1
            gen = generation
            started += 1
            let previous = running?.task
            task = Task.detached(priority: .userInitiated) { [weak self] in
                if let previous { _ = await previous.result }   // alter (verworfener) Lauf muss erst fertig sein
                await self?.enter()
                do {
                    let v = try await work()
                    await self?.leave()
                    return v
                } catch {
                    await self?.leave()
                    throw error
                }
            }
            running = (gen, task)
            Task { [weak self] in
                let r = await task.result
                await self?.finish(gen, r)
            }
        }
        guard let result = await Self.race(seconds: timeout, { await task.result }) else { throw Failure.timedOut }
        finish(gen, result)
        let v = try result.get()
        guard gen == generation else { throw Failure.superseded }
        return value ?? v
    }

    /// Ergebnis verwerfen (anderes Modell, Fehlerbild): der nächste Aufruf lädt neu, ein noch laufender Lauf zählt nicht.
    public func invalidate() {
        generation += 1
        value = nil
    }

    private func enter() { active += 1; peakConcurrent = max(peakConcurrent, active) }
    private func leave() { active -= 1 }

    private func finish(_ gen: Int, _ result: Result<Value, Error>) {
        if running?.gen == gen { running = nil }
        guard gen == generation, case .success(let v) = result, value == nil else { return }
        value = v
    }

    /// Erstes Ergebnis von `op` oder nil nach `seconds`. Wartet nie auf `op` über die Frist hinaus.
    static func race<T: Sendable>(seconds: TimeInterval, _ op: @escaping @Sendable () async -> T) async -> T? {
        let once = Once()
        return await withCheckedContinuation { (c: CheckedContinuation<T?, Never>) in
            Task.detached(priority: .userInitiated) {
                let v = await op()
                if once.claim() { c.resume(returning: v) }
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                if once.claim() { c.resume(returning: nil) }
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
    }
}
