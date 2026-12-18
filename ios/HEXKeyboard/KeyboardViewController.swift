import os
import SwiftUI
import UIKit

@MainActor
final class KeyboardViewController: UIInputViewController {
    private let bridge = KeyboardBridge()
    private let viewModel = KeyboardViewModel()
    private let localDictation = KeyboardLocalDictation()
    private var pollTimer: Timer?
    private var levelTimer: Timer?
    private var pollInterval: TimeInterval = 0
    /// Gates `FullKeyboardView.syncSettings()` so settings and vocabulary are not re-read on
    /// every poll tick.
    private var settingsSyncGate = KeyboardSettingsSyncGate()
    /// Gates the 4 Hz bridge poll's non-signal-critical settings/language reads to 3 s.
    private var sideWorkGate = KeyboardSettingsSyncGate()
    /// Cached Settings › Keyboard › Emoji key, read with the 3 s side work.
    private var emojiKeySetting = true
    /// A freshly mounted FullKeyboardView already ran its single `prepareForField()` pass.
    private var fieldPreparedInMount = false
    private var snapshotSignal: KeyboardSignalObserver?
    private var lastRemountBucket = 0
    private var lastFullAccessReport: KeyboardFullAccessReport?
    /// When this keyboard process started (its first load): its Full Access reports' generation.
    private static let processLaunchedAt = Date().timeIntervalSince1970
    private var surface: UIView?
    private var fullKeyboard: FullKeyboardView?
    /// The dictation bar's emoji panel, at the full keyboard's height while it's open, and
    /// the index it reads (kept while the keyboard runs, as the full keyboard's).
    private var barEmojiPanel: EmojiPanelView?
    private var barEmojiLibrary: EmojiLibrary?
    private var heightConstraint: NSLayoutConstraint?
    /// The dictation bar's top edge, `barTopInset` below the keyboard's.
    private var barTopConstraint: NSLayoutConstraint?
    /// Whether the last applied keyboard height was the collapsed recording mini bar.
    private var appliedRecordingCollapsed = false
    /// A thin material under the surface, mounted only when iOS kept an earlier Hex keyboard on
    /// screen in this field (`KeyboardsOnScreen`): then Apple's keys may be under this one, and
    /// through the material they have no shapes. Otherwise Hex allocates no blur view and sits
    /// clear on iOS's glass panel.
    private var backdrop: KeyboardBackdropView?
    private var didConfigureView = false
    /// Hex's keyboards on screen in this process, and this one's name among them.
    private static var onScreen = KeyboardsOnScreen() {
        didSet {
            guard onScreen != oldValue else { return }
            NotificationCenter.default.post(name: onScreenDidChange, object: nil)
        }
    }
    private static let onScreenDidChange = Notification.Name("app.usetell.Tell.keyboard.onScreenDidChange")
    private final class WeakInputView {
        weak var view: KeyboardInputView?
        init(_ view: KeyboardInputView) { self.view = view }
    }
    private static var inputViews: [Int: WeakInputView] = [:]
    private static var lastKeyboardID = 0
    private let keyboardID: Int = {
        KeyboardViewController.lastKeyboardID += 1
        return KeyboardViewController.lastKeyboardID
    }()
    private var presencePublication = KeyboardPresence.Publication()
    private let presenceInstanceID = UUID().uuidString
    private var didWarmLexicon = false
    /// Learn how I type: what becomes of each dictation Hex inserts.
    private let dictationEdits = DictationEditTracker()
    private lazy var documentTarget = DocumentProxyTextTarget { [weak self] in self?.textDocumentProxy }
    /// Record typing logs: the process's logger while the experiment is on.
    private var typingLog: TypingLogger?
    /// The field the current typing log session is for.
    private var typingLogTraits: TypingLogTraits?
    /// Follows dictations for typing logs' outcomes, apart from Learn how I type's tracker.
    private let logDictationEdits = DictationEditTracker()
    private var pendingHostContext: DispatchWorkItem?
    /// Hides the translation note (`showTranslationNote`).
    private var translationNoteWork: DispatchWorkItem?
    /// How long the note that a dictation went in as spoken stays up.
    static let translationNoteDuration: TimeInterval = 8
    private var isShown = false
    private var isSyncingFromBridge = false
    /// Retired while a newer Hex keyboard sits over this one in the same field (`KeyboardsOnScreen`):
    /// keeps listening and restores its surface if the newer one goes away.
    private var isRetired = false
    /// This appearance hasn't yet checked Settings › Keyboard › Auto-start, which waits until
    /// its keys are up (and UIKit has named the field).
    private var autoStartPending = false
    private let switchGuess = KeyboardSwitchGuessStore()
    /// Notes when the field's app goes to the background, for `KeyboardSwitchGuess`; one per process.
    private static let hostLeaveObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: .NSExtensionHostDidEnterBackground,
        object: nil,
        queue: .main
    ) { _ in
        KeyboardSwitchGuessStore().hostLeft(at: Date().timeIntervalSince1970)
    }
    /// The dictation bar's key haptic; the full keyboard has its own generator.
    private lazy var barHaptics = UIImpactFeedbackGenerator(style: FullKeyboardView.keyTickStyle(hapticStrength))
    /// Settings › Keyboard › Strength as of the last bridge sync.
    private var hapticStrength = KeyHapticStrength.light {
        didSet {
            if hapticStrength != oldValue { barHaptics = UIImpactFeedbackGenerator(style: FullKeyboardView.keyTickStyle(hapticStrength)) }
        }
    }
    /// The dictation bar's selection ticks, as the full keyboard's.
    private lazy var barSelectionHaptics = UISelectionFeedbackGenerator()
    private lazy var recordingHaptics = UIImpactFeedbackGenerator(style: .rigid)
    private lazy var insertionHaptics = UINotificationFeedbackGenerator()
    /// The Hex key's last touch-down (wall clock), where a start's probe timeline begins.
    private var hexKeyPressedAt: TimeInterval?
    private var armedWarmJobID: String?
    private var armedWarmTimer: Task<Void, Never>?
    /// The warm job this keyboard committed (confirmed), kept while Tell starts, records or
    /// transcribes it so the route stays `.warm` instead of falling back to `.inKeyboard`.
    private var warmDictationJobID: String?
    private var warmStartTimeline: WarmStartTimeline?
    /// What `scheduleLaunchWork` will still run once the keys are up.
    private var launchWork: [DispatchWorkItem] = []
    /// iOS warned this keyboard about memory: optional work stays off.
    private var memoryWarned = false
    /// The launch's optional work ran: Translation's languages may be listed from now on.
    private var mayRunOptionalWork = false

    /// Haptics need Full Access, and Settings › Keyboard › Haptics covers both keyboards.
    private var allowsKeyHaptics: Bool {
        hasFullAccess && hapticsSetting
    }

    /// Settings › Keyboard › Haptics as of the last bridge sync (on appearing and every poll),
    /// so a key press doesn't open the App Group's settings to ask.
    private var hapticsSetting = true

    /// UIKit's own input view, as a `KeyboardInputView` so the keys can click.
    override func loadView() {
        super.loadView()
        let system = inputView
        let input = KeyboardInputView(frame: system?.frame ?? .zero, inputViewStyle: system?.inputViewStyle ?? .keyboard)
        input.allowsSelfSizing = system?.allowsSelfSizing ?? false
        input.autoresizingMask = system?.autoresizingMask ?? []
        input.translatesAutoresizingMaskIntoConstraints = system?.translatesAutoresizingMaskIntoConstraints ?? true
        inputView = input
        if viewIfLoaded !== input { view = input }
        Self.inputViews[keyboardID] = WeakInputView(input)
    }

    deinit {
        // iOS frees a keyboard it never said disappeared without another word.
        let id = keyboardID
        Task { @MainActor in
            KeyboardViewController.onScreen.disappeared(id)
            KeyboardViewController.inputViews.removeValue(forKey: id)?.view?.unmountHexViews()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        reportFullAccess(force: true)
        // Before any typing log or ASR engine choice starts: the keyboard may update before Tell is opened.
        TypingLogSettings().turnOffOnce()
        KeyboardParakeetSettings.normalizeRouteBIfNeeded()
        KeyboardLocalDictation.allowHapticsWhileRecording()
        _ = Self.hostLeaveObserver
        // The first complete bridge sync belongs in viewWillAppear, once the
        // document proxy is attached. It also recovers interrupted recordings.
        configureView()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reportFullAccess(force: true)
        isRetired = false
        autoStartPending = true
        // The keyboard may come back for another field: settle on where the dictation was last seen.
        dictationEdits.finish(nil)
        mountSurface()
        if fullKeyboard != nil {
            if !fieldPreparedInMount {
                fullKeyboard?.prepareForField()
            }
            fieldPreparedInMount = false
            settingsSyncGate.markSynced(at: Date().timeIntervalSince1970)
        }
        sideWorkGate.reset()
        isShown = true
        Self.onScreen.appeared(keyboardID, in: currentDocument)
        updateBackdrop()
        beginTypingLogSession(trigger: "appear")
        // Reopening the keyboard: look for a held dictation/left recording now, not after
        // the idle poll's 5 s cadence. The poll stays throttled afterwards.
        if dictationAccess(now: Date().timeIntervalSince1970) {
            localDictation.checkLeftRecordingsNow()
        }
        syncFromBridge(animated: false)
        schedulePoll(force: true)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The extension is now connected to the host field and its system keyboard bar.
        hasDictationKey = true
        // iOS holds back touches near the screen's side edges in a keyboard's window while it
        // waits to see whether they start a system gesture: on an iPhone they reached the keys
        // about 80 ms late (Record typing logs), so q, a, p, l, shift and delete lagged and
        // could land after the next key. Apple's own keyboard has no such delay.
        view.window?.gestureRecognizers?.forEach { $0.delaysTouchesBegan = false }
        fullKeyboard?.keyboardDidAppear()
        if fullKeyboard == nil, allowsKeyHaptics { recordingHaptics.prepare() }
        fullKeyboard?.offerModelNotice()
        // Onboarding's practice tells Hex's keyboard on screen from another one, or iOS's
        // dictation, by these.
        publishPresence(force: true)
        scheduleLaunchWork()
        _ = Self.reportBuild
    }

    // Build metadata is diagnostic only. Publish once per extension process,
    // after UIKit has presented the first keyboard.
    private static let reportBuild: Void = {
        KeyboardBridge().recordKeyboardBuild(
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        )
    }()

    /// The work a keyboard needs only once its keys are up waits for its first frame
    /// (`KeyboardLaunchWork`): the text checker and lexicon, then, while memory allows, Apple
    /// Speech's and Translation's languages and the capture page. Until that frame iOS shows
    /// an empty panel, and it goes back to the previous keyboard when a keyboard is slow to
    /// draw or ends while it starts.
    private func scheduleLaunchWork() {
        launchWork.forEach { $0.cancel() }
        let lexicon = DispatchWorkItem { [weak self] in
            guard let self, self.isShown else { return }
            self.warmFullKeyboardLexiconIfNeeded()
            // Settings › Dictation › Speech model in keyboard: loads off the main thread.
            // After a memory warning it loads nothing, and says so.
            if self.hasFullAccess { KeyboardTranscription.warmUp(memoryWarned: self.memoryWarned) }
            // Build 44: the job's disk reads happen here, not on the Hex key's touch-down.
            if self.hasFullAccess, self.viewModel.route == .inKeyboard { self.localDictation.warmJobInputs() }
        }
        let optional = DispatchWorkItem { [weak self] in
            guard let self, self.isShown,
                  KeyboardLaunchWork.allowsOptionalWork(
                      headroom: os_proc_available_memory(),
                      memoryWarned: self.memoryWarned
                  ) else { return }
            self.prepareLocalDictationIfNeeded()
            if self.autoStartPending, self.viewModel.route == .inKeyboard,
               !self.localDictation.hasPreparedCapture {
                self.autoStartPending = false
            }
            self.autoStartLocalIfPending()
            self.mayRunOptionalWork = true
            self.listDictationLanguagesIfNeeded()
            self.listTranslationLanguagesIfNeeded()
        }
        // `.warm` starts at once on the first frame; `.inKeyboard` starts as soon as the
        // prepared capture page reports `.loaded` (`onCaptureReady`), with no fixed delay.
        let warmAutoStart = DispatchWorkItem { [weak self] in self?.autoStartWarmIfPending() }
        launchWork = [lexicon, optional, warmAutoStart]
        DispatchQueue.main.asyncAfter(deadline: .now() + KeyboardLaunchWork.afterFirstFrame, execute: lexicon)
        DispatchQueue.main.asyncAfter(deadline: .now() + KeyboardLaunchWork.optionalWorkDelay, execute: optional)
        DispatchQueue.main.async(execute: warmAutoStart)
    }

    /// Settings › Keyboard › Auto-start for this appearance: Always, or When switching if you
    /// seem to have switched back to Hex in this field (`KeyboardSwitchGuess`).
    private func wantsAutoStart() -> Bool {
        switch FullKeyboardSettings().dictationBarAutoStart {
        case .never: false
        case .always: true
        case .whenSwitching: switchGuess.guess.isSwitchBack(to: currentDocument)
        }
    }

    /// Whether Auto-start may begin now: on the dictation bar, idle, and in a field where
    /// dictation works without leaving it.
    private func autoStartAllowedNow() -> Bool {
        wantsAutoStart() && fullKeyboard == nil && barEmojiPanel == nil && viewModel.hasFullAccess
            && viewModel.stagePhase == .idle
            && !KeyboardFieldRouting.route(for: textDocumentProxy.keyboardType).field.isNumberPad
    }

    /// `.warm` Auto-start on the first frame, with no fixed delay.
    private func autoStartWarmIfPending() {
        guard autoStartPending, isShown else { return }
        if viewModel.route == .inKeyboard { return }
        autoStartPending = false
        guard autoStartAllowedNow(), viewModel.route == .warm else { return }
        startWarmDictation()
    }

    /// `.inKeyboard` Auto-start as soon as the prepared capture page is ready (`onCaptureReady`).
    private func autoStartLocalIfPending() {
        guard autoStartPending, isShown else { return }
        switch viewModel.route {
        case .warm:
            autoStartWarmIfPending()
        case .inKeyboard:
            guard localDictation.isCaptureReady else { return }
            autoStartPending = false
            guard autoStartAllowedNow() else { return }
            viewModel.onLocalDictateTap?()
        case .setUp, .needsModel, .opensHex:
            autoStartPending = false
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if fullKeyboard?.isHoldingToDictate == true { fullKeyboard?.stopHoldIfNeeded() }
        abandonWarmDictation()
        bridge.recordKeyboardHidden(at: Date().timeIntervalSince1970, instanceID: presenceInstanceID)
        switchGuess.keyboardHid(in: currentDocument, at: Date().timeIntervalSince1970)
        autoStartPending = false
        isRetired = false
        if dictationEdits.isTracking { dictationEdits.finish(editContext) }
        TypingJournal.sharedIfEnabled()?.save()
        AdaptiveTouch.current?.save()
        isShown = false
        Self.onScreen.disappeared(keyboardID)
        launchWork.forEach { $0.cancel() }
        launchWork = []
        viewModel.dismissDictationBlock()
        viewModel.dismissRecentDictations()
        closeBarEmojiPanel()
        // A dictation under way finishes without the keyboard, and the next one delivers it.
        // Build 42: a host app pushing the keyboard (or its mini bar) away mid-recording gets a
        // warning haptic, so the user feels the stop instead of talking on into nothing.
        if localDictation.keyboardWillHide(), allowsKeyHaptics {
            insertionHaptics.notificationOccurred(.warning)
        }
        endTypingLogSession(reason: "disappear", settleDictation: editContext)
        pollTimer?.invalidate()
        pollTimer = nil
        levelTimer?.invalidate()
        levelTimer = nil
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard !isShown else { return }
        tearDownSurface()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        memoryWarned = true
        fullKeyboard?.handleMemoryWarning()
        closeBarEmojiPanel()
        barEmojiLibrary = nil
        EmojiLibrary.evictCached()
        localDictation.handleMemoryWarning()
        typingLog?.flush()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        if let fullKeyboard {
            let collapsed = fullKeyboard.isRecordingCollapsed && fullKeyboard.showsRecording
            applyHeight(fullKeyboard.preferredHeight, animated: collapsed != appliedRecordingCollapsed)
            appliedRecordingCollapsed = collapsed
        } else {
            appliedRecordingCollapsed = false
            applyBarInset()
        }
    }

    /// The dictation bar's own height, under `barTopInset`: 2 pt top padding, the 44 pt
    /// top row (44 pt tap areas around 26 pt pills), a 2 pt gap, the 44 pt stage well, an
    /// 8 pt gap, the 42 pt keys, and 4 pt bottom padding.
    private static let barHeight: CGFloat = 146

    /// On an iPad, iPadOS adds its shortcut bar (undo, redo, paste, and the app's own buttons)
    /// to a custom keyboard. Mostly it sits above the keyboard, but some apps draw it over the
    /// keyboard's top instead: in Notes on an iPad mini (iPadOS 26.6, TestFlight) its buttons
    /// reached about 40 pt down and covered the bar's top row and its language and style trays.
    /// The keyboard can't tell which an app does, so on an iPad the bar keeps that strip clear.
    /// A floating keyboard is iPhone-wide and has no shortcut bar; before the first layout
    /// (no width yet) the keyboard is taken to be docked, as it mostly is.
    private var barTopInset: CGFloat {
        let width = view.bounds.width
        return UIDevice.current.userInterfaceIdiom == .pad && (width == 0 || width >= 500) ? 44 : 0
    }

    /// Keeps the dictation bar's top inset, and with it the keyboard's height, right for the
    /// keyboard's width (it changes as an iPad keyboard floats or docks).
    private func applyBarInset() {
        guard fullKeyboard == nil, barEmojiPanel == nil, let barTopConstraint else { return }
        let inset = barTopInset
        if barTopConstraint.constant != inset { barTopConstraint.constant = inset }
        applyHeight(Self.barHeight + inset)
    }

    /// The keyboard's height. Set once before the first layout (the surface's own height), then
    /// when the surface asks for another (the emoji search's row or the recording mini bar).
    /// Collapsing to the 52 pt mini bar and expanding back animate gently; otherwise the height
    /// changes without animation as iOS sizes the panel while it swaps keyboards.
    private func applyHeight(_ height: CGFloat, animated: Bool = false) {
        guard let heightConstraint else {
            let constraint = view.heightAnchor.constraint(equalToConstant: height)
            constraint.priority = UILayoutPriority(999)
            constraint.isActive = true
            heightConstraint = constraint
            preferredContentSize.height = height
            return
        }
        guard heightConstraint.constant != height else { return }
        if animated, view.window != nil, !UIAccessibility.isReduceMotionEnabled {
            preferredContentSize.height = height
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState]) {
                heightConstraint.constant = height
                self.view.layoutIfNeeded()
            }
        } else {
            UIView.performWithoutAnimation {
                heightConstraint.constant = height
                preferredContentSize.height = height
            }
        }
    }

    private func publishPresence(force: Bool = false) {
        let now = Date().timeIntervalSince1970
        let document = currentDocument
        guard presencePublication.shouldPublish(
            at: now, document: document, field: textDocumentProxy.keyboardType?.rawValue, force: force
        ) else { return }
        bridge.recordKeyboardShown(at: now, document: document, instanceID: presenceInstanceID)
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        if isShown || isRetired { Self.onScreen.moved(keyboardID, to: currentDocument) }
        if isShown { publishPresence() }
        updateKeyboardTraits()
        followTypingLogField()
        fullKeyboard?.textDidChange()
        observeDictationEdits(fromKeys: false)
        noteHostTextChange()
    }

    // MARK: - Record typing logs

    /// Starts a session for the field the keyboard is in, while the experiment is on. A
    /// field that must not be logged gets a `skipped` line and nothing else.
    private func beginTypingLogSession(trigger: String) {
        guard let log = TypingLogger.sharedIfEnabled() else {
            typingLog = nil
            return
        }
        typingLog = log
        log.contextSource = { [weak self] in
            self?.typingLogContext ?? TypingLogContext(before: nil, after: nil, hasText: false)
        }
        let traits = TypingLogTraits(textDocumentProxy, document: TypingLogTraits.documentIdentifier(of: textDocumentProxy))
        typingLogTraits = traits
        log.beginSession(typingLogSessionInfo(trigger: trigger, traits: traits))
        attachTypingLog()
    }

    /// `settleDictation` is the text the last dictation's outcome is judged on (nil: where
    /// it was last seen, for a field the keyboard already left).
    private func endTypingLogSession(reason: String, settleDictation context: DictationEditTracker.Context?) {
        pendingHostContext?.cancel()
        pendingHostContext = nil
        guard let log = typingLog else { return }
        if logDictationEdits.isTracking { logDictationEdits.finish(context) }
        fullKeyboard?.typingLog = nil
        log.endSession(reason: reason)
        typingLogTraits = nil
    }

    private func attachTypingLog() {
        guard let fullKeyboard else { return }
        let log = typingLog?.isRecording == true ? typingLog : nil
        guard fullKeyboard.typingLog !== log || log != nil else { return }
        fullKeyboard.typingLog = log
        fullKeyboard.typingLogSessionBegan()
    }

    /// Turned on or off while the keyboard is shown.
    private func syncTypingLogEnabled() {
        let enabled = TypingLogSettings().isEnabled
        if enabled, typingLog == nil, isShown {
            beginTypingLogSession(trigger: "enabled")
        } else if !enabled, typingLog != nil {
            endTypingLogSession(reason: "disabled", settleDictation: nil)
            typingLog = nil
            _ = TypingLogger.sharedIfEnabled()
        }
    }

    /// Another field, or the same field with new traits: a new session (which may be skipped).
    private func followTypingLogField() {
        guard typingLog != nil, isShown else { return }
        let traits = TypingLogTraits(textDocumentProxy, document: TypingLogTraits.documentIdentifier(of: textDocumentProxy))
        if let current = typingLogTraits, !current.isOtherField(than: traits) {
            // The same field: keep its document once UIKit names it.
            if current.document == nil { typingLogTraits?.document = traits.document }
            return
        }
        endTypingLogSession(reason: "field_changed", settleDictation: nil)
        beginTypingLogSession(trigger: "field")
    }

    /// The host changed the text or moved the cursor. Hosts call this in bursts (and some
    /// after Hex's own edits), so the context is written once things settle, at once when
    /// the field was emptied.
    private func noteHostTextChange() {
        guard let log = typingLog, log.isRecording else { return }
        pendingHostContext?.cancel()
        guard textDocumentProxy.hasText else {
            pendingHostContext = nil
            log.context("text_did_change")
            return
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pendingHostContext = nil
                self?.typingLog?.context("text_did_change")
            }
        }
        pendingHostContext = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private var typingLogContext: TypingLogContext {
        TypingLogContext(
            before: textDocumentProxy.documentContextBeforeInput,
            after: textDocumentProxy.documentContextAfterInput,
            hasText: textDocumentProxy.hasText
        )
    }

    private func typingLogSessionInfo(trigger: String, traits: TypingLogTraits) -> TypingLogSessionInfo {
        let bundle = Bundle.main.infoDictionary
        let orientation = fullKeyboard?.orientation ?? FullKeyboardView.orientation(for: traitCollection)
        let dark = textDocumentProxy.keyboardAppearance == .dark || traitCollection.userInterfaceStyle == .dark
        return TypingLogSessionInfo(
            trigger: trigger,
            surface: fullKeyboard == nil ? "bar" : "full",
            traits: traits,
            bounds: view.bounds.size,
            safeArea: view.safeAreaInsets,
            orientation: orientation == .landscape ? "landscape" : "portrait",
            appearance: dark ? "dark" : "light",
            device: TypingLogSessionInfo.deviceModel,
            system: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            version: bundle?["CFBundleShortVersionString"] as? String ?? "",
            build: bundle?["CFBundleVersion"] as? String ?? "",
            locale: Locale.current.identifier,
            languages: Array(Locale.preferredLanguages.prefix(4)),
            keyboardLanguage: primaryLanguage,
            inputMode: textDocumentProxy.documentInputMode?.primaryLanguage,
            fullAccess: hasFullAccess,
            settings: [
                TypingLogField("autocorrect", .bool(FullKeyboardSettings().autocorrect)),
                TypingLogField("spatialAutocorrect", .bool(FullKeyboardSettings().spatialAutocorrect)),
                TypingLogField("swipeTyping", .bool(FullKeyboardSettings().swipeTyping)),
                TypingLogField("emoji", .bool(FullKeyboardSettings().emojiKey)),
                TypingLogField("emojiSuggestions", .bool(FullKeyboardSettings().emojiSuggestions)),
                TypingLogField("key_popups", .bool(FullKeyboardSettings().keyPopups)),
                TypingLogField("haptics", .bool(FullKeyboardSettings().haptics)),
                TypingLogField("learnHowIType", .bool(TypingJournalSettings().isEnabled)),
                TypingLogField("cleanupTagger", .bool(CleanupTaggerSettings().isEnabled)),
                TypingLogField("hexKeyPlacement", .string(HexKeyPlacement.current.rawValue)),
                TypingLogField("keyboardLayout", .string(fullKeyboard?.engine.language.rawValue ?? "")),
                TypingLogField("dictationLanguage", .string(LanguageSettings().dictationLanguage ?? "automatic")),
                TypingLogField("style", .string(bridge.style.rawValue)),
            ]
        )
    }

    // MARK: - Learn how I type

    /// Dictations are followed only while Learn how I type is on, in text and web search
    /// fields that allow autocorrect.
    private var learnsFromDictation: Bool {
        guard TypingJournalSettings().isEnabled,
              case .keys(let kind, _) = KeyboardFieldRouting.route(for: textDocumentProxy.keyboardType)
        else { return false }
        return TypingJournal.allows(field: kind, target: documentTarget)
    }

    private var editContext: DictationEditTracker.Context {
        DictationEditTracker.Context(
            before: textDocumentProxy.documentContextBeforeInput,
            after: textDocumentProxy.documentContextAfterInput,
            hasText: textDocumentProxy.hasText
        )
    }

    private func observeDictationEdits(fromKeys: Bool) {
        guard dictationEdits.isTracking || logDictationEdits.isTracking else { return }
        let context = editContext
        if logDictationEdits.isTracking { logDictationEdits.observe(context, fromKeys: fromKeys) }
        if dictationEdits.isTracking { dictationEdits.observe(context, fromKeys: fromKeys) }
    }

    /// A return key labelled Send ends the dictation's edit window: what is there is sent.
    private func returnKeyWillInsert() {
        guard textDocumentProxy.returnKeyType == .send else { return }
        if logDictationEdits.isTracking { logDictationEdits.finish(editContext) }
        guard dictationEdits.isTracking else { return }
        dictationEdits.finish(editContext)
    }


    private func warmFullKeyboardLexiconIfNeeded() {
        guard let fullKeyboard else { return }
        fullKeyboard.warmUpTextCheckerAsync()
        guard !didWarmLexicon else { return }
        didWarmLexicon = true
        // UIKit calls back on its lexicon-request queue. A main-actor closure here trips
        // Swift's runtime isolation check (EXC_BREAKPOINT, TestFlight build 3), so the
        // callback is nonisolated and hops to the main actor itself.
        requestSupplementaryLexicon { @Sendable [weak self] lexicon in
            Task { @MainActor in
                self?.fullKeyboard?.loadLexicon(lexicon)
            }
        }
    }

    /// The backdrop shows only over an earlier Hex keyboard iOS never took off screen; a keyboard
    /// superseded under a newer one in the same field retires its views and poll timer, and wakes
    /// back up if the newer one disappears while iOS still keeps this one on screen.
    @objc private func updateBackdrop() {
        if isShown, Self.onScreen.isSuperseded(keyboardID) {
            retireSupersededKeyboard()
            return
        }
        if isRetired, !Self.onScreen.isSuperseded(keyboardID) {
            restoreRetiredKeyboard()
        }
        guard isShown else { return }
        if Self.onScreen.isOverAnother(keyboardID) {
            if backdrop == nil {
                let created = KeyboardBackdropView()
                created.translatesAutoresizingMaskIntoConstraints = false
                (view as? KeyboardInputView)?.noteHexSubview(created)
                view.insertSubview(created, at: 0)
                NSLayoutConstraint.activate([
                    created.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                    created.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                    created.topAnchor.constraint(equalTo: view.topAnchor),
                    created.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                ])
                backdrop = created
            }
        } else if let backdrop {
            backdrop.removeFromSuperview()
            self.backdrop = nil
        }
    }

    private func tearDownSurface() {
        closeBarEmojiPanel()
        barEmojiLibrary = nil
        children.forEach { child in
            child.willMove(toParent: nil)
            child.viewIfLoaded?.removeFromSuperview()
            child.removeFromParent()
        }
        surface?.removeFromSuperview()
        surface = nil
        fullKeyboard = nil
        fieldPreparedInMount = false
        barTopConstraint = nil
        appliedRecordingCollapsed = false
        didWarmLexicon = false
        backdrop?.removeFromSuperview()
        backdrop = nil
        settingsSyncGate.reset()
        (viewIfLoaded as? KeyboardInputView)?.unmountHexViews()
    }

    private func retireSupersededKeyboard() {
        fullKeyboard?.stopHoldIfNeeded()
        abandonWarmDictation()
        autoStartPending = false
        if dictationEdits.isTracking { dictationEdits.finish(nil) }
        TypingJournal.sharedIfEnabled()?.save()
        AdaptiveTouch.current?.save()
        isShown = false
        isRetired = true
        launchWork.forEach { $0.cancel() }
        launchWork = []
        localDictation.keyboardWillHide()
        endTypingLogSession(reason: "superseded", settleDictation: nil)
        pollTimer?.invalidate()
        pollTimer = nil
        levelTimer?.invalidate()
        levelTimer = nil
        tearDownSurface()
    }

    private func restoreRetiredKeyboard() {
        isRetired = false
        autoStartPending = false
        mountSurface()
        if fullKeyboard != nil {
            if !fieldPreparedInMount {
                fullKeyboard?.prepareForField()
            }
            fieldPreparedInMount = false
            settingsSyncGate.markSynced(at: Date().timeIntervalSince1970)
        }
        sideWorkGate.reset()
        isShown = true
        publishPresence(force: true)
        syncFromBridge(animated: false)
        schedulePoll(force: true)
        if viewIfLoaded?.window != nil {
            scheduleLaunchWork()
        }
    }

    private func configureView() {
        guard !didConfigureView else { return }
        didConfigureView = true
        view.backgroundColor = .clear
        NotificationCenter.default.addObserver(self, selector: #selector(updateBackdrop), name: Self.onScreenDidChange, object: nil)

        snapshotSignal = KeyboardSignalObserver(.snapshot) { [weak self] in
            guard let self, self.isShown else { return }
            self.syncFromBridge(animated: true)
        }
        viewModel.inputViewController = self
        dictationEdits.onResult = { [weak self] result in
            let language = LanguageLearning.dictationCode(LanguageSettings().effectiveDictationLanguage)
            TypingJournal.sharedIfEnabled()?.recordDictation(result, language: language)
            self?.localDictation.invalidateJobInputs()
        }
        logDictationEdits.onResult = { [weak self] result in
            self?.typingLog?.dictationOutcome(result)
        }
        localDictation.corrections = {
            let language = LanguageLearning.dictationCode(LanguageSettings().effectiveDictationLanguage)
            return TypingJournal.sharedIfEnabled()?.dictationCorrections(language: language) ?? []
        }
        localDictation.currentDocument = { [weak self] in self?.currentDocument }
        localDictation.contextBeforeInput = { [weak self] in self?.textDocumentProxy.documentContextBeforeInput }
        localDictation.liveText = viewModel.liveText
        localDictation.onPhaseChange = { [weak self] in
            guard let self, self.isShown, !self.isSyncingFromBridge else { return }
            self.syncFromBridge(animated: true)
            // Build 44: the capsule shows in this frame, not on the model's next main-queue turn.
            self.fullKeyboard?.showStageNow()
        }
        // Build 35: live words never type into the host field (truncated host contexts and
        // cursor moves could delete or duplicate text); they stay in the keyboard preview and
        // the final text goes in once through `insertText()`.
        viewModel.liveText.fieldTakesTyping = { false }
        localDictation.onCaptureReady = { [weak self] in self?.autoStartLocalIfPending() }
        viewModel.onPasteDictation = { [weak self] in self?.pasteOfferedDictation() }
        viewModel.onDismissOfferedDictation = { [weak self] in self?.dismissOfferedDictation() }
        viewModel.onShowRecentDictations = { [weak self] in self?.showRecentDictations() }
        viewModel.onRecentDictationSelected = { [weak self] entry in self?.insertRecentDictation(entry) }
        viewModel.onDictateTap = { [weak self] in self?.startWarmDictation() }
        viewModel.onHexKeyPress = { [weak self] at in self?.hexKeyPressed(at: at) }
        viewModel.onHexKeyAbandon = { [weak self] in
            guard let self else { return }
            self.abandonWarmDictation()
            // Only an armed touch-down is dropped; a running local WebKit capture is never
            // discarded by a warm-session transition.
            if self.localDictation.isArmed { self.localDictation.discard() }
        }
        viewModel.onKeyFeedback = { [weak self] in
            UIDevice.current.playInputClick()
            guard let self, self.allowsKeyHaptics else { return }
            self.barHaptics.impactOccurred(intensity: FullKeyboardView.keyTickIntensity(self.hapticStrength))
            self.barHaptics.prepare()
        }
        viewModel.onSelectionStep = { [weak self] in
            guard let self, self.allowsKeyHaptics else { return }
            self.barSelectionHaptics.selectionChanged()
            self.barSelectionHaptics.prepare()
        }
        viewModel.onStopTap = { [weak self] in
            guard let self else { return }
            if self.viewModel.stagePhase == .recording || self.viewModel.stagePhase == .starting {
                self.viewModel.onSelectionStep?()
                if self.allowsKeyHaptics { self.insertionHaptics.prepare() }
            }
            if self.localDictation.isActive {
                self.localDictation.stop()
                // Loading the cleanup model while recording starts ran older iPhones out of
                // keyboard memory, so it loads after the microphone closes.
                CleanupTagger.prepareIfEnabled(
                    style: self.bridge.style,
                    language: LanguageSettings().effectiveDictationLanguage
                )
            } else {
                self.stopWarmDictation()
            }
        }
        viewModel.onCancelTap = { [weak self] in
            guard let self else { return }
            if self.localDictation.isActive { self.localDictation.cancel() } else { self.cancelWarmDictation() }
        }
        viewModel.onEndMicHold = { [weak self] reason in
            self?.localDictation.endMicHold(reason)
        }
        localDictation.onMicHoldChange = { [weak self] in
            self?.syncMicHold(now: Date().timeIntervalSince1970)
        }
        viewModel.onStyleSelected = { [weak self] style in
            guard let self else { return }
            self.bridge.style = style
            self.localDictation.updateActiveStyle(style)
            if self.viewModel.style != style {
                self.viewModel.style = style
            }
            self.mountSurface()
        }
        viewModel.onLanguageSelected = { [weak self] language in
            LanguageSettings().chooseDictationLanguage(language)
            self?.languageSignature = nil
            self?.syncLanguageState()
        }
        viewModel.onLanguageRemoved = { [weak self] language in
            self?.typingLog?.ui("dictation_language_removed", [TypingLogField("language", .string(language))])
            LanguageSettings().removeDictationLanguage(language)
            self?.languageSignature = nil
            self?.syncLanguageState()
        }
        viewModel.onTranslationToggled = { [weak self] on in
            DictationTranslationSettings().isEnabled = on
            self?.languageSignature = nil
            self?.syncLanguageState()
        }
        viewModel.onTranslationTargetSelected = { [weak self] target in
            let settings = DictationTranslationSettings()
            settings.targetLanguage = target
            settings.isEnabled = true
            self?.languageSignature = nil
            self?.syncLanguageState()
        }
        viewModel.onSpace = { [weak self] in
            self?.clearOfferedDictationAfterTyping()
            self?.typingLog?.edit("insert", [
                TypingLogField("inserted", .string(" ")),
                TypingLogField("src", .string("bar")),
            ])
            self?.textDocumentProxy.insertText(" ")
            self?.observeDictationEdits(fromKeys: true)
            self?.typingLog?.context("space")
        }
        viewModel.onMoveCursor = { [weak self] offset in
            self?.typingLog?.edit("cursor", [
                TypingLogField("offset", .int(offset)),
                TypingLogField("src", .string("bar")),
            ])
            self?.textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
        }
        viewModel.onInsertText = { [weak self] text in
            self?.clearOfferedDictationAfterTyping()
            self?.typingLog?.edit("insert", [
                TypingLogField("inserted", .string(text)),
                TypingLogField("src", .string("bar")),
            ])
            self?.textDocumentProxy.insertText(text)
            self?.observeDictationEdits(fromKeys: true)
        }
        viewModel.onEmojiTap = { [weak self] in self?.openBarEmojiPanel() }
        viewModel.onDelete = { [weak self] in
            self?.clearOfferedDictationAfterTyping()
            if let self, let log = self.typingLog {
                let deleted = self.textDocumentProxy.documentContextBeforeInput?.last.map { String($0) }
                log.edit("delete", [
                    deleted.map { TypingLogField("deleted", .string($0)) } ?? TypingLogField("deletedCount", .int(1)),
                    TypingLogField("src", .string("bar")),
                ])
            }
            self?.textDocumentProxy.deleteBackward()
            self?.observeDictationEdits(fromKeys: true)
        }
        viewModel.onReturn = { [weak self] in
            self?.clearOfferedDictationAfterTyping()
            if let self {
                self.typingLog?.edit("return", [
                    TypingLogField("inserted", .string("\n")),
                    TypingLogField("returnKeyType", .string(TypingLogTraits.name(self.textDocumentProxy.returnKeyType ?? .default))),
                    TypingLogField("send", .bool(self.textDocumentProxy.returnKeyType == .send)),
                    TypingLogField("src", .string("bar")),
                ])
            }
            self?.returnKeyWillInsert()
            self?.textDocumentProxy.insertText("\n")
            self?.observeDictationEdits(fromKeys: true)
            self?.typingLog?.context("return")
        }
        viewModel.onDismissTranslationNote = { [weak self] in self?.showTranslationNote(nil) }

        mountSurface()
    }

    /// The full keyboard, or the dictation bar once it was chosen, on an iPhone and an iPad alike.
    /// Without Full Access always the full keyboard: the bar types nothing but spaces and line
    /// breaks, and its Dictate needs Full Access. Only switches while idle.
    private func mountSurface() {
        let wantsFull = FullKeyboardSettings().isEnabled || !hasFullAccess
        guard surface == nil || wantsFull != (fullKeyboard != nil) else { return }
        guard surface == nil || viewModel.stagePhase == .idle || viewModel.stagePhase == .failed else { return }
        closeBarEmojiPanel()
        settingsSyncGate.reset()

        // Hex's own views only (UIKit may keep views of its own here): the surface, and any
        // keyboard or bar an earlier mount left behind.
        children.forEach { child in
            child.willMove(toParent: nil)
            child.viewIfLoaded?.removeFromSuperview()
            child.removeFromParent()
        }
        surface?.removeFromSuperview()
        fullKeyboard = nil
        fieldPreparedInMount = false
        barTopConstraint = nil
        didWarmLexicon = false

        let mounted: UIView
        var topInset: CGFloat = 0
        if wantsFull {
            let keyboard = FullKeyboardView(
                model: viewModel,
                target: DocumentProxyTextTarget { [weak self] in self?.textDocumentProxy }
            )
            keyboard.hostController = self
            keyboard.onPreferredHeightChange = { [weak self] in
                self?.view.setNeedsLayout()
                self?.view.layoutIfNeeded()
            }
            keyboard.allowsHaptics = { [weak self] in
                self?.allowsKeyHaptics ?? false
            }
            keyboard.onTextEdit = { [weak self] in
                self?.observeDictationEdits(fromKeys: true)
                self?.clearOfferedDictationAfterTyping()
            }
            keyboard.onUndoDictation = { [weak self] in
                self?.dictationEdits.didUndo()
                self?.logDictationEdits.didUndo()
            }
            keyboard.onReturnKey = { [weak self] in self?.returnKeyWillInsert() }
            fullKeyboard = keyboard
            fieldPreparedInMount = true
            mounted = keyboard
            applyHeight(keyboard.preferredHeight)
        } else {
            let hosting = UIHostingController(
                rootView: KeyboardSurfaceView(model: viewModel, defersDotScopeUntilActive: true)
            )
            hosting.view.backgroundColor = .clear
            addChild(hosting)
            hosting.didMove(toParent: self)
            mounted = hosting.view
            topInset = barTopInset
            applyHeight(Self.barHeight + topInset)
        }
        mounted.translatesAutoresizingMaskIntoConstraints = false
        (view as? KeyboardInputView)?.noteHexSubview(mounted)
        if let backdrop {
            view.insertSubview(mounted, aboveSubview: backdrop)
        } else {
            view.addSubview(mounted)
        }
        let top = mounted.topAnchor.constraint(equalTo: view.topAnchor, constant: topInset)
        NSLayoutConstraint.activate([
            mounted.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            mounted.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            top,
            mounted.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        if !wantsFull { barTopConstraint = top }
        surface = mounted
        attachTypingLog()
        schedulePoll(force: false)
    }

    /// Tell signals its changes (`KeyboardSignal.snapshot`); this catches a missed one. The
    /// bridge fallback runs at 4 Hz during an active dictation and 1 Hz while idle, while the
    /// local level meter has its own 30 Hz in-memory timer.
    private func schedulePoll(force: Bool) {
        syncLevelTimer()
        let interval = bridgePollInterval
        guard force || pollTimer == nil || interval != pollInterval else { return }
        pollInterval = interval
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                self.syncFromBridge(animated: true)
            }
        }
    }

    private var bridgePollInterval: TimeInterval {
        isDictationActive ? KeyboardPolling.activeBridgeInterval : KeyboardPolling.idleBridgeInterval
    }

    private var isDictationActive: Bool {
        localDictation.isActive
            || localDictation.micHeldUntil != nil
            || viewModel.stagePhase == .starting
            || viewModel.stagePhase == .recording
            || viewModel.stagePhase == .transcribing
            || viewModel.pendingCommand != nil
            || armedWarmJobID != nil
            || warmStartTimeline != nil
            || dictationEdits.isTracking
            || logDictationEdits.isTracking
    }

    private func syncLevelTimer() {
        if localDictation.showsLevels {
            guard levelTimer == nil else { return }
            levelTimer = Timer.scheduledTimer(withTimeInterval: KeyboardPolling.levelInterval, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                MainActor.assumeIsolated {
                    self.tickLevels()
                }
            }
        } else {
            levelTimer?.invalidate()
            levelTimer = nil
        }
    }

    /// The quick 30 Hz tick: only the level meter's loudness from the keyboard's own capture.
    /// It reads no App Group defaults, decodes no JSON, and syncs no settings or traits.
    private func tickLevels() {
        guard localDictation.showsLevels else {
            syncLevelTimer()
            return
        }
        let snapshot = localDictation.snapshot(now: Date().timeIntervalSince1970)
        viewModel.liveLoudnessDB = snapshot?.state == .recording ? (snapshot?.effectiveLoudnessDB ?? -62) : -62
    }

    /// Full Access, which dictation needs (Hex's App Group, the microphone). In the simulator
    /// a live Hex session stands in for it.
    private func dictationAccess(now: TimeInterval) -> Bool {
        #if targetEnvironment(simulator)
        return hasFullAccess || bridge.keyboardSnapshot().isAvailable(at: now)
        #else
        return hasFullAccess
        #endif
    }

    /// Tells Hex what this keyboard sees of Full Access, which only a keyboard can see: as it
    /// loads and each time it appears, before anything else runs, then every 5 s while it's
    /// shown. One small App Group write; it reads nothing from the field.
    private func reportFullAccess(force: Bool) {
        let now = Date().timeIntervalSince1970
        let isOn = hasFullAccess
        if let last = lastFullAccessReport, last.isOn == isOn, now - last.at < (force ? 1 : 5) { return }
        let report = KeyboardFullAccessReport(isOn: isOn, at: now, launchedAt: Self.processLaunchedAt)
        lastFullAccessReport = report
        bridge.recordFullAccess(report)
    }

    private func syncFromBridge(animated: Bool) {
        isSyncingFromBridge = true
        defer { isSyncingFromBridge = false }
        let now = Date().timeIntervalSince1970
        reportFullAccess(force: false)
        let sideWorkDue = sideWorkGate.syncIfDue(now: now)
        if sideWorkDue {
            let settings = FullKeyboardSettings()
            hapticsSetting = settings.haptics
            hapticStrength = settings.hapticStrength
            emojiKeySetting = settings.emojiKey
            syncTypingLogEnabled()
        }
        updateKeyboardTraits()
        if let fullKeyboard, settingsSyncGate.syncIfDue(now: now) {
            fullKeyboard.syncSettings()
        }
        let effectiveFullAccess = dictationAccess(now: now)
        syncLocalDictationAvailability(access: effectiveFullAccess)

        guard effectiveFullAccess else {
            viewModel.setRecoveringLeftRecording(false)
            viewModel.applyBridgeState(
                hasFullAccess: false,
                snapshot: .offline,
                isModelInstalled: false,
                style: viewModel.style,
                now: now,
                clearPending: true,
                animated: animated,
                isWarmSessionActive: false,
                isLocalCaptureActive: localDictation.isActive
            )
            return
        }

        if dictationEdits.isTracking {
            dictationEdits.tick { editContext }
        }
        if logDictationEdits.isTracking {
            logDictationEdits.tick { editContext }
        }

        localDictation.healIfStalled(now: now)
        viewModel.setRecoveringLeftRecording(localDictation.isRecoveringLeftRecording)
        syncMicHold(now: now)
        let localSnapshot = localDictation.snapshot(now: now)
        let appSnapshot = bridge.keyboardSnapshot()
        let snap = localSnapshot ?? appSnapshot
        // Keep the idle trigger mounted until the touch commits or abandons its capture.
        if let armedWarmJobID, appSnapshot.jobID == armedWarmJobID,
           appSnapshot.state == .recording || appSnapshot.state == .starting {
            schedulePoll(force: false)
            return
        }
        // Forget the committed warm job once Tell moved on to another job or finished it,
        // so the route can leave `.warm` only after our dictation actually ended.
        if let active = warmDictationJobID, armedWarmJobID == nil, viewModel.pendingCommand == nil,
           !appSnapshot.isWarmDictationActive(jobID: active, at: now) {
            warmDictationJobID = nil
        }
        // Build 37 D1: a fresh keyboard instance reopened while Tell is still starting,
        // recording or transcribing a warm dictation adopts that job again. Otherwise the
        // route falls back to `.inKeyboard`/`.opensHex` and may start an unnecessary WebKit
        // capture instead of keeping Stop/Done attached to the running warm recording.
        if warmDictationJobID == nil, armedWarmJobID == nil, viewModel.pendingCommand == nil,
           let reattached = appSnapshot.reattachableWarmJobID(at: now) {
            warmDictationJobID = reattached
        }
        if let timeline = warmStartTimeline, timeline.observe(snap, now: now) { warmStartTimeline = nil }
        var insertedResult = false

        // The keyboard's own dictation, and Hex's even while one of the keyboard's is on screen.
        // Only while shown: a keyboard iOS starts afresh as you come back from Hex syncs in
        // viewWillAppear, when its field is connected. Earlier inserts never reach the field
        // though the proxy takes them (iPad, TestFlight build 115).
        if isShown {
            if let localSnapshot, insertResult(of: localSnapshot, source: "keyboard", now: now) {
                insertedResult = true
            } else if let localSnapshot, localSnapshot.hasDeliverableResult(at: now),
                      !localSnapshot.canAutoInsert(in: currentDocument, at: now) {
                // Finished for another field, or one UIKit didn't name: offered, never typed here.
                localDictation.holdFinishedResult()
            }
            if insertResult(of: appSnapshot, source: "app", now: now) {
                insertedResult = true
            }
            // Build 35: no silent auto-insert of held/recovered dictations; they are always
            // offered below as the manual one-tap "Insert last dictation" chip.
        }
        refreshOfferedDictation(app: appSnapshot, now: now)

        if sideWorkDue { syncLanguageState() }

        let previousRoute = viewModel.route
        let previousStage = viewModel.stagePhase
        viewModel.applyBridgeState(
            hasFullAccess: true,
            snapshot: snap,
            isModelInstalled: bridge.isModelInstalled,
            style: bridge.style,
            now: now,
            clearPending: insertedResult,
            animated: animated,
            isWarmSessionActive: appSnapshot.isWarmActiveForKeyboard(
                armedJobID: armedWarmJobID,
                activeJobID: warmDictationJobID,
                at: now
            ),
            isLocalCaptureActive: localDictation.isActive
        )

        // A provisional touch can still be abandoned. Confirm once, when the
        // microphone is live. The full keyboard already gives its own start impact.
        if isShown, fullKeyboard == nil, previousStage != .recording,
           viewModel.stagePhase == .recording, allowsKeyHaptics {
            recordingHaptics.impactOccurred(intensity: 0.65)
            barSelectionHaptics.prepare()
        }
        if previousRoute == .warm, viewModel.route == .inKeyboard {
            prepareLocalDictationIfNeeded()
            autoStartLocalIfPending()
        }
        if viewModel.stagePhase == .starting || viewModel.stagePhase == .recording || viewModel.stagePhase == .transcribing {
            closeBarEmojiPanel()
        }
        remountSurfaceIfDue(now: now)
        schedulePoll(force: false)
    }

    // MARK: - Delivering dictations

    /// The field the keyboard is in, when UIKit names it.
    private var currentDocument: UUID? {
        TypingLogTraits.documentIdentifier(of: textDocumentProxy)
    }

    /// Inserts `snap`'s finished dictation once, while it's deliverable.
    /// The strip's open-microphone notice follows the page's hold; one the page outlived (a lost
    /// "released") is closed here.
    private func syncMicHold(now: TimeInterval) {
        localDictation.showsMicHold = fullKeyboard != nil
        let until = localDictation.micHeldUntil
        let left = KeyboardMicHold.secondsLeft(until: until, now: now)
        if until != nil, left == nil || fullKeyboard == nil {
            localDictation.endMicHold(left == nil ? "time" : "no strip to show it in")
        } else if let until, let left {
            localDictation.checkMicHold(until: until, seconds: left)
        }
        viewModel.setMicHoldSecondsLeft(localDictation.micHeldUntil == nil ? nil : left)
    }

    private func insertResult(of snap: KeyboardSnapshot, source: String, now: TimeInterval) -> Bool {
        guard bridge.delivery(of: snap, in: currentDocument, at: now) == .insert,
              let resultID = snap.resultID, let transcript = snap.transcript else { return false }
        insertDictation(
            transcript,
            resultID: resultID,
            heard: snap.heard,
            stages: snap.stages,
            translationFailure: snap.translationFailure,
            source: source
        )
        if source == "keyboard" {
            localDictation.markDelivered(resultID: resultID)
            KeyboardSelfDictation().clearHandedToHex()
        }
        return true
    }

    private struct OfferedDictation {
        let id: String
        let text: String
        let heard: String?
        let held: Bool
        let stages: DictationStages?
        let translationFailure: TranslationFailure?
        let stoppedAfter: TimeInterval?
    }

    /// What the strip's Insert/Paste dictation inserts.
    private var offeredDictation: OfferedDictation?
    /// An offer the person dismissed with ✕ or typed over: don't bring the same one back.
    private var dismissedOfferID: String?

    /// A held dictation for another field while fresh, else Hex's result that came too late
    /// to go in by itself (the keyboard wasn't up, or came back after it). Never one already
    /// inserted or dismissed.
    private func refreshOfferedDictation(app: KeyboardSnapshot, now: TimeInterval) {
        var offer: OfferedDictation?
        if let held = bridge.heldDictationToOffer(in: currentDocument, at: now, dismissedID: dismissedOfferID) {
            offer = OfferedDictation(
                id: held.id, text: held.text, heard: held.heard, held: true,
                stages: held.stages, translationFailure: held.translationFailure,
                stoppedAfter: held.stoppedAfter
            )
        }
        if offer == nil, dismissedOfferID != app.resultID,
           bridge.delivery(of: app, in: currentDocument, at: now) == .offer,
           let id = app.resultID, let text = app.transcript {
            offer = OfferedDictation(
                id: id, text: text, heard: app.heard, held: false,
                stages: nil, translationFailure: nil, stoppedAfter: nil
            )
        }
        if offer?.id != offeredDictation?.id {
            viewModel.showStoppedNote(offer?.stoppedAfter)
        }
        offeredDictation = offer
        viewModel.setOfferedDictation(offer?.text, isHeld: offer?.held == true)
    }

    private func pasteOfferedDictation() {
        guard let offer = offeredDictation else { return }
        // The durable draft stays in the App Group until insertText actually ran below; only
        // then is its history completed and its protected WAV/queue entry cleared — strictly
        // for the exact ID and text this offer showed. A newer draft B is never touched.
        let heldDraft = offer.held ? bridge.heldDictation.flatMap {
            $0.id == offer.id && $0.text == offer.text ? $0 : nil
        } : nil
        offeredDictation = nil
        viewModel.dismissOfferedDictation()
        insertDictation(
            offer.text,
            resultID: offer.id,
            heard: offer.heard,
            stages: offer.stages,
            translationFailure: offer.translationFailure,
            source: offer.held ? "keyboard" : "app"
        )
        if let heldDraft {
            KeyboardInterruptedRecording.completeDelivery(of: heldDraft)
            bridge.clearHeldDictationIfMatches(offer.id, text: offer.text)
        }
    }

    // MARK: - Recent dictations (long press on the Tell key)

    /// Reads the newest three saved dictations (app-published history merged with the App
    /// Group spool) and shows them over the keyboard.
    private func showRecentDictations() {
        guard viewModel.hasFullAccess else { return }
        viewModel.presentRecentDictations(KeyboardRecentDictations.load(defaults: bridge.sharedDefaults))
    }

    /// One tap in the recent-dictations list inserts that text into the current field right
    /// away, with the usual spacing, undo and typing-log handling.
    private func insertRecentDictation(_ entry: TellHistoryEntry) {
        guard let text = KeyboardRecentDictations.insertionText(for: entry) else { return }
        clearOfferedDictation(dismissed: true)
        insertDictation(
            text,
            resultID: "recent-\(entry.id)",
            heard: nil,
            stages: nil,
            translationFailure: nil,
            source: "recent"
        )
    }

    /// ✕ on the chip: drop the hint (the text already sits in Verlauf) and clear both keyboards.
    private func dismissOfferedDictation() {
        clearOfferedDictation(dismissed: true)
    }

    /// Typing or starting a new dictation replaces the offered text's hint. With no visible
    /// offer this must stay a purely in-memory check: zero App Group reads per typed key.
    private func clearOfferedDictationAfterTyping() {
        guard offeredDictation != nil else { return }
        clearOfferedDictation(dismissed: true)
    }

    private func clearOfferedDictation(dismissed: Bool) {
        guard let offer = offeredDictation else { return }
        if dismissed { dismissedOfferID = offer.id }
        if offer.held {
            bridge.dismissHeldDictation(matchingID: offer.id, text: offer.text)
        }
        offeredDictation = nil
        viewModel.dismissOfferedDictation()
    }

    private func insertDictation(
        _ transcript: String,
        resultID: String,
        heard: String?,
        stages: DictationStages?,
        translationFailure: TranslationFailure? = nil,
        source: String
    ) {
        // A two-thumb Dictate's words replace the range it picked, if the field still shows
        // it; either way, the context below is read after that, so spacing sees the result.
        fullKeyboard?.applyPendingSelectionDictation()
        // No live field typing exists in the product path: the final dictation goes in once.
        let context = editContext
        let insertion = TranscriptFormatter.insertionText(
            for: transcript,
            beforeContext: context.before,
            afterContext: context.after,
            isWord: dictationWordCheck()
        )
        if learnsFromDictation {
            dictationEdits.willInsert(heard: heard, inserted: insertion, context: context)
        } else {
            dictationEdits.finish(context)
        }
        if let log = typingLog, log.isRecording {
            // A translation can't be compared with what was heard.
            let logHeard = stages?.translated == nil ? (heard ?? stages?.raw) : nil
            logDictationEdits.willInsert(heard: logHeard, inserted: insertion, context: context)
        } else if logDictationEdits.isTracking {
            logDictationEdits.finish(context)
        }
        textDocumentProxy.insertText(insertion)
        bridge.recordDelivery(resultID: resultID)
        fullKeyboard?.didInsertDictation(
            insertion, before: context.before ?? "", after: context.after ?? "", resultID: resultID
        )
        typingLog?.dictation(
            source: source,
            resultID: resultID,
            style: bridge.style.rawValue,
            stages: stages,
            delivered: transcript,
            inserted: insertion
        )
        observeDictationEdits(fromKeys: true)
        if !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bridge.recordSuccessfulDictation()
            if allowsKeyHaptics {
                insertionHaptics.notificationOccurred(.success)
                if fullKeyboard == nil { recordingHaptics.prepare() }
            }
        }
        showTranslationNote(translationFailure)
    }

    /// Translate what I say pasted a dictation as spoken: both keyboards say so with the fix
    /// for a few seconds, or until the next dictation.
    private func showTranslationNote(_ failure: TranslationFailure?) {
        translationNoteWork?.cancel()
        translationNoteWork = nil
        if viewModel.translationNote != failure {
            viewModel.translationNote = failure
            fullKeyboard?.refreshStrip()
        }
        guard let failure else { return }
        UIAccessibility.post(notification: .announcement, argument: "\(TranslationFailure.note). \(failure.fix)")
        let work = DispatchWorkItem { [weak self] in self?.showTranslationNote(nil) }
        translationNoteWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.translationNoteDuration, execute: work)
    }

    // MARK: - The dictation bar's emoji panel

    /// The full keyboard's emoji panel in place of the dictation bar, at the full keyboard's
    /// height (the bar's 146 pt can't hold its grid); its back key (in place of ABC) goes back to the bar. No
    /// search: its query is typed on letter keys the bar doesn't have.
    private func openBarEmojiPanel() {
        guard barEmojiPanel == nil, fullKeyboard == nil, let surface else { return }
        let language = viewModel.effectiveLanguage
            .flatMap { Locale(identifier: $0).language.languageCode?.identifier } ?? "en"
        guard let library = barEmojiLibrary?.language == language ? barEmojiLibrary
            : EmojiLibrary.bundled(language: language, bundle: Bundle(for: FullKeyboardView.self)) else { return }
        barEmojiLibrary = library
        typingLog?.ui("emoji_open")
        let orientation = FullKeyboardView.orientation(for: traitCollection)
        let panel = EmojiPanelView(library: library, usage: EmojiUsageStore())
        panel.metrics = KeyboardMetrics.for(orientation, innerWidth: view.bounds.width)
        panel.palette = FullKeyboardPalette(isDark: FullKeyboardPalette.isDark(traits: traitCollection))
        panel.showsKeyPopups = FullKeyboardSettings().keyPopups
        panel.showsSearch = false
        panel.returnsToBar = true
        panel.onKeyDown = { [weak self] in self?.viewModel.onKeyFeedback?() }
        panel.onSelectionStep = { [weak self] in self?.viewModel.onKeyFeedback?() }
        panel.onInsert = { [weak self, weak panel] text, entry, source in
            guard let self else { return }
            self.clearOfferedDictationAfterTyping()
            self.typingLog?.edit("insert", [
                TypingLogField("inserted", .string(text)),
                TypingLogField("src", .string("emoji_\(source)")),
            ])
            self.textDocumentProxy.insertText(text)
            self.observeDictationEdits(fromKeys: true)
            if let panel, entry < panel.library.entries.count {
                panel.usage.record(panel.library.entries[entry].emoji)
            }
        }
        panel.onDelete = { [weak self] in self?.viewModel.onDelete?() }
        panel.onDeleteRepeat = { [weak self] _ in self?.viewModel.onDelete?() }
        panel.onLetters = { [weak self] in
            self?.typingLog?.ui("emoji_close")
            self?.closeBarEmojiPanel()
        }
        panel.translatesAutoresizingMaskIntoConstraints = false
        (view as? KeyboardInputView)?.noteHexSubview(panel)
        view.insertSubview(panel, aboveSubview: surface)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            panel.topAnchor.constraint(equalTo: view.topAnchor),
            panel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        surface.isHidden = true
        barEmojiPanel = panel
        applyHeight(KeyboardLayout.height(for: orientation))
        panel.fill(before: textDocumentProxy.documentContextBeforeInput)
    }

    private func closeBarEmojiPanel() {
        guard let panel = barEmojiPanel else { return }
        panel.tearDown()
        panel.removeFromSuperview()
        barEmojiPanel = nil
        surface?.isHidden = false
        applyBarInset()
    }

    // MARK: - In-keyboard dictation

    /// Whether the Dictate and Hex keys dictate in the keyboard; nil until first decided.
    private var localDictationAvailable: Bool?
    private var lastAvailabilityNote: TimeInterval = 0

    /// Feeds in-keyboard dictation availability and any handoff reason into `viewModel` so
    /// `viewModel.route` stays the single source of truth for every tap and hold.
    private func syncLocalDictationAvailability(access: Bool) {
        guard KeyboardLocalDictation.isSupported else { return }
        guard access || localDictation.isActive else {
            if viewModel.onLocalDictateTap != nil { viewModel.onLocalDictateTap = nil }
            viewModel.opensHexReason = nil
            localDictationAvailable = nil
            return
        }
        let reason: KeyboardSelfDictation.Reason? = localDictation.isActive
            ? nil
            : KeyboardSelfDictation().handoffReason(
                hasMemoryToStart: localDictation.hasMemoryToStart,
                includeRecentHandoff: false
            )
        let available = reason == nil
        viewModel.opensHexReason = reason
        guard available != localDictationAvailable else { return }
        // Noted at most every 5 s, as the footprint can hover at the line.
        let now = Date().timeIntervalSince1970
        if localDictationAvailable != nil || !available, now - lastAvailabilityNote >= 5 {
            lastAvailabilityNote = now
            let change: String = switch reason {
            case nil: "dictating in the keyboard"
            case .speechModel, .languageUnavailable: "speech model missing here, Dictate says so"
            case .memory, .openedHex: "short of memory, Dictate says so"
            }
            KeyboardProbeLog.shared.write("\(change) \(KeyboardProbeLog.memory())")
        }
        let wasAvailable = localDictationAvailable
        localDictationAvailable = available
        viewModel.onLocalDictateTap = available ? { [weak self] in
            guard let self else { return }
            self.autoStartPending = false
            self.clearOfferedDictation(dismissed: true)
            // The route was fixed at touch-down: finish this gesture on the local route even if
            // a warm session came up meanwhile. Never hand it to warm or discard its capture.
            let pressedAt = self.takeHexKeyPress()
            self.viewModel.unlockRouteAfterPress()
            self.localDictation.start(
                in: self.view,
                microphone: self.bridge.microphone,
                pressedAt: pressedAt
            )
        } : nil
        viewModel.localDictationChanged(available: available, was: wasAvailable, reason: reason)
    }

    /// Loads in-keyboard dictation's capture page once the keyboard has shown
    /// (`scheduleLaunchWork`, after its first frame), so the Hex key only waits for the
    /// microphone. Only when the route dictates in the keyboard; `prepare` checks memory.
    private func prepareLocalDictationIfNeeded() {
        guard !memoryWarned, viewModel.route == .inKeyboard else { return }
        localDictation.prepare(in: view)
        if localDictation.isCaptureReady { autoStartLocalIfPending() }
    }

    // MARK: - Dictation language

    /// The dictation language's dictionary, for lowercasing a dictation that continues a
    /// sentence; nil (case kept) when the iPhone has no dictionary for it.
    private func dictationWordCheck() -> ((String) -> Bool)? {
        let settings = LanguageSettings()
        let germanFallback = (fullKeyboard?.engine.language == .german || settings.keyboardLanguages == [.german]) ? "de-DE" : nil
        let language = settings.resolvedDictationLanguage
            ?? settings.effectiveDictationLanguage
            ?? germanFallback
            ?? Locale.preferredLanguages.first
            ?? "de-DE"
        guard TranscriptFormatter.lowercasesContinuations(in: language),
              let code = KeyboardLanguage.spellCheckLanguage(
            forDictation: language,
            available: UITextChecker.availableLanguages
        ) else { return nil }
        let checker = SystemTextChecker(language: code)
        return { checker.isWordValid($0) }
    }

    /// What `syncLanguageState` last read, so the 25 Hz poll only works out the choices on a change.
    private var languageSignature: String?
    /// Apple Speech's languages are listed once per keyboard process.
    private static var didListDictationLanguages = false

    /// Settings › Dictation language, what Automatic picks, and the switch's choices, plus
    /// Translate what I say's target and paste switch, from the App Group (iOS 26, where
    /// dictation is Apple Speech).
    private func syncLanguageState() {
        guard KeyboardLocalDictation.isSupported else { return }
        let settings = LanguageSettings()
        let explicit = settings.dictationLanguage
        // Automatic follows the keyboard's language while it switches between two or more,
        // and defaults to German ("de-DE") on the German QWERTZ layout before Apple Speech resolves.
        let germanDefault: String? = (fullKeyboard?.engine.language == .german || settings.keyboardLanguages == [.german]) ? "de-DE" : nil
        let automatic = settings.keyboardDictationLanguage() ?? settings.automaticDictationLanguage ?? germanDefault
        let recent = settings.recentDictationLanguages
        let removed = settings.removedDictationLanguages
        let supported = settings.supportedDictationLanguages
        let translation = DictationTranslationSettings()
        let target = translation.isEnabled ? translation.targetLanguage : nil
        // Apple's translation (iOS 26+) backs the keyboards' Translate to <language> switch.
        let translationLanguage: String? = if #available(iOS 26.0, *) { translation.targetLanguage } else { nil }
        let translationLanguages = Self.translationLanguages
        let hinglish = HinglishSettings().isEnabled
        let greeklish = GreeklishSettings().isEnabled
        let signature = [
            explicit ?? "", automatic ?? "", recent.joined(separator: ","), removed.joined(separator: ","),
            "\(supported.count)",
            target ?? "", "\(hinglish)", "\(greeklish)",
            translationLanguage ?? "", "\(translationLanguages?.count ?? -1)",
        ].joined(separator: "|")
        guard signature != languageSignature else { return }
        languageSignature = signature
        let choices = settings.keyboardLanguageChoices(hinglish: hinglish, greeklish: greeklish)
        let more = DictationLanguageSwitch.more(choices: choices, preferred: Locale.preferredLanguages, supported: supported)
        if viewModel.dictationLanguage != explicit { viewModel.dictationLanguage = explicit }
        if viewModel.automaticLanguage != automatic { viewModel.automaticLanguage = automatic }
        if viewModel.languageChoices != choices { viewModel.languageChoices = choices }
        if viewModel.moreLanguages != more { viewModel.moreLanguages = more }
        if viewModel.translationTarget != target { viewModel.translationTarget = target }
        if viewModel.translationLanguage != translationLanguage { viewModel.translationLanguage = translationLanguage }
        let targets = translationLanguage.map {
            DictationTranslationSettings.targetChoices(
                current: $0,
                dictation: choices,
                preferred: Locale.preferredLanguages,
                supported: translationLanguages
            )
        } ?? []
        if viewModel.translationTargetChoices != targets { viewModel.translationTargetChoices = targets }
        listTranslationLanguagesIfNeeded()
    }

    /// Apple's translation languages (minimal identifiers), listed once per keyboard process
    /// so the Hex key menu offers only targets Apple can translate into.
    private static var translationLanguages: [String]?
    private static var didListTranslationLanguages = false

    private func listTranslationLanguagesIfNeeded() {
        guard #available(iOS 26.0, *), hasFullAccess, mayRunOptionalWork, !Self.didListTranslationLanguages else { return }
        Self.didListTranslationLanguages = true
        Task { [weak self] in
            Self.translationLanguages = await DictationTranslator.supportedTargets()
            self?.languageSignature = nil
            self?.syncLanguageState()
        }
    }

    /// Asks Apple Speech which languages it has and what Automatic picks, so the switch can
    /// offer them before Hex has listed them.
    private func listDictationLanguagesIfNeeded() {
        guard #available(iOS 26.0, *), hasFullAccess, !Self.didListDictationLanguages else { return }
        Self.didListDictationLanguages = true
        Task { [weak self] in
            _ = await AppleSpeechLanguages.options()
            _ = await AppleSpeechLanguages.automatic()
            self?.languageSignature = nil
            self?.syncLanguageState()
        }
    }

    /// Every two seconds: Full Access or the keyboard choice may have changed in Tell or Settings.
    private func remountSurfaceIfDue(now: TimeInterval) {
        let bucket = Int(now / 2.0)
        guard bucket != lastRemountBucket else { return }
        lastRemountBucket = bucket
        mountSurface()
    }

    private func updateKeyboardTraits() {
        let globe = needsInputModeSwitchKey
        if viewModel.needsGlobeKey != globe {
            viewModel.needsGlobeKey = globe
        }
        // No interface style override: iOS already gives the keyboard the field's appearance
        // (a field that asks for a dark keyboard gets dark traits in light mode, like the system
        // keyboard), while the document proxy's `keyboardAppearance` can go stale.
        let nextReturn = ReturnKeyStyle(textDocumentProxy.returnKeyType)
        if viewModel.returnKey != nextReturn {
            viewModel.returnKey = nextReturn
        }
        let returnOn = ReturnKeyStyle.isEnabled(
            automatically: textDocumentProxy.enablesReturnKeyAutomatically,
            hasText: textDocumentProxy.hasText
        )
        if viewModel.returnKeyEnabled != returnOn {
            viewModel.returnKeyEnabled = returnOn
        }
        // As the full keyboard's emoji key: fields that take any text.
        let takesEmoji: Bool = {
            guard case .keys(let kind, _) = KeyboardFieldRouting.route(for: textDocumentProxy.keyboardType), kind.takesWords else { return false }
            return textDocumentProxy.keyboardType != .asciiCapable
        }()
        let showsEmoji = emojiKeySetting && takesEmoji
        if viewModel.showsEmojiKey != showsEmoji {
            viewModel.showsEmojiKey = showsEmoji
        }
    }

    /// In-keyboard dictation starts listening as the finger lands on the Hex key, not when the
    /// touch has become a tap (on lifting) or a hold (0.35 s): both keep that capture, and a
    /// slide to the menu or a cancelled touch drops it (`onHexKeyAbandon`). The same checks as
    /// the Hex key's own choice of in-keyboard dictation; a warm Hex session records instead.
    private func hexKeyPressed(at time: TimeInterval) {
        autoStartPending = false
        hexKeyPressedAt = time
        // Fast path: trigger capture/warm command first, without a full bridge sync (up to six
        // App Group file reads on the main actor) ahead of the touch-down capture.
        guard viewModel.stagePhase == .idle || viewModel.stagePhase == .failed else { return }
        if fullKeyboard == nil, allowsKeyHaptics { recordingHaptics.prepare() }
        // Fix the route once at touch-down: a warm-session transition during the press can
        // neither hijack a local capture nor discard one already running.
        let route = viewModel.route
        if route == .warm || route == .inKeyboard { viewModel.lockRouteForPress() }
        if route == .warm {
            armWarmDictation(pressedAt: time)
        } else if route == .inKeyboard {
            localDictation.arm(in: view, microphone: bridge.microphone, pressedAt: time)
        }
        schedulePoll(force: false)
    }

    /// The touch-down that led to this start, if it was the Hex key's in the last 2 s.
    private func takeHexKeyPress() -> TimeInterval? {
        defer { hexKeyPressedAt = nil }
        guard let at = hexKeyPressedAt, Date().timeIntervalSince1970 - at < 2 else { return nil }
        return at
    }

    private func armWarmDictation(pressedAt: TimeInterval) {
        guard armedWarmJobID == nil else { return }
        let jobID = UUID().uuidString
        let now = Date().timeIntervalSince1970
        armedWarmJobID = jobID
        warmDictationJobID = jobID
        warmStartTimeline = WarmStartTimeline(jobID: jobID, pressedAt: pressedAt, sentAt: now)
        // Provisional: Tell drops it by itself unless this keyboard confirms it, so a keyboard
        // that ends right after the touch never leaves Tell recording. The touch timestamp
        // travels with the command so Tell's AudioTapHub includes the lag in its pre-roll.
        bridge.send(
            .start, jobID: jobID, style: viewModel.style, sentAt: now,
            document: currentDocument, provisional: true, pressedAt: pressedAt
        )
        armedWarmTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.abandonWarmDictation()
        }
    }

    private func abandonWarmDictation() {
        armedWarmTimer?.cancel()
        armedWarmTimer = nil
        viewModel.unlockRouteAfterPress()
        if let jobID = armedWarmJobID {
            armedWarmJobID = nil
            if warmDictationJobID == jobID { warmDictationJobID = nil }
            bridge.abandonWarmJob(jobID)
            warmStartTimeline = nil
            bridge.send(.cancel, jobID: jobID)
        }
    }

    private func startWarmDictation() {
        autoStartPending = false
        let now = Date().timeIntervalSince1970
        viewModel.unlockRouteAfterPress()
        let snapshot = bridge.keyboardSnapshot()
        let armed = armedWarmJobID
        guard viewModel.hasFullAccess,
              let command = snapshot.warmDictationCommand(armedJobID: armed, at: now),
              !localDictation.isActive else { return }
        clearOfferedDictation(dismissed: true)
        // A warm session that came up during a local keyboard capture never displaces it or
        // discards its audio; that route is only reached when the keyboard can't dictate locally.
        armedWarmTimer?.cancel()
        armedWarmTimer = nil
        armedWarmJobID = nil
        let touchAt = takeHexKeyPress() ?? now
        let jobID: String
        if let armed {
            jobID = armed
        } else {
            jobID = UUID().uuidString
            warmStartTimeline = WarmStartTimeline(jobID: jobID, pressedAt: touchAt, sentAt: now)
        }
        warmDictationJobID = jobID
        viewModel.setPendingCommand(
            KeyboardViewModel.PendingCommand(kind: .start, jobID: jobID, sentAt: now),
            now: now,
            animated: true
        )
        // The touch-down's recording is kept (confirm), or a new one starts, bound to this field.
        bridge.send(
            command, jobID: jobID, style: viewModel.style, sentAt: now,
            document: currentDocument, pressedAt: touchAt
        )
        syncFromBridge(animated: false)
    }

    private func stopWarmDictation() {
        let now = Date().timeIntervalSince1970
        guard viewModel.pendingCommand?.kind != .stop,
              let jobID = viewModel.pendingCommand?.jobID ?? armedWarmJobID ?? viewModel.currentSnapshot.jobID else { return }
        armedWarmTimer?.cancel()
        armedWarmTimer = nil
        armedWarmJobID = nil
        viewModel.setPendingCommand(
            KeyboardViewModel.PendingCommand(kind: .stop, jobID: jobID, sentAt: now),
            now: now,
            animated: true
        )
        bridge.send(.stop, jobID: jobID, style: viewModel.style, sentAt: now)
        schedulePoll(force: false)
    }

    private func cancelWarmDictation() {
        let now = Date().timeIntervalSince1970
        guard let jobID = viewModel.currentSnapshot.jobID ?? viewModel.pendingCommand?.jobID else { return }
        viewModel.setPendingCommand(
            KeyboardViewModel.PendingCommand(kind: .cancel, jobID: jobID, sentAt: now),
            now: now,
            animated: true
        )
        bridge.send(.cancel, jobID: jobID, style: viewModel.style, sentAt: now)
        schedulePoll(force: false)
    }
}
