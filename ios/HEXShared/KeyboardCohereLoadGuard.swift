import Foundation

/// A crash during load leaves an atomic marker in the App Group. A new app build or
/// explicit Settings toggle changes the identity, granting a single fresh attempt.
nonisolated struct KeyboardCohereLoadGuard {
    private let marker: URL
    private let identity: String

    init(
        directory: URL = SpeechModelStore.root,
        build: String = "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "")-\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "")",
        reset: String = CohereNanoSettings().keyboardReset
    ) {
        marker = directory.appendingPathComponent(".keyboard-cohere-load")
        identity = "\(build):\(reset)"
    }

    private var loadInProgress: String { "loading:\(identity)" }
    private var interrupted: String { "interrupted:\(identity)" }
    private var record: String? { try? String(contentsOf: marker, encoding: .utf8) }

    /// Only called on launch, never while this process is loading.
    func noteLaunch() {
        if record == loadInProgress {
            try? Data(interrupted.utf8).write(to: marker, options: .atomic)
        }
    }

    var lastLoadWasInterrupted: Bool {
        let value = record
        return value == interrupted || value == loadInProgress
    }

    /// Fail closed: no model load if the crash marker cannot be persisted.
    func begin() throws {
        try Data(loadInProgress.utf8).write(to: marker, options: .atomic)
    }

    func end() {
        if record == loadInProgress { try? FileManager.default.removeItem(at: marker) }
    }
}

/// Notes Parakeet loads in the keyboard that iOS ended (Jetsam) before the model returned.
/// Two interrupted loads in a row for the same app build and reset lock Parakeet in the
/// keyboard, which then cleanly uses Apple's speech recognition instead of entering a
/// keyboard crash loop. A later app update, a settings toggle or "Try again" changes the
/// identity and grants fresh attempts. An atomic marker is written before the load and
/// removed once loading returns, so only a killed process leaves it behind.
nonisolated struct KeyboardParakeetLoadGuard: Sendable {
    static let interruptionsBeforeLock = 2
    private let marker: URL
    private let identity: String

    init(
        directory: URL = SpeechModelStore.root,
        build: String = "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "")-\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "")",
        reset: String = KeyboardParakeetSettings().keyboardReset
    ) {
        marker = directory.appendingPathComponent(".keyboard-parakeet-load")
        identity = "\(build):\(reset)"
    }

    private func loading(_ attempt: Int) -> String { "loading:\(attempt):\(identity)" }
    private func interrupted(_ count: Int) -> String { "interrupted:\(count):\(identity)" }
    private var record: String? { try? String(contentsOf: marker, encoding: .utf8) }

    private var parsedRecord: (kind: String, count: Int)? {
        guard let record, record.hasSuffix(":\(identity)") else { return nil }
        let head = String(record.dropLast(identity.count + 1))
        let parts = head.split(separator: ":", maxSplits: 1)
        guard parts.count == 2,
              parts[0] == "loading" || parts[0] == "interrupted",
              let count = Int(parts[1]) else { return nil }
        return (String(parts[0]), count)
    }

    /// Consecutive interrupted loads recorded for this build/reset.
    var interruptedLoads: Int { parsedRecord?.count ?? 0 }

    /// Parakeet stays disabled in the keyboard after two interrupted loads until an app
    /// update or an explicit reset (settings toggle / Try again) changes the identity.
    var isLocked: Bool { interruptedLoads >= Self.interruptionsBeforeLock }

    /// Only called on launch, never while this process is loading. A marker still saying
    /// "loading" belongs to a process that ended mid-load.
    func noteLaunch() {
        guard let parsed = parsedRecord, parsed.kind == "loading" else { return }
        try? Data(interrupted(parsed.count).utf8).write(to: marker, options: .atomic)
    }

    /// Fail closed: no model load if the crash marker cannot be persisted.
    func begin() throws {
        try Data(loading(interruptedLoads + 1).utf8).write(to: marker, options: .atomic)
    }

    /// A load that returned (loaded or failed normally) clears the in-progress marker and
    /// the interrupted count; only a killed load leaves it for `noteLaunch`.
    func end() {
        guard let parsed = parsedRecord, parsed.kind == "loading" else { return }
        try? FileManager.default.removeItem(at: marker)
    }

    /// Explicit reset (settings toggle, Try again, or a new identity already ignoring it).
    func forget() {
        try? FileManager.default.removeItem(at: marker)
    }
}
