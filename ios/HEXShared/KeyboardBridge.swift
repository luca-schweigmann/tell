import Foundation

nonisolated enum KeyboardDictationState: String, Codable, Sendable {
    case offline
    case ready
    case starting
    case recording
    case transcribing
    case failed
}

nonisolated enum WarmSessionDuration: String, Codable, CaseIterable, Sendable {
    /// 1.0.3 (Build 29): `twoMinutes` is the battery-friendly window; it sits right after `off`.
    case off, twoMinutes, fifteenMinutes, sixtyMinutes, focus

    init?(storedRawValue: String) {
        self.init(rawValue: storedRawValue == "fiveMinutes" ? "fifteenMinutes" : storedRawValue)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let value = Self(storedRawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown warm duration")
        }
        self = value
    }

    var seconds: TimeInterval? {
        switch self {
        case .off, .focus: nil
        case .twoMinutes: 120
        case .fifteenMinutes: 900
        case .sixtyMinutes: 3600
        }
    }

    var isFocus: Bool { self == .focus }
    var keepsWarm: Bool { self != .off }
    func expiry(from now: TimeInterval) -> TimeInterval? {
        isFocus ? now + 86400 : seconds.map { now + $0 }
    }

    var shortLabel: String {
        switch self {
        case .off: "Aus"
        case .twoMinutes: "2m"
        case .fifteenMinutes: "15m"
        case .sixtyMinutes: "60m"
        case .focus: "Fokus"
        }
    }

    var title: String {
        switch self {
        case .off: "Aus"
        case .twoMinutes: "2 Minuten"
        case .fifteenMinutes: "15 Minuten"
        case .sixtyMinutes: "60 Minuten"
        case .focus: "Fokus (bis Stopp)"
        }
    }
}

nonisolated enum KeyboardCommandKind: String, Codable, Sendable {
    case start
    /// The touch that sent a provisional `start` became a tap or a hold: keep recording.
    case confirm
    case stop
    case cancel
}

nonisolated struct KeyboardCommand: Codable, Equatable, Sendable {
    let id: String
    let kind: KeyboardCommandKind
    let jobID: String
    let style: DictationStyle
    let sentAt: TimeInterval
    /// The field the keyboard is in (`UITextDocumentProxy.documentIdentifier`): the dictation's
    /// text goes in by itself only there.
    var document: UUID? = nil
    /// A `start` sent at touch-down, before the touch is a tap or a hold: Tell drops the
    /// recording unless a `confirm`, `stop` or `cancel` follows within `provisionalGrace`.
    var provisional: Bool? = nil
    /// When the finger first touched the key, so `AudioTapHub.heardSeconds(lag:)` includes
    /// the lag from the touch to Tell's capture start. Nil for older/other callers (`sentAt`).
    var pressedAt: TimeInterval? = nil

    /// Longer than the keyboard's own 1.5 s wait for the touch, so its confirmation never races this.
    static let provisionalGrace: TimeInterval = 1.9

    init(
        id: String = UUID().uuidString,
        kind: KeyboardCommandKind,
        jobID: String,
        style: DictationStyle = .polished,
        sentAt: TimeInterval = Date().timeIntervalSince1970,
        document: UUID? = nil,
        provisional: Bool = false,
        pressedAt: TimeInterval? = nil
    ) {
        self.id = id
        self.kind = kind
        self.jobID = jobID
        self.style = style
        self.sentAt = sentAt
        self.document = document
        self.provisional = provisional ? true : nil
        self.pressedAt = pressedAt
    }

    var isProvisional: Bool { provisional == true }
}

nonisolated enum KeyboardLaunchRequest: Equatable, Sendable {
    /// Any cold-start recording handoff older than 10 seconds warms the session instead of surprise-recording.
    static let handoffWindow: TimeInterval = 10.0

    /// Opens Hex's keyboard setup screen without starting a session.
    case setup
    /// Opens Settings › Dictation, where Translate what I say downloads its languages: the
    /// keyboard's note after a dictation went in as spoken.
    case translationSettings
    /// Jumps through Hex to iOS Settings › Apps › Hex so Paste from Other Apps can be set to
    /// Allow without hunting through Settings.
    case pasteSettings
    /// Opens Tell at Home.
    case home
    case startSession(requestedAt: TimeInterval?)
    /// `document` is the field the Hex key was tapped in, bound when the request was made, so
    /// switching fields before the recording starts never sends the text elsewhere. A request
    /// without one (an older keyboard) never goes into a field by itself: it is offered.
    case startRecording(
        jobID: String,
        requestedAt: TimeInterval?,
        style: DictationStyle?,
        document: UUID? = nil
    )

    init?(url: URL) {
        guard (url.scheme == "tell-dictation" || url.scheme == "tell"), url.host == "keyboard" else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = components?.queryItems ?? []

        func value(_ name: String) -> String? {
            guard let v = query.first(where: { $0.name == name })?.value, !v.isEmpty else {
                return nil
            }
            return v
        }

        let requestedAt = value("ts").flatMap(TimeInterval.init)
        let style = value("style").flatMap(DictationStyle.init(rawValue:))

        switch url.path {
        case "/setup":
            self = .setup
        case "/translation":
            self = .translationSettings
        case "/paste-settings":
            self = .pasteSettings
        case "/home":
            self = .home
        case "/start":
            self = .startSession(requestedAt: requestedAt)
        case "/record":
            guard let jobID = value("job"), KeyboardInterruptedRecording.isValidJobID(jobID) else { return nil }
            self = .startRecording(
                jobID: jobID,
                requestedAt: requestedAt,
                style: style,
                document: value("doc").flatMap(UUID.init(uuidString:))
            )
        default:
            return nil
        }
    }

    /// Opens a page of Hex, starting no session.
    var opensPage: Bool {
        switch self {
        case .setup, .translationSettings, .pasteSettings, .home: true
        case .startSession, .startRecording: false
        }
    }

    var requestedAt: TimeInterval? {
        switch self {
        case .setup, .translationSettings, .pasteSettings, .home:
            nil
        case .startSession(let ts), .startRecording(_, let ts, _, _):
            ts
        }
    }

    func isHandoffExpired(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard let requestedAt else { return false }
        return now - requestedAt > Self.handoffWindow
    }

    var url: URL {
        var components = URLComponents()
        components.scheme = "tell-dictation"
        components.host = "keyboard"

        var items: [URLQueryItem] = []
        switch self {
        case .setup:
            components.path = "/setup"

        case .translationSettings:
            components.path = "/translation"

        case .pasteSettings:
            components.path = "/paste-settings"

        case .home:
            components.path = "/home"

        case .startSession(let requestedAt):
            components.path = "/start"
            if let requestedAt {
                items.append(URLQueryItem(name: "ts", value: String(format: "%.3f", requestedAt)))
            }

        case .startRecording(let jobID, let requestedAt, let style, let document):
            components.path = "/record"
            items.append(URLQueryItem(name: "job", value: jobID))
            if let document {
                items.append(URLQueryItem(name: "doc", value: document.uuidString))
            }
            if let requestedAt {
                items.append(URLQueryItem(name: "ts", value: String(format: "%.3f", requestedAt)))
            }
            if let style {
                items.append(URLQueryItem(name: "style", value: style.rawValue))
            }
        }

        if !items.isEmpty {
            components.queryItems = items
        }
        return components.url!
    }
}

nonisolated struct KeyboardSnapshot: Codable, Equatable, Sendable {
    let state: KeyboardDictationState
    var heartbeat: TimeInterval
    let expiresAt: TimeInterval
    let recordingStartedAt: TimeInterval?
    let audioLevel: Float
    let loudnessDB: Float?
    let jobID: String?
    let resultID: String?
    let resultExpiresAt: TimeInterval?
    let transcript: String?
    let message: String?
    /// The raw transcript behind `transcript`, before cleanup and formatting, sent only while
    /// Learn how I type is on so the keyboard can tell misheard words from formatting.
    /// Nil when it can't be learned from (translated) or the experiment is off.
    let heard: String?
    /// Record typing logs: what each step of the dictation made of it, sent only while
    /// that experiment is on.
    let stages: DictationStages?
    /// Why `transcript` went in as spoken while Translate what I say was on: the keyboard
    /// says so as it inserts it.
    let translationFailure: TranslationFailure?
    /// When `message` was written (wall clock). The keyboard says it only for
    /// `messageShownFor` after that; nil (an earlier build's) reads as long past.
    let messageAt: TimeInterval?
    let targetDocument: UUID?
    var writtenAt: TimeInterval?

    init(
        state: KeyboardDictationState,
        heartbeat: TimeInterval,
        expiresAt: TimeInterval,
        recordingStartedAt: TimeInterval? = nil,
        audioLevel: Float = 0,
        loudnessDB: Float? = nil,
        jobID: String? = nil,
        resultID: String? = nil,
        resultExpiresAt: TimeInterval? = nil,
        transcript: String? = nil,
        message: String? = nil,
        heard: String? = nil,
        stages: DictationStages? = nil,
        translationFailure: TranslationFailure? = nil,
        messageAt: TimeInterval? = nil,
        targetDocument: UUID? = nil,
        writtenAt: TimeInterval? = nil
    ) {
        self.state = state
        self.heartbeat = heartbeat
        self.expiresAt = expiresAt
        self.recordingStartedAt = recordingStartedAt
        self.audioLevel = audioLevel
        self.loudnessDB = loudnessDB
        self.jobID = jobID
        self.resultID = resultID
        self.resultExpiresAt = resultExpiresAt
        self.transcript = transcript
        self.message = message
        self.heard = heard
        self.stages = stages
        self.translationFailure = translationFailure
        self.messageAt = messageAt
        self.targetDocument = targetDocument
        self.writtenAt = writtenAt
    }

    var effectiveLoudnessDB: Float {
        loudnessDB ?? DotScopeSimulation.loudness(fromNormalized: audioLevel)
    }

    static let offline = KeyboardSnapshot(
        state: .offline,
        heartbeat: 0,
        expiresAt: 0
    )

    var isAvailable: Bool {
        isAvailable(at: Date().timeIntervalSince1970)
    }

    /// True while the background warm session or an active capture/transcription heartbeat is live.
    func isAvailable(at now: TimeInterval) -> Bool {
        let heartbeatFresh = now - heartbeat < 3.0 && heartbeat > 0
        guard heartbeatFresh else { return false }
        if state == .starting || state == .recording || state == .transcribing {
            return true
        }
        return expiresAt > now
    }

    /// Accepted jobs keep their completed transcript deliverable even after a one-shot or expiring session closes.
    func hasDeliverableResult(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard let resultID, !resultID.isEmpty,
              let transcript, !transcript.isEmpty else {
            return false
        }
        if let resultExpiresAt {
            return resultExpiresAt > now
        }
        return true
    }

    /// Only into the field it was said for: both fields named, and the same one. Anywhere
    /// else, or with a field either side couldn't name, it waits as Paste dictation.
    func canAutoInsert(in document: UUID?, at now: TimeInterval) -> Bool {
        guard hasDeliverableResult(at: now), let targetDocument, let document else { return false }
        return targetDocument == document
    }

    func recordingElapsed(at now: TimeInterval = Date().timeIntervalSince1970) -> TimeInterval {
        guard state == .recording, let recordingStartedAt else { return 0 }
        return max(0, now - recordingStartedAt)
    }

    /// Hex heartbeats a keyboard's recording or transcription at least every 0.6 s
    /// (`DictationController`'s keyboard loop). One whose heartbeat is older than this has no
    /// one working on it: Hex ended, crashed or was suspended mid-job.
    static let orphanedJobTimeout: TimeInterval = 6
    /// How long a finished dictation the keyboard didn't insert by itself stays on offer as
    /// Paste dictation. Inserting it, or a newer one, ends the offer.
    static let resultOfferWindow: TimeInterval = 10 * 60

    /// A recording or transcription Hex stopped heartbeating for. Nothing will finish it, and
    /// a new keyboard process reads it the same way: the heartbeat is wall-clock time.
    func isOrphanedJob(at now: TimeInterval) -> Bool {
        guard state == .starting || state == .recording || state == .transcribing else { return false }
        return heartbeat <= 0 || now - heartbeat > Self.orphanedJobTimeout
    }

    /// The snapshot as the keyboard acts on it: an orphaned job reads as offline, so it can't
    /// hold the keyboard in recording or transcribing. A result it carries still arrives.
    func droppingOrphanedJob(at now: TimeInterval) -> KeyboardSnapshot {
        guard isOrphanedJob(at: now) else { return self }
        return withoutActiveJob()
    }

    /// Keep a previous result even when a provisional capture was cancelled.
    func withoutActiveJob() -> KeyboardSnapshot {
        return KeyboardSnapshot(
            state: .offline,
            heartbeat: heartbeat,
            expiresAt: expiresAt,
            resultID: resultID,
            resultExpiresAt: resultExpiresAt,
            transcript: transcript,
            message: message,
            heard: heard,
            stages: stages,
            translationFailure: translationFailure,
            messageAt: messageAt,
            targetDocument: targetDocument,
            writtenAt: writtenAt
        )
    }

    /// How long the keyboard says why Hex's last dictation failed ("Another app is using the
    /// microphone. Try again."), a little longer than its own failures show.
    static let messageShownFor: TimeInterval = 8

    /// A message from more than `messageShownFor` ago, or with no time. Hex writes the
    /// snapshot only while it runs, so a failure stayed in the App Group after Hex was
    /// suspended: every keyboard after showed it, and the full keyboard's Hex key sent its
    /// dictations to a Hex still marked failed, which ignored them, though dictation itself
    /// worked (TestFlight: "showing for me all the time although it's working fine").
    func hasStaleMessage(at now: TimeInterval) -> Bool {
        guard message != nil || state == .failed else { return false }
        guard let messageAt else { return true }
        return now - messageAt > Self.messageShownFor
    }

    /// The snapshot as the keyboard shows it: a stale failure reads as offline and a stale
    /// message is dropped. Whether a warm session is up, and any result, stay as they are.
    func droppingStaleMessage(at now: TimeInterval) -> KeyboardSnapshot {
        guard hasStaleMessage(at: now) else { return self }
        return KeyboardSnapshot(
            state: state == .failed ? .offline : state,
            heartbeat: heartbeat,
            expiresAt: expiresAt,
            recordingStartedAt: recordingStartedAt,
            audioLevel: audioLevel,
            loudnessDB: loudnessDB,
            jobID: jobID,
            resultID: resultID,
            resultExpiresAt: resultExpiresAt,
            transcript: transcript,
            heard: heard,
            stages: stages,
            translationFailure: translationFailure,
            targetDocument: targetDocument,
            writtenAt: writtenAt
        )
    }

    /// A finished dictation still on offer as Paste dictation: past its time to insert by
    /// itself (`hasDeliverableResult`), within `resultOfferWindow` of it.
    func hasOfferableResult(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard let resultID, !resultID.isEmpty, let transcript, !transcript.isEmpty else { return false }
        guard let resultExpiresAt else { return true }
        return now < resultExpiresAt + Self.resultOfferWindow
    }
}

/// A finished keyboard dictation kept durably in the App Group until the keyboard actually
/// inserts it (`insertText`): either an open draft written before any cleanup, or one the
/// keyboard hid mid-dictation, or one recovered from an interrupted recording. It keeps its
/// original timestamp and is ALWAYS offered as a manual one-tap chip (never silently inserted
/// at a cursor that may have moved while the keyboard was hidden or the app changed fields).
nonisolated struct KeyboardHeldDictation: Codable, Equatable, Sendable {
    let id: String
    let text: String
    /// Learn how I type's raw transcript, as `KeyboardSnapshot.heard`.
    let heard: String?
    /// The field it was started in (`UITextDocumentProxy.documentIdentifier`), when UIKit named it.
    let document: UUID?
    /// Original timestamp when the dictation finished/started; never refreshed on retries.
    let finishedAt: TimeInterval
    /// Where its recording stopped when the keyboard closed during it (`KeyboardInterruptedRecording`).
    var stoppedAfter: TimeInterval? = nil
    /// The `KeyboardInterruptedRecording` job whose WAV/entry stay protected until delivery.
    var recordingID: String? = nil
    /// Verlauf metadata captured with the draft.
    var language: String? = nil
    var seconds: TimeInterval? = nil
    var stages: DictationStages? = nil
    var translationFailure: TranslationFailure? = nil

    /// Retained for source compatibility; no held dictation auto-inserts any more.
    static let insertWindow: TimeInterval = 30
    /// How long after it finished a legacy held dictation (without an open recording draft)
    /// is still offered. Open drafts with a `recordingID` stay offered until inserted/dismissed.
    static let offerWindow: TimeInterval = 120

    enum Delivery: Equatable {
        case insert
        case offer
        case expired
    }

    /// `document` is the field the keyboard is in now. Recovered/aborted dictations are always
    /// manual offers: a changed cursor or another field must never receive silent text. The
    /// legacy `.insert` case is kept for source compatibility and is never returned.
    func delivery(in document: UUID?, at now: TimeInterval) -> Delivery {
        if recordingID != nil { return .offer }
        let age = now - finishedAt
        guard age < Self.offerWindow else { return .expired }
        return .offer
    }
}

/// When an in-keyboard dictation has stopped making progress, so the keyboard resets to idle
/// instead of showing it forever: its capture went quiet (WebKit's page ended or lost the
/// microphone without saying so), or its transcription never returned.
nonisolated enum KeyboardJobWatchdog {
    enum Stage {
        case recording
        case transcribing
    }

    /// The capture page sends audio about twelve times a second once it starts, and starting
    /// (web view, page, microphone) takes a second or two.
    static let captureSilence: TimeInterval = 6
    /// Apple Speech takes seconds for a long dictation; this is far past any of them.
    static let transcription: TimeInterval = 120
    /// How long a capture the page says another sound interrupted may wait to come back. A
    /// notification's tone is a second or two and Siri reading one out a few more, and the page
    /// then needs up to a second to resume and open the microphone again; a call or an alarm
    /// outlasts this, and the dictation finishes with what was said, as it always did.
    static let captureInterruption: TimeInterval = 15

    /// `lastProgress`: the stage's start, or the capture's last audio. `interruptedSince`: when
    /// the page said its capture was interrupted, nil while it isn't; that wait is never quiet.
    static func isStalled(
        _ stage: Stage,
        lastProgress: TimeInterval,
        interruptedSince: TimeInterval? = nil,
        now: TimeInterval
    ) -> Bool {
        if stage == .recording, let interruptedSince { return now - interruptedSince > captureInterruption }
        return now - lastProgress > (stage == .recording ? captureSilence : transcription)
    }
}

/// What a keyboard saw of Full Access, written from inside the keyboard: iOS tells only the
/// keyboard. `launchedAt` is when that keyboard process started. iOS can keep a keyboard
/// process running, so one started earlier may still say what it saw then.
nonisolated struct KeyboardFullAccessReport: Codable, Equatable, Sendable {
    var isOn: Bool
    var at: TimeInterval
    var launchedAt: TimeInterval
}

/// Whether Hex's keyboard is on screen, from what it writes to the App Group: shown since its
/// view last appeared (after its first frame) and not hidden since, with a sign of life less
/// than `heartbeatWindow` old (that appearance, or the Full Access report it repeats every 5 s
/// while shown), so a keyboard process that ended without hiding doesn't count. Another
/// keyboard, or iOS's dictation, takes Hex's keyboard off screen.
nonisolated enum KeyboardPresence {
    static let heartbeatWindow: TimeInterval = 7

    /// Per keyboard instance. Appearance and restoration always publish immediately.
    struct Publication {
        private var last: (at: TimeInterval, document: UUID?, field: Int?)?

        mutating func shouldPublish(at now: TimeInterval, document: UUID?, field: Int?, force: Bool = false) -> Bool {
            if !force, let last, last.document == document, last.field == field,
               now >= last.at, now - last.at < 2 { return false }
            last = (now, document, field)
            return true
        }
    }

    static func isShown(shownAt: TimeInterval?, hiddenAt: TimeInterval?, heartbeat: TimeInterval?, now: TimeInterval) -> Bool {
        guard let shownAt else { return false }
        if let hiddenAt, hiddenAt >= shownAt { return false }
        return now - max(shownAt, heartbeat ?? 0) < heartbeatWindow
    }
}

/// Full Access as Hex can know it: on once a keyboard ran with it, off only when a keyboard
/// said so since Hex last came to the foreground, and unconfirmed otherwise.
nonisolated enum KeyboardFullAccess: Equatable, Sendable {
    case on
    case off
    case unconfirmed

    /// `activeSince` is when Hex last came to the foreground. Full Access changes only in
    /// Settings, outside Hex, so a keyboard's "off" from before then may predate a grant.
    /// An "off" counts over an "on" only when it is newer and from the same or a later
    /// keyboard process: an older process may still say what it saw before the grant.
    static func resolve(
        on: KeyboardFullAccessReport?,
        off: KeyboardFullAccessReport?,
        activeSince: TimeInterval
    ) -> KeyboardFullAccess {
        if let off, on.map({ off.at > $0.at && off.launchedAt >= $0.launchedAt }) ?? true {
            return off.at >= activeSince ? .off : .unconfirmed
        }
        return on == nil ? .unconfirmed : .on
    }
}

@MainActor
struct KeyboardBridge {
    nonisolated static let appGroup = "group.app.usetell.tell"

    private enum Key {
        static let command = "keyboard.command"
        static let modelInstalled = "model.installed"
        static let speechModelPrepared = "model.preparedBefore"
        static let snapshot = "keyboard.snapshot"
        /// Tiny wall-clock heartbeat while the warm session idles, so its freshness costs
        /// 8 bytes instead of re-encoding and atomically rewriting the full snapshot.
        static let warmHeartbeat = "warm-heartbeat"
        static let warmDuration = "settings.warmDuration"
        /// The duration Sofortstart had when it was last switched off.
        static let instantStartDuration = "settings.instantStartDuration"
        static let showWarmLiveActivity = "settings.showWarmLiveActivity"
        static let style = "settings.dictationStyle"
        static let microphone = "settings.microphone"
        /// Before Settings › Microphone: true allowed Bluetooth microphones (Always use iPhone
        /// microphone off). Read only while Microphone is unset.
        static let allowBluetoothMic = "settings.allowBluetoothMic"
        static let deliveredBridgeResultIDs = "keyboard.deliveredBridgeResultIDs"
        static let abandonedWarmJobIDs = "keyboard.abandonedWarmJobIDs"
        static let lastInsertedResultID = "keyboard.lastInsertedResultID"
        static let fullAccessSeenAt = "keyboard.fullAccessSeenAt"
        static let fullAccessOn = "keyboard.fullAccessOn"
        static let fullAccessOff = "keyboard.fullAccessOff"
        static let appMicrophoneAllowed = "app.microphoneAllowed"
        static let lastEmptyDictationAt = "keyboard.lastEmptyDictationAt"
        static let heldDictation = "keyboard.heldDictation"
        static let pendingAlternatives = "keyboard.pendingAlternatives"
        static let shownAt = "keyboard.shownAt"
        static let hiddenAt = "keyboard.hiddenAt"
        static let successfulDictationCount = "successful_dictation_count"
    }

    private let defaults: UserDefaults?
    /// The App Group defaults this bridge reads, where the keyboard queues its recordings
    /// (`KeyboardInterruptedRecording`).
    var sharedDefaults: UserDefaults? { defaults }
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// Mutable cache shared by this value's copies, so `KeyboardBridge` stays a cheap struct
    /// while polls avoid repeated JSON decodes and full writes.
    private final class Cache {
        /// Last snapshot decoded from the IPC file / defaults, kept by raw bytes so an
        /// unchanged snapshot is never JSON-decoded twice at keyboard poll rate.
        var snapshotFile: (data: Data, snapshot: KeyboardSnapshot)?
        var snapshotDefaults: (data: Data, snapshot: KeyboardSnapshot)?
        var warmHeartbeat: (data: Data, at: TimeInterval)?
        /// Content of the last full publish, without heartbeat and wall-clock timestamp, to
        /// tell a heartbeat-only tick in the warm idle state from a real state change.
        var lastPublishedContent: KeyboardSnapshot?
    }

    private let cache = Cache()
    private let ipcDirectory: URL?

    init(defaults: UserDefaults? = nil, containerURL: URL? = nil) {
        self.defaults = defaults ?? UserDefaults(suiteName: Self.appGroup)
        ipcDirectory = (containerURL ?? (defaults == nil
            ? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroup)
            : nil))?.appendingPathComponent("BridgeIPC", isDirectory: true)
    }

    private func writeIPC(_ data: Data, key: String) {
        guard let ipcDirectory else { return }
        let url = ipcDirectory.appendingPathComponent(key)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        do {
            try data.write(to: url, options: options)
        } catch {
            // Readers and existing containers need no mkdir. Also recover if the
            // directory disappeared after this bridge was created.
            try? FileManager.default.createDirectory(at: ipcDirectory, withIntermediateDirectories: true)
            try? data.write(to: url, options: options)
        }
    }

    private func readIPCFile(_ key: String) -> Data? {
        guard let ipcDirectory else { return nil }
        return try? Data(contentsOf: ipcDirectory.appendingPathComponent(key))
    }

    private func readDefaults(_ key: String) -> Data? {
        defaults?.data(forKey: key)
    }

    private func readIPC(_ key: String) -> Data? {
        readIPCFile(key) ?? readDefaults(key)
    }

    private func newest<T: Decodable>(_ type: T.Type, key: String, time: (T) -> TimeInterval) -> T? {
        let fileData = readIPCFile(key)
        let storedData = readDefaults(key)
        let file = fileData.flatMap { try? decoder.decode(type, from: $0) }
        // Both stores normally carry the same bytes. Preserve the timestamp
        // comparison when one write failed or the other process is publishing.
        if fileData == storedData { return file }
        let stored = storedData.flatMap { try? decoder.decode(type, from: $0) }
        if let file, let stored { return time(file) >= time(stored) ? file : stored }
        return file ?? stored
    }

    private struct BuildInfo: Codable {
        let version: String
        let build: String
    }

    func recordKeyboardBuild(version: String, build: String) {
        guard let data = try? encoder.encode(BuildInfo(version: version, build: build)) else { return }
        writeIPC(data, key: "keyboard.build")
        defaults?.set(data, forKey: "keyboard.build")
    }

    var keyboardBuildInfo: (version: String, build: String)? {
        guard let data = readIPC("keyboard.build"), let info = try? decoder.decode(BuildInfo.self, from: data) else { return nil }
        return (info.version, info.build)
    }

    func send(
        _ kind: KeyboardCommandKind,
        jobID: String,
        style: DictationStyle? = nil,
        sentAt: TimeInterval = Date().timeIntervalSince1970,
        document: UUID? = nil,
        provisional: Bool = false,
        pressedAt: TimeInterval? = nil
    ) {
        let command = KeyboardCommand(
            kind: kind,
            jobID: jobID,
            style: style ?? self.style,
            sentAt: sentAt,
            document: document,
            provisional: provisional,
            pressedAt: pressedAt
        )
        guard let data = try? encoder.encode(command) else { return }
        writeIPC(data, key: Key.command)
        defaults?.set(data, forKey: Key.command)
        KeyboardSignal.command.post()
    }

    func latestCommand() -> KeyboardCommand? {
        newest(KeyboardCommand.self, key: Key.command, time: { $0.sentAt })
    }

    var isModelInstalled: Bool {
        if let data = readIPC(Key.modelInstalled), let value = try? decoder.decode(Bool.self, from: data) { return value }
        return defaults?.bool(forKey: Key.modelInstalled) ?? false
    }

    /// Whether Tell made a speech model ready on this iPhone and still has it, so a cold start
    /// knows it only loads that model into memory (`DictationController.speechModelOnDevice`).
    var speechModelPrepared: Bool {
        get { defaults?.bool(forKey: Key.speechModelPrepared) ?? false }
        nonmutating set { defaults?.set(newValue, forKey: Key.speechModelPrepared) }
    }

    func setModelInstalled(_ installed: Bool) {
        if let data = try? encoder.encode(installed) { writeIPC(data, key: Key.modelInstalled) }
        defaults?.set(installed, forKey: Key.modelInstalled)
    }

    /// How long Tell stays ready once it's been made ready. It never opens the microphone by
    /// itself (D-020): only the person does, in Tell or with its control.
    ///
    /// 1.0.2: `.off` until the person picks a duration (Zero-Friction). A warm session holds
    /// `.playAndRecord`, which some routes (AirPods, CarPlay) hear as a call and duck or pause
    /// Spotify, Music or a podcast; off, the microphone opens only on the tap and is released
    /// with `.notifyOthersOnDeactivation` right after. A stored choice always wins.
    nonisolated static let defaultWarmDuration: WarmSessionDuration = .off
    /// Build 37 D1: the idle "Bereit" Live Activity is visible by default, so every warm
    /// dictation from the keyboard takes it over through a background `activity.update(...)`
    /// and shows the timer and Abbrechen/Fertig in the Dynamic Island. An explicit choice in
    /// Settings still wins (`showWarmLiveActivity`).
    nonisolated static let defaultShowWarmLiveActivity = true

    var warmDuration: WarmSessionDuration {
        get {
            guard let raw = defaults?.string(forKey: Key.warmDuration),
                  let parsed = WarmSessionDuration(storedRawValue: raw) else {
                return Self.defaultWarmDuration
            }
            return parsed
        }
        nonmutating set {
            let current = warmDuration
            if newValue == .off, current.keepsWarm {
                defaults?.set(current.rawValue, forKey: Key.instantStartDuration)
            }
            defaults?.set(newValue.rawValue, forKey: Key.warmDuration)
        }
    }

    /// How long Sofortstart keeps the microphone ready once it is switched on: Tell's 15 minutes,
    /// or the duration someone picked before the switch became on or off.
    var instantStartDuration: WarmSessionDuration {
        let current = warmDuration
        if current.keepsWarm { return current }
        return defaults?.string(forKey: Key.instantStartDuration).flatMap(WarmSessionDuration.init(storedRawValue:))
            ?? Self.standardInstantStartDuration
    }

    nonisolated static let standardInstantStartDuration: WarmSessionDuration = .fifteenMinutes

    /// Whether the warm session shows on the Lock Screen and in the Dynamic Island. Off only
    /// hides the Live Activity; the microphone stays ready as long as `warmDuration` says.
    var showWarmLiveActivity: Bool {
        get { defaults?.object(forKey: Key.showWarmLiveActivity) as? Bool ?? Self.defaultShowWarmLiveActivity }
        nonmutating set { defaults?.set(newValue, forKey: Key.showWarmLiveActivity) }
    }

    /// The keyboard opened Hex for a dictation: it doesn't dictate by itself for now.
    func noteKeyboardOpenedHex(now: Date = Date()) {
        KeyboardSelfDictation(defaults: defaults).recordOpenedHex(at: now)
    }

    var style: DictationStyle {
        get {
            guard let raw = defaults?.string(forKey: Key.style),
                  let parsed = DictationStyle(rawValue: raw) else {
                return .polished
            }
            return parsed
        }
        nonmutating set {
            defaults?.set(newValue.rawValue, forKey: Key.style)
        }
    }

    /// Settings › Microphone. Unset, it is Automatic, or Bluetooth for someone who turned off
    /// Always use iPhone microphone (the switch it replaced).
    var microphone: MicrophoneChoice {
        get {
            if let raw = defaults?.string(forKey: Key.microphone), let choice = MicrophoneChoice(rawValue: raw) {
                return choice
            }
            return defaults?.bool(forKey: Key.allowBluetoothMic) == true ? .bluetooth : .automatic
        }
        nonmutating set {
            defaults?.set(newValue.rawValue, forKey: Key.microphone)
        }
    }

    var lastInsertedResultID: String? {
        get {
            defaults?.string(forKey: Key.lastInsertedResultID)
        }
        nonmutating set {
            defaults?.set(newValue, forKey: Key.lastInsertedResultID)
        }
    }

    /// Persist across extension restarts. The legacy ID also drives onboarding.
    private var deliveredBridgeResultIDs: [String] {
        defaults?.stringArray(forKey: Key.deliveredBridgeResultIDs) ?? []
    }

    func hasDelivered(_ id: String) -> Bool {
        lastInsertedResultID == id || deliveredBridgeResultIDs.contains(id)
    }

    enum ResultDelivery: Equatable { case insert, offer, ignore }

    /// The same acknowledgement gates automatic insertion and the later manual offer.
    func delivery(of snapshot: KeyboardSnapshot, in document: UUID?, at now: TimeInterval) -> ResultDelivery {
        guard let id = snapshot.resultID, !hasDelivered(id) else { return .ignore }
        if snapshot.canAutoInsert(in: document, at: now) { return .insert }
        return snapshot.hasOfferableResult(at: now) ? .offer : .ignore
    }

    func recordDelivery(resultID: String) {
        guard !resultID.hasPrefix("recent-"), !hasDelivered(resultID) else { return }
        var ids = deliveredBridgeResultIDs
        if let previous = lastInsertedResultID, !previous.hasPrefix("recent-"), !ids.contains(previous) {
            ids.append(previous)
        }
        ids.append(resultID)
        defaults?.set(Array(ids.suffix(32)), forKey: Key.deliveredBridgeResultIDs)
        lastInsertedResultID = resultID
    }

    /// A delayed start/recording snapshot may arrive after cancel, even in a new
    /// keyboard instance. Job UUIDs are never reused. Keep recent cancellations
    /// through the terminal snapshot so even a replay cannot revive the gesture.
    func abandonWarmJob(_ id: String) {
        var ids = defaults?.stringArray(forKey: Key.abandonedWarmJobIDs) ?? []
        ids.append(id)
        defaults?.set(Array(ids.suffix(32)), forKey: Key.abandonedWarmJobIDs)
    }

    func keyboardSnapshot() -> KeyboardSnapshot {
        let current = snapshot()
        guard let id = current.jobID,
              current.state == .starting || current.state == .recording || current.state == .transcribing,
              defaults?.stringArray(forKey: Key.abandonedWarmJobIDs)?.contains(id) == true else { return current }
        return current.withoutActiveJob()
    }

    /// One-tap alternatives from Apple's live transcriber, waiting for the keyboard to insert
    /// that dictation's final text. Consumed once by `takePendingDictationAlternatives(for:)`.
    var pendingDictationAlternatives: KeyboardPendingAlternatives? {
        get {
            guard let data = defaults?.data(forKey: Key.pendingAlternatives) else { return nil }
            return try? decoder.decode(KeyboardPendingAlternatives.self, from: data)
        }
        nonmutating set {
            if let newValue, let data = try? encoder.encode(newValue) {
                defaults?.set(data, forKey: Key.pendingAlternatives)
            } else {
                defaults?.removeObject(forKey: Key.pendingAlternatives)
            }
        }
    }

    /// Takes the alternatives stored for this dictation, never offering a stale entry to the
    /// next one, and anchors them to the exact final text the keyboard inserted.
    func takePendingDictationAlternatives(
        for insertedText: String,
        resultID: String? = nil,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> [DictationAlternative] {
        guard let pending = pendingDictationAlternatives else { return [] }
        guard now - pending.createdAt <= KeyboardPendingAlternatives.lifetime else {
            pendingDictationAlternatives = nil
            return []
        }
        guard pending.resultID == resultID else { return [] }
        pendingDictationAlternatives = nil
        return DictationAlternatives.prepare(pending.alternatives, for: insertedText)
    }

    /// When the keyboard last ran with Full Access. Without Full Access the keyboard
    /// cannot write to the App Group at all, so only the keyboard sets this.
    var fullAccessSeenAt: TimeInterval? {
        get {
            let value = defaults?.double(forKey: Key.fullAccessSeenAt) ?? 0
            return value > 0 ? value : nil
        }
        nonmutating set {
            if let newValue {
                defaults?.set(newValue, forKey: Key.fullAccessSeenAt)
            } else {
                defaults?.removeObject(forKey: Key.fullAccessSeenAt)
            }
        }
    }

    /// Only the keyboard writes these, and a keyboard without Full Access may not be able to
    /// (an iPhone's App Group can refuse it). An "on" also sets `fullAccessSeenAt`, which
    /// builds before these reports read.
    func recordFullAccess(_ report: KeyboardFullAccessReport) {
        guard let data = try? encoder.encode(report) else { return }
        if report.isOn {
            writeIPC(data, key: Key.fullAccessOn)
            defaults?.set(data, forKey: Key.fullAccessOn)
            defaults?.set(report.at, forKey: Key.fullAccessSeenAt)
        } else {
            writeIPC(data, key: Key.fullAccessOff)
            defaults?.set(data, forKey: Key.fullAccessOff)
        }
        KeyboardSignal.fullAccess.post()
    }

    /// The last "on". A keyboard from before these reports left only `fullAccessSeenAt`:
    /// it counts as an "on" from the oldest process.
    var fullAccessOnReport: KeyboardFullAccessReport? {
        if let data = readIPC(Key.fullAccessOn),
           let report = try? decoder.decode(KeyboardFullAccessReport.self, from: data) {
            return report
        }
        return fullAccessSeenAt.map { KeyboardFullAccessReport(isOn: true, at: $0, launchedAt: 0) }
    }

    var fullAccessOffReport: KeyboardFullAccessReport? {
        guard let data = readIPC(Key.fullAccessOff) else { return nil }
        return try? decoder.decode(KeyboardFullAccessReport.self, from: data)
    }

    func fullAccess(activeSince: TimeInterval) -> KeyboardFullAccess {
        KeyboardFullAccess.resolve(on: fullAccessOnReport, off: fullAccessOffReport, activeSince: activeSince)
    }

    /// Whether Hex has the microphone, as the app last read it. Only the app sets this. A
    /// keyboard process keeps the permission it read when it started (iOS doesn't update it
    /// there), so a keyboard opened before Hex was allowed the microphone needs the app's word.
    var appMicrophoneAllowed: Bool {
        get {
            defaults?.bool(forKey: Key.appMicrophoneAllowed) ?? false
        }
        nonmutating set {
            guard newValue != appMicrophoneAllowed else { return }
            defaults?.set(newValue, forKey: Key.appMicrophoneAllowed)
        }
    }

    /// When the keyboard's own dictation last ended with nothing to insert (no speech, or too
    /// short). The keyboard stays quiet about it; onboarding's practice says it heard nothing.
    var lastEmptyDictationAt: TimeInterval? {
        get {
            let value = defaults?.double(forKey: Key.lastEmptyDictationAt) ?? 0
            return value > 0 ? value : nil
        }
        nonmutating set {
            if let newValue {
                defaults?.set(newValue, forKey: Key.lastEmptyDictationAt)
            } else {
                defaults?.removeObject(forKey: Key.lastEmptyDictationAt)
            }
        }
    }

    /// Only the keyboard writes it: a dictation it finished after it hid, until it's
    /// inserted, pasted from the strip, or expired (`KeyboardHeldDictation`).
    var heldDictation: KeyboardHeldDictation? {
        get {
            guard let data = defaults?.data(forKey: Key.heldDictation) else { return nil }
            return try? decoder.decode(KeyboardHeldDictation.self, from: data)
        }
        nonmutating set {
            if let newValue, let data = try? encoder.encode(newValue) {
                defaults?.set(data, forKey: Key.heldDictation)
            } else {
                defaults?.removeObject(forKey: Key.heldDictation)
            }
        }
    }

    /// Build 35: nothing is ever auto-inserted from a held/recovered dictation. Kept as a
    /// source-compatible no-op; the keyboard always offers the manual one-tap chip instead.
    func takeHeldDictationToInsert(in document: UUID?, at now: TimeInterval) -> KeyboardHeldDictation? {
        nil
    }

    /// A held/recovered dictation to offer as the manual one-tap "Insert last dictation" chip,
    /// or nil when already inserted/dismissed or a legacy entry expired. Open drafts tied to a
    /// recording stay offered until inserted or dismissed, even in the same field, because
    /// the cursor may have moved while the keyboard was hidden.
    func heldDictationToOffer(
        in document: UUID?,
        at now: TimeInterval,
        dismissedID: String? = nil
    ) -> KeyboardHeldDictation? {
        guard let held = heldDictation else { return nil }
        if hasDelivered(held.id) || dismissedID == held.id {
            heldDictation = nil
            return nil
        }
        switch held.delivery(in: document, at: now) {
        case .offer, .insert: return held
        case .expired:
            heldDictation = nil
            return nil
        }
    }

    /// Removes the held dictation only after its manual one-tap insert ran: callers read
    /// `heldDictation` first, execute `insertText`, complete history/WAV cleanup, then clear it.
    /// A matching `text` keeps an offer bound to both its ID and its text: a newer draft B is
    /// never acknowledged or removed by a stale offer A.
    @discardableResult
    func clearHeldDictationIfMatches(_ id: String, text: String? = nil) -> Bool {
        guard let held = heldDictation, held.id == id, text == nil || held.text == text else { return false }
        heldDictation = nil
        return true
    }

    /// ✕ on the "Insert last dictation" chip, typing, or a new dictation: the hint goes away
    /// and the held text stays in Verlauf. The protected WAV/entry is cleaned once the text was
    /// already stored in the draft path (or left marked delivered for history recovery if not).
    func dismissHeldDictation() {
        guard let held = heldDictation else { return }
        heldDictation = nil
        if let recordingID = held.recordingID {
            KeyboardInterruptedRecording.markDelivered(jobID: recordingID, defaults: defaults)
        }
    }

    /// Dismisses the held dictation only when it is still the exact draft the offer showed.
    func dismissHeldDictation(matchingID id: String, text: String? = nil) {
        guard let held = heldDictation, held.id == id, text == nil || held.text == text else { return }
        dismissHeldDictation()
    }

    /// Only the keyboard writes these: when its view last appeared and last went away
    /// (`KeyboardPresence`).
    private struct ShownDocument: Codable {
        let at: TimeInterval
        let document: UUID?
        var instanceID: String? = nil
    }

    var activeDocumentID: UUID? {
        newest(ShownDocument.self, key: "keyboard.shownDocument", time: { $0.at })?.document
    }

    func recordKeyboardShown(at time: TimeInterval, document: UUID? = nil, instanceID: String? = nil) {
        if let data = try? encoder.encode(ShownDocument(at: time, document: document, instanceID: instanceID)) {
            writeIPC(data, key: "keyboard.shownDocument")
            defaults?.set(data, forKey: "keyboard.shownDocument")
        }
        if let data = try? encoder.encode(time) { writeIPC(data, key: Key.shownAt) }
        defaults?.set(time, forKey: Key.shownAt)
    }

    func recordKeyboardHidden(at time: TimeInterval, instanceID: String? = nil) {
        if let instanceID,
           let current = newest(ShownDocument.self, key: "keyboard.shownDocument", time: { $0.at }),
           let activeInstance = current.instanceID,
           activeInstance != instanceID {
            return
        }
        if let data = try? encoder.encode(time) { writeIPC(data, key: Key.hiddenAt) }
        defaults?.set(time, forKey: Key.hiddenAt)
    }

    /// Hex's keyboard is on screen now (`KeyboardPresence`).
    func isKeyboardShown(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        func time(_ key: String) -> TimeInterval? {
            let file = readIPCFile(key).flatMap { try? decoder.decode(TimeInterval.self, from: $0) } ?? 0
            let value = max(file, defaults?.double(forKey: key) ?? 0)
            return value > 0 ? value : nil
        }
        return KeyboardPresence.isShown(
            shownAt: time(Key.shownAt),
            hiddenAt: time(Key.hiddenAt),
            heartbeat: fullAccessOnReport?.at,
            now: now
        )
    }

    /// Total completed dictations with non-empty text across the keyboard and app.
    /// Written silently by both targets; read only by the container app for review prompting.
    var successfulDictationCount: Int {
        defaults?.integer(forKey: Key.successfulDictationCount) ?? 0
    }

    @discardableResult
    func recordSuccessfulDictation() -> Int {
        let next = successfulDictationCount + 1
        defaults?.set(next, forKey: Key.successfulDictationCount)
        return next
    }

    func publish(_ snapshot: KeyboardSnapshot) {
        var snapshot = snapshot
        let now = Date().timeIntervalSince1970
        let content = Self.content(of: snapshot)

        // Warm idle: only the heartbeat moved and the IPC file is available. A tiny timestamp
        // file keeps `isAvailable`/orphan detection fresh without rewriting the full JSON, the
        // defaults copy, and posting a Darwin notification at keyboard poll rate.
        if snapshot.heartbeat > 0,
           cache.lastPublishedContent == content,
           ipcDirectory != nil {
            if writeWarmHeartbeat(snapshot.heartbeat) { return }
        }

        snapshot.writtenAt = now
        guard let data = try? encoder.encode(snapshot) else { return }
        writeIPC(data, key: Key.snapshot)
        defaults?.set(data, forKey: Key.snapshot)
        cache.snapshotFile = (data, snapshot)
        if let storedData = defaults?.data(forKey: Key.snapshot) {
            cache.snapshotDefaults = (storedData, snapshot)
        } else {
            cache.snapshotDefaults = nil
        }
        cache.lastPublishedContent = content
        writeWarmHeartbeat(snapshot.heartbeat)
        KeyboardSignal.snapshot.post()
    }

    func snapshot() -> KeyboardSnapshot {
        let file = cachedSnapshotFromIPCFile()
        let storedData = defaults?.data(forKey: Key.snapshot)
        let stored = cachedSnapshotFromDefaults(storedData)
        let chosen: KeyboardSnapshot?
        if let file, let stored {
            chosen = (file.writtenAt ?? file.heartbeat) >= (stored.writtenAt ?? stored.heartbeat) ? file : stored
        } else {
            chosen = file ?? stored
        }
        guard var result = chosen else { return .offline }
        if let heartbeat = warmHeartbeat(),
           heartbeat > max(result.writtenAt ?? 0, result.heartbeat) {
            // The tiny heartbeat file is the freshest sign of a live warm session.
            result.heartbeat = heartbeat
            result.writtenAt = heartbeat
        }
        return result
    }

    private static func content(of snapshot: KeyboardSnapshot) -> KeyboardSnapshot {
        var content = snapshot
        content.heartbeat = 0
        content.writtenAt = nil
        return content
    }

    private func cachedSnapshotFromIPCFile() -> KeyboardSnapshot? {
        guard let url = ipcDirectory?.appendingPathComponent(Key.snapshot),
              let data = try? Data(contentsOf: url) else {
            cache.snapshotFile = nil
            return nil
        }
        if let cached = cache.snapshotFile, cached.data == data { return cached.snapshot }
        guard let snapshot = try? decoder.decode(KeyboardSnapshot.self, from: data) else {
            cache.snapshotFile = nil
            return nil
        }
        cache.snapshotFile = (data, snapshot)
        return snapshot
    }

    private func cachedSnapshotFromDefaults(_ data: Data?) -> KeyboardSnapshot? {
        guard let data else { return nil }
        if let cached = cache.snapshotDefaults, cached.data == data { return cached.snapshot }
        guard let snapshot = try? decoder.decode(KeyboardSnapshot.self, from: data) else { return nil }
        cache.snapshotDefaults = (data, snapshot)
        return snapshot
    }

    private var warmHeartbeatURL: URL? {
        // The App Group container root: shared by app and keyboard, beside the IPC folder.
        ipcDirectory?.deletingLastPathComponent().appendingPathComponent(Key.warmHeartbeat)
    }

    @discardableResult
    private func writeWarmHeartbeat(_ timestamp: TimeInterval) -> Bool {
        guard let url = warmHeartbeatURL else { return false }
        var bits = timestamp.bitPattern.littleEndian
        let data = withUnsafeBytes(of: &bits) { Data($0) }
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        if (try? data.write(to: url, options: options)) == nil {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            guard (try? data.write(to: url, options: options)) != nil else { return false }
        }
        cache.warmHeartbeat = (data, timestamp)
        return true
    }

    private func warmHeartbeat() -> TimeInterval? {
        guard let url = warmHeartbeatURL, let data = try? Data(contentsOf: url) else {
            cache.warmHeartbeat = nil
            return nil
        }
        if let cached = cache.warmHeartbeat, cached.data == data { return cached.at }
        guard data.count == 8 else { return nil }
        let raw = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        let timestamp = Double(bitPattern: UInt64(littleEndian: raw))
        guard timestamp > 0, timestamp.isFinite else { return nil }
        cache.warmHeartbeat = (data, timestamp)
        return timestamp
    }
}
