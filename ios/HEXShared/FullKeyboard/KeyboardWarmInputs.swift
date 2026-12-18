import Foundation

/// What a dictation's job reads before it starts (the glossary, snippets and learned
/// corrections from disk), read once after the keyboard's first frame instead of on the
/// Hex key's touch-down. Build 44: those reads ran on the main thread between touch-down
/// and the tap, so the tap and its recording capsule waited for them.
nonisolated struct KeyboardWarmInputs<Key: Equatable, Value> {
    /// Older than this, the next touch-down reads again: an edit in Tell reaches the
    /// keyboard within half a minute even while it stays open.
    static var maxAge: TimeInterval { 30 }

    private var stored: (key: Key, value: Value, at: TimeInterval)?

    init() {}

    mutating func store(_ value: Value, for key: Key, at now: TimeInterval) {
        stored = (key, value, now)
    }

    /// The warmed value for `key`, if it is fresh; nil means the caller reads it itself.
    func value(for key: Key, at now: TimeInterval) -> Value? {
        guard let stored, stored.key == key, now >= stored.at, now - stored.at < Self.maxAge else { return nil }
        return stored.value
    }

    mutating func clear() {
        stored = nil
    }
}
