import Combine
import SwiftUI
import UIKit

/// Which dictation starts when a finger lands on Dictate or the Hex key.
/// Every surface (dictation bar, full keyboard, selection dictation, auto-start, touch-down
/// arming) switches on this single resolution.
nonisolated enum DictationRoute: Equatable, Sendable {
    /// Full Access is off: the keyboard says where to turn it on.
    case setUp
    /// Full Access is on, but Tell's speech model isn't installed yet and the keyboard can't
    /// dictate by itself: the keyboard says to finish setting up Tell (`KeyboardDictationBlock`).
    case needsModel
    /// Hex's warm session takes the dictation (including warm retry after a failure).
    case warm
    /// In-keyboard dictation (iOS 26+) runs in the keyboard's own process.
    case inKeyboard
    /// In-keyboard dictation can't take it, so it needs Tell. The reason says why (`memory`,
    /// `speechModel`), or is nil where in-keyboard dictation isn't supported. The keyboard says
    /// so (`KeyboardDictationBlock`) and opens nothing.
    case opensHex(KeyboardSelfDictation.Reason?)

    static func resolve(
        hasFullAccess: Bool,
        isModelInstalled: Bool,
        isWarmAvailable: Bool,
        localAvailable: Bool,
        opensHexReason: KeyboardSelfDictation.Reason?,
        isLocalCaptureActive: Bool = false
    ) -> DictationRoute {
        guard hasFullAccess else { return .setUp }
        // Build 36: a local WebKit capture that is already running is binding. Never switch it
        // to the warm session or discard it mid-dictation.
        if isLocalCaptureActive { return .inKeyboard }
        // In-keyboard dictation uses the keyboard's own speech model, not Hex's, so it still
        // dictates while Hex's isn't installed (a first download, Continue without a model, a
        // failed preparation), as 1.0.4 did. A warm session needs Hex's model.
        guard isModelInstalled else { return localAvailable ? .inKeyboard : .needsModel }
        // Build 36: an active, healthy background warm session (`Tell bereit halten`) takes the
        // dictation in place over its native stereo session — no WebKit microphone, no music pause.
        // With the warm session off, the local WebKit cold start stays exactly as before.
        if isWarmAvailable { return .warm }
        if localAvailable { return .inKeyboard }
        // Never opens Tell (App Review 4.4.1): the keyboard only says where to dictate.
        return .opensHex(opensHexReason)
    }

    /// Build 36 alias for callers that name the healthy background warm session explicitly.
    static func resolve(
        hasFullAccess: Bool,
        isModelInstalled: Bool,
        isWarmSessionActive: Bool,
        localAvailable: Bool,
        opensHexReason: KeyboardSelfDictation.Reason?,
        isLocalCaptureActive: Bool = false
    ) -> DictationRoute {
        resolve(
            hasFullAccess: hasFullAccess,
            isModelInstalled: isModelInstalled,
            isWarmAvailable: isWarmSessionActive,
            localAvailable: localAvailable,
            opensHexReason: opensHexReason,
            isLocalCaptureActive: isLocalCaptureActive
        )
    }

    /// Whether dictation starts without leaving the host app (warm session or in-keyboard).
    var dictatesInPlace: Bool {
        self == .warm || self == .inKeyboard
    }
}

extension KeyboardSnapshot {
    /// Build 36: a live, healthy background warm session (`Tell bereit halten`): fresh heartbeat,
    /// ready state and unexpired timeout. A local keyboard snapshot or a stale recording is not one.
    func isWarmSessionActive(at now: TimeInterval) -> Bool {
        let heartbeatFresh = heartbeat > 0 && now - heartbeat < 3.0
        return heartbeatFresh && state == .ready && expiresAt > now
    }

    /// Build 37 P0 (`test52`): a warm dictation may start or confirm while the warm session is
    /// idle and healthy, OR while the touch-down's provisional `.start` has already made Tell
    /// record `armedJobID` (`.starting` / `.recording`, or `.ready` before it picks the start up).
    /// The running provisional recording is ours and must be confirmed instead of abandoned.
    func canConfirmOrStartWarm(armedJobID: String?, at now: TimeInterval) -> Bool {
        if isWarmSessionActive(at: now) { return true }
        guard let armedJobID,
              jobID == armedJobID,
              isAvailable(at: now) else { return false }
        return state == .starting || state == .recording || state == .ready
    }

    /// The command a committed warm dictation sends: `.confirm` keeps the touch-down's
    /// provisional recording, `.start` opens one; nil when no warm session can take it.
    func warmDictationCommand(armedJobID: String?, at now: TimeInterval) -> KeyboardCommandKind? {
        guard canConfirmOrStartWarm(armedJobID: armedJobID, at: now) else { return nil }
        return armedJobID == nil ? .start : .confirm
    }

    /// Whether this snapshot is the live job `jobID` of a warm dictation (starting, recording,
    /// transcribing or its ready heartbeat). Keeps the warm route while our own warm job runs.
    func isWarmDictationActive(jobID: String?, at now: TimeInterval) -> Bool {
        guard let jobID, self.jobID == jobID, isAvailable(at: now) else { return false }
        return state == .starting || state == .recording || state == .transcribing || state == .ready
    }

    /// Whether the keyboard must treat the warm route as active: either the healthy ready warm
    /// session or a warm dictation it started for `armedJobID`/`activeJobID` that is still running.
    /// Build 37 D1: a fresh keyboard instance (after closing the keyboard or switching apps)
    /// can also re-attach to an available `.starting`/`.recording`/`.transcribing` warm job
    /// even though it has no local `armedJobID`/`activeJobID` yet.
    func isWarmActiveForKeyboard(armedJobID: String?, activeJobID: String?, at now: TimeInterval) -> Bool {
        if isWarmSessionActive(at: now) { return true }
        if isWarmDictationActive(jobID: activeJobID ?? armedJobID, at: now) { return true }
        return reattachableWarmJobID(at: now) != nil
    }

    /// The running warm job a fresh keyboard instance should adopt so its route stays `.warm`
    /// instead of falling back to a local `WKWebView` capture while Tell still records or
    /// transcribes it in the background.
    func reattachableWarmJobID(at now: TimeInterval) -> String? {
        guard isAvailable(at: now),
              state == .starting || state == .recording || state == .transcribing,
              let jobID, !jobID.isEmpty else { return nil }
        return jobID
    }
}

/// Why a dictation tap can't dictate where you are. Both keyboards say so in one line that tells
/// the person to open Tell themselves: a keyboard must not open another app (App Review 4.4.1).
nonisolated enum KeyboardDictationBlock: Equatable, Sendable {
    /// The keyboard couldn't get this language's speech model (BCP 47) twice in a row; Tell
    /// downloads it (`LanguageSettings.keyboardNeedsHex`).
    case speechModel(language: String)
    /// Apple has no speech model for this language on this iPhone, so Tell can't help either
    /// (`LanguageSettings.keyboardLanguageUnavailable`).
    case languageUnavailable(language: String)
    /// Less memory left than a dictation needs to start (`KeyboardLocalDictation.hasMemoryToStart`).
    /// Dictate works again by itself once there is.
    case memory
    /// Lockdown Mode leaves the keyboard without a microphone (`KeyboardCaptureAvailability`).
    /// Tell itself still dictates.
    case webCapture
    /// Tell's own speech model isn't set up, and the keyboard can't dictate by itself.
    case setUp
    /// Before iOS 26 the keyboard can't dictate by itself.
    case inTell

    var line: String {
        switch self {
        case .speechModel(let language):
            String(localized: "Open Tell to download \(SpeechModelUnavailable.interfaceName(language)) for dictation")
        case .languageUnavailable(let language):
            String(localized: "\(SpeechModelUnavailable.interfaceName(language)) isn't available on this iPhone yet")
        case .memory:
            String(localized: "Not enough memory here. Open Tell and dictate there")
        case .webCapture:
            String(localized: "Lockdown Mode blocks dictation here. Open Tell and dictate there")
        case .setUp:
            String(localized: "Open Tell on your Home Screen and finish setting up")
        case .inTell:
            String(localized: "Open Tell on your Home Screen to dictate")
        }
    }

    /// What a dictation tap on `route` says instead of dictating, or nil where it dictates or asks
    /// for Full Access. `language` is the one dictation uses, for the speech model's line.
    static func resolve(route: DictationRoute, language: String?) -> KeyboardDictationBlock? {
        switch route {
        case .setUp, .warm, .inKeyboard:
            nil
        case .needsModel:
            .setUp
        case .opensHex(.speechModel):
            .speechModel(language: language ?? "en-US")
        case .opensHex(.languageUnavailable):
            .languageUnavailable(language: language ?? "en-US")
        case .opensHex(.memory):
            .memory
        case .opensHex(.webCapture):
            .webCapture
        case .opensHex(.openedHex), .opensHex(nil):
            .inTell
        }
    }
}

/// The dictation bar's state: its phase, the style and language trays, the message and
/// transcript, and the clock the surface reads. Kept beside the surface view.
@MainActor
final class KeyboardViewModel: ObservableObject {
    enum PickerTray: Equatable {
        case none
        case style
        case language
        /// More languages…: every other language Apple Speech has, in place of the keys.
        case moreLanguages
    }

    enum StagePhase: Equatable {
        case idle
        case starting
        case recording
        case transcribing
        case failed
    }

    /// Mutually exclusive status shown in the dictation bar's leading slot and read by the full
    /// keyboard's strip for failures.
    enum StatusSlot: Equatable {
        case none
        case noAccess
        case starting
        case recording
        case message(String, isFailure: Bool)
        case translationNote(TranslationFailure)
        /// A dictation tap couldn't dictate here: why, and ✕.
        case dictationBlock(KeyboardDictationBlock)
        case warm
    }

    struct PendingCommand: Equatable {
        let kind: KeyboardCommandKind
        let jobID: String
        let sentAt: TimeInterval
    }

    static let commandAckTimeout: TimeInterval = 1.6

    let clock = KeyboardClockModel()
    /// The words so far while the keyboard records with live words on (`LiveDictationPreviewHost`).
    let liveText = LiveDictationText()

    @Published var hasFullAccess = true
    @Published var needsGlobeKey = true
    /// The bar's return key for the field's type, as the full keyboard's, and whether it's on.
    @Published var returnKey = ReturnKeyStyle(.default)
    @Published var returnKeyEnabled = true
    @Published var isModelInstalled = false
    @Published private(set) var isWarmAvailable = false
    /// Build 36: active, healthy warm session from the app snapshot (`Tell bereit halten`).
    @Published private(set) var isWarmSessionActive = false
    /// Build 36: a local WebKit capture is already running or transcribing.
    @Published private(set) var isLocalCaptureActive = false
    /// Route fixed at the touch-down on Dictate/the Hex key, so a warm transition mid-press can
    /// never change the gesture's target or discard a running local capture.
    private var pressedRoute: DictationRoute?
    @Published private(set) var stagePhase: StagePhase = .idle
    @Published private(set) var statusMessage: String?
    /// Why Dictate needs Tell when in-keyboard dictation can't take it, fed by `KeyboardViewController`.
    var opensHexReason: KeyboardSelfDictation.Reason?

    /// The single precedence table for what happens when a finger lands to dictate.
    var route: DictationRoute {
        if let pressedRoute { return pressedRoute }
        return DictationRoute.resolve(
            hasFullAccess: hasFullAccess,
            isModelInstalled: isModelInstalled,
            isWarmAvailable: isWarmSessionActive,
            localAvailable: onLocalDictateTap != nil,
            opensHexReason: opensHexReason,
            isLocalCaptureActive: isLocalCaptureActive
        )
    }

    /// Fixes the route for the current touch-down: exactly one route per key press.
    func lockRouteForPress() {
        pressedRoute = route
    }

    func unlockRouteAfterPress() {
        pressedRoute = nil
    }

    /// A tap on Dictate or the Hex key records through Hex's warm session (including retrying
    /// after a warm-session failure).
    var dictatesThroughHex: Bool {
        route == .warm
    }

    /// Push-to-talk is available when idle or after a failure and dictation stays in-place.
    var canPushToTalk: Bool {
        route.dictatesInPlace && (stagePhase == .idle || stagePhase == .failed)
    }

    /// Single mutually exclusive status for the leading bar slot and full-keyboard failure strip.
    var statusSlot: StatusSlot {
        guard hasFullAccess else { return .noAccess }
        switch stagePhase {
        case .starting:
            return .starting
        case .recording:
            return .recording
        case .transcribing:
            return .none
        case .failed:
            if let dictationBlock { return .dictationBlock(dictationBlock) }
            if let statusMessage { return .message(statusMessage, isFailure: true) }
            if let translationNote { return .translationNote(translationNote) }
            return isWarmAvailable ? .warm : .none
        case .idle:
            if let dictationBlock { return .dictationBlock(dictationBlock) }
            if let translationNote { return .translationNote(translationNote) }
            if let statusMessage { return .message(statusMessage, isFailure: false) }
            if let stoppedNote { return .message("\(stoppedNote.title). \(stoppedNote.detail)", isFailure: false) }
            return isWarmAvailable ? .warm : .none
        }
    }

    /// What both keyboards say beside Paste dictation while `offeredDictationStoppedAfter` shows.
    var stoppedNote: (title: String, detail: String)? {
        guard hasFullAccess, offeredDictation != nil, let offeredDictationStoppedAfter else { return nil }
        return KeyboardInterruptedRecording.note(stoppedAfter: offeredDictationStoppedAfter)
    }

    /// What the last dictation tap said instead of dictating (`KeyboardDictationBlock`), for
    /// `dictationBlockDuration` or until its ✕ or a route that dictates here.
    @Published private(set) var dictationBlock: KeyboardDictationBlock?
    private var dictationBlockWork: Task<Void, Never>?
    static let dictationBlockDuration: Duration = .seconds(8)

    /// The line a dictation tap shows on this route instead of dictating.
    var routeDictationBlock: KeyboardDictationBlock? {
        KeyboardDictationBlock.resolve(route: route, language: effectiveLanguage)
    }

    /// Dictate, the Hex key or the bar's Hex mark where the route can't dictate in place.
    func dictateWhereUnavailable() {
        if let block = routeDictationBlock { showDictationBlock(block) }
    }

    func showDictationBlock(_ block: KeyboardDictationBlock) {
        dictationBlockWork?.cancel()
        dictationBlock = block
        UIAccessibility.post(notification: .announcement, argument: block.line)
        dictationBlockWork = Task { [weak self] in
            try? await Task.sleep(for: Self.dictationBlockDuration)
            guard !Task.isCancelled else { return }
            self?.dictationBlock = nil
        }
    }

    func dismissDictationBlock() {
        dictationBlockWork?.cancel()
        dictationBlockWork = nil
        if dictationBlock != nil { dictationBlock = nil }
    }

    /// In-keyboard dictation came or went: dictating here again puts the line away, and losing
    /// the speech model at a dictation (the second time in a row) says so as a tap would.
    func localDictationChanged(available: Bool, was: Bool?, reason: KeyboardSelfDictation.Reason?) {
        if available { return dismissDictationBlock() }
        if was == true, reason == .speechModel, let block = routeDictationBlock { showDictationBlock(block) }
    }

    func showStoppedNote(_ stoppedAfter: TimeInterval?) {
        stoppedNoteWork?.cancel()
        offeredDictationStoppedAfter = stoppedAfter
        guard stoppedAfter != nil else { return }
        stoppedNoteWork = Task { [weak self] in
            try? await Task.sleep(for: Self.stoppedNoteDuration)
            guard !Task.isCancelled else { return }
            self?.offeredDictationStoppedAfter = nil
        }
    }

    /// The stopped notice's ✕, or typing: the note goes at once. An offered dictation stays
    /// where it is (Paste dictation), and the recording stays in the history either way.
    func dismissStoppedNote() {
        stoppedNoteWork?.cancel()
        stoppedNoteWork = nil
        guard offeredDictationStoppedAfter != nil else { return }
        offeredDictationStoppedAfter = nil
    }

    /// Failure message shown consistently by both the dictation bar and the full keyboard.
    var failureMessage: String? {
        if case .message(let text, isFailure: true) = statusSlot { return text }
        return nil
    }
    @Published var style: DictationStyle = .polished
    @Published var activeTray: PickerTray = .none
    /// Settings › Dictation language (nil for Automatic), what Automatic resolves to, and the
    /// languages the keyboard's quick switch offers. Empty choices hide the switch.
    @Published var dictationLanguage: String?
    @Published var automaticLanguage: String?
    @Published var languageChoices: [String] = []
    /// Every other language Apple Speech has, for More languages… (`DictationLanguageSwitch.more`).
    @Published var moreLanguages: [String] = []
    /// The language a long press on its chip offered to remove: Remove shows beside it.
    @Published var removingLanguage: String?
    /// Translate what I say's target (BCP 47) while it is on, else nil.
    @Published var translationTarget: String?
    /// The last dictation went in as spoken while Translate what I say was on: both keyboards
    /// say so for a few seconds, with the fix.
    @Published var translationNote: TranslationFailure?
    /// A short "DE"/"EN" badge on the space bar after a quick space-bar language swipe.
    @Published private(set) var spaceLanguageHint: String?
    private var spaceLanguageHintWork: Task<Void, Never>?
    /// Translate what I say's target whether it is on or off, for the keyboards' Translate to
    /// <language> switch; nil hides the switch (no Apple translation before iOS 26).
    @Published var translationLanguage: String?
    /// The targets the full keyboard's Hex key menu offers (`DictationTranslationSettings.targetChoices`).
    @Published var translationTargetChoices: [String] = []
    /// The dictation bar's emoji key: Settings › Keyboard › Emoji, in a field that takes emoji.
    @Published var showsEmojiKey = true
    /// A finished dictation the keyboard didn't insert by itself (it missed its moment, or
    /// the keyboard came back in another field): the full keyboard's strip and the dictation
    /// bar's top row offer it, which calls `onPasteDictation`.
    @Published var offeredDictation: String?
    /// True while an offered dictation is the keyboard's own but came from a different field
    /// and is still fresh (`KeyboardHeldDictation`): the offer says "Insert last dictation"
    /// with ✕, not the plain "Paste dictation".
    @Published private(set) var offeredDictationIsHeld = false
    /// Where an offered dictation stopped when the keyboard closed during it, said beside
    /// Paste dictation for a few seconds (`showStoppedNote`).
    @Published private(set) var offeredDictationStoppedAfter: TimeInterval?
    private var stoppedNoteWork: Task<Void, Never>?
    static let stoppedNoteDuration: Duration = .seconds(8)

    /// A leftover recording from an earlier keyboard is being transcribed right now
    /// (`KeyboardLocalDictation`): both keyboards show "Transcribing…" so reopening doesn't
    /// look like an empty idle bar.
    @Published private(set) var isRecoveringLeftRecording = false

    /// "Transcribing…" while a leftover recording is recovered or a dictation is still
    /// being transcribed, so reopening doesn't look like an empty idle bar.
    var recoveryStatusText: String? {
        hasFullAccess && (isRecoveringLeftRecording || stagePhase == .transcribing)
            ? String(localized: "Transcribing…")
            : nil
    }

    func setRecoveringLeftRecording(_ active: Bool) {
        if isRecoveringLeftRecording != active { isRecoveringLeftRecording = active }
    }

    /// Shows or clears an offered dictation with its kind; a held dictation is the keyboard's
    /// fresh leftover from another field and gets the "Insert last dictation" chip with ✕.
    func setOfferedDictation(_ text: String?, isHeld: Bool = false) {
        let held = text != nil && isHeld
        if offeredDictation != text { offeredDictation = text }
        if offeredDictationIsHeld != held { offeredDictationIsHeld = held }
    }

    /// Tapped ✕, typed elsewhere, or started a new dictation: the offer goes away cleanly.
    func dismissOfferedDictation() {
        if offeredDictation != nil { offeredDictation = nil }
        if offeredDictationIsHeld { offeredDictationIsHeld = false }
        showStoppedNote(nil)
    }

    // Non-published live telemetry read directly by `TellVoiceWaveView` / button tap handlers
    // so 25–30 Hz polling never invalidates SwiftUI views mid-spring.
    var liveLoudnessDB: Float = -62.0
    var currentTimestamp: TimeInterval = Date().timeIntervalSince1970
    private(set) var currentSnapshot: KeyboardSnapshot = .offline
    private(set) var pendingCommand: PendingCommand?

    var onDictateTap: (() -> Void)?
    var onLocalDictateTap: (() -> Void)?
    /// The finger landed on the full keyboard's Hex key (wall clock), before it is a tap,
    /// a hold or a slide.
    var onHexKeyPress: ((TimeInterval) -> Void)?
    /// That press became a slide (the style menu) or was cancelled before it was a tap or a hold.
    var onHexKeyAbandon: (() -> Void)?
    var onStopTap: (() -> Void)?
    var onCancelTap: (() -> Void)?
    let cancelConfirmation = CancelConfirmation()

    @discardableResult
    func cancelTapped(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        if currentSnapshot.state == .recording, let start = currentSnapshot.recordingStartedAt,
           !cancelConfirmation.shouldCancel(startedAt: start, now: now) {
            return false
        }
        onCancelTap?()
        return true
    }

    func stopTapped() {
        cancelConfirmation.reset()
        onStopTap?()
    }

    /// Seconds left while the keyboard keeps the microphone open after a dictation
    /// (`KeyboardMicHold`), nil when it doesn't.
    @Published private(set) var micHoldSecondsLeft: Int?
    /// ✕ on the open microphone's notice, or typing: close it now.
    var onEndMicHold: ((String) -> Void)?

    func setMicHoldSecondsLeft(_ seconds: Int?) {
        if micHoldSecondsLeft != seconds { micHoldSecondsLeft = seconds }
    }
    var onStyleSelected: ((DictationStyle) -> Void)?
    /// A language picked in the keyboard's switch; nil is Automatic.
    var onLanguageSelected: ((String?) -> Void)?

    /// A short horizontal swipe (< 350 ms) along the space bar: switches only the dictation
    /// language between German and English, never the keys' layout.
    @discardableResult
    func swipeDictationLanguage(by step: Int) -> String? {
        guard hasFullAccess else { return nil }
        let supported = languageChoices + moreLanguages
        let target = SpaceLanguageSwipe.nextLanguage(from: effectiveLanguage, step: step, supported: supported)
        onLanguageSelected?(target)
        if dictationLanguage != target { dictationLanguage = target }
        let hint = SpaceLanguageSwipe.badge(for: target)
        showSpaceLanguageHint(hint)
        return target
    }

    func showSpaceLanguageHint(_ hint: String) {
        spaceLanguageHint = hint
        spaceLanguageHintWork?.cancel()
        spaceLanguageHintWork = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.3))
            guard !Task.isCancelled else { return }
            self?.spaceLanguageHint = nil
        }
    }
    /// A language taken off the keyboard's switch (a long press on it, then Remove).
    var onLanguageRemoved: ((String) -> Void)?
    /// Translate to <language> switched on (true) or off where you dictate.
    var onTranslationToggled: ((Bool) -> Void)?
    /// A target picked in the Hex key menu; it also turns translation on.
    var onTranslationTargetSelected: ((String) -> Void)?
    var onSpace: (() -> Void)?
    /// The dictation bar's space bar slid as a trackpad: move the cursor by this many characters.
    var onMoveCursor: ((Int) -> Void)?
    /// A trackpad step or a long press that opened Remove, for the selection haptic.
    var onSelectionStep: (() -> Void)?
    /// A punctuation key on the dictation bar.
    var onInsertText: ((String) -> Void)?
    /// The dictation bar's emoji key: the full keyboard's emoji panel opens in its place.
    var onEmojiTap: (() -> Void)?
    var onDelete: (() -> Void)?
    var onReturn: (() -> Void)?
    /// The translation note's ✕.
    var onDismissTranslationNote: (() -> Void)?
    var onPasteDictation: (() -> Void)?
    /// ✕ on the "Insert last dictation" offer: drop the held dictation and clear the chip.
    var onDismissOfferedDictation: (() -> Void)?
    /// Long press on the Tell mark / Hex key: load and show the last saved dictations.
    var onShowRecentDictations: (() -> Void)?
    /// One tap on a recent dictation: insert it into the current field right away.
    var onRecentDictationSelected: ((TellHistoryEntry) -> Void)?
    @Published private(set) var recentDictations: [TellHistoryEntry] = []
    @Published private(set) var showsRecentDictations = false

    func presentRecentDictations(_ entries: [TellHistoryEntry]) {
        recentDictations = Array(entries.prefix(KeyboardRecentDictations.limit))
        showsRecentDictations = true
    }

    /// Selects one of the presented recent dictations, closes the list and hands its text to
    /// the keyboard for insertion. Returns the selected entry for tests.
    @discardableResult
    func selectRecentDictation(id: String) -> TellHistoryEntry? {
        guard let entry = KeyboardRecentDictations.entry(in: recentDictations, matching: id) else { return nil }
        showsRecentDictations = false
        onRecentDictationSelected?(entry)
        return entry
    }

    func dismissRecentDictations() {
        showsRecentDictations = false
    }
    /// The dictation bar's light haptic for each press; the keyboard allows it with Full
    /// Access and Settings › Keyboard › Haptics, as the full keyboard's keys.
    var onKeyFeedback: (() -> Void)?
    weak var inputViewController: UIInputViewController?

    /// The language dictation uses now, when known.
    var effectiveLanguage: String? {
        dictationLanguage ?? automaticLanguage
    }

    /// Its own short name ("Norsk", "English"), for the switch and the space bar.
    var languageLabel: String? {
        effectiveLanguage.map(DictationLanguageSwitch.nativeName(for:))
    }

    var showsLanguageSwitch: Bool {
        hasFullAccess && !(languageChoices.isEmpty && moreLanguages.isEmpty)
    }

    /// "Paste in English" or "Paste in Spanish", when Translate what I say is on and you
    /// dictate in another language than its target.
    var pasteChoice: TranslationPasteChoice? {
        guard hasFullAccess, let translationTarget else { return nil }
        return TranslationPasteChoice(target: translationTarget, source: effectiveLanguage)
    }

    /// The keyboards' Translate to <language> switch can show: Full Access and a target.
    var showsTranslationSwitch: Bool {
        hasFullAccess && translationLanguage != nil
    }

    /// Dictations paste translated: Translate what I say is on. The Hex key wears the target's
    /// badge ("EN") the whole time.
    var isTranslating: Bool {
        hasFullAccess && translationTarget != nil
    }

    /// The target while `isTranslating`, for the badge beside the Hex key ("EN").
    var translatingTo: String? {
        isTranslating ? translationTarget : nil
    }

    /// The language label with where dictations go while they paste translated:
    /// "Español → English".
    var languageSummary: String? {
        guard let languageLabel else { return nil }
        guard let target = pasteChoice?.target else { return languageLabel }
        return "\(languageLabel) → \(DictationLanguageSwitch.nativeName(for: target))"
    }

    var dotScopePhase: DotScopePhase {
        switch stagePhase {
        case .idle:
            return .idle
        case .starting:
            return .starting
        case .recording:
            return .recording
        case .transcribing:
            return .processing
        case .failed:
            return .failed
        }
    }

    func setActiveTray(_ tray: PickerTray, reduceMotion: Bool) {
        guard activeTray != tray else { return }
        withAnimation(HexMotion.trayAnimation(reduceMotion: reduceMotion)) {
            activeTray = tray
            removingLanguage = nil
        }
    }

    func setPendingCommand(_ command: PendingCommand?, now: TimeInterval, animated: Bool) {
        currentTimestamp = now
        pendingCommand = command
        reconcileVisualState(
            hasFullAccess: hasFullAccess,
            snapshot: currentSnapshot,
            isModelInstalled: isModelInstalled,
            style: style,
            now: now,
            isWarmSessionActive: isWarmSessionActive,
            isLocalCaptureActive: isLocalCaptureActive,
            animated: animated
        )
    }

    func applyBridgeState(
        hasFullAccess newFullAccess: Bool,
        snapshot newSnapshot: KeyboardSnapshot,
        isModelInstalled newModelInstalled: Bool,
        style newStyle: DictationStyle,
        now: TimeInterval,
        clearPending: Bool = false,
        animated: Bool,
        isWarmSessionActive warmSessionActiveOverride: Bool? = nil,
        isLocalCaptureActive localCaptureActive: Bool = false
    ) {
        // A job Hex stopped heartbeating for is over (Hex ended, crashed or was suspended
        // mid-dictation): without this its last snapshot held every keyboard in recording or
        // transcribing for good, with Done and Cancel sent to no one.
        // A failure Hex wrote a while ago is over too (`KeyboardSnapshot.hasStaleMessage`).
        let newSnapshot = newSnapshot.droppingOrphanedJob(at: now).droppingStaleMessage(at: now)
        currentTimestamp = now
        if newSnapshot.jobID != currentSnapshot.jobID
            || newSnapshot.recordingStartedAt != currentSnapshot.recordingStartedAt {
            cancelConfirmation.reset()
        }
        currentSnapshot = newSnapshot
        liveLoudnessDB = newSnapshot.state == .recording ? newSnapshot.effectiveLoudnessDB : -62.0

        if clearPending {
            pendingCommand = nil
        } else if let pending = pendingCommand {
            let expired = now - pending.sentAt >= Self.commandAckTimeout
            let acknowledged = (pending.kind == .start && (newSnapshot.state == .starting || newSnapshot.state == .recording))
                || (pending.kind == .stop && newSnapshot.state != .starting && newSnapshot.state != .recording)
                || (pending.kind == .cancel && newSnapshot.state != .starting && newSnapshot.state != .recording)
            if expired || acknowledged {
                pendingCommand = nil
            }
        }

        let recordingElapsed: TimeInterval? = if newSnapshot.state == .recording {
            newSnapshot.recordingElapsed(at: now)
        } else {
            nil
        }
        let warmRemaining: TimeInterval? = newSnapshot.isAvailable(at: now)
            ? max(0, newSnapshot.expiresAt - now)
            : nil
        clock.update(recordingElapsed: recordingElapsed, warmRemaining: warmRemaining)

        let nextWarmSession = newFullAccess
            && (warmSessionActiveOverride ?? newSnapshot.isWarmSessionActive(at: now))
        reconcileVisualState(
            hasFullAccess: newFullAccess,
            snapshot: newSnapshot,
            isModelInstalled: newModelInstalled,
            style: newStyle,
            now: now,
            isWarmSessionActive: nextWarmSession,
            isLocalCaptureActive: localCaptureActive,
            animated: animated
        )
    }

    /// Convenience for deterministic preview/snapshot fixtures (`KeyboardPreviewHost`).
    func configureFixture(
        snapshot: KeyboardSnapshot,
        now: TimeInterval,
        hasFullAccess: Bool = true,
        isModelInstalled: Bool = true,
        style: DictationStyle = .polished,
        activeTray: PickerTray = .none
    ) {
        self.activeTray = activeTray
        applyBridgeState(
            hasFullAccess: hasFullAccess,
            snapshot: snapshot,
            isModelInstalled: isModelInstalled,
            style: style,
            now: now,
            clearPending: true,
            animated: false
        )
    }

    private func reconcileVisualState(
        hasFullAccess newFullAccess: Bool,
        snapshot snap: KeyboardSnapshot,
        isModelInstalled newModelInstalled: Bool,
        style newStyle: DictationStyle,
        now: TimeInterval,
        isWarmSessionActive newWarmSessionActive: Bool = false,
        isLocalCaptureActive newLocalCaptureActive: Bool = false,
        animated: Bool
    ) {
        let nextWarm = newFullAccess && snap.isAvailable(at: now)
        let nextStage = computeStagePhase(snapshot: snap, now: now, hasFullAccess: newFullAccess)
        if nextStage != .recording { cancelConfirmation.reset() }
        let trimmedMsg = snap.message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextMessage = (trimmedMsg?.isEmpty == false) ? trimmedMsg : nil

        let changed = hasFullAccess != newFullAccess
            || isWarmAvailable != nextWarm
            || isWarmSessionActive != newWarmSessionActive
            || isLocalCaptureActive != newLocalCaptureActive
            || isModelInstalled != newModelInstalled
            || stagePhase != nextStage
            || statusMessage != nextMessage
            || style != newStyle

        guard changed else { return }

        let commit = {
            if self.hasFullAccess != newFullAccess { self.hasFullAccess = newFullAccess }
            if self.isWarmAvailable != nextWarm { self.isWarmAvailable = nextWarm }
            if self.isWarmSessionActive != newWarmSessionActive { self.isWarmSessionActive = newWarmSessionActive }
            if self.isLocalCaptureActive != newLocalCaptureActive { self.isLocalCaptureActive = newLocalCaptureActive }
            if self.isModelInstalled != newModelInstalled { self.isModelInstalled = newModelInstalled }
            if self.stagePhase != nextStage { self.stagePhase = nextStage }
            if self.statusMessage != nextMessage { self.statusMessage = nextMessage }
            if self.style != newStyle { self.style = newStyle }
        }

        if animated {
            withAnimation(HexMotion.stageAnimation(reduceMotion: UIAccessibility.isReduceMotionEnabled)) {
                commit()
            }
        } else {
            commit()
        }
    }

    private func computeStagePhase(
        snapshot snap: KeyboardSnapshot,
        now: TimeInterval,
        hasFullAccess: Bool
    ) -> StagePhase {
        guard hasFullAccess else { return .idle }

        if let pending = pendingCommand, now - pending.sentAt < Self.commandAckTimeout {
            switch pending.kind {
            case .cancel:
                return .idle
            case .stop where snap.state == .recording:
                return .transcribing
            case .stop where snap.state == .starting:
                return .idle
            case .start where snap.state != .recording:
                return .starting
            default:
                break
            }
        }

        switch snap.state {
        case .starting:
            return .starting
        case .recording:
            return .recording
        case .transcribing:
            return .transcribing
        case .failed:
            return .failed
        case .offline, .ready:
            return .idle
        }
    }
}
