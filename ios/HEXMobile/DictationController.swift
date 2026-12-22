import AVFAudio
import Foundation
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class DictationController {
    static let shared = DictationController(
        autoPrepareOnInit: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
        cleaner: AppleIntelligenceCleaner()
    )

    private static let minCaptureDuration: TimeInterval = 0.30
    /// Every path (Tell, the warm keyboard, the Action Button) records 20 minutes and more:
    /// the cap sits a minute past the promise, so a 20-minute dictation always ends by itself.
    static let maxCaptureDuration: TimeInterval = 21 * 60
    private static let resultDeliveryTTL: TimeInterval = 30.0

    enum Phase: Equatable {
        case modelRequired
        case preparingModel
        case ready
        case requestingPermission
        case recording
        case transcribing
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .preparingModel, .requestingPermission, .transcribing:
                true
            default:
                false
            }
        }

        /// Recording and transcribing keep the screen on, so the iPhone doesn't dim and lock
        /// while you talk or wait for the text.
        var keepsScreenAwake: Bool {
            self == .recording || self == .transcribing
        }
    }

    struct PendingKeyboardHandoff {
        let jobID: String?
        let style: DictationStyle
        let requestedAt: TimeInterval
        /// The field the Hex key was tapped in, bound with the request; nil never goes in by itself.
        var document: UUID? = nil
    }

    var transcriber: any LocalTranscribing
    let transcriberFactory: () async -> any LocalTranscribing
    /// Settings › Dictation › Model: Multilingual: its download, beside the engine Hex
    /// dictates with until it's ready.
    @ObservationIgnored let multilingualDownload: ParakeetUltraDownload
    @ObservationIgnored let cohereDownload: CohereNanoDownload
    /// Whether Settings › Dictation › Model's downloads may run: Wi-Fi, or Use mobile data.
    @ObservationIgnored let downloadNetwork: SpeechModelDownloadNetwork
    private let cleaner: (any TranscriptCleaning)?
    private let cleanupSettings: AppleIntelligenceCleanupSettings
    private let cleanupV2: any CleanupV2Cleaning
    private let cleanupV2Settings: CleanupV2Settings
    private let customVocabularySettings: CustomVocabularySettings
    private let lowercaseSettings: DictationLowercaseSettings
    private let listSettings: DictationListSettings
    private let punctuationSettings: DictationPunctuationSettings
    private let numberSettings: DictationNumberSettings
    private let periodSettings: DictationPeriodSettings
    private let hinglishSettings: HinglishSettings
    private let greeklishSettings: GreeklishSettings
    private let typingJournalSettings: TypingJournalSettings
    private let learnedDictationCorrections: @MainActor (String?) -> [DictationCorrection]
    let audio: any AudioManaging
    let keyboardBridge: KeyboardBridge
    private let fileManager: FileManager
    let now: () -> TimeInterval
    private let liveActivity: any DictationLiveActivityManaging
    /// Where dictations record, each noted before its first audio (`DictationRecordings`).
    @ObservationIgnored let recordings: DictationRecordings
    /// Recordings left without their text saved, offered for recovery in Verlauf.
    private(set) var pendingRecoveries: [DictationRecordings.Pending] = []
    private(set) var isRecoveringRecordings = false
    /// Recordings still recording or being transcribed, which recovery leaves alone.
    @ObservationIgnored private var busyRecordingURLs: Set<URL> = []
    /// A keyboard dictation started at touch-down (`KeyboardCommand.provisional`), dropped
    /// unless the keyboard confirms, stops or cancels it within `provisionalGrace`.
    @ObservationIgnored private var provisionalJobID: String?
    @ObservationIgnored private var provisionalTask: Task<Void, Never>?
    @ObservationIgnored var provisionalGrace: TimeInterval = KeyboardCommand.provisionalGrace
    /// What each warm session costs: battery, RAM, dictations (`TellWarmTelemetry`).
    @ObservationIgnored let warmTelemetry: TellWarmTelemetry
    /// Labs › Turbo: the recording's finished stretches, transcribed while it goes on.
    @ObservationIgnored private var pauseTurbo: TellPauseTurbo?
    @ObservationIgnored private var commandSignal: KeyboardSignalObserver?

    /// Whether the user explicitly turned warm readiness off during this foreground visit.
    var autoWarmSuppressedInForeground = false
    /// Set by `appBecameActive()` when the model is still loading so auto-warm runs as soon as it becomes `.ready`.
    var autoWarmPendingAfterModelReady = false
    /// The last dictation start: warm or cold path and the time from the tap to `.recording`
    /// (logged to `KeyboardProbeLog`; the Zero-Friction budget is 120 ms).
    @ObservationIgnored private(set) var lastStartLatency: (path: String, milliseconds: Double)?
    /// Whether the device screen is currently locked (`protectedDataWillBecomeUnavailable`).
    private(set) var isDeviceLocked = false
    /// Injectable microphone-permission check (default: live `AVAudioApplication` status).
    @ObservationIgnored var microphonePermissionGranted: () -> Bool = {
        AVAudioApplication.shared.recordPermission == .granted
    }

    private var jobGeneration: UInt64 = 0
    var modelPrepGeneration: UInt64 = 0
    /// The preparation now running, cancelled when a newer one replaces it.
    @ObservationIgnored var preparationTask: Task<Void, Never>?
    private var meterTask: Task<Void, Never>?
    private var transcriptionTask: Task<Void, Never>?
    private var lastCompletedTranscript: (generation: UInt64, text: String)?
    private var keyboardSessionTask: Task<Void, Never>?

    private var lastKeyboardCommandID: String?
    private var lastHandledLaunchJobID: String?
    private(set) var modelState: ModelState = .required
    let cancelConfirmation = CancelConfirmation()
    private(set) var capture: Capture = .idle
    private(set) var warmSession: Session = .cold
    /// „Tell bereit halten“ was started from Control Center / Action Button (`AudioRecordingIntent`):
    /// Apple requires a Live Activity for background audio, so it stays up even when the idle
    /// Warm-Ready Live Activity is turned off in Settings.
    @ObservationIgnored private var warmSessionRequiresLiveActivity = false
    private var fixturePhase: Phase?
    /// `--snap-state recoveries-<n>`: synthetic rescued recordings for the Verlauf's banner.
    private var fixtureRecoveries: [DictationRecordings.Pending]?
    private var keyboardResult: KeyboardResult?
    private var keyboardMessage: TimedMessage?
    var pendingHandoff: PendingKeyboardHandoff?
    @ObservationIgnored private var keepaliveBackoff = KeepaliveBackoff()

    /// Derived from `capture` and `modelState` (or `fixturePhase` for `--snap-state` scenes),
    /// so `.recording` without an `ActiveCaptureSession` is unrepresentable.
    var phase: Phase {
        if let fixturePhase { return fixturePhase }
        switch capture {
        case .opening:
            return .requestingPermission
        case .recording:
            return .recording
        case .transcribing:
            return .transcribing
        case .failed(let message, _):
            return .failed(message.text)
        case .idle:
            switch modelState {
            case .required:
                return .modelRequired
            case .preparing:
                return .preparingModel
            case .ready:
                return .ready
            case .failed(let message):
                return .failed(message.text)
            }
        }
    }

    var isModelReady = false {
        didSet { if isModelReady, !speechModelOnDevice { speechModelOnDevice = true } }
    }
    /// Whether this iPhone already has the speech model: Parakeet's files are complete, or a
    /// preparation here succeeded before. A cold start then only loads it into memory, which is
    /// neither an open setup step nor a download (`isLoadingModelLocally`).
    private(set) var speechModelOnDevice = false {
        didSet { if speechModelOnDevice != oldValue { keyboardBridge.speechModelPrepared = speechModelOnDevice } }
    }
    /// Loading a model that is already on this iPhone (every cold start): Home shows a quiet
    /// "Startet lokal…" and keeps setup done, instead of a progress bar that reads as a download.
    var isLoadingModelLocally: Bool {
        phase == .preparingModel && speechModelOnDevice && !modelPreparation.isLongRunning
    }
    /// Setup's model step: ready, or only loading a model that is already here.
    var isModelSetUp: Bool { isModelReady || isLoadingModelLocally }
    /// After a preparation failed with nothing loaded: only Parakeet's complete files still count.
    func forgetSpeechModelOnDevice() {
        speechModelOnDevice = ParakeetTranscriber.hasCachedModel
    }
    var transcript = ""
    @ObservationIgnored var audioLevel: Float = 0
    @ObservationIgnored var loudnessDB: Float = -120
    @ObservationIgnored private var rawRecordingDuration: TimeInterval = 0
    private(set) var recordingWholeSeconds: Int = 0
    var recordingDuration: TimeInterval {
        get { rawRecordingDuration }
        set {
            rawRecordingDuration = newValue
            let whole = max(0, Int(newValue))
            if recordingWholeSeconds != whole {
                recordingWholeSeconds = whole
            }
        }
    }
    var copied = false
    var keyboardSessionEnabled: Bool { warmSession.isWarm }
    @ObservationIgnored private var rawKeyboardSessionRemaining: TimeInterval = 0
    private(set) var keyboardSessionDisplayRemaining = "0:00"
    var keyboardSessionRemaining: TimeInterval { rawKeyboardSessionRemaining }
    @ObservationIgnored private var lastPublishedSnapshotSignature: String?
    @ObservationIgnored private var lastPublishedSnapshotAt: TimeInterval = -100
    var warmDuration: WarmSessionDuration
    /// Settings › Dictation › Live-Aktivität im Sperrbildschirm (`KeyboardBridge.showWarmLiveActivity`,
    /// on by default so the keyboard's warm dictations appear in the Dynamic Island).
    private(set) var showWarmLiveActivity: Bool
    private(set) var style: DictationStyle
    private(set) var microphone: MicrophoneChoice
    private(set) var handoffNotice: String?
    /// Said after a dictation whose recording lacks audio, until the next one starts.
    private(set) var recordingNotice: String?
    var engine: DictationEngine = .undecided
    var engineName: String { engine.displayName }
    var transcriptionLanguage = "Deutsch"
    /// The BCP 47 identifier of `transcriptionLanguage`, for the steps that depend on it.
    var transcriptionLanguageID = "de-DE"
    /// Optional hook called when a non-empty dictation finishes so the companion Verlauf records it.
    /// Returns whether the text is saved on disk; until it is, the recording stays. The last
    /// argument is the recording's Verlauf entry ID (`DictationRecordings.historyEntryID`): the
    /// same on the first save and on every retry, so a retry never makes a second entry.
    @ObservationIgnored var sharingAtStart: (() -> MobileSharing)?
    @ObservationIgnored private var initialSharing: MobileSharing?
    @ObservationIgnored private(set) var canShareCurrent = false
    @ObservationIgnored var onDictationRecorded: (@MainActor (String, TellHistoryEntry.Source, String, TimeInterval, String) -> Bool)?
    /// Hooks bridging Warm Session & audio interruptions to `TellMeetingRecorder` (Move 37 pre-roll).
    @ObservationIgnored var onWarmSessionChanged: (@MainActor (Bool, Date?) -> Void)?
    @ObservationIgnored var isMeetingRecording: (@MainActor () -> Bool)?
    @ObservationIgnored var onMeetingAudioSystemEvent: (@MainActor (AudioSystemEvent) -> Void)?
    /// Settings › Dictation language: a BCP 47 identifier, or nil for Automatic.
    private(set) var dictationLanguage: String?
    /// The keyboard's language Automatic followed when the model was last asked for
    /// (`LanguageSettings.keyboardDictationLanguage`), so a switch on the space bar prepares
    /// the new one.
    private var followedKeyboardLanguage: String?
    /// A language change made while busy, applied once the dictation in flight is done.
    var pendingLanguagePreparation = false
    /// Said once Automatic moved on from a language this iPhone can't dictate yet
    /// ("Russian isn't available on this iPhone yet. Hex switched to English.").
    var languageNotice: String?
    /// The language to offer (BCP 47) when the one chosen can't be dictated here yet.
    var languageOffer: String?
    /// What Home says beside the offer's Use <language> button
    /// (`SpeechModelUnavailable.lineBesideOffer`).
    var languageOfferLine: String?
    private let languageSettings: LanguageSettings
    var modelPreparation = ModelPreparationProgress(
        fractionCompleted: 0,
        detail: String(localized: "Checking the speech model")
    )
    /// Whether Hex is in the background, where iOS suspends it and a download's connection
    /// drops.
    var isInBackground = false
    /// A model download or preparation step that failed while Hex was in the background, tried
    /// again on return.
    var preparationFailedInBackground = false
    /// Cold-launched in the background (e.g. Lock-Screen `StartMeetingIntent`): defer heavy
    /// CoreML / Parakeet model loading until foreground so iOS never kills the background process
    /// for GPU/ANE usage or background Jetsam (~10–12 s into load).
    var deferredBackgroundLaunchPreparation = false
    /// `watchPreparation`: when the preparation last said something new, whether it has said
    /// anything yet, and how long each may last.
    @ObservationIgnored var preparationChangedAt = ContinuousClock.now
    @ObservationIgnored var preparationReported = false
    @ObservationIgnored var preparationLimits = (firstReport: Duration.seconds(30), stall: Duration.seconds(120))
    /// Whether the preparation now running picked Parakeet Ultra, for its failure path.
    @ObservationIgnored var preparingMultilingualParakeet = false
    /// As above for Cohere, and whether it loads beside the engine that dictates now.
    @ObservationIgnored var preparingCohereNano = false
    @ObservationIgnored var loadingCohereNanoBeside = false

    @ObservationIgnored private let batterySafety: () -> (level: Float, charging: Bool, lowPower: Bool)

    init(
        audio: (any AudioManaging)? = nil,
        keyboardBridge: KeyboardBridge? = nil,
        transcriber: (any LocalTranscribing)? = nil,
        transcriberFactory: (() async -> any LocalTranscribing)? = nil,
        fileManager: FileManager = .default,
        now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
        autoPrepareOnInit: Bool = true,
        cleaner: (any TranscriptCleaning)? = nil,
        cleanupSettings: AppleIntelligenceCleanupSettings = AppleIntelligenceCleanupSettings(),
        cleanupV2: any CleanupV2Cleaning = CleanupV2Engine.shared,
        cleanupV2Settings: CleanupV2Settings = CleanupV2Settings(),
        customVocabularySettings: CustomVocabularySettings = CustomVocabularySettings(),
        lowercaseSettings: DictationLowercaseSettings = DictationLowercaseSettings(),
        listSettings: DictationListSettings = DictationListSettings(),
        punctuationSettings: DictationPunctuationSettings = DictationPunctuationSettings(),
        numberSettings: DictationNumberSettings = DictationNumberSettings(),
        periodSettings: DictationPeriodSettings = DictationPeriodSettings(),
        hinglishSettings: HinglishSettings = HinglishSettings(),
        greeklishSettings: GreeklishSettings = GreeklishSettings(),
        typingJournalSettings: TypingJournalSettings = TypingJournalSettings(),
        learnedDictationCorrections: (@MainActor (String?) -> [DictationCorrection])? = nil,
        languageSettings: LanguageSettings = LanguageSettings(),
        multilingualDownload: ParakeetUltraDownload? = nil,
        cohereDownload: CohereNanoDownload? = nil,
        downloadNetwork: SpeechModelDownloadNetwork? = nil,
        warmTelemetry: TellWarmTelemetry? = nil,
        recordings: DictationRecordings = .shared,
        liveActivity: (any DictationLiveActivityManaging)? = nil,
        batterySafety: @escaping () -> (level: Float, charging: Bool, lowPower: Bool) = {
            let device = UIDevice.current
            return (device.batteryLevel, device.batteryState == .charging || device.batteryState == .full,
                    ProcessInfo.processInfo.isLowPowerModeEnabled)
        }
    ) {
        // Before anything reads them: Parakeet's files live in the App Group now.
        SpeechModelStore.moveLegacyDownloads()
        let resolvedBridge = keyboardBridge ?? KeyboardBridge()
        let resolvedAudio = audio ?? SystemAudioManager()
        let initialTranscriber = transcriber ?? ParakeetTranscriber()

        self.audio = resolvedAudio
        self.keyboardBridge = resolvedBridge
        self.transcriber = initialTranscriber
        self.transcriberFactory = transcriberFactory ?? Self.defaultTranscriber
        self.multilingualDownload = multilingualDownload ?? ParakeetUltraDownload()
        self.cohereDownload = cohereDownload ?? CohereNanoDownload()
        self.downloadNetwork = downloadNetwork ?? .shared
        self.cleaner = cleaner
        self.cleanupSettings = cleanupSettings
        self.cleanupV2 = cleanupV2
        self.cleanupV2Settings = cleanupV2Settings
        self.customVocabularySettings = customVocabularySettings
        self.lowercaseSettings = lowercaseSettings
        self.listSettings = listSettings
        self.punctuationSettings = punctuationSettings
        self.numberSettings = numberSettings
        self.periodSettings = periodSettings
        self.hinglishSettings = hinglishSettings
        self.greeklishSettings = greeklishSettings
        self.typingJournalSettings = typingJournalSettings
        self.learnedDictationCorrections = learnedDictationCorrections ?? { language in
            TypingJournal.storedDictationCorrections(settings: typingJournalSettings, language: language)
        }
        self.fileManager = fileManager
        self.now = now
        self.warmTelemetry = warmTelemetry ?? TellWarmTelemetry()
        self.recordings = recordings
        self.liveActivity = liveActivity ?? LiveActivityCoordinator()
        self.batterySafety = batterySafety
        self.languageSettings = languageSettings
        self.dictationLanguage = languageSettings.dictationLanguage
        self.followedKeyboardLanguage = languageSettings.keyboardDictationLanguage()
        self.warmDuration = resolvedBridge.warmDuration
        self.showWarmLiveActivity = resolvedBridge.showWarmLiveActivity
        self.style = resolvedBridge.style
        self.microphone = resolvedBridge.microphone

        let hasCachedModel = ParakeetTranscriber.hasCachedModel
        resolvedBridge.publish(.offline)
        resolvedBridge.setModelInstalled(hasCachedModel)
        speechModelOnDevice = hasCachedModel || resolvedBridge.speechModelPrepared

        wireAudioCallbacks()
        wireSystemIntentBus()
        commandSignal = KeyboardSignalObserver(.command) { [weak self] in
            guard let self, self.warmSession.isWarm || self.keyboardJobInFlight else { return }
            self.consumeKeyboardCommand()
        }
        self.multilingualDownload.onDownloaded = { [weak self] in
            self?.downloadNetwork.forgetMobileData(for: .multilingual)
            self?.syncMultilingualParakeet()
        }
        // Settings › Dictation › Model: Multilingual downloads by itself only on Wi-Fi, as English does.
        let network = self.downloadNetwork
        let download = self.multilingualDownload
        download.mayDownload = { network.mayDownload(.multilingual) }
        network.observe { [weak download] _ in download?.connectionChanged() }
        self.cohereDownload.onDownloaded = { [weak self] in
            self?.downloadNetwork.forgetMobileData(for: .cohereNano)
            self?.syncCohereNano()
        }
        let cohere = self.cohereDownload
        cohere.mayDownload = { network.mayDownload(.cohereNano) }
        network.observe { [weak cohere] _ in cohere?.connectionChanged() }
        if autoPrepareOnInit {
            // At launch no dictation is running, so any Hex Live Activity is left over.
            self.liveActivity.endImmediately()
        }

        if Self.applyLaunchFixtureIfPresent(to: self) {
            return
        }

        if autoPrepareOnInit {
            reconcilePendingRecordings()
            prepareAtLaunch(hasCachedModel: hasCachedModel)
        }
    }

    var isRecording: Bool {
        phase == .recording
    }

    var primaryTitle: String {
        switch phase {
        case .modelRequired, .failed:
            "Prepare \(engineName)"
        case .preparingModel:
            "Preparing \(engineName)"
        case .ready:
            "Start dictation"
        case .requestingPermission:
            "Checking microphone"
        case .recording:
            "Finish"
        case .transcribing:
            "Transcribing…"
        }
    }

    // MARK: - State Transitions

    func transition(model newState: ModelState) {
        let oldPhase = phase
        modelState = newState
        if case .failed = capture {
            capture = .idle
        }
        didTransitionPhase(from: oldPhase)
    }

    func failModel(_ message: String) {
        transition(model: .failed(TimedMessage(text: message, at: now())))
    }

    func transition(capture newCapture: Capture) {
        let oldPhase = phase
        // A recording that ends any way but `finishRecording` (which takes Turbo along) drops it.
        if newCapture.activeSession == nil, let turbo = pauseTurbo {
            turbo.cancel()
            pauseTurbo = nil
        }
        cancelConfirmation.reset()
        capture = newCapture
        didTransitionPhase(from: oldPhase)
    }

    func applyFixturePhase(_ fixture: Phase) {
        let oldPhase = phase
        fixturePhase = fixture
        didTransitionPhase(from: oldPhase)
    }

    /// Snapshot scenes: `count` rescued recordings without any audio behind them.
    func applyFixtureRecoveries(count: Int) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FixtureRecoveries", isDirectory: true)
        let start = Date().timeIntervalSince1970
        fixtureRecoveries = (0..<count).map { index in
            DictationRecordings.Pending(
                url: folder.appendingPathComponent("fixture-\(index).wav"),
                note: .init(startedAt: start - Double(index) * 60, needsRecovery: true)
            )
        }
        pendingRecoveries = fixtureRecoveries ?? []
    }

    /// Snapshot scenes: the dictation language the fixture stored, without preparing a model
    /// for it (Settings › Dictation would otherwise prepare one as it appears).
    func applyFixtureDictationLanguage() {
        dictationLanguage = languageSettings.dictationLanguage
    }

    func setWarmSession(_ newSession: Session, remaining explicitRemaining: TimeInterval? = nil) {
        let wasWarm = warmSession.isWarm
        if !newSession.isWarm { warmSessionRequiresLiveActivity = false }
        warmSession = newSession
        if !wasWarm, newSession.isWarm {
            warmTelemetry.begin()
            if isModelReady { prewarmTranscriber() }
        } else if wasWarm, !newSession.isWarm {
            warmTelemetry.end()
            releaseIdleSpeechModel()
        }
        let remaining: TimeInterval
        let expiresDate: Date?
        switch newSession {
        case .cold:
            remaining = 0
            expiresDate = nil
        case .warm(let expiresAt, let suspended):
            remaining = explicitRemaining ?? max(0, expiresAt - now())
            expiresDate = suspended ? nil : Date(timeIntervalSince1970: expiresAt)
        }
        updateWarmSessionRemaining(remaining)
        onWarmSessionChanged?(newSession.isWarm && !newSession.isSuspendedOnInterruption, expiresDate)
        syncWarmLiveActivity()
    }

    /// Build 20: Warm-Ready with its 1-tap "Aus" lives in the dictation Live Activity. A meeting
    /// shows its own, so Warm-Ready goes while one runs and comes back after it
    /// (`TellMeetingRecorder.onMeetingActiveChanged`); a dictation in flight returns to
    /// Warm-Ready when it's done.
    func syncWarmLiveActivity() {
        guard showWarmLiveActivity || warmSessionRequiresLiveActivity,
              warmSession.isWarm, !warmSession.isSuspendedOnInterruption,
              isMeetingRecording?() != true else {
            liveActivity.endWarmReady()
            return
        }
        liveActivity.showWarmReady(
            expiresAt: warmDuration.isFocus ? nil : Date(timeIntervalSince1970: warmSession.expiresAt)
        )
    }

    /// Whether the dictation Live Activity holds Warm-Ready now.
    var showsWarmReadyLiveActivity: Bool { liveActivity.showsWarmReady }

    private func updateWarmSessionRemaining(_ remaining: TimeInterval) {
        rawKeyboardSessionRemaining = remaining
        let formatted = warmDuration.isFocus && remaining > 0 ? "Fokus" : HexTheme.formatRemaining(remaining)
        if keyboardSessionDisplayRemaining != formatted {
            keyboardSessionDisplayRemaining = formatted
        }
    }

    private func setKeyboardMessage(_ text: String?) {
        keyboardMessage = text.map { TimedMessage(text: $0, at: now()) }
    }

    private func didTransitionPhase(from oldValue: Phase) {
        let newValue = phase
        // Speech model in keyboard holds back while a preparation runs; it starts once that ends.
        if oldValue == .preparingModel, newValue != .preparingModel {
            startKeyboardParakeetDownloadIfWanted()
        }
        // Readiness that waited for the model starts once it is ready, however it got there.
        if newValue == .ready, oldValue != .ready, autoWarmPendingAfterModelReady {
            autoWarmPendingAfterModelReady = false
            autoWarmOnForegroundIfEligible()
        }
        if oldValue == .preparingModel, newValue == .ready { prepareColdStartIfEligible() }
        guard newValue.keepsScreenAwake != oldValue.keepsScreenAwake else { return }
        // Only applies while Hex is in front; nothing else in Hex sets it, so ending a
        // dictation hands the screen back to Auto-Lock.
        UIApplication.shared.isIdleTimerDisabled = newValue.keepsScreenAwake
    }

    // MARK: - Settings

    func setWarmDuration(_ duration: WarmSessionDuration) {
        warmDuration = duration
        keyboardBridge.warmDuration = duration

        if warmSession.isWarm {
            if let expiry = duration.expiry(from: now()) {
                let seconds = expiry - now()
                setWarmSession(warmSession.refreshing(expiresAt: now() + seconds), remaining: seconds)
                publishKeyboardSnapshot()
            } else if phase == .ready {
                endWarmSession()
            }
        }
    }

    /// Turning it off ends the warm session's Live Activity now and leaves the session warm.
    func setShowWarmLiveActivity(_ show: Bool) {
        showWarmLiveActivity = show
        keyboardBridge.showWarmLiveActivity = show
        syncWarmLiveActivity()
    }

    /// Used by the settings segmented control: picking a duration warms immediately; picking Off ends it.
    func selectWarmDuration(_ duration: WarmSessionDuration) {
        setWarmDuration(duration)
        if duration == .off {
            if keyboardSessionEnabled {
                endWarmSession()
            } else {
                endStaleLiveActivities()
            }
        } else {
            autoWarmSuppressedInForeground = false
            if !keyboardSessionEnabled {
                requestWarmSession()
            }
        }
    }

    /// Settings › Sofortstart: one switch. How long it lasts is Tell's choice, or the one made
    /// before there was only a switch (`KeyboardBridge.instantStartDuration`).
    func setInstantStart(_ on: Bool) {
        selectWarmDuration(on ? keyboardBridge.instantStartDuration : .off)
    }

    func setStyle(_ newStyle: DictationStyle) {
        style = newStyle
        keyboardBridge.style = newStyle
    }

    /// Settings › Dictation language. Prepares the new language's model now, or once the
    /// dictation in flight is done.
    func setDictationLanguage(_ identifier: String?) {
        let normalized = (identifier?.isEmpty == true) ? nil : identifier
        guard normalized != dictationLanguage else { return }
        languageSettings.chooseDictationLanguage(normalized)
        applyDictationLanguage(normalized)
    }

    /// Picks up a language the keyboard switched to in the App Group: a pick in its language
    /// switch, or, on Automatic, the keyboard's own language switched on the space bar.
    private var lastProfileID: UUID?
    func followDictationLanguageSetting() {
        let profileID = MobileProfiles().active?.id
        let changedProfile = profileID != lastProfileID
        lastProfileID = profileID
        let stored = languageSettings.dictationLanguage
        let following = languageSettings.keyboardDictationLanguage()
        guard changedProfile || stored != dictationLanguage || following != followedKeyboardLanguage else { return }
        applyDictationLanguage(stored)
    }

    /// Takes the language offered after the chosen one couldn't be dictated here.
    func useOfferedLanguage() {
        guard let languageOffer else { return }
        setDictationLanguage(languageOffer)
    }

    private func applyDictationLanguage(_ identifier: String?) {
        dictationLanguage = identifier
        followedKeyboardLanguage = languageSettings.keyboardDictationLanguage()
        languageNotice = nil
        languageOffer = nil
        switch phase {
        case .recording, .transcribing, .requestingPermission:
            pendingLanguagePreparation = true
        case .modelRequired, .preparingModel, .ready, .failed:
            prepareModel()
        }
    }

    /// Runs a language change that waited for the dictation in flight.
    private func prepareDeferredLanguageIfNeeded() {
        guard pendingLanguagePreparation else { return }
        switch phase {
        case .ready, .failed, .modelRequired:
            pendingLanguagePreparation = false
            prepareModel()
        case .recording, .transcribing, .requestingPermission, .preparingModel:
            break
        }
    }

    /// The next dictation records from the new choice's input; the warm keepalive stays on
    /// the iPhone's microphone whatever the choice.
    func setMicrophone(_ choice: MicrophoneChoice) {
        guard microphone != choice else { return }
        microphone = choice
        keyboardBridge.microphone = choice
    }

    // MARK: - Standalone & System Actions

    /// Home's button sets the model up (Set up) rather than dictating: no model yet, or a
    /// failure that left none ready. A microphone or transcription failure with the model
    /// still ready dictates again, as home's Ready says it can.
    var primaryActionPreparesModel: Bool {
        switch phase {
        case .modelRequired: true
        case .failed: !isModelReady
        default: false
        }
    }

    func performPrimaryAction() {
        if primaryActionPreparesModel {
            prepareModel()
            return
        }
        switch phase {
        case .ready, .failed:
            startRecording(copyToPasteboard: false)
        case .recording:
            finishRecording()
        case .modelRequired, .preparingModel, .requestingPermission, .transcribing:
            break
        }
    }

    func cancelTapped() {
        guard let session = capture.activeSession,
              cancelConfirmation.shouldCancel(startedAt: session.startedAt, now: now()) else { return }
        cancelCurrentJob()
    }

    /// Cancels the dictation on purpose (the keyboard's or the Action Button's cancel, an
    /// unconfirmed touch, a capture too short to hold a word): its recording goes.
    func cancelCurrentJob() {
        jobGeneration &+= 1
        transcriptionTask?.cancel()
        transcriptionTask = nil
        liveActivity.endImmediately()
        clearProvisional()

        let hadKeyboardJob = capture.keyboardJobID != nil
        if case .recording(let session) = capture {
            stopMetering()
            session.capture.stop()
            recordings.settle(session.capture.url)
            busyRecordingURLs.remove(session.capture.url)
        }

        if hadKeyboardJob {
            setKeyboardMessage(nil)
        }
        audioLevel = 0
        loudnessDB = -120
        recordingDuration = 0
        switch capture {
        case .opening, .recording, .transcribing:
            transition(capture: .idle)
        case .idle, .failed:
            break
        }
        restoreAudioAfterCapture()
        publishKeyboardSnapshot()
        prepareDeferredLanguageIfNeeded()
    }

    var attemptID: UInt64 { jobGeneration }

    /// Leaving the speaking step dismisses only its own error. A pending recognition
    /// still finishes and keeps its recording and transcript through the usual path.
    func dismissOnboardingFailure(for attempt: UInt64) {
        guard jobGeneration == attempt else { return }
        if case .failed = capture {
            transition(capture: .idle)
        } else if case .transcribing = capture, let task = transcriptionTask {
            Task { [weak self] in
                await task.value
                guard let self, self.jobGeneration == attempt, case .failed = self.capture else { return }
                self.transition(capture: .idle)
            }
        }
    }

    func clearTranscript() {
        transcript = ""
        copied = false
    }

    func copyTranscript() {
        guard !transcript.isEmpty else { return }
        UIPasteboard.general.string = transcript
        KeyboardClipboardTracker().markOwnedCopy()
        copied = true
    }

    func toggleWarmSession() {
        if keyboardSessionEnabled {
            endWarmSession()
        } else {
            if warmDuration == .off {
                setWarmDuration(keyboardBridge.instantStartDuration)
            }
            requestWarmSession()
        }
    }

    func endWarmSession(message: String? = nil) {
        if !isInBackground, message == nil {
            autoWarmSuppressedInForeground = true
        }
        keyboardSessionTask?.cancel()
        keyboardSessionTask = nil
        pendingHandoff = nil

        // Hex #3259: a warm start (or a recording) still waiting on the microphone permission
        // would start the keepalive after this and leave it running, or stay `.opening`. A new
        // generation makes its task drop what it would start.
        if case .opening = capture {
            jobGeneration &+= 1
            transition(capture: .idle)
            audio.stopKeepalive()
        }

        // Only readiness ends: a confirmed dictation records on until it is stopped, and its
        // end finds the session cold (`restoreAudioAfterCapture` releases the microphone then).
        // An unconfirmed touch-down is dropped.
        if case .recording(let session) = capture,
           let job = session.keyboardJobID, job == provisionalJobID {
            cancelCurrentJob()
        }

        setWarmSession(.cold)
        setKeyboardMessage(message)

        if !capture.isRecording {
            audio.deactivateSession()
        }
        endStaleLiveActivities()

        publishKeyboardSnapshot()
        // An accepted transcription the keyboard waits on keeps its heartbeat.
        if keyboardJobInFlight {
            startKeyboardSessionLoop()
        }
    }

    /// Starts warm readiness automatically when Tell is opened in the foreground, provided the user
    /// keeps warm mode enabled, already granted microphone access, and hasn't turned it off manually
    /// during this foreground visit. Never triggers a surprise permission prompt.
    func autoWarmOnForegroundIfEligible() {
        guard !isInBackground,
              !isDeviceLocked,
              !autoWarmSuppressedInForeground,
              warmDuration.keepsWarm,
              !warmSession.isWarm,
              !capture.isBusy,
              microphonePermissionGranted(),
              SettingsSnapshotFixture.scene == nil,
              TellBuild13Fixture.current == nil else {
            return
        }
        // A cold launch can open Tell before the launch's model preparation has even begun
        // (Apple Speech decides its language first): the model is still `.modelRequired` then.
        // Readiness waits for the model either way instead of silently staying off.
        if phase == .preparingModel || phase == .modelRequired {
            autoWarmPendingAfterModelReady = true
            return
        }
        guard phase == .ready else { return }
        autoWarmPendingAfterModelReady = false
        if warmDuration.isFocus {
            let battery = batterySafety()
            if battery.lowPower || (!battery.charging && battery.level >= 0 && battery.level < 0.20) {
                return
            }
        }
        // Build 42: opening Tell over running music or a podcast never claims the audio session
        // by itself; starting it made the music stutter on every open. Readiness then starts
        // only with a real dictation or a tap on „Jetzt bereit“ (`toggleWarmSession`).
        if audio.isOtherAudioPlaying {
            KeyboardProbeLog.shared.write("auto-warm skipped: other audio playing")
            return
        }
        // Turning it on by hand still works with Bluetooth.
        if audio.mayInvolveBluetooth() {
            KeyboardProbeLog.shared.write("auto-warm skipped: Bluetooth in play or unknown")
            return
        }
        do {
            try audio.startKeepalive()
            enableWarmSessionBookkeeping(preservingInterruptionSuspension: false)
            startKeyboardSessionLoop()
            publishKeyboardSnapshot()
            KeyboardProbeLog.shared.write("auto-warm started on foreground (\(warmDuration.rawValue))")
        } catch {
            // Starting the engine may fail after activation. Release the session too.
            audio.deactivateSession()
        }
    }

    /// Zero-Friction cold start (1.0.2, warm mode off by default): readies the capture path in
    /// the foreground without claiming `AVAudioSession`, so a tap only activates the session
    /// and opens the recorder. Music keeps playing untouched until the tap.
    func prepareColdStartIfEligible() {
        guard !isInBackground,
              !isDeviceLocked,
              !warmSession.isWarm,
              !audio.isKeepaliveRunning,
              !capture.isBusy,
              !(isMeetingRecording?() ?? false),
              audio.hasRecordPermission else {
            return
        }
        audio.prepareColdCapture(microphone: microphone)
    }

    /// Build 29 battery protection: an idle warm session ends at once when the iPhone locks, so
    /// no microphone stays open in a pocket or overnight. A dictation or a meeting in flight is
    /// never cut. The next tap on the keyboard wakes Tell through the zero-friction cold start.
    func deviceDidLock() {
        isDeviceLocked = true
        guard warmSession.isWarm,
              !capture.isBusy,
              !(isMeetingRecording?() ?? false) else {
            return
        }
        KeyboardProbeLog.shared.write("warm session ended on lock")
        endWarmSession()
    }

    /// Clears lock state when the iPhone unlocks; restores `Fokus` expiry if still warm.
    func deviceDidUnlock() {
        isDeviceLocked = false
        if warmSession.isWarm, warmDuration.isFocus {
            refreshWarmExpiry()
        }
    }

    /// Ends Live Activities no dictation owns, such as one a suspended or killed process left.
    func endStaleLiveActivities() {
        guard !capture.isBusy else { return }
        liveActivity.endImmediately()
    }

    // MARK: - Keyboard Launch

    func handleKeyboardLaunch(_ request: KeyboardLaunchRequest) {
        if request.opensPage {
            return
        }
        // Whatever made the keyboard open Hex, it isn't dictating by itself: the warm default is back.
        keyboardBridge.noteKeyboardOpenedHex()
        // A language picked in the keyboard: prepare it before the handoff records.
        followDictationLanguageSetting()
        handoffNotice = nil

        let currentTime = now()
        if request.isHandoffExpired(at: currentTime) {
            handoffNotice = String(localized: "Timed out")
            pendingHandoff = PendingKeyboardHandoff(
                jobID: nil,
                style: style,
                requestedAt: currentTime
            )
            fulfillPendingHandoffOrPrepare()
            return
        }

        switch request {
        case .setup, .translationSettings, .pasteSettings, .home:
            break

        case .startSession:
            pendingHandoff = PendingKeyboardHandoff(
                jobID: nil,
                style: style,
                requestedAt: currentTime
            )
            fulfillPendingHandoffOrPrepare()

        case .startRecording(let jobID, _, let requestedStyle, let document):
            guard !jobID.isEmpty, jobID != lastHandledLaunchJobID else { return }
            lastHandledLaunchJobID = jobID
            if let requestedStyle {
                setStyle(requestedStyle)
            }
            // The field comes with the request: the one the keyboard reports later may be another.
            pendingHandoff = PendingKeyboardHandoff(
                jobID: jobID,
                style: requestedStyle ?? style,
                requestedAt: currentTime,
                document: document
            )
            fulfillPendingHandoffOrPrepare()
        }
    }

    private func fulfillPendingHandoffOrPrepare() {
        guard let handoff = pendingHandoff else { return }

        if now() - handoff.requestedAt > KeyboardLaunchRequest.handoffWindow {
            handoffNotice = String(localized: "Timed out")
            pendingHandoff = PendingKeyboardHandoff(
                jobID: nil,
                style: handoff.style,
                requestedAt: now()
            )
        }

        switch phase {
        case .modelRequired, .failed:
            prepareModel()
        case .ready:
            activateWarmSessionAndRunHandoff()
        case .preparingModel, .requestingPermission, .recording, .transcribing:
            break
        }
    }

    private func requestWarmSession() {
        pendingHandoff = PendingKeyboardHandoff(
            jobID: nil,
            style: style,
            requestedAt: now()
        )
        fulfillPendingHandoffOrPrepare()
    }

    func activateWarmSessionAndRunHandoff() {
        guard phase == .ready else { return }
        let handoff = pendingHandoff
        pendingHandoff = nil

        // If a one-shot recording was requested (`warmDuration == .off` and a jobID is present),
        // go straight into recording and release the mic as soon as capture finishes.
        if warmDuration == .off, let jobID = handoff?.jobID {
            let expired = handoff.map { now() - $0.requestedAt > KeyboardLaunchRequest.handoffWindow } ?? false
            if !expired {
                startRecording(
                    keyboardJobID: jobID,
                    styleOverride: handoff?.style,
                    copyToPasteboard: false,
                    targetDocument: handoff?.document
                )
                // The keyboard finishes what it handed off: without the loop its Done and
                // Cancel went unread and the recording ran to its limit.
                startKeyboardSessionLoop()
            } else {
                handoffNotice = String(localized: "Timed out")
            }
            return
        }

        if warmSession.isWarm, audio.isKeepaliveRunning {
            refreshWarmExpiry()
            if let jobID = handoff?.jobID {
                let expired = handoff.map { now() - $0.requestedAt > KeyboardLaunchRequest.handoffWindow } ?? false
                if !expired {
                    startRecording(
                        keyboardJobID: jobID,
                        styleOverride: handoff?.style,
                        copyToPasteboard: false,
                        targetDocument: handoff?.document
                    )
                    return
                } else {
                    handoffNotice = String(localized: "Timed out")
                }
            }
            return
        }

        jobGeneration &+= 1
        let requestGen = jobGeneration
        // The keyboard can stop or cancel the dictation it handed off before the microphone opens.
        transition(capture: .opening(generation: requestGen, keyboardJobID: handoff?.jobID))
        setKeyboardMessage(nil)

        Task {
            let granted = await audio.requestPermission()
            guard self.jobGeneration == requestGen else { return }
            guard granted else {
                transition(capture: .failed(
                    message: TimedMessage(
                        text: String(localized: "Allow microphone access in Settings to dictate."),
                        at: now()
                    ),
                    retryableWithModelReady: false
                ))
                publishKeyboardSnapshot()
                return
            }

            // If we also have a fresh recording job, begin capture directly so we don't bounce keepalive -> recorder!
            if let jobID = handoff?.jobID,
               let requestedAt = handoff?.requestedAt,
               self.now() - requestedAt <= KeyboardLaunchRequest.handoffWindow {
                self.enableWarmSessionBookkeeping()
                self.transition(capture: .idle)
                self.startKeyboardSessionLoop()
                self.startRecording(
                    keyboardJobID: jobID,
                    styleOverride: handoff?.style,
                    copyToPasteboard: false,
                    targetDocument: handoff?.document
                )
                return
            }

            if let jobID = handoff?.jobID, !jobID.isEmpty {
                self.handoffNotice = String(localized: "Timed out")
            }

            do {
                try audio.startKeepalive()
                enableWarmSessionBookkeeping(preservingInterruptionSuspension: false)
                transition(capture: .idle)
                startKeyboardSessionLoop()
                publishKeyboardSnapshot()
            } catch {
                audio.deactivateSession()
                warmSessionRequiresLiveActivity = false
                transition(capture: .failed(
                    message: TimedMessage(
                        text: UserFacingError.message(for: error, context: .microphone),
                        at: now()
                    ),
                    retryableWithModelReady: false
                ))
                publishKeyboardSnapshot()
            }
        }
    }

    private func enableWarmSessionBookkeeping(preservingInterruptionSuspension: Bool = true) {
        let seconds = warmDuration.isFocus ? 86400 : (warmDuration.seconds ?? 900)
        let suspended = preservingInterruptionSuspension && warmSession.isSuspendedOnInterruption
        setWarmSession(.warm(expiresAt: now() + seconds, suspendedOnInterruption: suspended), remaining: seconds)
    }

    private func refreshWarmExpiry() {
        guard warmSession.isWarm, let expiry = warmDuration.expiry(from: now()) else { return }
        let seconds = expiry - now()
        setWarmSession(warmSession.refreshing(expiresAt: now() + seconds), remaining: seconds)
    }

    // MARK: - Capture & Generation-Scoped Transcription

    func startRecording(
        keyboardJobID: String? = nil,
        styleOverride: DictationStyle? = nil,
        copyToPasteboard: Bool = false,
        microphoneOverride: MicrophoneChoice? = nil,
        targetDocument: UUID? = nil,
        fallbackCopyIfKeyboardHidden: Bool = false,
        pressedAt: TimeInterval? = nil
    ) {
        guard !capture.isRecording else { return }
        if let keyboardJobID, keyboardJobID == capture.keyboardJobID {
            return
        }
        if keyboardJobID != nil {
            setKeyboardMessage(nil)
        }

        // Bumping generation invalidates any stale winding-down transcription task so it can never
        // overwrite our new capture's phase, job state, or temporary WAV file.
        jobGeneration &+= 1
        let captureGeneration = jobGeneration
        lastCompletedTranscript = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        let effectiveStyle = styleOverride ?? style
        let usesCleanup = cleanupSettings.isEnabled
        let usesCleanupV2 = cleanupV2Settings.isEnabled && cleanupV2.isAvailable
        let language = transcriptionLanguageID
        let preferences = pipelinePreferences(style: effectiveStyle, language: language)
        let sharesHeard = typingJournalSettings.isEnabled

        // A failed re-preparation left the previously loaded model ready; starting a dictation
        // with it dismisses that stale failure so finishing returns to `.ready`.
        if isModelReady, case .failed = modelState {
            modelState = .ready
        }
        transition(capture: .opening(generation: captureGeneration, keyboardJobID: keyboardJobID))
        copied = false
        recordingNotice = nil
        let tappedAt = DispatchTime.now().uptimeNanoseconds
        let startPath = audio.isKeepaliveRunning ? "warm" : "cold"

        func openCapture(granted: Bool) {
            guard self.jobGeneration == captureGeneration else { return }
            guard granted else {
                let message = String(localized: "Allow microphone access in Settings.")
                setKeyboardMessage(keyboardJobID != nil ? message : nil)
                transition(capture: .failed(
                    message: TimedMessage(text: message, at: now()),
                    retryableWithModelReady: false
                ))
                publishKeyboardSnapshot()
                return
            }

            // A durable folder, never the temporary one, with its note written before the
            // first audio: a recording iOS ends mid-way is found again at the next launch.
            // Without either, the microphone never opens: nothing is recorded that couldn't
            // be recovered.
            let captureURL: URL
            do {
                initialSharing = sharingAtStart?()
                captureURL = try recordings.makeURL(generation: captureGeneration)
                do {
                    try recordings.begin(captureURL, startedAt: now(), keyboardJobID: keyboardJobID)
                } catch {
                    recordings.settle(captureURL)
                    throw error
                }
            } catch {
                KeyboardProbeLog.shared.write("recording not prepared, microphone stays closed: \(error)")
                let message = Self.storageFailureMessage
                setKeyboardMessage(keyboardJobID != nil ? message : nil)
                transition(capture: .failed(
                    message: TimedMessage(text: message, at: now()),
                    retryableWithModelReady: isModelReady
                ))
                restoreAudioAfterCapture()
                publishKeyboardSnapshot()
                return
            }
            busyRecordingURLs.insert(captureURL)

            do {
                let activeAudio = try audio.beginCapture(
                    at: captureURL,
                    maxDuration: Self.maxCaptureDuration,
                    microphone: microphoneOverride ?? microphone,
                    lag: pressedAt.map { now() - $0 } ?? 0
                )
                guard self.jobGeneration == captureGeneration else {
                    activeAudio.stop()
                    recordings.settle(captureURL)
                    busyRecordingURLs.remove(captureURL)
                    return
                }

                let startedAt = now()
                let session = ActiveCaptureSession(
                    generation: captureGeneration,
                    capture: activeAudio,
                    startedAt: startedAt,
                    keyboardJobID: keyboardJobID,
                    preferences: preferences,
                    usesCleanup: usesCleanup,
                    usesCleanupV2: usesCleanupV2,
                    sharesHeard: sharesHeard,
                    copyToPasteboard: copyToPasteboard,
                    targetDocument: targetDocument,
                    fallbackCopyIfKeyboardHidden: fallbackCopyIfKeyboardHidden,
                    language: language
                )
                if warmSession.isSuspendedOnInterruption {
                    setWarmSession(warmSession.clearingInterruption())
                }
                refreshWarmExpiry()
                audioLevel = 0
                loudnessDB = -120
                recordingDuration = 0
                transition(capture: .recording(session))
                publishKeyboardSnapshot()
                let latencyMs = Double(DispatchTime.now().uptimeNanoseconds - tappedAt) / 1_000_000
                lastStartLatency = (path: startPath, milliseconds: latencyMs)
                KeyboardProbeLog.shared.write("\(startPath) start: tap -> recording in \(String(format: "%.1f", latencyMs)) ms")
                Task { @MainActor in
                    guard self.jobGeneration == captureGeneration, self.capture.isRecording else { return }
                    if usesCleanupV2 && effectiveStyle != .verbatim && SpeechLanguagePicker.isEnglish(language) {
                        cleanupV2.prepare()
                    } else {
                        CleanupTagger.prepareIfEnabled(style: effectiveStyle, language: language)
                    }
                    if isModelReady {
                        prewarmTranscriber()
                        startPauseTurbo(url: captureURL, hints: preferences.recognitionHints)
                    }
                }
                // The Action Button, Control Center, and Siri (the dictations that copy) get a
                // Live Activity. Any other dictation while Warm-Ready shows takes it over too,
                // so Warm-Ready's „Aus“ never stands beside a recording; it comes back after.
                if copyToPasteboard || microphoneOverride != nil || liveActivity.showsWarmReady
                    || warmSessionRequiresLiveActivity {
                    liveActivity.startRecording(startedAt: Date(timeIntervalSince1970: startedAt))
                }
                startMetering(for: captureGeneration)
                publishKeyboardSnapshot()
            } catch {
                recordings.settle(captureURL)
                busyRecordingURLs.remove(captureURL)
                let message = UserFacingError.message(for: error, context: .microphone)
                setKeyboardMessage(keyboardJobID != nil ? message : nil)
                transition(capture: .failed(
                    message: TimedMessage(text: message, at: now()),
                    retryableWithModelReady: isModelReady
                ))
                restoreAudioAfterCapture()
                publishKeyboardSnapshot()
            }
        }
        // Zero-Friction: with the microphone already allowed the capture opens in this same
        // run-loop turn; only a first-time permission prompt waits on an async hop.
        if audio.isKeepaliveRunning || audio.hasRecordPermission {
            openCapture(granted: true)
        } else {
            Task { openCapture(granted: await audio.requestPermission()) }
        }
    }

    private static let incompleteNotice = "Die Aufnahme war unvollständig. Das gesicherte Audio bleibt erhalten."
    /// The recordings folder or the recording's note couldn't be written: nothing was recorded.
    static let storageFailureMessage = "Aufnahme konnte nicht vorbereitet werden. Bitte freien Speicher prüfen."

    /// Returns where the recording is now; it stays in place if it can't be moved.
    private func keepIncomplete(_ url: URL) -> URL {
        guard var folder = try? recordings.resolvedIncompleteDirectory() else { return url }
        let kept = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
            try FileManager.default.moveItem(at: url, to: kept)
            recordings.moved(from: url, to: kept)
            return kept
        } catch {
            KeyboardProbeLog.shared.write("incomplete recording stays where it was recorded: \(error)")
            return url
        }
    }

    /// The pipeline's settings for a dictation in `language`.
    private func pipelinePreferences(style: DictationStyle, language: String) -> DictationPipeline.Preferences {
        DictationPipeline.Preferences.current(
            style: style,
            vocabulary: customVocabularySettings,
            corrections: learnedDictationCorrections(language),
            lowercase: lowercaseSettings,
            lists: listSettings,
            punctuation: punctuationSettings,
            numbers: numberSettings,
            hinglish: hinglishSettings,
            greeklish: greeklishSettings,
            period: periodSettings
        )
    }

    /// What becomes of a finished dictation's recording.
    private enum RecordingOutcome {
        /// Its text is saved, it held nothing, or it was cancelled: it goes (a partial one stays as audio only).
        case settle
        /// Its text isn't saved: it stays and is offered for recovery.
        case recover
    }

    /// `evenIfShort`: the recording ended by itself, so its length says nothing about what was meant to be said.
    func finishRecording(evenIfShort: Bool = false) {
        guard case .recording(let session) = capture else { return }
        // The keyboard's stop, or a recording that ended by itself: no longer a touch to confirm.
        clearProvisional()

        stopMetering()
        let finalDuration = max(recordingDuration, session.capture.currentTime)
        session.capture.stop()
        audioLevel = 0
        loudnessDB = -120

        let captureURL = session.capture.url
        let captureGeneration = session.generation
        let keyboardJobID = session.keyboardJobID
        let turbo = pauseTurbo
        pauseTurbo = nil
        let recordings = recordings

        transition(capture: .transcribing(generation: captureGeneration, keyboardJobID: keyboardJobID))
        liveActivity.markTranscribing(startedAt: Date(timeIntervalSince1970: session.startedAt))
        restoreAudioAfterCapture()
        publishKeyboardSnapshot()

        // A keyboard's dictation finishes with Hex in the background, and in One shot nothing
        // keeps Hex running once the microphone closes: iOS would suspend it mid-transcription
        // and the text would never reach the keyboard.
        let backgroundTime = keyboardJobID != nil ? BackgroundTime("Keyboard dictation") : nil

        transcriptionTask?.cancel()
        transcriptionTask = Task { [weak self] in
            let transcribeStarted = Date()
            let recording = await session.capture.finish()
            // Check partial-capture errors BEFORE applying the minimum-duration discard rule so a write failure
            // in the first 300 ms can never silently delete a recoverable recording.
            if !recording.isPartial && !(evenIfShort || finalDuration >= Self.minCaptureDuration) {
                turbo?.cancel()
                recordings.settle(captureURL)
                self?.busyRecordingURLs.remove(captureURL)
                backgroundTime?.end()
                guard let self, self.jobGeneration == captureGeneration, !Task.isCancelled else { return }
                self.recordingDuration = 0
                self.setKeyboardMessage(nil)
                self.transition(capture: .idle)
                self.liveActivity.endImmediately()
                self.publishKeyboardSnapshot()
                self.prepareDeferredLanguageIfNeeded()
                return
            }
            let audioURL = recording.isPartial ? (self?.keepIncomplete(captureURL) ?? captureURL) : captureURL
            let notice = recording.isPartial ? Self.incompleteNotice : nil
            // Kept unless this dictation's text is saved, it held nothing, or it was cancelled.
            var outcome = RecordingOutcome.recover
            defer {
                switch outcome {
                case .settle where recording.isPartial:
                    // A link that can't be saved keeps the note: recovery saves into the same entry and tries again.
                    try? recordings.release(
                        audioURL,
                        historyEntryID: DictationRecordings.historyEntryID(for: captureURL, keyboardJobID: keyboardJobID)
                    )
                case .settle:
                    recordings.settle(audioURL)
                case .recover:
                    recordings.markNeedsRecovery(audioURL, failedAttempt: true)
                }
                self?.busyRecordingURLs.remove(captureURL)
                if outcome == .recover { self?.reconcilePendingRecordings() }
                self?.releaseIdleSpeechModel()
                backgroundTime?.end()
            }
            if recording.isPartial { turbo?.cancel() }

            do {
                let rawText: String
                let resolvedLanguage: String
                let resolvedPreferences: DictationPipeline.Preferences
                if !recording.isPartial, let turbo, let stitched = await turbo.finish() {
                    rawText = stitched
                    resolvedLanguage = session.language
                    resolvedPreferences = session.preferences
                    KeyboardProbeLog.shared.write("turbo: \(turbo.piecesStarted) pieces, text \(Int(Date().timeIntervalSince(transcribeStarted) * 1000)) ms after stop")
                } else {
                    guard let self else { return }
                    if !self.isModelReady { try await self.waitUntilReady(timeoutSeconds: 15) }
                    guard self.isModelReady else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    resolvedLanguage = self.transcriptionLanguageID
                    resolvedPreferences = resolvedLanguage == session.language
                        ? session.preferences
                        : self.pipelinePreferences(style: session.preferences.style, language: resolvedLanguage)
                    rawText = try await self.transcriber.transcribe(
                        audioURL,
                        vocabulary: resolvedPreferences.recognitionHints
                    )
                }
                guard let self, self.jobGeneration == captureGeneration, !Task.isCancelled else {
                    // Cancelled, or replaced by a newer dictation.
                    if self != nil { outcome = .settle }
                    return
                }
                // The steps in-keyboard dictation runs too, plus Apple Intelligence's cleanup.
                let pipeline = DictationPipeline(
                    preferences: resolvedPreferences,
                    language: resolvedLanguage
                )
                let stages = await pipeline.run(
                    rawText,
                    cleanupOverride: session.usesCleanupV2 ? { spelled in
                        await self.cleanupV2.clean(
                            spelled,
                            protectedTerms: resolvedPreferences.recognitionHints
                        )
                    } : nil
                ) { tagged in
                    await self.cleanedTranscriptIfEnabled(tagged, session: session, language: resolvedLanguage)
                }
                let translated = stages.translated
                guard self.jobGeneration == captureGeneration, !Task.isCancelled else {
                    outcome = .settle
                    return
                }
                let formatted = stages.formatted
                self.recordingDuration = 0
                self.transcript = formatted
                self.lastCompletedTranscript = (captureGeneration, formatted)
                if formatted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Words heard but none left after the steps: the recording stays on offer.
                    outcome = EmptyCapture.cleanupEmptiedSpeech(heard: rawText, formatted: formatted, language: resolvedLanguage)
                        ? .recover : .settle
                } else {
                    // The recording goes only once its text is saved in Verlauf.
                    self.canShareCurrent = self.initialSharing?.locked == false && self.initialSharing == self.sharingAtStart?()
                    defer { self.canShareCurrent = false }
                    let saved = self.onDictationRecorded?(
                        formatted,
                        keyboardJobID == nil ? .app : .keyboard,
                        resolvedLanguage,
                        finalDuration,
                        DictationRecordings.historyEntryID(for: captureURL, keyboardJobID: keyboardJobID)
                    ) ?? true
                    outcome = saved ? .settle : .recover
                }
                if keyboardJobID == nil && !formatted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.keyboardBridge.recordSuccessfulDictation()
                }
                let keyboardHidden = keyboardJobID != nil && !self.keyboardBridge.isKeyboardShown()
                let copyForHiddenKeyboard = keyboardJobID != nil && session.fallbackCopyIfKeyboardHidden
                    && keyboardHidden
                let hasText = !formatted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                // Build 37 D1: a warm dictation that finished while the keyboard was hidden
                // keeps its text durably as a `KeyboardHeldDictation` (the 1-tap chip when the
                // keyboard returns, even after 30 s or an app relaunch) and shows the completion
                // stage in the Dynamic Island instead of vanishing with `endImmediately()`.
                // Within 30 s in the same field the app snapshot still auto-inserts as before.
                let finishedWarmWhileHidden = keyboardHidden
                    && !session.copyToPasteboard
                    && !copyForHiddenKeyboard
                    && hasText
                let dictationStages: DictationStages? = keyboardJobID != nil && TypingLogSettings().isEnabled
                    ? DictationStages(
                        engine: self.engineName,
                        language: self.transcriptionLanguage,
                        style: session.preferences.style.rawValue,
                        recordedMS: Int((finalDuration * 1000).rounded()),
                        transcribeMS: Int((Date().timeIntervalSince(transcribeStarted) * 1000).rounded()),
                        raw: rawText,
                        fixed: stages.fixed,
                        spelled: stages.spelled,
                        tagged: (CleanupTaggerSettings().cleans(session.preferences.style) || session.usesCleanupV2) && session.preferences.style != .verbatim ? stages.tagged : nil,
                        cleaned: session.usesCleanup && session.preferences.style != .verbatim ? stages.cleaned : nil,
                        translated: translated,
                        formatted: formatted
                    )
                    : nil
                if keyboardJobID != nil {
                    // A translation's words can't be compared with what was heard.
                    let learnedHeard = session.sharesHeard && translated == nil ? stages.heard : nil
                    let resultID = UUID().uuidString
                    self.keyboardResult = KeyboardResult(
                        id: resultID,
                        transcript: formatted,
                        heard: learnedHeard,
                        stages: dictationStages,
                        translationFailure: stages.translationFailure,
                        expiresAt: (copyForHiddenKeyboard || (session.fallbackCopyIfKeyboardHidden && session.targetDocument == nil))
                            ? self.now() : self.now() + Self.resultDeliveryTTL,
                        targetDocument: session.targetDocument
                    )
                    if finishedWarmWhileHidden {
                        self.keyboardBridge.heldDictation = KeyboardHeldDictation(
                            id: resultID,
                            text: formatted,
                            heard: learnedHeard,
                            document: session.targetDocument,
                            finishedAt: self.now(),
                            language: resolvedLanguage,
                            seconds: finalDuration,
                            stages: dictationStages,
                            translationFailure: stages.translationFailure
                        )
                    }
                    self.setKeyboardMessage(notice)
                }
                if finishedWarmWhileHidden {
                    self.liveActivity.finishReadyToPaste()
                } else if (session.copyToPasteboard || copyForHiddenKeyboard) && !formatted.isEmpty {
                    UIPasteboard.general.string = formatted
                    KeyboardClipboardTracker().markOwnedCopy()
                    self.copied = true
                    self.liveActivity.finishCopied()
                } else {
                    self.liveActivity.endImmediately()
                }
                self.recordingNotice = notice
                // Every finished dictation starts the warm session's time again (D-020).
                self.refreshWarmExpiry()
                self.warmTelemetry.noteDictation()
                self.transition(capture: .idle)
                self.publishKeyboardSnapshot()
                self.prepareDeferredLanguageIfNeeded()
            } catch {
                guard !Task.isCancelled, let self, self.jobGeneration == captureGeneration else {
                    // Cancelled, or replaced by a newer dictation.
                    if self != nil { outcome = .settle }
                    return
                }
                self.recordingDuration = 0
                self.liveActivity.endImmediately()
                // Nothing was said: end quietly, as a capture too short to hold a word does. A
                // technical cancellation (not the person's cancel, handled above) keeps the recording.
                if !recording.isPartial, EmptyCapture.deletesRecording(after: error, cancelledByUser: false) {
                    outcome = .settle
                    self.setKeyboardMessage(nil)
                    self.refreshWarmExpiry()
                    self.transition(capture: .idle)
                    self.publishKeyboardSnapshot()
                    return
                }
                let message = notice ?? UserFacingError.message(for: error, context: .transcription)
                self.setKeyboardMessage(keyboardJobID != nil ? message : nil)
                self.transition(capture: .failed(
                    message: TimedMessage(text: message, at: self.now()),
                    retryableWithModelReady: self.isModelReady
                ))
                self.publishKeyboardSnapshot()
                self.prepareDeferredLanguageIfNeeded()
            }
        }
    }

    /// The cleanup experiment's one pass, before formatting. Any failure keeps the raw text.
    private func cleanedTranscriptIfEnabled(
        _ rawText: String,
        session: ActiveCaptureSession,
        language: String? = nil
    ) async -> String {
        let effectiveLanguage = language ?? session.language
        guard session.usesCleanup,
              session.preferences.style != .verbatim,
              !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let cleaner,
              cleaner.isAvailable,
              cleaner.supports(language: effectiveLanguage) else {
            return rawText
        }
        return await cleaner.clean(rawText) ?? rawText
    }

    private func restoreAudioAfterCapture() {
        guard case .warm(let expiresAt, let suspended) = warmSession,
              warmDuration.keepsWarm,
              expiresAt - now() > 0 else {
            setWarmSession(.cold)
            audio.deactivateSession()
            return
        }
        // Leave an interruption-suspended warm session alone until `.interruptionEnded`
        // arrives: reactivating the audio session during a phone call fails and would
        // destroy the warm session before the resume guard ever runs.
        if suspended {
            audio.stopKeepalive()
            return
        }
        do {
            try audio.startKeepalive()
        } catch {
            setWarmSession(.cold)
            setKeyboardMessage(UserFacingError.message(for: error, context: .microphone))
            audio.deactivateSession()
        }
    }

    private func startMetering(for generation: UInt64) {
        stopMetering()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self,
                      case .recording(let session) = self.capture,
                      session.generation == generation else {
                    break
                }

                // Recorder readiness is a sample, not the capture's lifetime. A transient
                // false must not strand the app meter and keyboard heartbeat until Stop.
                // Completion/interruption callbacks and explicit Stop own capture teardown.
                guard session.capture.isRecording else {
                    try? await Task.sleep(for: .milliseconds(33))
                    continue
                }

                let db = session.capture.averagePowerDB()
                self.loudnessDB = db
                self.audioLevel = max(0, min(1, (db + 48) / 48))
                self.recordingDuration = session.capture.currentTime
                self.publishKeyboardSnapshot(minInterval: 0.10)

                if self.recordingDuration >= Self.maxCaptureDuration - 0.25 {
                    self.finishRecording()
                    return
                }

                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private func stopMetering() {
        meterTask?.cancel()
        meterTask = nil
    }

    // MARK: - Recovering recordings

    /// Finds recordings left without their text saved: a dictation whose transcription
    /// failed, or one iOS ended along with Tell. Runs at launch and on each return to Tell.
    func reconcilePendingRecordings() {
        // Keyboard recordings whose automatic retries paused (past a day) join this list, where
        // they are retried or discarded on the person's word; none is deleted for its age.
        let defaults = keyboardBridge.sharedDefaults
        for record in KeyboardInterruptedRecording.pausedForManualRecovery(now: now(), defaults: defaults) {
            recordings.adopt(record, defaults: defaults)
        }
        var busy = busyRecordingURLs
        if let url = capture.activeSession?.capture.url { busy.insert(url) }
        let found = fixtureRecoveries ?? recordings.reconcile(excluding: busy)
        if found != pendingRecoveries { pendingRecoveries = found }
    }

    /// Transcribes each recording left without its text and saves the text in Verlauf. One
    /// that fails again stays for the next try.
    func recoverPendingRecordings() async {
        guard !isRecoveringRecordings else { return }
        isRecoveringRecordings = true
        defer {
            isRecoveringRecordings = false
            reconcilePendingRecordings()
        }
        if !isModelReady {
            if preparationTask == nil, modelState != .preparing { prepareModel() }
            try? await waitUntilReady(timeoutSeconds: 30)
        }
        guard isModelReady else { return }
        for pending in pendingRecoveries where !busyRecordingURLs.contains(pending.url) {
            busyRecordingURLs.insert(pending.url)
            defer { busyRecordingURLs.remove(pending.url) }
            let keptAsAudio = pending.url.deletingLastPathComponent().standardizedFileURL
                == recordings.incompleteDirectory.standardizedFileURL
            do {
                let language = transcriptionLanguageID
                let preferences = pipelinePreferences(style: style, language: language)
                let raw = try await transcriber.transcribe(pending.url, vocabulary: preferences.recognitionHints)
                let text = await DictationPipeline(preferences: preferences, language: language).run(raw).formatted
                let saved = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || (onDictationRecorded?(
                        text,
                        pending.note.keyboardJobID == nil ? .app : .keyboard,
                        language,
                        WAVRepair.duration(of: pending.url),
                        pending.historyEntryID
                    ) ?? true)
                if saved {
                    settleRecovered(pending, keptAsAudio: keptAsAudio)
                } else {
                    recordings.markNeedsRecovery(pending.url, failedAttempt: true)
                }
            } catch {
                if EmptyCapture.deletesRecording(after: error, cancelledByUser: false) {
                    settleRecovered(pending, keptAsAudio: keptAsAudio)
                } else {
                    recordings.markNeedsRecovery(pending.url, failedAttempt: true)
                }
            }
        }
    }

    /// Its text is saved (or it held none): a kept partial keeps its audio linked to the entry, any other goes. A link
    /// that can't be saved keeps the note, so the recording stays pending and the next try saves into the same entry.
    private func settleRecovered(_ pending: DictationRecordings.Pending, keptAsAudio: Bool) {
        if keptAsAudio {
            try? recordings.release(pending.url, historyEntryID: pending.historyEntryID)
        } else {
            recordings.settle(pending.url)
        }
    }

    /// Deletes every recording left without its text, on the person's word.
    func discardPendingRecordings() {
        for pending in pendingRecoveries where !busyRecordingURLs.contains(pending.url) {
            recordings.settle(pending.url)
        }
        reconcilePendingRecordings()
    }

    // MARK: - Warm Session Loop & Snapshot Truth

    /// A keyboard's dictation is recording or transcribing: Hex reads its commands and
    /// heartbeats its snapshot until the text is in, warm session or not (One shot).
    private var keyboardJobInFlight: Bool {
        capture.keyboardJobID != nil
    }

    /// Reads the keyboard's commands and keeps its snapshot's heartbeat fresh, for a warm
    /// session and for any keyboard dictation in flight. The keyboard takes a job whose
    /// heartbeat stops as over (`KeyboardSnapshot.isOrphanedJob`).
    private func startKeyboardSessionLoop() {
        keyboardSessionTask?.cancel()
        keepaliveBackoff.reset()
        keyboardSessionTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.warmSession.isWarm || self.keyboardJobInFlight else { return }

                // Never expire an in-flight recording, accepted transcription, or active meeting mid-work.
                let meetingActive = self.isMeetingRecording?() ?? false
                if case .warm(let expiresAt, let suspended) = self.warmSession, !self.capture.isBusy, self.phase != .requestingPermission, !meetingActive {
                    // The keyboard's language switch writes the App Group; follow it.
                    self.followDictationLanguageSetting()
                    if self.warmDuration.isFocus {
                        let battery = self.batterySafety()
                        if battery.lowPower || (!battery.charging && battery.level >= 0 && battery.level < 0.20) {
                            KeyboardProbeLog.shared.write("focus warm session paused: battery safety")
                            self.endWarmSession(message: "Bereitschaft wegen Akku pausiert")
                            return
                        }
                        if !self.isDeviceLocked, expiresAt - self.now() < 23 * 3600 { self.refreshWarmExpiry() }
                    }
                    let remaining = (self.warmDuration.isFocus ? self.warmSession.expiresAt : expiresAt) - self.now()
                    if remaining <= 0 {
                        self.endWarmSession()
                        return
                    }
                    self.updateWarmSessionRemaining(remaining)
                    self.warmTelemetry.sample()

                    // Verify the keepalive engine is genuinely alive so we never publish a stuck "Ready".
                    if self.audio.isKeepaliveRunning {
                        self.keepaliveBackoff.noteRunning()
                    } else if self.phase == .ready && !suspended,
                              self.keepaliveBackoff.shouldRestart(at: self.now()) {
                        do {
                            try self.audio.startKeepalive()
                        } catch {
                            self.endWarmSession()
                            return
                        }
                    }
                }

                // The keyboard signals its commands; this catches one that was missed.
                self.consumeKeyboardCommand()
                if !self.capture.isRecording {
                    // A warm idle session only needs a fresh heartbeat about every 1.5 s: the
                    // bridge writes the tiny heartbeat file, not the full snapshot. An in-flight
                    // keyboard dictation keeps the faster 0.6 s beat for its orphan watchdog.
                    let heartbeatInterval: TimeInterval = self.keyboardJobInFlight ? 0.60 : 1.5
                    self.publishKeyboardSnapshot(minInterval: heartbeatInterval)
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func processPendingKeyboardCommandForTesting() {
        consumeKeyboardCommand()
        publishKeyboardSnapshot()
    }

    func updateRecordingDurationForTesting(_ duration: TimeInterval) {
        recordingDuration = duration
    }

    private func consumeKeyboardCommand() {
        guard let command = keyboardBridge.latestCommand(),
              command.id != lastKeyboardCommandID else { return }
        lastKeyboardCommandID = command.id

        // Ignore stale commands left in UserDefaults from >10s ago.
        guard now() - command.sentAt <= KeyboardLaunchRequest.handoffWindow else { return }

        switch command.kind {
        case .start:
            startKeyboardDictation(command, provisional: command.isProvisional)
        case .confirm:
            if capture.keyboardJobID == command.jobID {
                clearProvisional()
            } else {
                // The touch-down's start was missed (the keyboard sent both before Tell read
                // either): the confirmed start records now.
                startKeyboardDictation(command, provisional: false)
            }
        case .stop:
            guard capture.keyboardJobID == command.jobID else { return }
            switch capture {
            case .recording:
                finishRecording()
            case .opening:
                // Nothing was recorded yet. The new generation keeps the microphone from opening late.
                cancelCurrentJob()
            case .idle, .transcribing, .failed:
                break
            }
        case .cancel:
            guard capture.keyboardJobID == command.jobID else { return }
            cancelCurrentJob()
        }
    }

    /// A warm keyboard's dictation, bound to the field the keyboard is in: its text goes in by
    /// itself only there (`KeyboardSnapshot.canAutoInsert`).
    private func startKeyboardDictation(_ command: KeyboardCommand, provisional: Bool) {
        // A warm session whose microphone failed for the last dictation stays marked failed:
        // the keyboard's next Hex key is its Try again. Without this Hex ignored every
        // start until it was opened, while the keyboard kept sending them.
        guard phase == .ready || capture.allowsKeyboardRetry, capture.keyboardJobID == nil else { return }
        setStyle(command.style)
        startRecording(
            keyboardJobID: command.jobID,
            styleOverride: command.style,
            copyToPasteboard: false,
            targetDocument: command.document,
            pressedAt: command.pressedAt ?? command.sentAt
        )
        if provisional, capture.keyboardJobID == command.jobID {
            armProvisionalGuard(jobID: command.jobID)
        }
    }

    /// The keyboard opened the microphone at touch-down, before the touch became a tap or a
    /// hold. Its own 1.5 s wait dies with it, so Tell keeps the guard too: unless a confirm,
    /// stop or cancel arrives within `provisionalGrace`, the recording is dropped, and a
    /// keyboard that ended right after the touch never leaves Tell recording.
    private func armProvisionalGuard(jobID: String) {
        provisionalTask?.cancel()
        provisionalJobID = jobID
        let grace = provisionalGrace
        provisionalTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(grace))
            guard !Task.isCancelled, let self, self.provisionalJobID == jobID else { return }
            self.provisionalJobID = nil
            self.provisionalTask = nil
            guard self.capture.keyboardJobID == jobID else { return }
            KeyboardProbeLog.shared.write("touch-down recording never confirmed: dropped after \(grace) s")
            self.cancelCurrentJob()
        }
    }

    private func clearProvisional() {
        provisionalJobID = nil
        provisionalTask?.cancel()
        provisionalTask = nil
    }

    /// Whether the keyboard's touch-down recording still waits for its confirmation.
    var isAwaitingKeyboardConfirmation: Bool { provisionalJobID != nil }

    func publishKeyboardSnapshot(minInterval: TimeInterval = 0) {
        let currentTime = now()

        // Past its time to go in by itself the keyboard can still offer it as Paste dictation.
        if let result = keyboardResult, result.isOfferExpired(at: currentTime) {
            keyboardResult = nil
        }

        let state: KeyboardDictationState
        switch capture {
        case .recording(let session):
            // Hardware truth guard: only claim `.recording` while the recorder sample is live.
            state = session.capture.isRecording ? .recording : (warmSession.isWarm ? .ready : .offline)
        case .transcribing:
            state = .transcribing
        case .failed:
            state = .failed
        case .opening:
            state = (warmSession.isWarm && audio.isKeepaliveRunning) ? .starting : .offline
        case .idle:
            switch modelState {
            case .ready:
                state = (warmSession.isWarm && audio.isKeepaliveRunning) ? .ready : .offline
            case .failed:
                state = .failed
            case .required, .preparing:
                state = .offline
            }
        }

        let displayedMessage: TimedMessage?
        if let captureFailure = capture.failureMessage {
            displayedMessage = captureFailure
        } else if case .idle = capture, let modelFailure = modelState.failureMessage {
            displayedMessage = modelFailure
        } else {
            displayedMessage = keyboardMessage
        }

        let jobID = capture.keyboardJobID
        let signature = "\(state.rawValue)|\(jobID ?? "")|\(keyboardResult?.id ?? "")|\(displayedMessage?.text ?? "")"
        if minInterval > 0,
           signature == lastPublishedSnapshotSignature,
           currentTime - lastPublishedSnapshotAt < minInterval {
            return
        }
        lastPublishedSnapshotSignature = signature
        lastPublishedSnapshotAt = currentTime

        let effectiveHeartbeat: TimeInterval
        if state == .starting || state == .recording || state == .transcribing || (warmSession.isWarm && audio.isKeepaliveRunning) {
            effectiveHeartbeat = currentTime
        } else {
            effectiveHeartbeat = 0
        }

        keyboardBridge.publish(
            KeyboardSnapshot(
                state: state,
                heartbeat: effectiveHeartbeat,
                expiresAt: warmSession.expiresAt,
                recordingStartedAt: capture.activeSession?.startedAt,
                audioLevel: state == .recording ? audioLevel : 0,
                loudnessDB: state == .recording ? loudnessDB : nil,
                jobID: jobID,
                resultID: keyboardResult?.id,
                resultExpiresAt: keyboardResult?.expiresAt,
                transcript: keyboardResult?.transcript,
                message: displayedMessage?.text,
                heard: keyboardResult?.heard,
                stages: keyboardResult?.stages,
                translationFailure: keyboardResult?.translationFailure,
                messageAt: displayedMessage?.at,
                targetDocument: keyboardResult?.targetDocument
            )
        )
    }

    // MARK: - Audio Interruptions, Route Changes, & System Intents

    private func wireAudioCallbacks() {
        audio.onUnexpectedCaptureEnd = { [weak self] finishedURL, _ in
            guard let self,
                  case .recording(let session) = self.capture,
                  session.capture.url == finishedURL else {
                return
            }
            // A recorder that failed still wrote what came before: it is transcribed, and kept
            // if that fails (`CaptureResult.isPartial`).
            self.finishRecording(evenIfShort: true)
        }

        audio.onSystemEvent = { [weak self] event in
            self?.handleAudioSystemEvent(event)
        }
    }

    private func restartWarmKeepalive() {
        do {
            try audio.startKeepalive()
            publishKeyboardSnapshot()
        } catch {
            endWarmSession()
        }
    }

    func handleAudioSystemEvent(_ event: AudioSystemEvent) {
        if isMeetingRecording?() == true {
            onMeetingAudioSystemEvent?(event)
            // The microphone stopped for the warm session and a dictation beside the meeting too.
            switch event {
            case .interruptionBegan, .mediaServicesReset:
                if event == .interruptionBegan { setWarmSession(warmSession.suspendingForInterruption()) }
                audio.stopKeepalive()
                endInterruptedRecording()
            case .interruptionEnded:
                setWarmSession(warmSession.clearingInterruption())
            case .routeOldDeviceUnavailable, .routeNewDeviceAvailable:
                break
            }
            return
        }
        switch event {
        case .interruptionBegan:
            setWarmSession(warmSession.suspendingForInterruption())
            if case .recording(let session) = capture {
                // Save spoken audio if >= 300ms; otherwise cancel cleanly so "Listening" never sticks during a call.
                if max(recordingDuration, session.capture.currentTime) >= Self.minCaptureDuration {
                    audio.stopKeepalive()
                    finishRecording()
                } else {
                    cancelCurrentJob()
                    setKeyboardMessage(String(localized: "Interrupted"))
                }
            } else if case .opening = capture {
                cancelCurrentJob()
                setKeyboardMessage(String(localized: "Interrupted"))
            } else {
                audio.stopKeepalive()
            }
            publishKeyboardSnapshot()

        case .interruptionEnded(let shouldResume):
            guard warmSession.isSuspendedOnInterruption else { return }
            setWarmSession(warmSession.clearingInterruption())
            guard warmSession.isWarm, warmSession.remaining(at: now()) > 0 else {
                endWarmSession()
                return
            }
            switch capture {
            case .opening, .recording:
                publishKeyboardSnapshot()
                return
            case .idle, .transcribing, .failed:
                break
            }
            if shouldResume || UIApplication.shared.applicationState == .active {
                restartWarmKeepalive()
            } else {
                endWarmSession()
            }

        case .routeOldDeviceUnavailable(let lostInput):
            // Only end an active recording when its input device actually went away (not an
            // output-only A2DP disconnect such as AirPods removed while recording on built-in mic).
            if case .recording = capture {
                guard lostInput else { return }
                endInterruptedRecording()
            } else if warmSession.canRestartKeepalive && phase == .ready {
                restartWarmKeepalive()
            }

        case .routeNewDeviceAvailable:
            // A headset or car that just connected can take the input: the keepalive goes back
            // to the iPhone's microphone, on a fresh engine for the route's format.
            if warmSession.canRestartKeepalive && phase == .ready {
                try? audio.startKeepalive()
                publishKeyboardSnapshot()
            }

        case .mediaServicesReset:
            if case .recording = capture {
                endInterruptedRecording()
            } else if case .opening = capture {
                cancelCurrentJob()
            } else if warmSession.canRestartKeepalive {
                restartWarmKeepalive()
            }
        }
    }

    /// Keeps what was said; a recording too short to hold a word is dropped.
    private func endInterruptedRecording() {
        guard case .recording(let session) = capture else { return }
        if max(recordingDuration, session.capture.currentTime) >= Self.minCaptureDuration {
            finishRecording()
        } else {
            cancelCurrentJob()
        }
    }

    private func wireSystemIntentBus() {
        Task {
            await HexSystemCommandBus.shared.register { [weak self] command in
                guard let self else { return nil }
                return await self.performSystemCommand(command)
            }
        }
    }

    func performSystemCommand(_ command: HexSystemCommand) async -> String? {
        switch command {
        case .toggleDictation:
            if case .opening = capture {
                cancelCurrentJob()
                return ""
            }
            if capture.isRecording {
                return await stopSystemDictation()
            }
            followDictationLanguageSetting()
            guard !capture.isBusy, phase != .requestingPermission else { return nil }
            if !isModelReady && preparationTask == nil { prepareModel() }
            let keyboardOpen = keyboardBridge.isKeyboardShown()
            let keyboardJobID = keyboardOpen ? UUID().uuidString : nil
            if warmDuration.keepsWarm { enableWarmSessionBookkeeping() }
            startRecording(keyboardJobID: keyboardJobID, copyToPasteboard: !keyboardOpen,
                           microphoneOverride: .iPhone,
                           targetDocument: keyboardOpen ? keyboardBridge.activeDocumentID : nil,
                           fallbackCopyIfKeyboardHidden: keyboardOpen)
            if keyboardOpen || warmDuration.keepsWarm { startKeyboardSessionLoop() }
            // Do not let iOS suspend the intent before microphone activation.
            let startedGeneration = jobGeneration
            while case .opening(let generation, _) = capture, generation == startedGeneration {
                if Task.isCancelled {
                    cancelCurrentJob()
                    return ""
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            if Task.isCancelled, case .opening(let generation, _) = capture, generation == startedGeneration {
                cancelCurrentJob()
                return ""
            }
            // The microphone never opened (no access, the model failed): the intent says so (Build 22 P1).
            if !capture.isRecording, jobGeneration == startedGeneration, isFailedPhase { return nil }
            return ""

        case .stopDictation:
            if case .opening = capture {
                cancelCurrentJob()
                return ""
            }
            return await stopSystemDictation()

        case .cancelDictation:
            cancelCurrentJob()
            return nil

        case .endWarmSession:
            // 1-tap „Aus“ on the Warm-Ready Live Activity.
            if keyboardSessionEnabled { endWarmSession() } else { endStaleLiveActivities() }
            return nil

        case .warmSession:
            // „Tell bereit halten“ (Shortcut, automation, Control Center): starts the warm
            // session, or gives a running one its full time again. The default 15-minute
            // inactivity timeout is extended by every dictation and ends the session on its own.
            if warmDuration == .off {
                setWarmDuration(.fifteenMinutes)
            }
            warmSessionRequiresLiveActivity = true
            requestWarmSession()
            // Started in the background, the intent runs until the keepalive does, so iOS
            // doesn't suspend Tell before the microphone is open.
            await waitUntilWarm(timeout: .seconds(10))
            let result = Self.warmIntentResult(
                isWarm: warmSession.isWarm,
                keepaliveRunning: audio.isKeepaliveRunning,
                failed: isFailedPhase
            )
            if result == nil { warmSessionRequiresLiveActivity = false }
            return result
        }
    }

    /// „Tell bereit halten“ succeeds only when the microphone keepalive really runs once the wait is over; ten
    /// seconds without an error but without a running keepalive is a failure (the intent then throws in German).
    nonisolated static func warmIntentResult(isWarm: Bool, keepaliveRunning: Bool, failed: Bool) -> String? {
        !failed && isWarm && keepaliveRunning ? "" : nil
    }

    private var isFailedPhase: Bool {
        if case .failed = phase { return true }
        return false
    }

    private func waitUntilWarm(timeout: Duration) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline, !(warmSession.isWarm && audio.isKeepaliveRunning), !isFailedPhase {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The model is loaded and waiting by the time the recording is done.
    private func prewarmTranscriber() {
        let active = transcriber
        Task { await active.prewarm() }
    }

    private func startPauseTurbo(url: URL, hints: [String]) {
        guard TellPauseTurbo.isAllowed(engine: engine) else { return }
        let active = transcriber
        let turbo = TellPauseTurbo(source: url) { piece in
            try await active.transcribe(piece, vocabulary: hints)
        }
        turbo.start()
        pauseTurbo = turbo
    }

    private func stopSystemDictation() async -> String {
        guard let generation = capture.activeSession?.generation else { return "" }
        finishRecording()
        if let task = transcriptionTask { await task.value }
        guard lastCompletedTranscript?.generation == generation else { return "" }
        return lastCompletedTranscript?.text ?? ""
    }

    private func waitUntilReady(timeoutSeconds: TimeInterval) async throws {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        while !isModelReady && modelState == .preparing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        if !isModelReady && modelState == .preparing {
            try Task.checkCancellation()
            let silentFor = ContinuousClock.now - preparationChangedAt
            let stalledLimit = preparationReported
                ? preparationLimits.stall
                : min(preparationLimits.firstReport, .seconds(timeoutSeconds))
            if silentFor >= stalledLimit {
                endStalledPreparation()
            }
        }
    }
}

/// Background time from iOS while Hex finishes a keyboard's dictation, ended when it's done
/// or when iOS asks for it back.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
