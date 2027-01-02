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

/// Notes Parakeet loads and transcriptions in the keyboard that iOS ended (Jetsam) before they
/// returned. Two in a row for the same app build and reset lock that model in the keyboard,
/// which then cleanly uses Apple's speech recognition instead of entering a keyboard crash
/// loop. A later app update, a settings toggle or "Try again" changes the identity and grants
/// fresh attempts. An atomic marker is written before the work and settled once it returns, so
/// only a killed process leaves it behind.
///
/// V2 and Ultra each have their own record, and so do loading and transcribing: a model that
/// loads every time but ends the keyboard when it transcribes would otherwise clear its count
/// with each load and never lock.
nonisolated struct KeyboardParakeetLoadGuard: Sendable {
    enum Work: String, CaseIterable, Sendable {
        case load
        case transcription
    }

    static let interruptionsBeforeLock = 2
    let multilingual: Bool
    let work: Work
    private let marker: URL
    private let identity: String

    init(
        multilingual: Bool,
        work: Work,
        directory: URL = SpeechModelStore.root,
        build: String = "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "")-\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "")",
        reset: String = KeyboardParakeetSettings().keyboardReset
    ) {
        self.multilingual = multilingual
        self.work = work
        marker = directory.appendingPathComponent(".keyboard-parakeet\(multilingual ? "-ultra" : "")-\(work.rawValue)")
        identity = "\(build):\(reset)"
    }

    /// Both models' records, for a launch and for Try again.
    static func all(directory: URL = SpeechModelStore.root, reset: String) -> [KeyboardParakeetLoadGuard] {
        [false, true].flatMap { multilingual in
            Work.allCases.map { KeyboardParakeetLoadGuard(multilingual: multilingual, work: $0, directory: directory, reset: reset) }
        }
    }

    private func running(_ attempt: Int) -> String { "loading:\(attempt):\(identity)" }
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

    /// Consecutive interruptions recorded for this build/reset.
    var interruptions: Int { parsedRecord?.count ?? 0 }

    /// The model stays out of the keyboard after two interruptions until an app update or an
    /// explicit reset (settings toggle / Try again) changes the identity.
    var isLocked: Bool { interruptions >= Self.interruptionsBeforeLock }

    /// Only called on launch, never while this process is loading or transcribing. A marker
    /// still saying "loading" belongs to a process that ended meanwhile.
    func noteLaunch() {
        guard let parsed = parsedRecord, parsed.kind == "loading" else { return }
        try? Data(interrupted(parsed.count).utf8).write(to: marker, options: .atomic)
    }

    /// Fail closed: neither a load nor a transcription if the crash marker cannot be persisted.
    func begin() throws {
        try Data(running(interruptions + 1).utf8).write(to: marker, options: .atomic)
    }

    /// The work returned. Only success clears earlier interruptions; an error or a cancelled
    /// load is no interruption itself but no evidence that the model works either.
    func end(succeeded: Bool) {
        guard let parsed = parsedRecord, parsed.kind == "loading" else { return }
        let earlier = parsed.count - 1
        if succeeded || earlier < 1 {
            try? FileManager.default.removeItem(at: marker)
        } else {
            try? Data(interrupted(earlier).utf8).write(to: marker, options: .atomic)
        }
    }

    /// Explicit reset (settings toggle, Try again, or a new identity already ignoring it).
    func forget() {
        try? FileManager.default.removeItem(at: marker)
    }
}
