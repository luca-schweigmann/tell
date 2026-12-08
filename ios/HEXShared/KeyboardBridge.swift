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
    case off, fifteenMinutes, sixtyMinutes, focus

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
        case .fifteenMinutes: "15m"
        case .sixtyMinutes: "60m"
        case .focus: "Fokus"
        }
    }

    var title: String {
        switch self {
        case .off: "Aus"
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

    /// Longer than the keyboard's own 1.5 s wait for the touch, so its confirmation never races this.
    static let provisionalGrace: TimeInterval = 1.9

    init(
        id: String = UUID().uuidString,
        kind: KeyboardCommandKind,
        jobID: String,
        style: DictationStyle = .polished,
        sentAt: TimeInterval = Date().timeIntervalSince1970,
        document: UUID? = nil,
        provisional: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.jobID = jobID
        self.style = style
        self.sentAt = sentAt
        self.document = document
        self.provisional = provisional ? true : nil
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
    let heartbeat: TimeInterval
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

/// An in-keyboard dictation that finished after the keyboard hid (dismissed, or another app
/// came forward mid-dictation). It's kept in the App Group, so the next keyboard, in this
/// process or a new one, inserts it into the field it was said for while it's fresh, and
/// offers it as Paste dictation anywhere else or later.
nonisolated struct KeyboardHeldDictation: Codable, Equatable, Sendable {
    let id: String
    let text: String
    /// Learn how I type's raw transcript, as `KeyboardSnapshot.heard`.
    let heard: String?
    /// The field it was started in (`UITextDocumentProxy.documentIdentifier`), when UIKit named it.
    let document: UUID?
    let finishedAt: TimeInterval
    /// Where its recording stopped when the keyboard closed during it (`KeyboardInterruptedRecording`).
    var stoppedAfter: TimeInterval? = nil

    /// How long after it finished it still goes straight into its own field.
    static let insertWindow: TimeInterval = 30

    enum Delivery: Equatable {
        case insert
        case offer
        case expired
    }

    /// `document` is the field the keyboard is in now. It goes in by itself only into the
    /// field it was said for, both named; a field either side couldn't name gets the offer.
    func delivery(in document: UUID?, at now: TimeInterval) -> Delivery {
        let age = now - finishedAt
        guard age < KeyboardSnapshot.resultOfferWindow else { return .expired }
        let sameField = self.document != nil && self.document == document
        return sameField && age < Self.insertWindow ? .insert : .offer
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
        static let warmDuration = "settings.warmDuration"
        static let showWarmLiveActivity = "settings.showWarmLiveActivity"
        static let style = "settings.dictationStyle"
        static let microphone = "settings.microphone"
        /// Before Settings › Microphone: true allowed Bluetooth microphones (Always use iPhone
        /// microphone off). Read only while Microphone is unset.
        static let allowBluetoothMic = "settings.allowBluetoothMic"
        static let lastInsertedResultID = "keyboard.lastInsertedResultID"
        static let fullAccessSeenAt = "keyboard.fullAccessSeenAt"
        static let fullAccessOn = "keyboard.fullAccessOn"
        static let fullAccessOff = "keyboard.fullAccessOff"
        static let appMicrophoneAllowed = "app.microphoneAllowed"
        static let lastEmptyDictationAt = "keyboard.lastEmptyDictationAt"
        static let heldDictation = "keyboard.heldDictation"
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

    private let ipcDirectory: URL?

    init(defaults: UserDefaults? = nil, containerURL: URL? = nil) {
        self.defaults = defaults ?? UserDefaults(suiteName: Self.appGroup)
        ipcDirectory = (containerURL ?? (defaults == nil
            ? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroup)
            : nil))?.appendingPathComponent("BridgeIPC", isDirectory: true)
        if let ipcDirectory {
            try? FileManager.default.createDirectory(at: ipcDirectory, withIntermediateDirectories: true)
        }
    }

    private func writeIPC(_ data: Data, key: String) {
        if let ipcDirectory {
            try? data.write(to: ipcDirectory.appendingPathComponent(key), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private func readIPCFile(_ key: String) -> Data? {
        guard let ipcDirectory else { return nil }
        return try? Data(contentsOf: ipcDirectory.appendingPathComponent(key))
    }

    private func readDefaults(_ key: String) -> Data? {
        defaults?.synchronize()
        return defaults?.data(forKey: key)
    }

    private func readIPC(_ key: String) -> Data? {
        readIPCFile(key) ?? readDefaults(key)
    }

    private func newest<T: Decodable>(_ type: T.Type, key: String, time: (T) -> TimeInterval) -> T? {
        let file = readIPCFile(key).flatMap { try? decoder.decode(type, from: $0) }
        let stored = readDefaults(key).flatMap { try? decoder.decode(type, from: $0) }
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
        provisional: Bool = false
    ) {
        let command = KeyboardCommand(
            kind: kind,
            jobID: jobID,
            style: style ?? self.style,
            sentAt: sentAt,
            document: document,
            provisional: provisional
        )
        guard let data = try? encoder.encode(command) else { return }
        writeIPC(data, key: Key.command)
        defaults?.set(data, forKey: Key.command)
        // Written through before the app is told to read it.
        defaults?.synchronize()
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

    var warmDuration: WarmSessionDuration {
        get {
            guard let raw = defaults?.string(forKey: Key.warmDuration),
                  let parsed = WarmSessionDuration(storedRawValue: raw) else {
                return Self.defaultWarmDuration
            }
            return parsed
        }
        nonmutating set {
            defaults?.set(newValue.rawValue, forKey: Key.warmDuration)
        }
    }

    /// Whether the warm session shows on the Lock Screen and in the Dynamic Island. Off only
    /// hides the Live Activity; the microphone stays ready as long as `warmDuration` says.
    var showWarmLiveActivity: Bool {
        get { defaults?.object(forKey: Key.showWarmLiveActivity) as? Bool ?? true }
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
        defaults?.synchronize()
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
        defaults?.synchronize()
    }

    /// Hex's keyboard is on screen now (`KeyboardPresence`).
    func isKeyboardShown(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        func time(_ key: String) -> TimeInterval? {
            let file = readIPCFile(key).flatMap { try? decoder.decode(TimeInterval.self, from: $0) } ?? 0
            defaults?.synchronize()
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
        snapshot.writtenAt = Date().timeIntervalSince1970
        guard let data = try? encoder.encode(snapshot) else { return }
        writeIPC(data, key: Key.snapshot)
        defaults?.set(data, forKey: Key.snapshot)
        defaults?.synchronize()
        KeyboardSignal.snapshot.post()
    }

    func snapshot() -> KeyboardSnapshot {
        newest(KeyboardSnapshot.self, key: Key.snapshot, time: { $0.writtenAt ?? $0.heartbeat }) ?? .offline
    }
}
