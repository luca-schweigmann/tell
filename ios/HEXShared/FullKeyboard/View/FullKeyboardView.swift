import Combine
import SwiftUI
import UIKit

/// The strip's notices, in the one order they are drawn and dismissed. Rendering and the ✕
/// both switch over this source, so no notice can appear without its dismissal path.
enum StripNoticeSource: CaseIterable, Equatable {
    /// Why the Hex key can't dictate here.
    case dictationBlock
    /// The microphone the keyboard keeps open after a dictation (`KeyboardMicHold`).
    case micHold
    /// Where to stop iOS asking Allow Paste.
    case allowPaste
    /// Add the word you held to the vocabulary.
    case vocabulary
    /// A dictation the keyboard closing cut short: where, and Paste.
    case stopped
    /// The last dictation went in as spoken while Translate was on.
    case translation
    /// The speech model the keyboard would dictate with isn't downloaded.
    case model
    /// A held dictation from another field: "Insert last dictation" with its own ✕.
    case lastDictation

    /// First present wins. The order matches the declaration, and `KeyboardStripView` gets
    /// the chosen notice only after this resolution, so notice and suggestions stay exclusive.
    static let priority: [StripNoticeSource] = [
        .dictationBlock, .micHold, .allowPaste, .vocabulary, .stopped, .translation, .model,
        .lastDictation,
    ]
}

/// The experimental full keyboard: a 3-slot suggestion strip, QWERTY keys with the Hex key
/// right of space, long-press accents, and the recording panel that replaces both while Hex records.
/// Dictation state comes from the same `KeyboardViewModel` the dictation bar uses.
@MainActor
final class FullKeyboardView: UIView {
    let model: KeyboardViewModel
    let engine: FullKeyboardEngine
    weak var hostController: UIInputViewController? {
        didSet {
            configureGlobe()
            // `init` resolves the language before the controller attaches (it is the caller's
            // to set), so report what is already known, not only later changes.
            if let reportedInputModeLanguage {
                hostController?.primaryLanguage = reportedInputModeLanguage
            }
            // Adaptive touch learned on disk needs Full Access, which only the attached
            // controller knows; rebind without repeating the whole settings pass.
            if hostController != nil { syncAdaptiveTouch() }
        }
    }

    /// Fixtures force light or dark and portrait or landscape; the keyboard follows its field.
    var appearanceOverride: Bool? { didSet { applyAppearance() } }
    var orientationOverride: KeyboardOrientation? { didSet { setNeedsLayout() } }
    /// Haptics need Full Access.
    var allowsHaptics: () -> Bool = { false } {
        didSet {
            if allowsHaptics() {
                keyTicks.prepare()
                selectionHaptics.prepare()
            }
        }
    }
    /// Draws a stand-in backdrop where there is no system keyboard behind the view.
    var drawsBackdrop = false { didSet { applyAppearance() } }
    /// The keys typed, deleted, or pasted something (Learn how I type follows dictations).
    var onTextEdit: (() -> Void)?
    /// Undo dictation took the last dictation back.
    var onUndoDictation: (() -> Void)?
    /// The return key is about to type its line break.
    var onReturnKey: (() -> Void)?

    let stripView = KeyboardStripView()
    /// The strip's two-thumb selection: the range, then its actions (Settings › Labs).
    let selectionStrip = TrackpadSelectionStripView()
    /// The keys' touch surface; tests feed it touch samples.
    let plane: KeyboardKeyPlaneView
    let callout = KeyCalloutView()
    let accentCallout = AccentCalloutView()
    let hexKey = HexKeyControl()
    let globeButton = UIButton(type: .custom)
    /// The words' side of the soft edge the recording bar's dots come out of the Hex key behind
    /// (`StripRevealMask`); only while the bar is coming, shown, or going.
    var wordsMask: StripRevealMask?
    var recordingPanel: HexKeyRecordingPanel?
    /// While recording, the keyboard can collapse to a 52 pt mini bar so the chat stays readable.
    var isRecordingCollapsed = false
    var recordingMiniBar: RecordingMiniBar?
    let recordingMinimizeButton = PanelKeyButton()
    var didConfigureRecordingMinimizeButton = false
    /// The words so far over the keys while recording (Show words as you speak).
    let livePreview = LiveDictationPreviewHost()
    private var styleMenu: HexStyleMenuView?
    private(set) var palette = FullKeyboardPalette(isDark: false)
    private var didApplyPalette = false
    private var subscriptions: Set<AnyCancellable> = []
    private var modelRefreshScheduled = false
    var showsRecording = false
    /// The Hex key's last tap or hold started a dictation here (not by opening Hex).
    private var dictatingFromHexKey = false
    var isHoldingToDictate: Bool {
        dictatingFromHexKey && (hexKey.isHolding || barHold.state == .fired)
    }

    func stopHoldIfNeeded() {
        guard isHoldingToDictate else { return }
        hexKeyReleased(from: "keyboard_disappear")
    }
    /// A finger on the bar where no word is: holding it dictates as holding the Hex key does.
    private var barHold = HexKeyGesture()
    private var barHoldTouch: UITouch?
    private var barHoldWork: DispatchWorkItem?
    private var lastDictation: DictationUndo?
    /// The field (documentIdentifier) `lastDictation` was inserted into. Kept until Undo/the
    /// correction completes; a document/field change within the 12 s window discards them.
    private var lastDictationDocument: UUID?
    /// One-tap alternatives for the dictation just inserted, valid only while its exact text is
    /// still immediately before the cursor unchanged.
    private var lastDictationAlternatives: [DictationAlternative] = []
    private struct PendingCorrection {
        let undo: DictationUndo
        let alternatives: [DictationAlternative]
        let document: UUID?
        let deadline: TimeInterval
    }
    private var pendingCorrection: PendingCorrection?
    private let inputModeListTouch = InputModeListTouch()
    /// The model's stage last seen, for a selection's dictation ending
    /// (`FullKeyboardView+Selection`).
    var lastStagePhase: KeyboardViewModel.StagePhase?
    var selectionDictationStarted = false
    var selectionDictationClear: DispatchWorkItem?
    /// A selection took the strip: whether it was hidden before, so it goes back that way.
    var stripWasHiddenBeforeSelection = false
    var selectionTookStrip = false

    /// A word you typed whose slot you held: the strip offers Add to vocabulary until the text
    /// changes (`FullKeyboardView+Vocabulary`).
    var vocabularyOffer: String?
    private var undoHideWork: DispatchWorkItem?
    /// The Hex key was tapped without Full Access: the strip says what dictation needs.
    var showsFullAccessHint = false
    var fullAccessHintHideWork: DispatchWorkItem?
    /// How long the Full Access hint stays unless a key or the strip is used first.
    static let fullAccessHintDuration: TimeInterval = 8
    private let haptics = UIImpactFeedbackGenerator(style: .light)
    private let dictationStartHaptics = UIImpactFeedbackGenerator(style: .rigid)
    /// Every key's touch-down tick (letters, space, delete and its repeats, shift, 123,
    /// return, suggestions), as hard as Settings › Keyboard › Strength asks. The Hex key's hold
    /// and its menu keep `haptics`' fuller thud.
    var hapticStrength: KeyHapticStrength = .light {
        didSet {
            guard hapticStrength != oldValue else { return }
            keyTicks = UIImpactFeedbackGenerator(style: Self.keyTickStyle(hapticStrength))
            if allowsHaptics() { keyTicks.prepare() }
        }
    }
    private var keyTicks = UIImpactFeedbackGenerator(style: FullKeyboardView.keyTickStyle(.light))

    /// Apple's key haptic is a crisp tick, so every strength is a rigid impact (the sharpest
    /// style) but Strong, a fuller medium one. Light, the default, is 0.5 of a rigid tap and
    /// Medium 0.8; before both, a 0.65 light impact felt much weaker than Apple's to testers.
    static func keyTickStyle(_ strength: KeyHapticStrength) -> UIImpactFeedbackGenerator.FeedbackStyle {
        strength == .strong ? .medium : .rigid
    }

    static func keyTickIntensity(_ strength: KeyHapticStrength) -> CGFloat {
        switch strength {
        case .light: 0.5
        case .medium: 0.8
        case .strong: 1
        }
    }
    private let selectionHaptics = UISelectionFeedbackGenerator()
    private(set) lazy var trackpadHaptics: TrackpadHapticFeedback = {
        let feedback = TrackpadHapticFeedback(driver: UIKitTrackpadHapticDriver(selectionGenerator: selectionHaptics))
        feedback.allowsHaptics = { [weak self] in self?.allowsHaptics() ?? false }
        feedback.boundaryHapticsEnabled = { [weak self] in self?.engine.trackpadSelectionState.hapticsEnabled ?? false }
        return feedback
    }()
    let clipboard = KeyboardClipboardTracker()
    /// What the strip's Paste chip offers now.
    var stripOffer: KeyboardClipboardOffer?
    /// Settings › Labs › Hide word suggestions: the strip keeps its height, chips,
    /// status and notices but shows no words (`refreshStrip`).
    private var hidesWordSuggestions = false
    /// Settings › Labs › Emoji shortcodes, cached by `syncEmojiShortcodes`: the strip
    /// offers emoji for a ":name" and the closing ":" completes one while it is on.
    private(set) var emojiShortcodesEnabled = false
    /// Settings › Labs › Key colors: Automatic keeps iOS's glass; another theme
    /// paints the keyboard's own colours. Read again by `syncSettings`, which rebuilds the
    /// palette when it changes.
    private var keyboardTheme = FullKeyboardSettings().effectiveKeyboardTheme
    /// A paste iOS asked about or refused: the strip points to the setting that stops it.
    var showsAllowPasteHint = false
    var showsModelNotice = false
    var allowPasteHintHideWork: DispatchWorkItem?
    static let allowPasteHintDuration: TimeInterval = 8

    // MARK: Emoji (Settings › Keyboard › Emoji; FullKeyboardView+Emoji.swift)

    /// The keys' target: the field, or the emoji search while you search.
    let routedTarget: EmojiRoutedTarget
    /// Fixtures turn the emoji key, and with it the emoji suggestions, on or off; otherwise the
    /// App Group's switches.
    var emojiOverride: Bool? { didSet { refreshEmojiKey() } }
    /// Fixtures and tests turn the emoji suggestions alone on or off.
    var emojiSuggestionsOverride: Bool? { didSet { refreshEmojiKey() } }
    /// The strip offers emoji here: Emoji suggestions on, in a field that takes emoji.
    var showsEmojiSuggestions = false
    /// Fixtures and tests turn the ABC experiment on or off; otherwise the App Group's switch.
    var emojiLettersUnderEmojiKeyOverride: Bool? { didSet { setNeedsLayout() } }
    /// Where emoji use is kept; fixtures give a seeded store.
    var makeEmojiUsage: () -> EmojiUsageStore = { EmojiUsageStore() }
    var emojiLibrary: EmojiLibrary?
    var emojiPanel: EmojiPanelView?
    var emojiSearchField: EmojiSearchField?
    var emojiResults: EmojiRowView?
    var emojiResultEntries: [Int] = []
    var emojiSearchLift: CGFloat = 0
    /// Record typing logs, held back while you type a search.
    var suspendedTypingLog: TypingLogger?
    /// From the emoji key to the panel's suggestions laid out, for probes.
    var lastEmojiPanelLatency: TimeInterval?

    /// Exposed so unit tests can verify lazy allocation and teardown of the Metal recording panel.
    var hasAllocatedRecordingPanel: Bool { recordingPanel != nil }
    /// Hosted SwiftUI overlay for the last three saved dictations (Hex key menu).
    private var recentDictationsHost: UIHostingController<RecentDictationsOverlay>?

    init(model: KeyboardViewModel, target: KeyboardTextTarget, autocorrect: AutocorrectEngine? = nil) {
        self.model = model
        routedTarget = EmojiRoutedTarget(document: target)
        engine = FullKeyboardEngine(target: routedTarget, autocorrect: autocorrect)
        plane = KeyboardKeyPlaneView(engine: engine)
        super.init(frame: .zero)
        backgroundColor = .clear

        addSubview(stripView)
        addSubview(plane)
        addSubview(selectionStrip)
        addSubview(hexKey)
        addSubview(globeButton)
        addSubview(callout)
        addSubview(accentCallout)
        accentCallout.isHidden = true

        stripView.onSelectSuggestion = { [weak self] suggestion in
            guard let self else { return }
            self.keyFeedback()
            if suggestion.kind == .emoji {
                if self.acceptEmojiShortcode(suggestion) { return }
                self.recordEmojiUse(suggestion.replacement)
            }
            self.engine.acceptSuggestion(suggestion)
        }
        stripView.onHoldSuggestion = { [weak self] suggestion in self?.offerVocabulary(suggestion) }
        stripView.onUndoDictation = { [weak self] in self?.undoDictation() }
        stripView.onSelectAlternative = { [weak self] alternative in
            guard let self else { return }
            self.keyFeedback()
            self.applyDictationAlternative(alternative)
        }
        stripView.onDismissAlternatives = { [weak self] in self?.dismissDictationCorrections() }
        stripView.onPaste = { [weak self] in self?.pasteFromClipboard() }
        stripView.onDismissDictation = { [weak self] in self?.dismissStripNotice() }
        stripView.onDismissNotice = { [weak self] in self?.dismissStripNotice() }
        stripView.onOpenNotice = { [weak self] in
            guard let self else { return }
            self.keyFeedback()
            self.performActiveNoticeAction()
        }
        stripView.onNextKeyboard = { [weak self] in
            guard let self else { return }
            self.typingLog?.ui("next_keyboard")
            self.hostController?.advanceToNextInputMode()
        }
        stripView.onKeyboardListTouch = { [weak self] chip, event in
            if event.touches(for: chip)?.first?.phase == .began { self?.typingLog?.ui("keyboard_list") }
            guard let self, let controller = self.hostController else { return }
            self.inputModeListTouch.forward(chip, with: event, to: controller, alwaysHoldsBackTap: true)
        }
        selectionStrip.onAction = { [weak self] action in self?.selectionAction(action) }

        globeButton.accessibilityLabel = String(localized: "Next keyboard")
        globeButton.isAccessibilityElement = true
        globeButton.accessibilityIdentifier = "tell.row.globe"
        globeButton.addTarget(self, action: #selector(globeTapped), for: .touchUpInside)

        hexKey.onPress = { [weak self] at in self?.model.onHexKeyPress?(at) }
        hexKey.onPressAbandoned = { [weak self] in self?.model.onHexKeyAbandon?() }
        hexKey.onHold = { [weak self] in self?.hexKeyHeld() }
        hexKey.onHoldRelease = { [weak self] in self?.hexKeyReleased() }
        hexKey.onRecentDictations = { [weak self] in self?.showRecentDictations() }
        hexKey.onMenuOpen = { [weak self] point in
            guard let self else { return }
            // Styles and languages are for dictation, which needs Full Access.
            guard self.model.hasFullAccess else {
                self.showFullAccessHint()
                return
            }
            self.typingLog?.ui("hex_menu")
            self.showStyleMenu()
            self.forwardMenuPoint(point, release: false)
        }
        hexKey.onMenuDrag = { [weak self] point in self?.forwardMenuPoint(point, release: false) }
        hexKey.onMenuRelease = { [weak self] point in self?.forwardMenuPoint(point, release: true) }

        plane.onKeyDown = { [weak self] _ in self?.keyFeedback() }
        plane.onAccentMenuOpened = { [weak self] in self?.selectionFeedback() }
        engine.onSelectionStep = { [weak self] in self?.selectionFeedback() }
        engine.trackpadSelectionState.onHaptic = { [weak self] event in self?.trackpadHaptics.handle(event) }
        engine.trackpadSelectionState.onMovementKeepWarm = { [weak self] time in self?.trackpadHaptics.keepWarmDuringMovement(at: time) }
        engine.onChange = { [weak self] in self?.engineChanged() }
        engine.onEdit = { [weak self] in
            guard let self else { return }
            if self.routedTarget.isSearching {
                self.refreshEmojiSearch()
                return
            }
            self.hideUndo()
            self.vocabularyOffer = nil
            self.hideFullAccessHint()
            self.hideAllowPasteHint()
            self.hideModelNotice()
            // Typing means the interrupted dictation's note has been read: the recording stays
            // in the history, the strip goes back to the words. The 60 s mic hold stays open:
            // typing and sending never end it.
            self.model.dismissStoppedNote()
            self.refreshReturnKey()
            self.refreshStrip()
            self.onTextEdit?()
        }
        engine.onReturn = { [weak self] in
            guard self?.routedTarget.isSearching == false else { return }
            self?.onReturnKey?()
        }
        engine.onEmojiKey = { [weak self] in self?.emojiKeyTapped() }
        engine.onDismissKey = { [weak self] in self?.hostController?.dismissKeyboard() }
        engine.onLanguageSwipe = { [weak self] step in
            guard let self else { return }
            if self.languages.switches {
                self.switchLanguage(by: step)
            } else {
                self.swipeDictationLanguage(by: step)
            }
        }
        routedTarget.onSearchReturn = { [weak self] in self?.endEmojiSearch() }

        // One bridge tick can change multiple @Published values. Read their final
        // values once, after objectWillChange and the synchronous assignments.
        model.objectWillChange
            .sink { [weak self] _ in
                guard let self, !self.modelRefreshScheduled else { return }
                self.modelRefreshScheduled = true
                DispatchQueue.main.async { [weak self] in
                    self?.modelRefreshScheduled = false
                    self?.refreshFromModel()
                }
            }
            .store(in: &subscriptions)

        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitVerticalSizeClass.self]) { (view: FullKeyboardView, _) in
            view.applyAppearance()
            view.setNeedsLayout()
        }

        livePreview.attach(to: self)
        // One consolidated settings/language/model pass; a fresh mount is already prepared
        // for its field (the controller skips its duplicate `prepareForField()`).
        prepareForField()
        refreshFromModel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Typing logs

    /// Record typing logs (Privacy › Advanced): set by the keyboard while a session may be logged,
    /// nil otherwise. The app's fixtures never set it.
    var typingLog: TypingLogger? {
        get { routedTarget.isSearching ? suspendedTypingLog : engine.typingLog }
        set {
            if routedTarget.isSearching {
                suspendedTypingLog = newValue
            } else {
                engine.typingLog = newValue
            }
        }
    }

    /// A typing log session began: write the layout, shift, and suggestions as they are now.
    func typingLogSessionBegan() {
        guard let log = engine.typingLog else { return }
        log.viewGeometry(size: bounds.size, safeArea: safeAreaInsets)
        engine.logState("session")
        log.commitGeometry()
        log.suggestionsChanged(engine.suggestions)
    }

    @objc private func globeTapped() {
        typingLog?.ui("globe")
    }

    // MARK: - Size

    static func orientation(for traits: UITraitCollection) -> KeyboardOrientation {
        traits.verticalSizeClass == .compact ? .landscape : .portrait
    }

    var orientation: KeyboardOrientation {
        orientationOverride ?? padOrientation ?? Self.orientation(for: traitCollection)
    }

    /// On an iPad, which way up its screen is (`KeyboardPadPlacement.orientation`); nil on an iPhone.
    private var padOrientation: KeyboardOrientation?

    var preferredHeight: CGFloat {
        if isRecordingCollapsed, showsRecording { return recordingCollapsedHeight }
        return keysHeight + lift
    }

    /// The strip and the keys, without the lift.
    private var keysHeight: CGFloat {
        KeyboardLayout.height(for: orientation, phoneSize: engine.phoneSize, pad: engine.pad, numberRow: engine.hasNumberRow)
    }

    /// Room above the strip for the emoji search results. The strip itself keeps its height in
    /// every state, the recording bar's included.
    private var lift: CGFloat { emojiSearchLift }

    /// Asks the host to apply `preferredHeight` now (the keyboard extension resizes itself).
    var onPreferredHeightChange: (() -> Void)?

    /// How much of the lift the view actually has yet, so nothing jumps before the host grows it.
    var appliedLift: CGFloat {
        max(0, min(lift, bounds.height - keysHeight))
    }

    /// Reads which iPhone key plane or iPad keyboard to draw from the keyboard's window.
    private func syncPosture() {
        guard let screen = window?.windowScene?.screen ?? window?.screen else { return }
        let size = screen.bounds.size
        let phoneSize = KeyboardPhoneSize.current(screenSize: size)
        let pad = Self.isPad ? KeyboardPadPlacement.current(screenSize: size, keyboardWidth: bounds.width) : nil
        let padOrientation = pad.map { KeyboardPadPlacement.orientation(screenSize: size, placement: $0, keyboardWidth: bounds.width) }
        let heightChanges = phoneSize != engine.phoneSize || pad != engine.pad || padOrientation != self.padOrientation
        engine.phoneSize = phoneSize
        engine.pad = pad
        self.padOrientation = padOrientation
        syncGlobe()
        if heightChanges { onPreferredHeightChange?() }
    }

    /// Hex's globe key where iOS asks for one, except floating on an iPad: iPadOS draws its own
    /// globe in the band under a floating keyboard.
    private func syncGlobe() {
        let globe = model.needsGlobeKey && engine.pad != .floating
        guard engine.showsGlobe != globe else { return }
        engine.showsGlobe = globe
        setNeedsLayout()
    }

    /// An iPad (the keyboard runs as an iPad keyboard even though the app is iPhone-only).
    static let isPad = UIDevice.current.userInterfaceIdiom == .pad

    // MARK: - Host events

    func warmUpTextCheckerAsync() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let checker = self.engine.autocorrect.checker as? SystemTextChecker else { return }
            checker.warmUp()
            // German's capitalisation list reads with the dictionary, off the open path, and only
            // while the German model is on: the dictionary engine never asks for it.
            if self.engine.language == .german, self.engine.letterOdds != nil,
               self.engine.autocorrect.germanCapitals == nil {
                self.engine.autocorrect.germanCapitals = GermanCapitals.bundled()
            }
            self.engine.refreshSuggestions()
        }
    }

    func loadLexicon(_ lexicon: UILexicon) {
        engine.autocorrect.loadLexicon(lexicon)
        engine.refreshSuggestions()
    }

    // MARK: - Language

    /// Fixtures pin one layout; otherwise Settings › Keyboard › Languages, whose Automatic
    /// follows the dictation language.
    var languageOverride: KeyboardLanguage? {
        didSet { syncLanguage() }
    }

    /// Fixtures pin how the letters are arranged; otherwise Settings › Keyboard › Languages ›
    /// Layout for the keys' language. Without the App Group (an iPhone that keeps it from a
    /// keyboard without Full Access) every language types on its own layout, as before.
    var letterLayoutOverride: KeyboardLetterLayout? {
        didSet { syncLanguage() }
    }

    /// Where Languages and the language last switched to are kept; tests give their own.
    var languageSettings = LanguageSettings() {
        didSet { syncLanguage() }
    }

    /// The languages the space bar switches between and the one typing now.
    private(set) var languages = KeyboardLanguageList(languages: [.english], current: .english)
    /// With Automatic, a space-bar swipe toggles only dictation. The layout is
    /// pinned to the language they showed before the swipe until the next field or an explicit
    /// layout pick. That keeps the swipe free of a layout jump.
    private var layoutLanguagePin: KeyboardLanguage?
    /// The input mode's language last reported to the host (`UIInputViewController.primaryLanguage`),
    /// so the host's spelling and autocorrection follow the language typing.
    private(set) var reportedInputModeLanguage: String?
    /// The language this keyboard last switched to, ahead of the App Group's copy, which an
    /// iPhone may not let a keyboard without Full Access write.
    private var switchedLanguage: KeyboardLanguage?
    private static let spellCheckLanguages = UITextChecker.availableLanguages

    /// The iPhone's keyboards and preferred languages, read when the keyboard appears, for
    /// Automatic before any dictation language is known.
    private var inputModeLanguages: [String] = []
    private var preferredLanguages: [String] = []

    private func refreshLanguageSignals() {
        inputModeLanguages = UITextInputMode.activeInputModes.compactMap(\.primaryLanguage)
        preferredLanguages = Locale.preferredLanguages
    }

    private func syncLanguage(_ fullSettings: FullKeyboardSettings = FullKeyboardSettings()) {
        let settings = languageSettings
        let list = if let languageOverride {
            KeyboardLanguageList(languages: [languageOverride], current: languageOverride)
        } else if let pin = layoutLanguagePin, settings.keyboardLanguages.isEmpty {
            KeyboardLanguageList(languages: [pin], current: pin)
        } else {
            KeyboardLanguageList.resolve(
                chosen: settings.keyboardLanguages,
                stored: switchedLanguage ?? settings.currentKeyboardLanguage,
                automatic: KeyboardLanguage.automatic(
                    dictationLanguage: settings.effectiveDictationLanguage,
                    inputModes: inputModeLanguages,
                    preferredLanguages: preferredLanguages
                )
            )
        }
        let letters = letterLayoutOverride.map(list.current.offered) ?? settings.letterLayout(for: list.current)
        // The host spells and autocorrects in the input mode's language, which supersedes the
        // Info.plist's `mul` (`primaryLanguage`): report every change, a space-bar switch too.
        let identifier = list.current.inputModeLanguage
        if identifier != reportedInputModeLanguage {
            reportedInputModeLanguage = identifier
            hostController?.primaryLanguage = identifier
        }
        engine.spaceLanguageSwipeEnabled = languageOverride == nil && (list.switches || model.hasFullAccess)
        guard list != languages || engine.language != list.current || engine.letterLayout != letters else { return }
        languages = list
        engine.switchesLanguage = list.switches
        engine.letterLayout = letters
        engine.language = list.current
        engine.partnerLanguage = list.partner(available: Self.spellCheckLanguages)
        syncSpatialAutocorrect(fullSettings)
        refreshSpaceLabel()
        syncSwipeTyping(fullSettings)
        setNeedsLayout()
    }

    /// A swipe along the space bar: the next or previous language (its letters, accents and
    /// autocorrect), kept for next time. Dictation on Automatic follows it
    /// (`LanguageSettings.keyboardDictationLanguage`); with Switch dictation too, a dictation
    /// language picked by hand goes back to Automatic, so it follows too.
    func switchLanguage(by step: Int) {
        guard languages.switches, languageOverride == nil else { return }
        let next = languages.switched(by: step)
        typingLog?.ui("keyboard_language", [TypingLogField("language", .string(next.rawValue))])
        switchedLanguage = next
        languageSettings.currentKeyboardLanguage = next
        selectionFeedback()
        syncLanguage()
        guard languageSettings.dictationFollowsKeyboard, model.hasFullAccess,
              languageSettings.dictationLanguage != nil else { return }
        model.onLanguageSelected?(nil)
    }

    /// With one keyboard, a short horizontal swipe switches only the dictation
    /// language (German/English), with a short tick. The keyboard's layout stays where it was.
    func swipeDictationLanguage(by step: Int) {
        guard languageOverride == nil, model.hasFullAccess else { return }
        if layoutLanguagePin == nil { layoutLanguagePin = engine.language }
        selectionFeedback()
        guard let target = model.swipeDictationLanguage(by: step) else { return }
        typingLog?.ui("dictation_language", [TypingLogField("language", .string(target))])
        refreshSpaceLabel()
    }

    /// With two or more languages the space bar names the keyboard's; otherwise, with Full
    /// Access, the dictation language's. Right after a swipe it shows the new language's short
    /// code for a moment, so the switch is visible on the space bar itself.
    func refreshSpaceLabel() {
        if let hint = model.spaceLanguageHint {
            plane.spaceLabel = hint
        } else {
            plane.spaceLabel = languages.spaceLabel ?? (model.hasFullAccess ? model.languageSummary : nil)
        }
    }

    /// Settings › Labs › Emoji shortcodes, in the App Group: cached for the strip, and
    /// the engine's closing ":" hook is set only while it is on, so an off keyboard types a
    /// colon exactly as it did before the experiment.
    private func syncEmojiShortcodes(_ settings: FullKeyboardSettings = FullKeyboardSettings()) {
        emojiShortcodesEnabled = settings.emojiShortcodes
        engine.emojiShortcode = emojiShortcodesEnabled
            ? { [weak self] before in self?.emojiShortcodeReplacement(before: before) }
            : nil
    }

    /// Adaptive touch keeps its averages on disk only with Full Access; without, in memory.
    private func syncAdaptiveTouch() {
        let adaptive = AdaptiveTouch.sharedIfEnabled(persistent: hostController?.hasFullAccess == true)
        if engine.adaptiveTouch !== adaptive {
            engine.adaptiveTouch = adaptive
        }
    }

    func syncSettings() {
        let settings = FullKeyboardSettings()
        syncLanguage(settings)
        // Learn each language separately: each keyboard language's own learned words, and the
        // partner's own; Learn how I type's journal filters its fixes the same way.
        let learnsPerLanguage = TypingJournalSettings().learnsPerLanguage
        if engine.autocorrect.learnsPerLanguage != learnsPerLanguage {
            engine.autocorrect.learnsPerLanguage = learnsPerLanguage
            engine.refreshSuggestions()
        }
        let journal = TypingJournal.sharedIfEnabled()
        if engine.journal !== journal {
            engine.journal = journal
        }
        syncAdaptiveTouch()
        engine.autocorrect.refreshLearnedWordsIfErased()
        engine.showsKeyPopups = settings.keyPopups
        engine.autoCapitalizes = settings.autoCapitalization
        engine.deletesSwipedWordsLetterByLetter = settings.deletesSwipedWordsLetterByLetter
        engine.quickAccentsEnabled = settings.quickAccents
        syncEmojiShortcodes(settings)
        let selectionEnabled = settings.twoThumbSelection
        engine.trackpadSelectionState.enabled = selectionEnabled
        engine.trackpadSelectionState.hapticsEnabled = settings.trackpadHaptics
        // Turned off mid-selection: end it now rather than let a thumb keep picking.
        if !selectionEnabled, engine.isSelectionActive {
            plane.cancelAllTouches()
        }
        let hidesSuggestions = settings.hideWordSuggestions
        if hidesSuggestions != hidesWordSuggestions {
            hidesWordSuggestions = hidesSuggestions
            refreshStrip()
        }
        let theme = settings.effectiveKeyboardTheme
        if theme != keyboardTheme {
            keyboardTheme = theme
            applyAppearance()
        }
        hapticStrength = settings.hapticStrength
        syncHexPlacement()
        syncNumberRow()
        syncCommaPeriodKeys()
        refreshEmojiKey()
        let wantsAutocorrect = settings.autocorrect
        if engine.autocorrect.isEnabled != wantsAutocorrect {
            engine.autocorrect.isEnabled = wantsAutocorrect
            engine.refreshSuggestions()
        }
        let vocabulary = CustomVocabularySettings().terms
        if engine.autocorrect.vocabulary != vocabulary {
            engine.autocorrect.setVocabulary(vocabulary)
            engine.refreshSuggestions()
        }
        let wantsSwearing = settings.suggestSwearWords
        if engine.autocorrect.allowsSwearing != wantsSwearing {
            engine.autocorrect.allowsSwearing = wantsSwearing
            engine.refreshSuggestions()
        }
        syncSpatialAutocorrect(settings)
        syncSwipeTyping(settings)
    }

    /// Fixtures pin where the Hex key sits; otherwise Settings › Keyboard › Hex key.
    var hexPlacementOverride: HexKeyPlacement? { didSet { syncHexPlacement() } }

    /// Fixtures and tests turn Swipe typing on or off; otherwise its switch in Settings › Keyboard.
    var swipeOverride: Bool? { didSet { syncSwipeTyping() } }

    /// Settings › Keyboard › Swipe typing (on by default): on the English and Spanish layouts, a
    /// drag across the letters types a word, read with the layout language's bundled model, and
    /// with Settings › Labs › Swipe typing in more languages on also in every language
    /// that has one (`FullKeyboardSettings.swipesIn`). Off under VoiceOver, which has its own
    /// way to type. Elsewhere a drag stays a slide to another key.
    private func syncSwipeTyping(_ settings: FullKeyboardSettings = FullKeyboardSettings()) {
        let on = (swipeOverride ?? settings.swipeTyping) && settings.swipesIn(engine.language)
            && !UIAccessibility.isVoiceOverRunning
        let model = on ? settings.typingModel(for: engine.language) : nil
        if plane.swipe?.model !== model {
            plane.swipe = model.map { SwipeTyping(engine: engine, model: $0) }
        } else {
            plane.swipe?.syncWords()
        }
    }

    /// Settings › Keyboard › Spatial autocorrect (on by default): maps the layout language's
    /// bundled model when the keyboard opens (English, Spanish, French, and German while its experiment
    /// in Settings › Labs is on; others keep `UITextChecker`), and moves the keys'
    /// centres to where Learn how I type saw you tap. The same word list lets the likely next
    /// letter claim a few points of its neighbour's touch target whether or not Spatial
    /// autocorrect is on (`FullKeyboardEngine.letterOdds`; only while autocorrecting).
    private func syncSpatialAutocorrect(_ settings: FullKeyboardSettings = FullKeyboardSettings()) {
        let words = settings.typingModel(for: engine.language)
        if engine.letterOdds !== words {
            engine.letterOdds = words
        }
        let model = settings.spatialAutocorrect ? words : nil
        if engine.autocorrect.decoder?.model !== model {
            engine.autocorrect.decoder = model.map { TypingDecoder(model: $0) }
            engine.refreshSuggestions()
        }
        // Bilingual autocorrect reads the same taps with the other language's model, where it has one.
        if let partner = engine.autocorrect.partner {
            let theirs = settings.spatialAutocorrect ? settings.typingModel(for: partner.language) : nil
            if partner.decoder?.model !== theirs {
                partner.decoder = theirs.map { TypingDecoder(model: $0) }
                engine.refreshSuggestions()
            }
        }
        let keys = model == nil ? [:] : (engine.journal?.current.keys ?? [:])
        engine.tapOffsets = TypingDecoder.offsets(from: keys, layout: engine.layout)
    }

    /// The field or its contents changed outside these keys.
    func textDidChange() {
        applyAppearance()
        let field = engine.field
        let routeField = KeyboardFieldRouting.route(for: engine.target.keyboardType).field
        // While you search emoji the keys still type the query, whatever the host changed.
        if routedTarget.isSearching {
            refreshReturnKey()
            return
        }
        // A field change (or the host's own edit) ends a range whose text no longer holds,
        // and clears any Dictate still waiting on its words.
        engine.selectionTextChanged()
        if routeField != field {
            plane.cancelAllTouches()
            engine.configureForField()
            refreshEmojiKey()
        } else {
            engine.textDidChange()
        }
        resolvePendingCorrection()
        if lastDictation != nil, lastDictationDocument != engine.target.documentIdentifier {
            // Another document/field: never let Undo or a correction touch its text.
            hideUndo()
        } else if !clearCorrectionBarIfMoved(), let undo = lastDictation, undoPlan(undo) == nil {
            // Moved somewhere it can't take the dictation back from: no button that does nothing.
            hideUndo()
        }
        refreshReturnKey()
        refreshStrip()
    }

    /// The keyboard came on screen for a (possibly new) field.
    func prepareForField() {
        pendingCorrection = nil
        if isRecordingCollapsed { setRecordingCollapsed(false) }
        if lastDictation != nil, lastDictationDocument != engine.target.documentIdentifier {
            hideUndo()
        }
        stripView.appearing = true
        layoutLanguagePin = nil
        model.dismissRecentDictations()
        closeEmojiPanel()
        refreshLanguageSignals()
        syncSettings()
        plane.cancelAllTouches()
        trackpadHaptics.tearDown()
        engine.configureForField()
        refreshReturnKey()
        applyAppearance()
        refreshStrip()
        dismissStyleMenu()
        if allowsHaptics() {
            keyTicks.prepare()
            selectionHaptics.prepare()
        }
    }

    /// The keyboard is on screen: from here the strip's words roll as they change.
    func keyboardDidAppear() {
        stripView.appearing = false
    }

    /// Frees non-essential UI and Metal drawables when the extension approaches its memory ceiling.
    func handleMemoryWarning() {
        dismissStyleMenu()
        if !engine.isTrackpadActive {
            trackpadHaptics.tearDown()
        }
        if emojiPanel == nil {
            emojiLibrary = nil
            EmojiLibrary.evictCached()
        }
        emojiPanel?.glyphs.purge()
        if !showsRecording {
            finishRecordingPresentation()
        }
    }

    /// Hex inserted a dictation between `before` and `after`; offer to take it back until the
    /// next edit, or until it can't be found from the cursor. `alternatives` are Apple's
    /// concise correction chips; when omitted they are taken from the live transcriber's
    /// pending result for this exact text.
    func didInsertDictation(
        _ text: String,
        before: String = "",
        after: String = "",
        resultID: String? = nil,
        alternatives: [DictationAlternative]? = nil
    ) {
        let undo = DictationUndo(text: text, before: before, after: after)
        // Bridge already anchors pending alternatives; callers passing alternatives directly
        // still get them prepared here, so prepare runs once per path.
        let choices: [DictationAlternative]
        if let alternatives {
            choices = DictationAlternatives.prepare(alternatives, for: text)
        } else {
            choices = KeyboardBridge().takePendingDictationAlternatives(for: text, resultID: resultID)
        }
        pendingCorrection = nil
        lastDictation = nil
        lastDictationDocument = nil
        lastDictationAlternatives = []
        if choices.isEmpty {
            lastDictation = undo
            lastDictationDocument = engine.target.documentIdentifier
        } else {
            // A proxy can still report the pre-insert field for one or more callbacks.
            // Don't flash Undo or chips until the entire insertion can be verified.
            pendingCorrection = PendingCorrection(
                undo: undo, alternatives: choices, document: engine.target.documentIdentifier,
                deadline: engine.clock() + FullKeyboardEngine.typingContextLifetime
            )
            resolvePendingCorrection()
        }
        engine.clearPendingSelectionDictation()
        refreshStrip()
        undoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideUndo() }
        undoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
        engine.forgetTextAroundKeys()
        engine.textDidChange()
        refreshReturnKey()
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        syncPosture()
        if isRecordingCollapsed, showsRecording {
            plane.isHidden = true
            layoutCollapsedRecording()
            return
        }
        // The emoji panel covers the keys; only its search types on them. Showing the plane
        // here would draw the letters through the panel on every layout pass.
        plane.isHidden = emojiPanel != nil && !routedTarget.isSearching
        if let panel = recordingPanel, showsRecording {
            panel.isHidden = false
        }
        let isLandscape = orientation == .landscape
        engine.typingLog?.viewGeometry(size: bounds.size, safeArea: safeAreaInsets)
        engine.orientation = orientation
        engine.horizontalInset = isLandscape ? max(safeAreaInsets.left, safeAreaInsets.right) : 0
        engine.width = bounds.width
        let lift = appliedLift
        // iOS hands a keyboard the screen's full height for a moment each time it comes up. The
        // plane and both callouts draw a bitmap of their size, so they never grow past the keys.
        let height = min(bounds.height - lift, keysHeight)
        engine.availableHeight = height
        engine.typingLog?.commitGeometry()
        let layout = engine.layout

        let content = CGRect(x: 0, y: lift, width: bounds.width, height: height)
        plane.frame = content
        callout.canvasOrigin = content.origin
        accentCallout.frame = content
        var trigger = layout.key(.hex)
        var stripFrame = layout.stripFrame
        if stripView.needsNoticeSpace, layout.metrics.appleBar, let normal = trigger, normal.row < 0 {
            let compact = KeyboardLayout.stripHexKey(width: layout.width, metrics: layout.metrics,
                                                    inset: layout.horizontalInset, placement: layout.hexPlacement, compact: true)
            let extra = normal.hitFrame.width - compact.hitFrame.width
            stripFrame.size.width += extra
            if layout.hexOnLeading { stripFrame.origin.x -= extra }
            trigger = compact
        }
        stripView.frame = stripFrame.offsetBy(dx: 0, dy: lift)
        selectionStrip.frame = stripView.frame
        stripView.slotFrames = layout.stripSlotFrames.map { $0.offsetBy(dx: -stripFrame.minX, dy: -stripFrame.minY) }
        stripView.pillInset = layout.metrics.stripInset
        stripView.textCenterY = layout.metrics.stripTextCenter
        stripView.chipHeight = layout.metrics.stripChipHeight
        stripView.appleBar = layout.metrics.appleBar
        stripView.dividerBesideHex = false
        stripView.hexOnLeading = layout.hexOnLeading
        stripView.barMidX = layout.stripBarFrame.midX - stripFrame.minX
        // The bar from the keyboard's top to the strip's bottom, up to the Hex key beside it.
        var bar = CGRect(x: layout.stripBarFrame.minX, y: 0, width: layout.stripBarFrame.width, height: layout.stripBarFrame.maxY)
        if let hex = trigger, hex.row < 0 {
            bar = layout.hexOnLeading
                ? CGRect(x: hex.hitFrame.maxX, y: bar.minY, width: bar.maxX - hex.hitFrame.maxX, height: bar.height)
                : CGRect(x: bar.minX, y: bar.minY, width: hex.hitFrame.minX - bar.minX, height: bar.height)
        }
        stripView.barTouchFrame = bar.offsetBy(dx: -stripFrame.minX, dy: -stripFrame.minY)

        hexKey.cornerRadius = layout.metrics.cornerRadius
        if let hex = trigger {
            hexKey.inStrip = hex.row < 0
            // Bounds and centre: the key may be mid-scale as the recording bar comes and goes.
            let hit = hex.hitFrame.offsetBy(dx: 0, dy: lift)
            hexKey.bounds = CGRect(origin: .zero, size: hit.size)
            hexKey.center = CGPoint(x: hit.midX, y: hit.midY)
            hexKey.keycapFrame = hex.frame.offsetBy(dx: -hex.hitFrame.minX, dy: -hex.hitFrame.minY)
            hexKey.markCenterY = layout.metrics.stripTop + layout.metrics.stripTextCenter - hex.hitFrame.minY
        }
        if let globe = layout.key(.globe), emojiPanel == nil || routedTarget.isSearching {
            globeButton.isHidden = false
            globeButton.frame = globe.hitFrame.offsetBy(dx: 0, dy: lift)
        } else {
            globeButton.isHidden = true
        }
        layoutEmoji(content: content, lift: lift)

        if let panel = recordingPanel {
            panel.frame = recordingPanelFrame
            panel.horizontalInset = layout.horizontalInset
            layoutRecordingMinimizeButton()
        } else {
            recordingMinimizeButton.isHidden = true
        }
        if let menu = styleMenu, let hex = layout.key(.hex) {
            if HexStyleMenuView.fits(anchor: hex.frame, in: bounds) {
                menu.frame = bounds
                menu.anchor = hex.frame
            } else {
                dismissStyleMenu()
            }
        }
        livePreview.layout()
        plane.refreshKeysIfNeeded()
        updateCallout()
    }

    // MARK: - State

    private func applyAppearance() {
        let isDark = appearanceOverride
            ?? FullKeyboardPalette.isDark(traits: traitCollection)
        let next = FullKeyboardPalette(isDark: isDark, theme: keyboardTheme)
        // iOS's glass is the background, with or without a theme: a theme colours the keys.
        backgroundColor = drawsBackdrop ? next.backdrop : .clear
        stripView.inSystemPlatter = !drawsBackdrop
        guard next != palette || !didApplyPalette else { return }
        didApplyPalette = true
        palette = next
        stripView.palette = next
        selectionStrip.palette = next
        plane.palette = next
        callout.palette = next
        callout.setNeedsDisplay()
        accentCallout.palette = next
        hexKey.palette = next
        recordingPanel?.palette = next
        recordingMinimizeButton.palette = next
        recordingMinimizeButton.stageFill = TellRecordingCapsule.controlFill(dark: next.isDark, primary: false)
        recordingMiniBar?.palette = next
        livePreview.palette = next
        styleMenu?.palette = next
        emojiPanel?.palette = next
        emojiSearchField?.palette = next
        emojiResults?.palette = next
    }

    func refreshReturnKey() {
        plane.returnStyle = ReturnKeyStyle(engine.target.returnKeyType)
        plane.returnIsEnabled = ReturnKeyStyle.isEnabled(
            automatically: engine.target.enablesReturnKeyAutomatically,
            hasText: engine.target.hasText
        )
    }

    private func refreshFromModel() {
        hexKey.isWarm = model.dictatesThroughHex
        hexKey.translatingTo = model.translatingTo
        syncGlobe()
        let recording = model.stagePhase == .starting || model.stagePhase == .recording || model.stagePhase == .transcribing
        if recording != showsRecording {
            setRecording(recording)
        }
        if isRecordingCollapsed, model.stagePhase != .starting, model.stagePhase != .recording {
            setRecordingCollapsed(false)
        }
        livePreview.sync()
        refreshRecordingPanel()
        // A language picked in the switch changes the layout at once when it follows dictation.
        syncLanguage()
        refreshSpaceLabel()
        if let menu = styleMenu {
            menu.style = model.style
            applyLanguages(to: menu)
        }
        trackSelectionDictation()
        refreshStrip()
        syncRecentDictationsOverlay()
    }

    /// Shows or removes the recent-dictations card over the keys, in the keyboard's Light or
    /// Dark appearance. The card is solid and leaves the keys readable underneath.
    private func syncRecentDictationsOverlay() {
        guard model.showsRecentDictations else {
            recentDictationsHost?.view.removeFromSuperview()
            recentDictationsHost = nil
            return
        }
        let host: UIHostingController<RecentDictationsOverlay>
        if let existing = recentDictationsHost {
            host = existing
        } else {
            host = UIHostingController(
                rootView: RecentDictationsOverlay(entries: [], compactLayout: false, onSelect: { _ in }, onDismiss: {})
            )
            host.view.backgroundColor = .clear
            host.view.isOpaque = false
            addSubview(host.view)
            recentDictationsHost = host
        }
        host.rootView = RecentDictationsOverlay(
            entries: model.recentDictations,
            compactLayout: false,
            palette: palette,
            onSelect: { [weak self] entry in
                guard let self else { return }
                _ = self.model.selectRecentDictation(id: entry.id)
                self.refreshFromModel()
            },
            onDismiss: { [weak self] in
                guard let self else { return }
                self.model.dismissRecentDictations()
                self.refreshFromModel()
            }
        )
        host.overrideUserInterfaceStyle = palette.isDark ? .dark : .light
        host.view.frame = bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        bringSubviewToFront(host.view)
    }

    private func applyLanguages(to menu: HexStyleMenuView) {
        menu.dictationLanguage = model.dictationLanguage
        menu.automaticLanguage = model.automaticLanguage
        menu.languageChoices = model.showsLanguageSwitch ? model.languageChoices : []
        menu.moreLanguages = model.showsLanguageSwitch ? model.moreLanguages : []
        menu.translationTarget = model.showsTranslationSwitch ? model.translationLanguage : nil
        menu.isTranslating = model.isTranslating
        menu.translationTargets = model.translationTargetChoices
    }

    func refreshStrip() {
        // A two-thumb selection takes the strip: the range while both thumbs are down, then
        // its actions. The keyboard's own strip (suggestions, Undo, chips) waits behind it.
        let selection = engine.selectionPresentation
        selectionStrip.update(selection, canUseClipboard: model.hasFullAccess)
        // Only a selection changes the strip's visibility: the emoji panel and the recording
        // bar hide and show it themselves, and refreshing must leave them alone.
        if selection != nil, !selectionTookStrip {
            stripWasHiddenBeforeSelection = stripView.isHidden
            stripView.isHidden = true
            selectionTookStrip = true
        } else if selection == nil, selectionTookStrip {
            selectionTookStrip = false
            stripView.isHidden = stripWasHiddenBeforeSelection || emojiPanel != nil || showsRecording
        }
        // Without Full Access the strip suggests and corrects like any keyboard's; what
        // dictation needs shows only once the Hex key is tapped (`showFullAccessHint`).
        let status = model.failureMessage ?? model.recoveryStatusText
        var clipboardOffer = clipboard.offer(
            textContentType: engine.target.textContentType,
            keyboardType: engine.target.keyboardType,
            autocorrectionType: engine.target.autocorrectionType,
            fieldIsEmpty: !engine.target.hasText,
            hasFullAccess: model.hasFullAccess,
            canSwitchKeyboard: true
        )
        // A dictation that didn't go in by itself comes before a copy, but not in a code field.
        if model.hasFullAccess, model.offeredDictation != nil {
            if clipboardOffer?.leadsToAppleKeyboard != true { clipboardOffer = .dictation }
        }
        stripOffer = clipboardOffer
        var suggestions = withStripEmoji(engine.suggestions, quiet: lastDictation != nil || status != nil || clipboardOffer != nil)
        // The experiment hides the words, not the strip: Undo, Paste, status, notices and the
        // Hex key keep their places, and an empty strip offers the clipboard as it does when no
        // word is suggested. What you typed before a correction (`.revert`) stays, so Delete
        // after a corrected word can still put it back; keep literal, swipe readings, next
        // words and the finished word's emoji go. Autocorrect still reads
        // `engine.suggestions`, never this.
        if hidesWordSuggestions {
            suggestions = suggestions.filter { $0.kind == .revert }
        }
        // Recovery status ("Transcribing…") always takes the strip, even if a word suggestion
        // would otherwise stay beside it.
        if status != nil {
            suggestions = []
        }
        let wasCompact = stripView.needsNoticeSpace
        stripView.update(
            suggestions: suggestions,
            showsUndo: lastDictation != nil,
            statusText: status,
            clipboard: clipboardOffer,
            dictationIsHeld: model.offeredDictationIsHeld,
            fullAccessHint: showsFullAccessHint && !model.hasFullAccess,
            notice: activeStripNotice,
            alternatives: lastDictation == nil ? [] : lastDictationAlternatives
        )
        if wasCompact != stripView.needsNoticeSpace { setNeedsLayout() }
    }

    /// Why the Hex key can't dictate here (`KeyboardDictationBlock`): one line and ✕.
    var dictationBlockNotice: KeyboardStripNotice? {
        guard model.hasFullAccess, let block = model.dictationBlock else { return nil }
        return KeyboardStripNotice(title: block.line, detail: "", dismissible: true)
    }

    /// The microphone the keyboard keeps open after a dictation (`KeyboardMicHold`): that it is
    /// open, for how long, and ✕, which closes it. The dictation's Undo stays on it as its chip.
    var micHoldNotice: KeyboardStripNotice? {
        guard model.hasFullAccess, !showsRecording, let seconds = model.micHoldSecondsLeft else { return nil }
        return KeyboardStripNotice(
            title: String(localized: "Microphone open"),
            detail: String(localized: "Closes in \(seconds) s · tap Tell to talk"),
            button: lastDictation == nil ? "" : String(localized: "Undo"),
            dismissible: true
        )
    }

    /// The source whose notice shows now: the first one with something to say, resolved once
    /// for both the strip and its ✕.
    var activeNoticeSource: StripNoticeSource? {
        StripNoticeSource.priority.first { source in
            source == .lastDictation ? lastDictationOfferActive : notice(for: source) != nil
        }
    }

    /// The offered held dictation of another field is a first-class strip state, not a notice
    /// view: the strip draws its chip from `KeyboardStripContent.heldDictation`.
    private var lastDictationOfferActive: Bool {
        model.hasFullAccess && model.offeredDictation != nil && model.offeredDictationIsHeld
            && stripOffer == .dictation && lastDictation == nil
            && model.failureMessage == nil && model.recoveryStatusText == nil
    }

    /// What `source` says now. `dismissStripNotice()` switches over the same source, so the
    /// compiler keeps rendering and dismissal complete together.
    func notice(for source: StripNoticeSource) -> KeyboardStripNotice? {
        switch source {
        case .dictationBlock: dictationBlockNotice
        case .micHold: micHoldNotice
        case .allowPaste: allowPasteNotice
        case .vocabulary: vocabularyNotice
        case .stopped: stoppedNotice
        case .translation: translationNotice
        case .model: modelNotice
        case .lastDictation:
            KeyboardStripNotice(
                title: String(localized: "Insert last dictation"),
                detail: "",
                dismissible: true
            )
        }
    }

    /// The one notice the strip may draw, or nil for the words (and for the held dictation
    /// chip, which has its own `KeyboardStripContent.heldDictation` case).
    var activeStripNotice: KeyboardStripNotice? {
        guard let source = activeNoticeSource, source != .lastDictation else { return nil }
        return notice(for: source)
    }

    /// The notice's ✕ puts away exactly the notice that shows.
    func dismissStripNotice() {
        guard let source = activeNoticeSource else { return }
        switch source {
        case .dictationBlock:
            model.dismissDictationBlock()
        case .micHold:
            model.onEndMicHold?("closed with ✕")
        case .allowPaste:
            hideAllowPasteHint()
        case .vocabulary:
            vocabularyOffer = nil
            refreshStrip()
        case .stopped:
            model.dismissStoppedNote()
            refreshStrip()
        case .translation:
            model.onDismissTranslationNote?()
        case .model:
            dismissModelNotice()
        case .lastDictation:
            model.onDismissOfferedDictation?()
            refreshStrip()
        }
    }

    /// The action chip of the notice that shows now, resolved from the same source as the
    /// notice itself so a stale offer can never take another notice's tap.
    func performActiveNoticeAction() {
        guard let source = activeNoticeSource else { return }
        switch source {
        case .dictationBlock, .allowPaste, .translation, .model:
            break
        case .micHold:
            // The open microphone's notice carries the dictation's Undo; the microphone stays open.
            undoDictation()
        case .vocabulary:
            if let word = vocabularyOffer { addToVocabulary(word) }
        case .stopped:
            model.onPasteDictation?()
            refreshStrip()
        case .lastDictation:
            model.onPasteDictation?()
            refreshStrip()
        }
    }

    /// A dictation the keyboard closing cut short: where it stopped, why, and Paste. Its ✕
    /// puts the note away; the recording itself stays in the history.
    private var stoppedNotice: KeyboardStripNotice? {
        guard let note = model.stoppedNote else { return nil }
        return KeyboardStripNotice(
            title: note.title,
            detail: note.detail,
            button: String(localized: "Paste"),
            dismissible: true
        )
    }

    /// The last dictation went in as spoken while Translate what I say was on: what happened
    /// and the fix.
    private var translationNotice: KeyboardStripNotice? {
        guard model.hasFullAccess, let note = model.translationNote else { return nil }
        return KeyboardStripNotice(title: TranslationFailure.note, detail: note.fix, dismissible: true)
    }

    func refreshRecordingPanel() {
        guard showsRecording else {
            recordingMinimizeButton.isHidden = true
            recordingMiniBar?.isHidden = true
            return
        }
        let phase = model.dotScopePhase
        recordingPanel?.update(phase: phase)
        recordingMiniBar?.update(phase: phase)
        recordingMinimizeButton.palette = palette
        recordingMinimizeButton.stageFill = TellRecordingCapsule.controlFill(dark: palette.isDark, primary: false)
        recordingMinimizeButton.isHidden = isRecordingCollapsed || recordingPanel == nil
    }

    /// The snapshot stage's motion scenes press the Hex key the way a finger would before recording.
    func debugPressHexKey(_ down: Bool) { hexKey.isHighlighted = down }

    /// What the strip shows this frame, from the presentation layers, for `--motion-trace`.
    func debugMotionSample() -> [String: Double] {
        func alpha(_ view: UIView?) -> Double {
            guard let view, !view.isHidden else { return 0 }
            return Double((view.layer.presentation() ?? view.layer).opacity)
        }
        func frame(_ view: UIView) -> CGRect { (view.layer.presentation() ?? view.layer).frame }
        var s: [String: Double] = [
            "strip": alpha(stripView),
            "hex": alpha(hexKey),
            "hexX": frame(hexKey).midX,
            "hexScale": Double((hexKey.layer.presentation() ?? hexKey.layer).transform.m11),
            "edge": wordsMask.map { Double(($0.layer.presentation() ?? $0.layer).frame.minX + StripRevealMask.reach + stripView.frame.minX) } ?? -1,
            "panel": alpha(recordingPanel),
            "keys": alpha(plane),
        ]
        if let panel = recordingPanel {
            s.merge(panel.debugMotionSample()) { a, _ in a }
        }
        s.merge(stripView.debugMotionSample()) { a, _ in a }
        return s
    }

    func makeRecordingPanel() -> HexKeyRecordingPanel {
        let panel = HexKeyRecordingPanel(loudness: { [weak model] in model?.liveLoudnessDB ?? -62 })
        panel.alpha = 0
        panel.bindClock(model.clock)
        panel.cancelButton.bind(model.cancelConfirmation)
        panel.onDone = { [weak self] in
            self?.typingLog?.ui("dictation_stop")
            self?.model.stopTapped()
        }
        panel.onCancel = { [weak self] in
            guard let self, self.model.cancelTapped() else { return }
            self.typingLog?.ui("dictation_cancel")
        }
        panel.horizontalInset = engine.layout.horizontalInset
        // Room for the collapse button from the first layout on (`layoutRecordingMinimizeButton`).
        panel.trailingAccessorySize = 44
        insertSubview(panel, belowSubview: callout)
        recordingPanel = panel
        setNeedsLayout()
        return panel
    }

    private func engineChanged() {
        if !engine.isTrackpadActive {
            trackpadHaptics.tearDown()
        }
        // A new selection replaces any Dictate still waiting on its words.
        if engine.isSelectionActive { engine.clearPendingSelectionDictation() }
        plane.refreshKeysIfNeeded()
        updateCallout()
        if engine.isTrackpadActive || engine.isSelectionActive {
            clearCorrectionBarIfMoved()
        }
        refreshStrip()
        let hexFrame = engine.layout.key(.hex)?.hitFrame.offsetBy(dx: 0, dy: appliedLift)
        if globeButton.isHidden != (engine.layout.key(.globe) == nil)
            || (!stripView.needsNoticeSpace && !showsRecording && hexFrame != nil && hexKey.frame != hexFrame) {
            setNeedsLayout()
        }
    }

    private var shownPreviewKind: KeyKind?
    private var calloutLingerWork: DispatchWorkItem?

    /// Only the accent picker is modal. The balloon intercepts just its painted
    /// part of the bar, including during the short linger after lift.
    private func popupBlocksBar(at point: CGPoint) -> Bool {
        let canvasPoint = callout.canvasPoint(fromParent: point)
        guard engine.layout.isInStripTouchBand(canvasPoint) else { return false }
        if accentCallout.menu != nil { return true }
        guard let balloon = callout.balloon else { return false }
        return KeyCalloutView.path(for: balloon).contains(canvasPoint)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event) else { return nil }
        if !showsRecording, emojiPanel == nil, styleMenu == nil, recentDictationsHost == nil,
           popupBlocksBar(at: point) {
            return self
        }
        return hit
    }

    var isKeyPopupOverlappingStrip: Bool {
        if accentCallout.menu != nil { return true }
        if let balloon = callout.balloon {
            return engine.layout.popupOverlapsStrip(balloon.bubble)
        }
        return false
    }

    private func updateCallout() {
        if let menu = engine.activeAccentMenu {
            endCalloutLinger(syncStrip: false)
            callout.show(nil, label: "")
            accentCallout.show(menu)
            syncStripPopupVisibility()
            return
        }
        accentCallout.show(nil)
        let layout = engine.layout
        if engine.showsKeyPopups, let key = engine.previewKey, let balloon = layout.balloon(for: key) {
            endCalloutLinger(syncStrip: false)
            let label = KeyboardKeyPlaneView.keycapLabel(engine.displayLabel(for: key))
            callout.show(balloon, label: label, style: KeyCalloutView.style(for: label))
            shownPreviewKind = key.kind
        } else if let kind = shownPreviewKind, calloutLingerWork == nil, engine.touches.isEmpty {
            // The finger lifted: Apple's pop-up and its grey key stay up 3 frames more (about
            // 50 ms after the letter lands, iOS 27.2 at 60 fps), then go in one frame.
            plane.lingeringKind = kind
            let work = DispatchWorkItem { [weak self] in self?.endCalloutLinger() }
            calloutLingerWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + KeyCalloutView.linger, execute: work)
        } else if calloutLingerWork == nil {
            shownPreviewKind = nil
            callout.show(nil, label: "")
        }
        syncStripPopupVisibility()
    }

    func endCalloutLinger(syncStrip: Bool = true) {
        calloutLingerWork?.cancel()
        calloutLingerWork = nil
        if plane.lingeringKind != nil || shownPreviewKind != nil {
            plane.lingeringKind = nil
            if engine.previewKey == nil {
                shownPreviewKind = nil
                callout.show(nil, label: "")
            }
        }
        if syncStrip { syncStripPopupVisibility() }
    }

    func syncStripPopupVisibility() {
        let modal = accentCallout.menu != nil && !showsRecording && emojiPanel == nil
        stripView.isUserInteractionEnabled = !modal
        hexKey.isUserInteractionEnabled = !modal || !hexKey.inStrip
    }

    // MARK: - Actions

    /// The system key click (`KeyboardInputView`), one for every key, delete and shift too:
    /// Apple's keyboard plays other sounds for those, but the click is the only keyboard sound
    /// a keyboard may play. Tests count it.
    var playInputClick: () -> Void = { UIDevice.current.playInputClick() }

    /// A key went down (or delete repeated): its click, and its tick while haptics are allowed.
    func keyFeedback() {
        playInputClick()
        if allowsHaptics() {
            keyTicks.impactOccurred(intensity: Self.keyTickIntensity(hapticStrength))
            keyTicks.prepare()
        }
    }

    func selectionFeedback() {
        if allowsHaptics() {
            selectionHaptics.selectionChanged()
            selectionHaptics.prepare()
        }
    }

    /// The slide already abandoned the provisional capture. VoiceOver can open
    /// history directly without arming a capture at all.
    private func showRecentDictations() {
        dismissStyleMenu()
        guard model.hasFullAccess else {
            showFullAccessHint()
            return
        }
        engine.clearPendingSelectionDictation()
        model.dismissStoppedNote()
        if allowsHaptics() {
            haptics.impactOccurred()
            haptics.prepare()
        }
        typingLog?.ui("recent_dictations_open")
        model.onShowRecentDictations?()
        refreshFromModel()
    }

    /// A tap or still hold on the bar where no word is (`from`): push to talk.
    func hexKeyHeld(from source: String = "hex_key") {
        // Any dictation the person starts themselves replaces a selection Dictate still
        // waiting on its words, and puts an earlier interrupted dictation's note away.
        if source != "selection_dictate" {
            engine.clearPendingSelectionDictation()
            model.dismissStoppedNote()
        }
        if allowsHaptics() {
            dictationStartHaptics.impactOccurred(intensity: 0.65)
            dictationStartHaptics.prepare()
        }
        dismissStyleMenu()
        switch model.route {
        case .setUp:
            // Dictation needs Full Access (the microphone and Hex's App Group): say so,
            // instead of a dictation that can't start.
            dictatingFromHexKey = false
            showFullAccessHint()
        case .warm:
            typingLog?.ui(source, [TypingLogField("dictation", .string("warm"))])
            dictatingFromHexKey = true
            model.onDictateTap?()
            showStageNow()
        case .inKeyboard:
            typingLog?.ui(source, [TypingLogField("dictation", .string("keyboard"))])
            dictatingFromHexKey = true
            model.onLocalDictateTap?()
            showStageNow()
        case .needsModel, .opensHex:
            typingLog?.ui(source, [TypingLogField("dictation", .string("blocked"))])
            dictatingFromHexKey = false
            model.dictateWhereUnavailable()
        }
    }

    /// Build 44: the tap's own frame shows the recording surface. The start sets `.starting`
    /// on the model at once; waiting for `objectWillChange`'s next main-queue turn let the
    /// keyboard's start-up work run first, and the capsule came up to a second after the tap.
    func showStageNow() {
        let phase = model.stagePhase
        guard phase == .starting || phase == .recording, !showsRecording else { return }
        refreshFromModel()
    }

    /// Push to talk: lifting the finger after a hold finishes the dictation the hold started,
    /// as Done does. A hold that couldn't dictate has nothing to finish here.
    private func hexKeyReleased(from source: String = "hex_key_release") {
        guard dictatingFromHexKey else { return }
        dictatingFromHexKey = false
        typingLog?.ui("dictation_stop", [TypingLogField("from", .string(source))])
        model.stopTapped()
    }

    // MARK: - Holding the bar

    /// Apple's long press: a still finger this long on the bar where no word is dictates.
    static let barHoldDuration: TimeInterval = 0.4

    /// Whether a finger at `point` may hold the bar to dictate. Only touches nothing else took
    /// reach here (an empty slot, beside the Hex key, a bar with no words); a word's slot,
    /// the Hex key and the keys take their own. Not while the bar shows the Full Access hint
    /// or a notice, or a dictation, the emoji panel or the style menu is up.
    func takesBarHold(at point: CGPoint) -> Bool {
        let m = engine.layout.metrics
        let bar = CGRect(x: 0, y: appliedLift, width: bounds.width, height: m.stripTop + m.stripHeight)
        guard bar.contains(point), !popupBlocksBar(at: point), !showsRecording, emojiPanel == nil, styleMenu == nil,
              !(showsFullAccessHint && !model.hasFullAccess), activeNoticeSource == nil
        else { return false }
        return model.stagePhase == .idle || model.stagePhase == .failed
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard barHoldTouch == nil, let touch = touches.first, takesBarHold(at: touch.location(in: self)) else {
            super.touchesBegan(touches, with: event)
            return
        }
        barHoldTouch = touch
        barHold.touchDown(at: touch.location(in: self))
        let work = DispatchWorkItem { [weak self] in self?.barHoldElapsed() }
        barHoldWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.barHoldDuration, execute: work)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = barHoldTouch, touches.contains(touch) else {
            super.touchesMoved(touches, with: event)
            return
        }
        // A slide before the hold is no hold (the bar has no menu); after it, moves don't matter.
        if barHold.touchMoved(to: touch.location(in: self)) == .openMenu { endBarHold() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = barHoldTouch, touches.contains(touch) else {
            super.touchesEnded(touches, with: event)
            return
        }
        // A tap does nothing; lifting after the hold finishes the dictation it started.
        let output = barHold.touchUp()
        endBarHold()
        if output == .release { hexKeyReleased(from: "bar_release") }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = barHoldTouch, touches.contains(touch) else {
            super.touchesCancelled(touches, with: event)
            return
        }
        let output = barHold.cancel()
        endBarHold()
        if output == .release { hexKeyReleased(from: "bar_cancel") }
    }

    private func barHoldElapsed() {
        barHoldWork = nil
        guard barHoldTouch != nil, barHold.holdElapsed() == .hold else { return }
        guard let touch = barHoldTouch, takesBarHold(at: touch.location(in: self)) else {
            endBarHold()
            return
        }
        // The Hex key's own path: its press (in-keyboard dictation arms) then its hold.
        model.onHexKeyPress?(Date().timeIntervalSince1970)
        hexKeyHeld(from: "bar_hold")
    }

    private func endBarHold() {
        barHoldWork?.cancel()
        barHoldWork = nil
        barHold.cancel()
        barHoldTouch = nil
    }

    /// Hold and slide: light the row under the finger, and pick it on release.
    private func forwardMenuPoint(_ point: CGPoint, release: Bool) {
        guard let menu = styleMenu else { return }
        let local = hexKey.convert(point, to: menu)
        if release {
            menu.finishDrag(at: local)
        } else {
            menu.updateDrag(at: local)
        }
    }

    private func showStyleMenu() {
        guard styleMenu == nil, !showsRecording else { return }
        if allowsHaptics() {
            haptics.impactOccurred()
            haptics.prepare()
        }
        plane.cancelAllTouches()
        let menu = HexStyleMenuView()
        menu.palette = palette
        menu.style = model.style
        applyLanguages(to: menu)
        menu.onRecentDictations = { [weak self] in self?.showRecentDictations() }
        menu.onHoverChanged = { [weak self] in self?.selectionFeedback() }
        menu.onLanguage = { [weak self] language in
            self?.typingLog?.ui("dictation_language", [TypingLogField("language", .string(language ?? "automatic"))])
            self?.layoutLanguagePin = nil
            self?.model.onLanguageSelected?(language)
            self?.dismissStyleMenu()
        }
        // The menu stays open, so the language is seen to go.
        menu.onRemoveLanguage = { [weak self] language in
            self?.typingLog?.ui("dictation_language_removed", [TypingLogField("language", .string(language))])
            self?.model.onLanguageRemoved?(language)
        }
        menu.onTranslationToggle = { [weak self] on in
            self?.typingLog?.ui("translate", [TypingLogField("on", .bool(on))])
            self?.model.onTranslationToggled?(on)
            self?.dismissStyleMenu()
        }
        menu.onTranslationTarget = { [weak self] target in
            self?.typingLog?.ui("translate", [TypingLogField("target", .string(target))])
            self?.model.onTranslationTargetSelected?(target)
            self?.dismissStyleMenu()
        }
        menu.onStyle = { [weak self] style in
            self?.typingLog?.ui("style", [
                TypingLogField("style", .string(style.rawValue)),
                TypingLogField("from", .string("hex_menu")),
            ])
            self?.model.onStyleSelected?(style)
            self?.dismissStyleMenu()
        }
        menu.onDismiss = { [weak self] in self?.dismissStyleMenu() }
        addSubview(menu)
        styleMenu = menu
        setNeedsLayout()
        layoutIfNeeded()
    }

    func dismissStyleMenu() {
        styleMenu?.removeFromSuperview()
        styleMenu = nil
    }

    /// Tests: the open style menu.
    var debugStyleMenu: HexStyleMenuView? { styleMenu }

    /// Fixtures: open the menu without a long press, optionally on another page.
    func debugShowStyleMenu(page: HexStyleMenuView.Page = .styles) {
        showStyleMenu()
        styleMenu?.show(page: page)
    }

    /// Fixtures: the language page with Remove on a language's row.
    func debugOfferRemove(_ language: String) {
        showStyleMenu()
        styleMenu?.debugOfferRemove(language)
    }

    /// Where the dictation is from the cursor, or nil when it can't be told apart from other
    /// text: right before the cursor (perhaps only its end shown), or found once around it.
    private func undoPlan(_ undo: DictationUndo) -> DictationUndo.Plan? {
        let target = engine.target
        let selected = target.selectedText
        guard selected?.isEmpty ?? true else { return nil }
        let text = undo.text
        let before = target.documentContextBeforeInput ?? ""
        let after = target.documentContextAfterInput ?? ""
        // Right before the cursor, with what followed it when it went in still after the cursor.
        // Only the complete dictation counts as proof: a short suffix of it in the field is not
        // enough to delete `text.count` characters that may belong to someone else.
        if after.hasPrefix(undo.after) || undo.after.hasPrefix(after),
           before.hasSuffix(text) {
            return DictationUndo.Plan(toEnd: 0, delete: text.count, back: 0)
        }
        return undo.plan(before: before, after: after, selected: selected)
    }

    private func undoDictation() {
        guard let undo = lastDictation else { return }
        guard lastDictationDocument == engine.target.documentIdentifier else {
            hideUndo()
            return
        }
        let text = undo.text
        let before = engine.target.documentContextBeforeInput ?? ""
        if let plan = undoPlan(undo) {
            // The host may show only the end of it; replay removes what the keys remove.
            typingLog?.edit("undo_dictation", before.hasSuffix(text) || plan.toEnd != 0
                ? [TypingLogField("deleted", .string(text))]
                : [TypingLogField("deletedCount", .int(text.count))])
            // Moves stay inside the text the host showed, so it doesn't drop them.
            if plan.toEnd != 0 { engine.target.adjustTextPosition(byCharacterOffset: plan.toEnd) }
            for _ in 0..<plan.delete {
                engine.target.deleteBackward()
            }
            if plan.back != 0 { engine.target.adjustTextPosition(byCharacterOffset: plan.back) }
            onUndoDictation?()
        } else {
            typingLog?.ui("undo_dictation", [TypingLogField("applied", .bool(false))])
        }
        hideUndo()
        engine.forgetTextAroundKeys()
        engine.textDidChange()
        typingLog?.context("undo_dictation")
        refreshReturnKey()
    }

    private func resolvePendingCorrection() {
        guard let pending = pendingCorrection else { return }
        let target = engine.target
        let before = target.documentContextBeforeInput
        let after = target.documentContextAfterInput
        let undo = pending.undo
        guard pending.document == target.documentIdentifier, (target.selectedText ?? "").isEmpty,
              engine.clock() <= pending.deadline else {
            pendingCorrection = nil
            return
        }
        if before?.hasSuffix(undo.text) == true, undoPlan(undo) != nil {
            lastDictation = undo
            lastDictationDocument = pending.document
            lastDictationAlternatives = pending.alternatives
            pendingCorrection = nil
        } else if (before != nil && before != undo.before) || (after != nil && after != undo.after) {
            pendingCorrection = nil
        }
    }

    /// Hides the whole correction bar (Undo and alternatives) as soon as the exact inserted
    /// text is no longer immediately before the cursor or anything is selected. Returns true
    /// when it cleared the correction bar.
    @discardableResult
    private func clearCorrectionBarIfMoved() -> Bool {
        guard lastDictation != nil || !lastDictationAlternatives.isEmpty else { return false }
        if lastDictation != nil, lastDictationDocument != engine.target.documentIdentifier {
            hideUndo()
            return true
        }
        guard !lastDictationAlternatives.isEmpty, let undo = lastDictation else { return false }
        let selected = engine.target.selectedText
        let before = engine.target.documentContextBeforeInput
        let intact = (selected?.isEmpty ?? true) && before?.hasSuffix(undo.text) == true
        guard !intact || undoPlan(undo) == nil else { return false }
        hideUndo()
        return true
    }

    /// ✕ on the correction bar: put Undo and alternatives away without touching the field.
    func dismissDictationCorrections() {
        guard lastDictation != nil || !lastDictationAlternatives.isEmpty else { return }
        hideUndo()
    }

    /// One-tap correction from the strip. Only replaces the affected word when the complete
    /// inserted dictation is still immediately before the cursor (`before.hasSuffix(text)`),
    /// never from a guessed short suffix or after the cursor moved; the choice is learned
    /// straight away for the next dictation.
    func applyDictationAlternative(_ alternative: DictationAlternative) {
        guard let undo = lastDictation else { return }
        guard lastDictationDocument == engine.target.documentIdentifier else {
            hideUndo()
            return
        }
        let target = engine.target
        let text = undo.text
        guard (target.selectedText?.isEmpty ?? true),
              let before = target.documentContextBeforeInput,
              before.hasSuffix(text),
              let range = DictationAlternatives.uniqueRange(of: alternative.original, in: text) else {
            typingLog?.ui("dictation_alternative", [TypingLogField("applied", .bool(false))])
            dismissDictationCorrections()
            return
        }
        let actualOriginal = String(text[range])
        let actualReplacement = actualOriginal == alternative.original
            ? alternative.replacement
            : DictationCorrections.matchCase(alternative.replacement, like: actualOriginal)
        guard actualOriginal != actualReplacement,
              let replacementRange = DictationAlternatives.uniqueRange(of: actualOriginal, in: text) else {
            dismissDictationCorrections()
            return
        }
        let suffix = String(text[replacementRange.upperBound...])
        if !suffix.isEmpty {
            target.adjustTextPosition(byCharacterOffset: -suffix.utf16.count)
        }
        for _ in 0..<actualOriginal.count {
            target.deleteBackward()
        }
        target.insertText(actualReplacement)
        if !suffix.isEmpty {
            target.adjustTextPosition(byCharacterOffset: suffix.utf16.count)
        }
        let updatedText = String(text[..<replacementRange.lowerBound]) + actualReplacement + suffix
        lastDictation = DictationUndo(text: updatedText, before: undo.before, after: undo.after)
        lastDictationAlternatives = []
        learnDictationAlternative(original: actualOriginal, replacement: actualReplacement)
        typingLog?.edit("dictation_alternative", [TypingLogField("applied", .bool(true))])
        engine.forgetTextAroundKeys()
        engine.textDidChange()
        refreshReturnKey()
        refreshStrip()
    }

    /// Saves a chosen correction in the personal vocabulary (used immediately for hints and
    /// spelling) and records it with dictation learning for later automatic fixes.
    private func learnDictationAlternative(original: String, replacement: String) {
        let term = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard VocabularySpelling.normalizedKey(term).count >= 2 else { return }
        let settings = CustomVocabularySettings()
        let terms = CustomVocabularySettings.sanitize(settings.terms + engine.autocorrect.vocabulary + [term])
        if terms != settings.terms {
            settings.terms = terms
        }
        if engine.autocorrect.vocabulary != terms {
            engine.autocorrect.setVocabulary(terms)
        }
        vocabularyOffer = nil
        if let journal = TypingJournal.sharedIfEnabled() {
            let language = LanguageLearning.dictationCode(LanguageSettings().effectiveDictationLanguage)
            let pair = DictationEditPair(
                kind: .substituted,
                heard: original,
                inserted: original,
                meant: term,
                before: nil,
                after: nil
            )
            journal.recordDictation(
                DictationEditResult(
                    outcome: .edited,
                    pairs: [pair],
                    wordCount: max(1, original.split(whereSeparator: { $0.isWhitespace }).count),
                    changedWordCount: 1
                ),
                language: language
            )
            journal.record(.picked, typed: original, final: term, language: language)
        }
        engine.refreshSuggestions()
    }

    func hideUndo() {
        pendingCorrection = nil
        undoHideWork?.cancel()
        undoHideWork = nil
        let hadUndo = lastDictation != nil
        let hadAlternatives = !lastDictationAlternatives.isEmpty
        if hadUndo { lastDictation = nil }
        lastDictationDocument = nil
        if hadAlternatives { lastDictationAlternatives = [] }
        if hadUndo || hadAlternatives { refreshStrip() }
    }

    /// The globe's touches go to UIKit's keyboard list (`InputModeListTouch`).
    private func configureGlobe() {
        globeButton.removeTarget(nil, action: nil, for: .allEvents)
        guard hostController != nil else { return }
        globeButton.addTarget(self, action: #selector(globeTouch(_:with:)), for: .allTouchEvents)
    }

    @objc private func globeTouch(_ sender: UIButton, with event: UIEvent) {
        guard let controller = hostController else { return }
        inputModeListTouch.forward(sender, with: event, to: controller)
    }
}
