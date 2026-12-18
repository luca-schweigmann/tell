import UIKit

/// What the strip shows, one case at a time. `KeyboardStripView.apply(content:)` makes exactly
/// this case's views visible and hides every other, so a notice and the suggestions can never
/// draw over each other whatever order updates arrive in.
enum KeyboardStripContent: Equatable {
    case empty
    case fullAccessHint
    case notice(KeyboardStripNotice)
    case status(String)
    case clipboard(KeyboardClipboardOffer)
    /// The held dictation from another field: "Insert last dictation" with its own ✕.
    case heldDictation
    case suggestions([KeyboardSuggestion], showsUndo: Bool)
    /// After a dictation: Undo plus up to two one-tap alternatives, with a dismiss ✕.
    case correction([DictationAlternative])
}

/// The 3-slot top bar above the keys, drawn as Apple's predictive bar is: SF 17 pt regular in
/// muted ink, slots a third of the keyboard wide, dividers ending on the thirds, and a pending
/// autocorrection as a full-slot capsule with the dividers beside it hidden. On an iPhone the
/// strip is Tell's compact 30 pt bar (`KeyboardMetrics.appleBar`): words, dividers and the
/// cell-wide 26 pt bubble on its middle line (`KeyboardMetrics.stripTextCenter`). Before iOS 26
/// it is the 38 pt strip, with a small chip around a word instead of the capsule. After a
/// dictation the compact `Undo` chip leads the bar and the suggestions stay beside it; a status
/// message replaces the slots when needed.
@MainActor
final class KeyboardStripView: UIView {
    var palette = FullKeyboardPalette(isDark: false) { didSet { if palette != oldValue { applyPalette() } } }
    /// Hosted in iOS's platter (not a snapshot scene's own backdrop).
    var inSystemPlatter = true {
        didSet {
            guard inSystemPlatter != oldValue else { return }
            for button in slotButtons { button.inSystemPlatter = inSystemPlatter }
            setNeedsLayout()
        }
    }
    /// Each slot's frame in this view, from `KeyboardLayout.stripSlotFrames`; thirds of the
    /// view until the keyboard lays it out.
    var slotFrames: [CGRect]? { didSet { if slotFrames != oldValue { setNeedsLayout(); setNeedsDisplay() } } }
    /// Where the words and dividers centre, from the strip's top (`KeyboardMetrics.stripTextCenter`).
    var textCenterY: CGFloat? {
        didSet {
            guard textCenterY != oldValue else { return }
            for button in slotButtons { button.textCenterY = textCenterY }
            setNeedsLayout()
        }
    }
    /// A suggestion's chip and the dividers' height (`KeyboardMetrics.stripChipHeight`).
    var chipHeight: CGFloat? {
        didSet {
            guard chipHeight != oldValue else { return }
            for button in slotButtons { button.chipHeight = chipHeight }
            setNeedsLayout()
        }
    }
    /// The strip is Apple's bar (`KeyboardMetrics.appleBar`): a pending word gets Apple's bubble,
    /// its cell's width, and the dividers beside it hide, as Apple's do.
    var appleBar = false {
        didSet {
            guard appleBar != oldValue else { return }
            for button in slotButtons { button.fillsCell = appleBar }
            setNeedsLayout()
        }
    }
    /// The Hex key has a cell of its own at the strip's end (Apple's bar): a divider stands
    /// between it and the slot beside it, as between Apple's icon and its first cell.
    var dividerBesideHex = false { didSet { if dividerBesideHex != oldValue { setNeedsLayout() } } }
    /// How far the pills sit in from the strip's top and bottom (`KeyboardMetrics.stripInset`).
    var pillInset: CGFloat = 0.5 {
        didSet {
            guard pillInset != oldValue else { return }
            for button in slotButtons { button.pillInset = pillInset }
            setNeedsLayout()
        }
    }
    var onSelectSuggestion: ((KeyboardSuggestion) -> Void)?
    /// A slot was held (half a second): the word you typed offers Add to vocabulary.
    var onHoldSuggestion: ((KeyboardSuggestion) -> Void)?
    var onUndoDictation: (() -> Void)?
    /// A one-tap alternative after a dictation was tapped.
    var onSelectAlternative: ((DictationAlternative) -> Void)?
    /// The correction bar's ✕ was tapped: put Undo and the alternatives away.
    var onDismissAlternatives: (() -> Void)?
    var onPaste: (() -> Void)?
    var onNextKeyboard: (() -> Void)?
    /// Code from Messages' and Passwords' touches where they open iOS's keyboard list (`opensList`).
    var onKeyboardListTouch: ((UIButton, UIEvent) -> Void)?
    /// The notice's chip was tapped (`KeyboardStripNotice`).
    var onOpenNotice: (() -> Void)?
    /// The notice's ✕ was tapped (a `dismissible` notice).
    var onDismissNotice: (() -> Void)?
    /// ✕ on the "Insert last dictation" chip: drop the held dictation.
    var onDismissDictation: (() -> Void)?

    private let statusLabel = UILabel()
    private let undoChip = BarActionButton(type: .custom)
    private let correctionDismissChip = BarActionButton(type: .custom)
    private let slotButtons: [SlotButton] = [SlotButton(), SlotButton(), SlotButton()]
    private var currentSuggestions: [KeyboardSuggestion] = []
    private var showsUndo = false
    private var statusText: String?
    private var clipboard: KeyboardClipboardOffer?
    /// The offered dictation is the keyboard's fresh leftover from another field: say
    /// "Insert last dictation" and show ✕ beside it.
    private var dictationIsHeld = false
    private var showsFullAccessHint = false
    /// Built the first time the Hex key is tapped without Full Access.
    private var fullAccessHintView: FullAccessHintView?
    private var notice: KeyboardStripNotice?
    /// What the strip shows now: the one case `apply(content:)` last made visible.
    private(set) var content: KeyboardStripContent = .empty
    var needsNoticeSpace: Bool { showsFullAccessHint || notice != nil || statusText != nil }
    /// Built for the first notice, in the Full Access hint's shape.
    private var noticeView: FullAccessHintView?
    /// The Hex key sits left of the strip (Settings › Keyboard › Hex key): the Full Access
    /// notice's chip leads, beside the key.
    var hexOnLeading = false {
        didSet {
            guard hexOnLeading != oldValue else { return }
            fullAccessHintView?.chipLeads = hexOnLeading
            noticeView?.chipLeads = hexOnLeading
            setNeedsLayout()
        }
    }
    /// Where the bar's middle slot centres, from this view's leading edge: the keyboard's middle,
    /// not this view's, which leaves out the Hex key. Paste and Next keyboard centre on it.
    var barMidX: CGFloat? { didSet { if barMidX != oldValue { setNeedsLayout() } } }
    /// The bar around this view, in its coordinates: from the keyboard's top to the bar's bottom
    /// and across it up to the Hex key's cell. While Paste (or Paste dictation) is the only chip,
    /// a tap anywhere on it pastes; beside Code from Messages each chip keeps its own frame. The
    /// Hex key and row 1's reach, laid over it, keep theirs.
    var barTouchFrame: CGRect? { didSet { if barTouchFrame != oldValue { setNeedsLayout() } } }
    /// Plain text on the words' line, as a suggestion is: `UIPasteControl` renders as an empty
    /// blue box inside a keyboard extension (TestFlight build 4), so this reads the clipboard on
    /// tap instead, once, which iOS asks about until Paste from Other Apps is Allow
    /// (`KeyboardClipboardTracker`).
    private let pasteControl = StripChip()
    private let dismissDictationChip = BarActionButton(type: .custom)
    private let nextKeyboardChip = BarActionButton(type: .custom)
    /// Between slots 0 and 1, slots 1 and 2, and beside the Hex key.
    private let dividers: [CALayer] = [CALayer(), CALayer(), CALayer()]

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw

        statusLabel.font = .systemFont(ofSize: 13.5)
        statusLabel.textAlignment = .center
        statusLabel.adjustsFontSizeToFitWidth = true
        statusLabel.minimumScaleFactor = 0.8
        statusLabel.isHidden = true
        addSubview(statusLabel)
        for divider in dividers {
            divider.opacity = 0
            layer.addSublayer(divider)
        }

        // The compact Undo chip: it shares the bar with the words after a dictation.
        var chip = UIButton.Configuration.plain()
        chip.image = Self.undoImage
        chip.imagePadding = 4
        chip.title = String(localized: "Undo")
        chip.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = Self.undoFont
            return attributes
        }
        chip.titleLineBreakMode = .byClipping
        chip.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)
        chip.background.cornerRadius = 13
        undoChip.configuration = chip
        undoChip.accessibilityLabel = String(localized: "Undo dictation")
        undoChip.isHidden = true
        undoChip.addTarget(self, action: #selector(handleUndo), for: .touchUpInside)
        // Apple's bar words: SF 17 pt regular in the bar's ink, no chip.
        var paste = UIButton.Configuration.plain()
        paste.image = UIImage(
            systemName: "doc.on.clipboard",
            withConfiguration: UIImage.SymbolConfiguration(font: Self.pasteFont, scale: .small)
        )
        paste.imagePadding = 5
        paste.title = String(localized: "Paste")
        paste.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = Self.pasteFont
            return attributes
        }
        paste.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
        paste.background.backgroundColor = .clear
        pasteControl.configuration = paste
        pasteControl.isHidden = true
        pasteControl.addTarget(self, action: #selector(handlePaste), for: .touchUpInside)
        addSubview(pasteControl)
        dismissDictationChip.setImage(
            UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)),
            for: .normal
        )
        dismissDictationChip.accessibilityLabel = String(localized: "Dismiss")
        dismissDictationChip.isHidden = true
        dismissDictationChip.addTarget(self, action: #selector(handleDismissDictation), for: .touchUpInside)
        addSubview(dismissDictationChip)
        addSubview(undoChip)
        correctionDismissChip.setImage(
            UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)),
            for: .normal
        )
        correctionDismissChip.accessibilityLabel = String(localized: "Dismiss corrections")
        correctionDismissChip.isHidden = true
        correctionDismissChip.addTarget(self, action: #selector(handleDismissAlternatives), for: .touchUpInside)
        addSubview(correctionDismissChip)

        var next = UIButton.Configuration.plain()
        next.image = UIImage(
            systemName: "keyboard",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        )
        next.imagePadding = 6
        next.title = String(localized: "Code from Messages")
        next.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 13, bottom: 0, trailing: 13)
        next.background.cornerRadius = 15
        nextKeyboardChip.configuration = next
        nextKeyboardChip.isHidden = true
        nextKeyboardChip.addTarget(self, action: #selector(handleNextKeyboard), for: .touchUpInside)
        nextKeyboardChip.addTarget(self, action: #selector(keyboardListTouch(_:with:)), for: .allTouchEvents)
        addSubview(nextKeyboardChip)

        for (index, button) in slotButtons.enumerated() {
            button.tag = index
            button.addTarget(self, action: #selector(handleSlotTap(_:)), for: .touchUpInside)
            button.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(handleSlotHold(_:))))
            addSubview(button)
        }
        // Over the leading slot it shares with words after a dictation, so it takes the tap.
        bringSubviewToFront(undoChip)
        bringSubviewToFront(correctionDismissChip)
        applyPalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let pasteFont = UIFont.systemFont(ofSize: 17, weight: .regular)
    private static let dictationFont = UIFont.systemFont(ofSize: 14, weight: .medium)
    private static let undoFont = UIFont.systemFont(ofSize: 15, weight: .medium)
    private static let undoImage = UIImage(
        systemName: "arrow.uturn.backward",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
    )

    /// While the recording bar covers the strip (and as it hands the strip back), changes just
    /// show: the edge running across the bar is the motion, and words rolling behind it would
    /// read as the old state coming back first.
    var holdsStill = false

    /// Until the keyboard is on screen (`FullKeyboardView.keyboardDidAppear`), changes just show
    /// too. iOS hands the field's traits over as it brings the keyboard in, after its first words
    /// were chosen without them: rolled, "the" turned into "The" and "I'm" into "I’m" in front of
    /// the person on every switch to Hex (iPhone and iPad, iOS 26 and 27).
    var appearing = true

    private var animates: Bool { window != nil && !holdsStill && !appearing }

    /// `fullAccessHint`, while true, replaces everything else in the strip with what
    /// dictation needs (`FullAccessHintView`); `notice` does the same after it.
    func update(
        suggestions: [KeyboardSuggestion],
        showsUndo: Bool,
        statusText: String?,
        clipboard: KeyboardClipboardOffer? = nil,
        dictationIsHeld: Bool = false,
        fullAccessHint: Bool = false,
        notice: KeyboardStripNotice? = nil,
        alternatives: [DictationAlternative] = []
    ) {
        update(content: Self.resolveContent(
            suggestions: suggestions,
            showsUndo: showsUndo,
            statusText: statusText,
            clipboard: clipboard,
            dictationIsHeld: dictationIsHeld,
            fullAccessHint: fullAccessHint,
            notice: notice,
            alternatives: alternatives
        ))
    }

    /// Which content wins, in one place: the Full Access hint, then a notice, then an empty
    /// bar kept for Undo, then a status, then the clipboard, then the words. The result is
    /// mutually exclusive by construction, so no notice can share the bar with a suggestion.
    static func resolveContent(
        suggestions: [KeyboardSuggestion],
        showsUndo: Bool,
        statusText: String?,
        clipboard: KeyboardClipboardOffer?,
        dictationIsHeld: Bool = false,
        fullAccessHint: Bool,
        notice: KeyboardStripNotice?,
        alternatives: [DictationAlternative] = []
    ) -> KeyboardStripContent {
        if fullAccessHint { return .fullAccessHint }
        if let notice { return .notice(notice) }
        if !alternatives.isEmpty, statusText == nil {
            return .correction(Array(alternatives.prefix(DictationAlternatives.maximumCount)))
        }
        if showsUndo, suggestions.isEmpty { return .suggestions([], showsUndo: true) }
        if let statusText, suggestions.isEmpty { return .status(statusText) }
        if let clipboard, !showsUndo, statusText == nil,
           clipboard.leadsToAppleKeyboard || suggestions.isEmpty {
            if clipboard == .dictation, dictationIsHeld { return .heldDictation }
            return .clipboard(clipboard)
        }
        if suggestions.isEmpty { return .empty }
        return .suggestions(suggestions, showsUndo: showsUndo)
    }

    /// A caller that already resolved the strip (or a test): adopt its content as the only state.
    func update(content: KeyboardStripContent) {
        guard content != self.content else { return }
        switch content {
        case .empty:
            currentSuggestions = []
            showsUndo = false
            statusText = nil
            clipboard = nil
            dictationIsHeld = false
            showsFullAccessHint = false
            notice = nil
        case .fullAccessHint:
            currentSuggestions = []
            showsUndo = false
            statusText = nil
            clipboard = nil
            dictationIsHeld = false
            showsFullAccessHint = true
            notice = nil
        case .notice(let notice):
            currentSuggestions = []
            showsUndo = false
            statusText = nil
            clipboard = nil
            dictationIsHeld = false
            showsFullAccessHint = false
            self.notice = notice
        case .status(let text):
            currentSuggestions = []
            showsUndo = false
            statusText = text
            clipboard = nil
            dictationIsHeld = false
            showsFullAccessHint = false
            notice = nil
        case .clipboard(let offer):
            currentSuggestions = []
            showsUndo = false
            statusText = nil
            clipboard = offer
            dictationIsHeld = false
            showsFullAccessHint = false
            notice = nil
        case .heldDictation:
            currentSuggestions = []
            showsUndo = false
            statusText = nil
            clipboard = .dictation
            dictationIsHeld = true
            showsFullAccessHint = false
            notice = nil
        case .suggestions(let suggestions, let undo):
            currentSuggestions = suggestions
            showsUndo = undo
            statusText = nil
            clipboard = nil
            dictationIsHeld = false
            showsFullAccessHint = false
            notice = nil
        case .correction:
            currentSuggestions = []
            showsUndo = true
            statusText = nil
            clipboard = nil
            dictationIsHeld = false
            showsFullAccessHint = false
            notice = nil
        }
        apply(content: content)
    }

    private static func alternatives(in content: KeyboardStripContent) -> [DictationAlternative] {
        if case .correction(let alternatives) = content { return alternatives }
        return []
    }

    private var correctionAlternatives: [DictationAlternative] {
        Self.alternatives(in: content)
    }

    /// Word changes keep the same controls and any in-flight animations.
    private func apply(content: KeyboardStripContent) {
        let previous = self.content
        self.content = content
        let animated = animates
        if case .suggestions = previous, case .suggestions(let suggestions, let undo) = content {
            configureSlots(suggestions, showsUndo: undo, animated: animated, inPlace: true)
            setNeedsLayout()
            updateDividers(animated: animated)
            return
        }
        let alternatives: [UIView?] = [
            fullAccessHintView, noticeView, statusLabel, undoChip, correctionDismissChip,
            pasteControl, dismissDictationChip, nextKeyboardChip,
        ]
        for view in alternatives { hideImmediately(view) }
        for button in slotButtons {
            button.layer.removeAllAnimations()
            button.isHidden = true
        }

        switch content {
        case .empty:
            break
        case .fullAccessHint:
            let hint = fullAccessHintView ?? makeFullAccessHintView()
            show(hint, true)
        case .notice(let notice):
            let view = noticeView ?? makeNoticeView()
            view.show(notice)
            show(view, true)
        case .status(let text):
            statusLabel.text = text
            show(statusLabel, true)
        case .clipboard(let offer):
            applyClipboard(offer, dictationIsHeld: false)
        case .heldDictation:
            applyClipboard(.dictation, dictationIsHeld: true)
        case .suggestions(let suggestions, let showsUndo):
            configureSlots(suggestions, showsUndo: showsUndo, animated: animated)
        case .correction(let alternatives):
            configureCorrectionSlots(alternatives, animated: animated)
        }
        setNeedsLayout()
        updateDividers(animated: animated)
    }

    private func configureSlots(_ suggestions: [KeyboardSuggestion], showsUndo: Bool, animated: Bool, inPlace: Bool = false) {
        let besideUndo = showsUndo && !suggestions.isEmpty
        let slots = Self.slots(for: suggestions, besideUndo: besideUndo)
        for (index, button) in slotButtons.enumerated() {
            let item = slots.firstIndex(of: index).map { suggestions[$0] }
            if inPlace && button.suggestion == item { continue }
            button.isHidden = false
            button.configure(with: item, palette: palette, animated: animated)
        }
        show(undoChip, showsUndo)
    }

    /// Undo leads in slot 0, up to two alternatives follow in slots 1 and 2, and a slim ✕ sits
    /// at the trailing edge.
    static func correctionSlots(count: Int) -> [Int] {
        Array([1, 2].prefix(max(0, min(DictationAlternatives.maximumCount, count))))
    }

    private static func correctionSuggestions(_ alternatives: [DictationAlternative]) -> [KeyboardSuggestion] {
        alternatives.prefix(DictationAlternatives.maximumCount).map {
            KeyboardSuggestion(displayText: $0.replacement, replacement: $0.replacement, kind: .secondary)
        }
    }

    private func configureCorrectionSlots(_ alternatives: [DictationAlternative], animated: Bool) {
        let items = Array(alternatives.prefix(DictationAlternatives.maximumCount))
        let suggestions = Self.correctionSuggestions(items)
        let slots = Self.correctionSlots(count: items.count)
        for (index, button) in slotButtons.enumerated() {
            let item = slots.firstIndex(of: index).map { suggestions[$0] }
            button.isHidden = false
            button.configure(with: item, palette: palette, animated: animated)
        }
        show(undoChip, true)
        show(correctionDismissChip, true)
    }

    private func applyClipboard(_ offer: KeyboardClipboardOffer, dictationIsHeld: Bool) {
        let dictationChip = offer == .dictation
        let heldChip = dictationChip && dictationIsHeld
        var paste = pasteControl.configuration
        let pasteTitle = dictationChip
            ? (heldChip ? String(localized: "Insert last dictation") : String(localized: "Paste dictation"))
            : String(localized: "Paste")
        if paste?.title != pasteTitle {
            paste?.title = pasteTitle
            let font = dictationChip ? Self.dictationFont : Self.pasteFont
            paste?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = font
                return attributes
            }
            pasteControl.configuration = paste
        }
        var pasteChrome = pasteControl.configuration
        pasteChrome?.baseForegroundColor = palette.stripText
        pasteChrome?.background.backgroundColor = dictationChip ? palette.chipFill : .clear
        pasteControl.configuration = pasteChrome
        show(pasteControl, offer.canPaste)
        show(dismissDictationChip, offer.canPaste && heldChip)
        let logins = if case .passwords = offer { true } else { false }
        let nextTitle = logins ? String(localized: "Passwords") : String(localized: "Code from Messages")
        var next = nextKeyboardChip.configuration
        if next?.title != nextTitle {
            next?.title = nextTitle
            next?.image = UIImage(
                systemName: logins ? "key" : "keyboard",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
            )
            nextKeyboardChip.configuration = next
        }
        nextKeyboardChip.accessibilityHint = switch (logins, offer.opensList == true) {
        case (true, true): String(localized: "Shows your keyboards: pick Apple's, where iOS offers your saved passwords")
        case (true, false): String(localized: "Switches to the next keyboard, where iOS offers your saved passwords")
        case (false, true): String(localized: "Shows your keyboards: pick Apple's, where iOS offers codes from Messages and Mail")
        case (false, false): String(localized: "Switches to the next keyboard, where iOS offers codes from Messages and Mail")
        }
        show(nextKeyboardChip, offer.leadsToAppleKeyboard)
    }

    private func hideImmediately(_ view: UIView?) {
        guard let view else { return }
        view.layer.removeAllAnimations()
        view.transform = .identity
        view.alpha = 0
        view.isHidden = true
    }

    /// Shows or hides a chip in place, on the same frame the words roll out or in: it grows
    /// from 0.96 as it fades in on the settle spring and goes back to 0.96 a fifth quicker. At
    /// first paint it just shows; with Reduce Motion it only fades.
    private func show(_ view: UIView, _ shown: Bool) {
        let target: CGFloat = shown ? 1 : 0
        guard view.isHidden == shown || view.alpha != target else { return }
        guard animates else {
            view.layer.removeAllAnimations()
            view.alpha = target
            view.transform = .identity
            view.isHidden = !shown
            return
        }
        let moves = !StripMotion.reduced
        let small = CGAffineTransform(scaleX: Self.chipScale, y: Self.chipScale)
        let fresh = shown && view.isHidden
        if fresh {
            view.alpha = 0
            view.transform = moves ? small : .identity
            view.isHidden = false
        }
        let duration = moves ? (shown ? StripMotion.settle : StripMotion.settleExit) : StripMotion.reducedFade
        StripMotion.animate(duration, fresh: fresh, {
            view.alpha = target
            view.transform = shown || !moves ? .identity : small
        }, completion: { _ in
            guard view.alpha == 0 else { return }
            view.isHidden = true
            view.transform = .identity
        })
    }

    /// How small a chip is as it arrives and leaves (Kit's motion: in-place enters from 0.96).
    private static let chipScale: CGFloat = 0.96

    /// Which slot shows each suggestion: in order, except a lone emoji, swiped word or reading
    /// of one, which takes the centre. A revert keeps the left slot. Beside the Undo chip, which
    /// takes the leading slot, the first two take the other two, in order.
    static func slots(for suggestions: [KeyboardSuggestion], besideUndo: Bool = false) -> [Int] {
        if besideUndo { return Array([1, 2].prefix(suggestions.count)) }
        if suggestions.count == 1, ![.keepLiteral, .secondary, .revert].contains(suggestions[0].kind) { return [1] }
        return Array(suggestions.indices.prefix(3))
    }

    /// The Undo chip shares the bar with words (it leads, they follow), rather than standing alone.
    private var undoBesideWords: Bool {
        showsUndo && (!currentSuggestions.isEmpty || !correctionAlternatives.isEmpty)
    }

    private var currentSlots: [Int] { Self.slots(for: currentSuggestions, besideUndo: undoBesideWords) }

    private var activeSlots: [Int] {
        let corrections = correctionAlternatives
        if !corrections.isEmpty { return Self.correctionSlots(count: corrections.count) }
        return currentSlots
    }

    /// The Undo chip's title while it shows, for tests.
    var shownUndoTitle: String? { undoChip.isHidden || undoChip.alpha == 0 ? nil : undoChip.configuration?.title }

    /// Clipboard chips replace the empty strip; suggestions and status win.
    private var showsClipboard: Bool {
        guard let clipboard, !showsUndo, statusText == nil, !showsFullAccessHint, notice == nil else { return false }
        if clipboard.leadsToAppleKeyboard { return true }
        return currentSuggestions.isEmpty
    }

    private var showsPasteChip: Bool {
        if clipboard?.canPaste == false { return false }
        return showsClipboard
    }

    private var showsDictationDismissChip: Bool {
        showsPasteChip && clipboard == .dictation && dictationIsHeld
    }

    private var chipOpensList: Bool {
        clipboard?.opensList == true
    }

    private var showsNextKeyboardChip: Bool {
        showsClipboard && clipboard?.leadsToAppleKeyboard == true
    }

    @objc private func handlePaste() {
        onPaste?()
    }

    @objc private func handleDismissDictation() {
        onDismissDictation?()
    }

    @objc private func handleNextKeyboard() {
        guard !chipOpensList else { return }
        onNextKeyboard?()
    }

    @objc private func keyboardListTouch(_ sender: UIButton, with event: UIEvent) {
        guard chipOpensList else { return }
        onKeyboardListTouch?(sender, event)
    }

    private func makeFullAccessHintView() -> FullAccessHintView {
        let hint = FullAccessHintView()
        hint.chipLeads = hexOnLeading
        hint.isHidden = true
        addSubview(hint)
        fullAccessHintView = hint
        applyPalette()
        setNeedsLayout()
        return hint
    }

    private func makeNoticeView() -> FullAccessHintView {
        let view = FullAccessHintView()
        view.chipLeads = hexOnLeading
        view.onButton = { [weak self] in self?.onOpenNotice?() }
        view.onDismiss = { [weak self] in self?.onDismissNotice?() }
        view.isHidden = true
        addSubview(view)
        noticeView = view
        applyPalette()
        setNeedsLayout()
        return view
    }

    private func applyPalette() {
        statusLabel.textColor = palette.textMuted
        var paste = pasteControl.configuration
        paste?.baseForegroundColor = palette.stripText
        paste?.background.backgroundColor = clipboard == .dictation ? palette.chipFill : .clear
        pasteControl.configuration = paste
        dismissDictationChip.tintColor = palette.textMuted
        var next = nextKeyboardChip.configuration
        next?.baseForegroundColor = palette.textMuted
        next?.background.backgroundColor = palette.chipFill
        nextKeyboardChip.configuration = next
        var chip = undoChip.configuration
        chip?.baseForegroundColor = palette.textMuted
        chip?.background.backgroundColor = palette.chipFill
        undoChip.configuration = chip
        fullAccessHintView?.palette = palette
        noticeView?.palette = palette
        correctionDismissChip.tintColor = palette.textMuted
        if !correctionAlternatives.isEmpty {
            let suggestions = Self.correctionSuggestions(correctionAlternatives)
            for (item, slot) in activeSlots.enumerated() where suggestions.indices.contains(item) {
                slotButtons[slot].configure(with: suggestions[item], palette: palette, animated: false)
            }
        } else {
            for (item, slot) in currentSlots.enumerated() {
                slotButtons[slot].configure(with: currentSuggestions[item], palette: palette, animated: false)
            }
        }
        updateDividers(animated: false)
    }

    private var contentCenterY: CGFloat {
        textCenterY ?? bounds.height * 0.5
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let midY = contentCenterY
        place(statusLabel, CGRect(x: 16, y: max(0, midY - 12), width: max(0, bounds.width - 32), height: 24))
        let symmetricRoom = 2 * min(midY, bounds.height - midY)
        let chipH = min(34, max(18, min(symmetricRoom, chipHeight ?? .infinity)))
        let chipRadius = chipH / 2
        // Beside words the chip centres in the leading slot and drops its arrow where the slot is
        // too narrow for both (the SE); alone it centres in the bar.
        let undoCell = undoBesideWords ? currentSlotFrames[0] : CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        var undoConfig = undoChip.configuration
        undoConfig?.image = Self.undoImage
        if let withImage = undoConfig {
            let fits = UIButton(configuration: withImage).sizeThatFits(CGSize(width: bounds.width, height: chipH)).width <= undoCell.width - 4
            let image = fits ? Self.undoImage : nil
            if undoChip.configuration?.image != image || undoChip.configuration?.background.cornerRadius != chipRadius {
                undoConfig?.image = image
                undoConfig?.background.cornerRadius = chipRadius
                undoChip.configuration = undoConfig
            }
        }
        if nextKeyboardChip.configuration?.background.cornerRadius != chipRadius {
            var nextConfig = nextKeyboardChip.configuration
            nextConfig?.background.cornerRadius = chipRadius
            nextKeyboardChip.configuration = nextConfig
        }
        let chipY = max(0, midY - chipH / 2)
        let barBottomOutset = max(0, bounds.height - (chipY + chipH))
        let barTopOutset = max(chipY, max(0, 44 - chipH - barBottomOutset))
        let chipHitOutsets = UIEdgeInsets(top: barTopOutset, left: 0, bottom: barBottomOutset, right: 0)
        let undoW = min(undoChip.sizeThatFits(CGSize(width: bounds.width, height: chipH)).width, max(0, undoCell.width - 4))
        place(undoChip, CGRect(
            x: undoCell.midX - undoW / 2,
            y: chipY,
            width: undoW,
            height: chipH
        ))
        undoChip.hitOutsets = chipHitOutsets
        if clipboard == .dictation, pasteControl.configuration?.background.cornerRadius != chipRadius {
            var paste = pasteControl.configuration
            paste?.background.cornerRadius = chipRadius
            paste?.background.backgroundColor = palette.chipFill
            pasteControl.configuration = paste
        }
        let pasteW = pasteControl.sizeThatFits(CGSize(width: bounds.width, height: chipH)).width
        let nextSize = nextKeyboardChip.sizeThatFits(CGSize(width: bounds.width, height: chipH))
        // Laid out for what is shown, not what is still fading out.
        let pasteShown = showsPasteChip
        let nextShown = showsNextKeyboardChip
        let dismissShown = showsDictationDismissChip
        let pair = pasteShown && nextShown
        let gap: CGFloat = 8
        // A full 44 pt square touch target for the dismiss ×; the icon itself stays slim.
        let dismissSize: CGFloat = 44
        let dismissGap: CGFloat = dismissShown ? 2 : 0
        let dismissW: CGFloat = dismissShown ? dismissSize : 0
        let total = (pair ? pasteW + gap + nextSize.width : (pasteShown ? pasteW : nextSize.width)) + dismissGap + dismissW
        // On the keyboard's middle, as the middle slot's word, kept inside the strip.
        let midX = barMidX ?? bounds.width / 2
        let startX = max(0, min(bounds.width - total, midX - total / 2))
        place(pasteControl, CGRect(x: startX, y: chipY, width: pasteW, height: chipH))
        pasteControl.hitOutsets = chipHitOutsets
        let afterPasteX = startX + (pair ? pasteW + gap + nextSize.width : (pasteShown ? pasteW : 0))
        place(dismissDictationChip, CGRect(
            x: afterPasteX + dismissGap,
            y: midY - dismissSize / 2,
            width: dismissSize,
            height: dismissSize
        ))
        dismissDictationChip.hitOutsets = .zero
        place(nextKeyboardChip, CGRect(
            x: pair ? startX + pasteW + gap : afterPasteX,
            y: chipY,
            width: nextSize.width,
            height: chipH
        ))
        nextKeyboardChip.hitOutsets = chipHitOutsets
        pasteControl.touchArea = pasteShown && !nextShown ? barTouchFrame ?? bounds : nil
        // The hint's two lines and chip centre on the words' line, as everything in the strip.
        let hintHalf = min(midY, bounds.height - midY)
        let hintY = midY - hintHalf
        let hintFrame = CGRect(x: 12, y: hintY, width: max(0, bounds.width - 24), height: 2 * hintHalf)
        if let fullAccessHintView { place(fullAccessHintView, hintFrame) }
        fullAccessHintView?.chipHeight = chipH
        if let noticeView { place(noticeView, hintFrame) }
        noticeView?.chipHeight = chipH
        var slots = currentSlotFrames
        let corrections = correctionAlternatives
        // A full 44 pt square touch target for the dismiss ×; the icon itself stays slim.
        let correctionDismissSize: CGFloat = 44
        if !corrections.isEmpty {
            let dismissX = bounds.width - correctionDismissSize - 2
            let used = Self.correctionSlots(count: corrections.count)
            for slot in used where slots.indices.contains(slot) {
                let frame = slots[slot]
                let limit = slot == used.last ? dismissX - 2 : frame.maxX
                slots[slot] = CGRect(
                    x: frame.minX, y: frame.minY,
                    width: max(0, min(frame.maxX, limit) - frame.minX),
                    height: frame.height
                )
            }
            place(correctionDismissChip, CGRect(
                x: dismissX, y: max(0, midY - correctionDismissSize / 2),
                width: correctionDismissSize, height: correctionDismissSize
            ))
            correctionDismissChip.hitOutsets = .zero
        }
        for (idx, button) in slotButtons.enumerated() {
            button.inSystemPlatter = inSystemPlatter
            button.frame = slots[idx]
        }
        updateDividers(animated: false)
    }

    /// Bounds and centre, not a frame: the chips may be mid-scale as they come and go.
    private func place(_ view: UIView, _ rect: CGRect) {
        view.bounds = CGRect(origin: .zero, size: rect.size)
        view.center = CGPoint(x: rect.midX, y: rect.midY)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if pasteControl.touchArea != nil, let barTouchFrame, barTouchFrame.contains(point) { return true }
        return super.point(inside: point, with: event)
    }

    private var currentSlotFrames: [CGRect] {
        if let slotFrames, slotFrames.count == 3 { return slotFrames }
        let slotW = bounds.width / 3
        return (0..<3).map { CGRect(x: CGFloat($0) * slotW, y: 0, width: slotW, height: bounds.height) }
    }

    /// Apple's dividers: 1 pt wide, ending on the slot boundary, centred on the words' line, no
    /// taller than a chip (24 pt where there's room), and only between two filled slots (nothing
    /// to show, no dividers, as Apple's bar in a field it offers nothing for). Apple's bar hides
    /// both beside its bubble, and the one beside a revert. The last stands beside the Hex key.
    private var dividerFrames: [CGRect?] {
        let none: [CGRect?] = [nil, nil, nil]
        guard !showsUndo || undoBesideWords, !showsClipboard, !showsFullAccessHint, notice == nil,
              statusText == nil || !currentSuggestions.isEmpty, bounds.width > 60 else { return none }
        let reverting = currentSuggestions.first?.kind == .revert
        let lineH: CGFloat = min(appleBar ? KeyboardMetrics.appleBarDividerHeight : 24, bounds.height - 2, chipHeight ?? .infinity, 2 * contentCenterY)
        let y = contentCenterY - lineH / 2
        let slots = activeSlots
        // The Undo chip fills the leading slot, so a divider stands between it and the words.
        let filled = Set(slots).union(undoBesideWords ? [0] : [])
        let bubbled: Set<Int> = appleBar && correctionAlternatives.isEmpty
            ? Set(zip(currentSuggestions, slots).filter { $0.0.willAutoReplace || $0.0.kind == .revert }.map(\.1))
            : []
        var frames = none
        for (index, slot) in currentSlotFrames.prefix(2).enumerated()
        where slot.maxX < bounds.width - 1 && filled.contains(index) && filled.contains(index + 1) && !(reverting && index == 0)
            && !bubbled.contains(index) && !bubbled.contains(index + 1) {
            frames[index] = CGRect(x: slot.maxX - 1, y: y, width: 1, height: lineH)
        }
        let besideHex = hexOnLeading ? 0 : 2
        if dividerBesideHex, filled.contains(besideHex), !bubbled.contains(besideHex) {
            frames[2] = CGRect(x: hexOnLeading ? 0 : bounds.width - 1, y: y, width: 1, height: lineH)
        }
        return frames
    }

    /// Each divider fades in and out with the words beside it (at once at first paint).
    private func updateDividers(animated: Bool) {
        let frames = dividerFrames
        let fades = animated && animates
        for (layer, frame) in zip(dividers, frames) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let frame { layer.frame = frame }
            layer.backgroundColor = palette.stripDivider.cgColor
            CATransaction.commit()
            let target: Float = frame == nil ? 0 : 1
            guard layer.opacity != target else { continue }
            if fades {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = (layer.presentation() ?? layer).opacity
                fade.toValue = target
                fade.duration = StripMotion.reduced ? StripMotion.reducedFade : (target == 1 ? SlotButton.letterIn : SlotButton.letterOut)
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(fade, forKey: "opacity")
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = target
            CATransaction.commit()
        }
    }

    /// What the bar shows this frame, for `--motion-trace`.
    func debugMotionSample() -> [String: Double] {
        func alpha(_ view: UIView) -> Double { view.isHidden ? 0 : Double((view.layer.presentation() ?? view.layer).opacity) }
        var s: [String: Double] = [
            "undo": alpha(undoChip),
            "undoScale": Double((undoChip.layer.presentation() ?? undoChip.layer).transform.m11),
        ]
        for (i, button) in slotButtons.enumerated() {
            let (progress, x) = button.debugSample()
            s["slot\(i)"] = progress
            s["slot\(i)X"] = x
        }
        return s
    }

    /// What is actually visible this frame, for the exclusivity tests: only the active
    /// `KeyboardStripContent` may report anything shown.
    struct DebugStripVisibility: Equatable {
        var fullAccessHint = false
        var notice = false
        var status = false
        var undo = false
        var paste = false
        var nextKeyboard = false
        var slots: [Bool] = []
        var slotWords: [String] = []
        var dividers: [Bool] = []
    }

    var debugStripVisibility: DebugStripVisibility {
        DebugStripVisibility(
            fullAccessHint: fullAccessHintView?.isHidden == false,
            notice: noticeView?.isHidden == false,
            status: !statusLabel.isHidden,
            undo: !undoChip.isHidden,
            paste: !pasteControl.isHidden,
            nextKeyboard: !nextKeyboardChip.isHidden,
            slots: slotButtons.map { !$0.isHidden },
            slotWords: slotButtons.filter { !$0.isHidden }.compactMap(\.debugText),
            dividers: dividers.map { $0.opacity > 0 }
        )
    }

    /// Inspection snapshot for unit tests verifying per-character rolling (incl. active autocorrect capsules).
    struct DebugSlotInspection: Equatable {
        let activeGlyphs: [String]
        let leavingGlyphs: [String]
        let hasVerticalRoll: Bool
        let isBubbled: Bool
        let maxAbsOffsetY: CGFloat
    }

    func debugSlotInspection(at index: Int) -> DebugSlotInspection? {
        guard slotButtons.indices.contains(index) else { return nil }
        return slotButtons[index].debugInspection()
    }

    @objc private func handleUndo() {
        onUndoDictation?()
    }

    @objc private func handleDismissAlternatives() {
        onDismissAlternatives?()
    }

    @objc private func handleSlotTap(_ sender: SlotButton) {
        let corrections = correctionAlternatives
        if !corrections.isEmpty {
            let slots = Self.correctionSlots(count: corrections.count)
            guard let index = slots.firstIndex(of: sender.tag), corrections.indices.contains(index) else { return }
            onSelectAlternative?(corrections[index])
            return
        }
        guard let item = currentSlots.firstIndex(of: sender.tag) else { return }
        onSelectSuggestion?(currentSuggestions[item])
    }

    @objc private func handleSlotHold(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, let slot = recognizer.view?.tag else { return }
        holdSuggestion(in: slot)
    }

    func holdSuggestion(in slot: Int) {
        guard case .suggestions = content, let item = currentSlots.firstIndex(of: slot) else { return }
        onHoldSuggestion?(currentSuggestions[item])
    }

    /// A chip whose touch can reach past its frame (`touchArea`, in the strip's coordinates): it
    /// lights wherever there the finger lands, follows it in and out, and acts only if it lifts
    /// inside, so a finger slid off the bar cancels. Without one, a plain button.
    private final class StripChip: UIButton {
        var touchArea: CGRect?
        var hitOutsets: UIEdgeInsets = .zero
        private var trackedTouch: UITouch?

        private func inArea(_ touch: UITouch) -> Bool {
            guard let touchArea, let superview else { return false }
            return touchArea.contains(touch.location(in: superview))
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            if let touchArea, let superview {
                return touchArea.contains(convert(point, to: superview))
            }
            return bounds.inset(by: UIEdgeInsets(
                top: -hitOutsets.top,
                left: -hitOutsets.left,
                bottom: -hitOutsets.bottom,
                right: -hitOutsets.right
            )).contains(point)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard touchArea != nil, trackedTouch == nil, let touch = touches.first else {
                super.touchesBegan(touches, with: event)
                return
            }
            trackedTouch = touch
            isHighlighted = true
            sendActions(for: .touchDown)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = trackedTouch, touches.contains(touch) else {
                super.touchesMoved(touches, with: event)
                return
            }
            let inside = inArea(touch)
            guard inside != isHighlighted else { return }
            isHighlighted = inside
            sendActions(for: inside ? .touchDragEnter : .touchDragExit)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = trackedTouch, touches.contains(touch) else {
                super.touchesEnded(touches, with: event)
                return
            }
            trackedTouch = nil
            let inside = inArea(touch)
            isHighlighted = false
            sendActions(for: inside ? .touchUpInside : .touchUpOutside)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = trackedTouch, touches.contains(touch) else {
                super.touchesCancelled(touches, with: event)
                return
            }
            trackedTouch = nil
            isHighlighted = false
            sendActions(for: .touchCancel)
        }
    }

    private final class SlotDisplayLinkProxy: NSObject {
        @MainActor var onTick: (() -> Void)?
        @MainActor @objc func tick() { onTick?() }
    }

    /// One suggestion slot with mechanical precision letter-rolling:
    /// - Shared prefix AND suffix letters stay anchored and glide smoothly to their new x/font
    ///   (even across active autocorrect capsules and 17→15→14 pt step-downs).
    /// - Replaced/removed letters roll upward out of a clipped, soft-feathered roller aperture;
    ///   added letters roll upward from below (`rise = 9 pt`, staggered `18–26 ms`, 0 bounce,
    ///   mid-flight retargetable at 120 Hz).
    /// - Reduce Motion crossfades whole words in place.
    private final class SlotButton: UIControl {
        var inSystemPlatter = true { didSet { if inSystemPlatter != oldValue { setNeedsDisplay() } } }
        var pillInset: CGFloat = 0.5 { didSet { if pillInset != oldValue { setNeedsDisplay() } } }
        var textCenterY: CGFloat? { didSet { if textCenterY != oldValue { settle() } } }
        var chipHeight: CGFloat? { didSet { if chipHeight != oldValue { setNeedsDisplay() } } }
        /// Apple's bar: the bubble fills the slot across, from `pillInset` down `chipHeight`.
        var fillsCell = false { didSet { if fillsCell != oldValue { setNeedsDisplay() } } }

        private(set) var suggestion: KeyboardSuggestion?
        /// What this slot shows now, for `debugStripVisibility`.
        var debugText: String? { suggestion?.displayText }
        private var palette = FullKeyboardPalette(isDark: false)
        private var glyphs: [Glyph] = []
        private var wordX = Glide.at(0)
        private var pill = Tween.at(0)
        /// Where the bubble was last drawn, so it can fade out after its word has gone.
        private var lastPill: (rect: CGRect, arrowAt: CGPoint?)?
        private var settledSize: CGSize = .zero
        private let linkProxy = SlotDisplayLinkProxy()
        private var displayLink: CADisplayLink?

        /// Mechanical drum timing tokens (0 bounce, 18–26 ms per-letter wave, 9 pt vertical throw).
        static let letterIn: CFTimeInterval = 0.24
        static let letterOut: CFTimeInterval = 0.19
        static let minStagger: CFTimeInterval = 0.018
        static let maxStagger: CFTimeInterval = 0.026
        static let staggerSpan: CFTimeInterval = 0.14
        /// Small head-start so leaving letter `i` clears the slot right as arriving letter `i` rolls in.
        static let replaceLead: CFTimeInterval = 0.022
        static let rise: CGFloat = 9
        static let rollerPadding: CGFloat = 3
        static let pillIn: CFTimeInterval = 0.15
        static let pillOut: CFTimeInterval = 0.12

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            contentMode = .redraw
            isAccessibilityElement = false
            isUserInteractionEnabled = false
            accessibilityTraits = .button
            linkProxy.onTick = { [weak self] in self?.tick() }
            addTarget(self, action: #selector(redraw), for: [.touchDown, .touchDragEnter, .touchDragExit, .touchCancel, .touchUpInside, .touchUpOutside])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { setNeedsDisplay() } } }

        /// Scene time, stretched by `--motion-slow`.
        private var clock: CFTimeInterval { CACurrentMediaTime() / MotionDebug.slow }

        /// nil empties the slot (its word rolls out when animated).
        func configure(with suggestion: KeyboardSuggestion?, palette: FullKeyboardPalette, animated: Bool) {
            let old = self.suggestion
            self.suggestion = suggestion
            self.palette = palette
            isAccessibilityElement = suggestion != nil
            isUserInteractionEnabled = suggestion != nil
            accessibilityLabel = suggestion?.displayText
            accessibilityHint = suggestion?.kind == .revert ? String(localized: "Undoes the autocorrection") : nil
            defer { setNeedsDisplay() }
            guard animated, window != nil else { return settle() }

            let t = clock
            let reduced = StripMotion.reduced
            let bubbled = suggestion.map(Self.bubbled) ?? false
            if bubbled != (old.map(Self.bubbled) ?? false) || (suggestion == nil && old != nil) {
                pill.retarget(to: bubbled ? 1 : 0, at: t, length: bubbled ? Self.pillIn : Self.pillOut)
            }
            guard old?.displayText != suggestion?.displayText || (old?.kind == .emoji && suggestion?.kind != .emoji) else {
                return startTicking()
            }

            let target = suggestion.map(layout)
            let previouslyLeaving = glyphs.filter(\.leaving)
            var active = glyphs.filter { !$0.leaving }
            let xNow = wordX.value(t)

            // Match shared prefix AND suffix even when autocorrect capsule is active or font stepped 17→15→14 pt.
            var prefixCount = 0
            var suffixCount = 0
            if !reduced, let target, target.box == nil, active.allSatisfy({ $0.box == nil }) {
                let newCount = target.glyphs.count
                let oldCount = active.count
                while prefixCount < min(oldCount, newCount),
                      active[prefixCount].text == target.glyphs[prefixCount].text {
                    prefixCount += 1
                }
                let remOld = oldCount - prefixCount
                let remNew = newCount - prefixCount
                if remOld > 0, remNew > 0 {
                    while suffixCount < min(remOld, remNew),
                          active[oldCount - 1 - suffixCount].text == target.glyphs[newCount - 1 - suffixCount].text {
                        suffixCount += 1
                    }
                }
            }

            let matchedCount = prefixCount + suffixCount
            if matchedCount == 0 {
                // Full replacement: freeze every leaving letter at its current screen x.
                for i in active.indices where active[i].fixedX == nil {
                    active[i].fixedX = xNow + active[i].offsetGlide.value(t)
                }
                wordX = .at(target?.origin.x ?? xNow)
            } else if let target {
                wordX.retarget(to: target.origin.x, at: t)
                // Keep matched prefix & suffix letters anchored and smoothly glide their offset & font.
                for k in 0..<prefixCount {
                    let dest = target.glyphs[k]
                    active[k].font = dest.font
                    active[k].y = dest.y
                    active[k].offsetGlide.retarget(to: dest.offset, at: t)
                    if active[k].tween.a1 < 1 {
                        active[k].tween.retarget(to: 1, y: 0, at: t, length: Self.letterIn)
                    }
                }
                for k in 0..<suffixCount {
                    let idx = active.count - 1 - k
                    let dest = target.glyphs[target.glyphs.count - 1 - k]
                    active[idx].font = dest.font
                    active[idx].y = dest.y
                    active[idx].offsetGlide.retarget(to: dest.offset, at: t)
                    if active[idx].tween.a1 < 1 {
                        active[idx].tween.retarget(to: 1, y: 0, at: t, length: Self.letterIn)
                    }
                }
            }

            // Leaving slice: middle/tail characters that are no longer part of target.
            let leaveRange = prefixCount..<(active.count - suffixCount)
            var newlyLeaving = Array(active[leaveRange])
            let leaveStagger = reduced ? 0 : Self.stagger(newlyLeaving.count)
            // Left-to-right wave on replacement (clears each column right before the new letter rolls in);
            // right-to-left peel when only shortening a word.
            let peelRightToLeft = target == nil || matchedCount == target?.glyphs.count
            let orderIndices = peelRightToLeft
                ? Array(newlyLeaving.indices.reversed())
                : Array(newlyLeaving.indices)
            for (order, idx) in orderIndices.enumerated() {
                if newlyLeaving[idx].fixedX == nil {
                    newlyLeaving[idx].fixedX = xNow + newlyLeaving[idx].offsetGlide.value(t)
                }
                newlyLeaving[idx].leaving = true
                newlyLeaving[idx].tween.retarget(
                    to: 0,
                    y: reduced ? 0 : -Self.rise,
                    at: t,
                    delay: Double(order) * leaveStagger,
                    length: reduced ? StripMotion.reducedFade : Self.letterOut
                )
            }

            // Entering slice: newly added or replaced letters roll up from below (+rise → 0).
            var enteringGlyphs: [Glyph] = []
            if let target {
                let enterStart = prefixCount
                let enterEnd = max(enterStart, target.glyphs.count - suffixCount)
                let entering = target.glyphs[enterStart..<enterEnd]
                let enterStagger = reduced ? 0 : Self.stagger(entering.count)
                let lead = (!reduced && !newlyLeaving.isEmpty) ? Self.replaceLead : 0
                enteringGlyphs.reserveCapacity(entering.count)
                for (n, var glyph) in entering.enumerated() {
                    glyph.tween = Tween(
                        a0: 0,
                        a1: 1,
                        y0: reduced ? 0 : Self.rise,
                        y1: 0,
                        start: t + lead + Double(n) * enterStagger,
                        length: reduced ? StripMotion.reducedFade : Self.letterIn
                    )
                    enteringGlyphs.append(glyph)
                }
            }

            // Preserve exact logical character order for active glyphs (`prefix + entering + suffix`)
            // so consecutive middle mutations (`schon → schön → schöner`) always match full prefixes.
            let prefixSlice = Array(active.prefix(prefixCount))
            let suffixSlice = suffixCount > 0 ? Array(active.suffix(suffixCount)) : []
            glyphs = previouslyLeaving + newlyLeaving + prefixSlice + enteringGlyphs + suffixSlice
            startTicking()
        }

        private static func bubbled(_ suggestion: KeyboardSuggestion) -> Bool {
            suggestion.willAutoReplace || suggestion.kind == .revert
        }

        /// Guarantees 18–26 ms per-character cadence so 5–9 letter German words stay visibly staggered.
        private static func stagger(_ count: Int) -> CFTimeInterval {
            guard count > 1 else { return 0 }
            let ideal = staggerSpan / Double(count - 1)
            return max(minStagger, min(maxStagger, ideal))
        }

        /// Shows the word as it is, with nothing in flight (first paint, layout, off-window).
        private func settle() {
            let target = suggestion.map(layout)
            glyphs = target?.glyphs ?? []
            wordX = .at(target?.origin.x ?? 0)
            pill = .at(suggestion.map(Self.bubbled) == true ? 1 : 0)
            settledSize = bounds.size
            stopTicking()
            setNeedsDisplay()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if abs(bounds.width - settledSize.width) > 0.5 || abs(bounds.height - settledSize.height) > 0.5 {
                settle()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { settle() }
        }

        private func startTicking() {
            guard displayLink == nil else { return }
            let link = CADisplayLink(target: linkProxy, selector: #selector(SlotDisplayLinkProxy.tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        private func stopTicking() {
            displayLink?.invalidate()
            displayLink = nil
        }

        private func tick() {
            let t = clock
            glyphs.removeAll { $0.leaving && $0.tween.done(t) }
            let allGlyphsSettled = glyphs.allSatisfy { $0.tween.done(t) && $0.offsetGlide.settled(t) }
            if allGlyphsSettled, wordX.settled(t), pill.done(t) {
                wordX = .at(wordX.target)
                for i in glyphs.indices {
                    glyphs[i].offsetGlide = .at(glyphs[i].offsetGlide.target)
                }
                stopTicking()
            }
            setNeedsDisplay()
        }

        @objc private func redraw() { setNeedsDisplay() }

        /// For `--motion-trace`: how settled the slot is (1 at rest) and where its word starts.
        func debugSample() -> (Double, Double) {
            let t = clock
            let busy = glyphs.contains { !$0.tween.done(t) || !$0.offsetGlide.settled(t) } || !wordX.settled(t) || !pill.done(t)
            let x = suggestion == nil ? -1 : Double(wordX.value(t) + frame.minX)
            return (busy ? 0 : 1, x)
        }

        func debugInspection() -> DebugSlotInspection {
            let t = clock
            let active = glyphs.filter { !$0.leaving }.map(\.text)
            let leaving = glyphs.filter(\.leaving).map(\.text)
            let maxY = glyphs.map { max(abs($0.tween.value(t).y), max(abs($0.tween.y0), abs($0.tween.y1))) }.max() ?? 0
            let rolling = glyphs.contains { abs($0.tween.y0 - $0.tween.y1) > 0.15 && !$0.tween.done(t) }
            return DebugSlotInspection(
                activeGlyphs: active,
                leavingGlyphs: leaving,
                hasVerticalRoll: rolling,
                isBubbled: suggestion.map(Self.bubbled) ?? false,
                maxAbsOffsetY: maxY
            )
        }

        private struct Glyph {
            let id = UUID()
            let text: String
            var font: UIFont
            /// Target offset from the word's start.
            var offset: CGFloat
            /// Smooth horizontal glide for matched letters when kerning/font shifts.
            var offsetGlide: Glide
            var y: CGFloat
            let box: CGSize?
            /// A replaced word's leaving letters freeze at their screen x as they roll out.
            var fixedX: CGFloat?
            var leaving = false
            var tween = Tween.at(1)
        }

        private struct Word {
            let text: String
            let font: UIFont
            let origin: CGPoint
            let width: CGFloat
            let box: CGSize?
            let glyphs: [Glyph]
        }

        /// Builds per-character glyphs even for long German words (17 pt → 15 pt → 14 pt → char-truncated `…`),
        /// so autocorrect capsules and long compounds never lose individual character rolling.
        private func layout(_ suggestion: KeyboardSuggestion) -> Word {
            let midY = textCenterY ?? bounds.height * 0.5
            let arrowRoom = suggestion.kind == .revert ? Self.revertArrowSize + Self.revertArrowGap : 0
            let textMidX = (bounds.width - arrowRoom) / 2
            let maxTextW = max(20, bounds.width - 12 - arrowRoom)
            let rawText = suggestion.displayText

            let candidates: [UIFont] = suggestion.kind == .emoji
                ? [UIFont.systemFont(ofSize: 22, weight: .regular)]
                : [
                    UIFont.systemFont(ofSize: 17, weight: .regular),
                    UIFont.systemFont(ofSize: 15, weight: .regular),
                    UIFont.systemFont(ofSize: 14, weight: .regular),
                ]

            var chosenFont = candidates.last!
            var renderedText = rawText
            var textSize = (rawText as NSString).size(withAttributes: [.font: chosenFont])

            var fit = false
            for font in candidates {
                let s = (rawText as NSString).size(withAttributes: [.font: font])
                if s.width <= maxTextW {
                    chosenFont = font
                    textSize = s
                    fit = true
                    break
                }
            }

            if !fit {
                // Keep per-character glyphs even when truncating with a trailing ellipsis.
                var trimmed = ""
                let ellipsis = "…"
                for ch in rawText {
                    let probe = trimmed + String(ch) + ellipsis
                    if (probe as NSString).size(withAttributes: [.font: chosenFont]).width <= maxTextW {
                        trimmed.append(ch)
                    } else {
                        break
                    }
                }
                renderedText = trimmed.isEmpty ? ellipsis : (trimmed + ellipsis)
                textSize = (renderedText as NSString).size(withAttributes: [.font: chosenFont])
            }

            let origin = CGPoint(x: textMidX - textSize.width / 2, y: midY - textSize.height / 2)
            var out: [Glyph] = []
            var prefix = ""
            for character in renderedText {
                let offset = (prefix as NSString).size(withAttributes: [.font: chosenFont]).width
                out.append(Glyph(
                    text: String(character),
                    font: chosenFont,
                    offset: offset,
                    offsetGlide: .at(offset),
                    y: origin.y,
                    box: nil
                ))
                prefix.append(character)
            }
            return Word(text: renderedText, font: chosenFont, origin: origin, width: textSize.width, box: nil, glyphs: out)
        }

        static let chipPadding: CGFloat = 12
        static let revertArrowSize: CGFloat = 13
        static let revertArrowGap: CGFloat = 5

        override func draw(_ rect: CGRect) {
            guard let ctx = UIGraphicsGetCurrentContext() else { return }
            let t = clock
            let bubble = isHighlighted && suggestion != nil ? 1 : pill.value(t).alpha
            let ink = Self.mix(palette.stripText, palette.stripPillText, bubble)
            let x = wordX.value(t)
            let midY = textCenterY ?? bounds.height * 0.5

            if let suggestion, Self.bubbled(suggestion) || isHighlighted {
                let word = layout(suggestion)
                let arrowRoom = suggestion.kind == .revert ? Self.revertArrowSize + Self.revertArrowGap : 0
                let chipH = chipHeight ?? max(22, bounds.height - 2 * pillInset)
                let chipW = min(bounds.width, word.width + arrowRoom + 2 * Self.chipPadding)
                let chip = fillsCell ? CGRect(x: 0, y: midY - chipH / 2, width: bounds.width, height: chipH) : CGRect(
                    x: max(0, min(bounds.width - chipW, x - (chipW - word.width - arrowRoom) / 2)),
                    y: midY - chipH / 2,
                    width: chipW,
                    height: chipH
                )
                let arrowAt = suggestion.kind == .revert ? CGPoint(x: x + word.width + Self.revertArrowGap, y: midY) : nil
                lastPill = (chip, arrowAt)
            }
            if bubble > 0.001, let (chip, arrowAt) = lastPill {
                let fill = isHighlighted ? palette.stripPillPressedFill : palette.stripPillFill
                fill.withAlphaComponent(fill.cgColor.alpha * bubble).setFill()
                UIBezierPath(roundedRect: chip, cornerRadius: chip.height / 2).fill()
                if let arrowAt { drawRevertArrow(at: arrowAt, ink: ink.withAlphaComponent(ink.cgColor.alpha * bubble)) }
            }

            // Detect active vertical rolling; only engage the feathered roller clip window while in flight.
            let isRolling = glyphs.contains { abs($0.tween.value(t).y) > 0.15 }
            let lineH = glyphs.first?.font.lineHeight ?? 20.3
            let bandH = min(bounds.height, ceil(lineH + 2 * Self.rollerPadding))
            let rollerRect = CGRect(
                x: 0,
                y: max(0, min(bounds.height - bandH, midY - bandH / 2)),
                width: bounds.width,
                height: bandH
            )

            if isRolling {
                ctx.saveGState()
                ctx.clip(to: rollerRect)
                ctx.beginTransparencyLayer(in: rollerRect, auxiliaryInfo: nil)
            }

            for glyph in glyphs {
                let (a, dy) = glyph.tween.value(t)
                guard a > 0.001 else { continue }
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: glyph.font,
                    .foregroundColor: ink.withAlphaComponent(ink.cgColor.alpha * a),
                ]
                let gx = glyph.fixedX ?? (x + glyph.offsetGlide.value(t))
                (glyph.text as NSString).draw(at: CGPoint(x: gx, y: glyph.y + dy), withAttributes: attributes)
            }

            if isRolling {
                // Soft top/bottom roller feather (0% clear → 18% solid → 82% solid → 100% clear).
                let clear = UIColor.clear.cgColor
                let solid = UIColor.black.cgColor
                let maskColors = [clear, solid, solid, clear] as CFArray
                let locations: [CGFloat] = [0.0, 0.18, 0.82, 1.0]
                if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: maskColors, locations: locations) {
                    ctx.setBlendMode(.destinationIn)
                    ctx.drawLinearGradient(
                        grad,
                        start: CGPoint(x: rollerRect.midX, y: rollerRect.minY),
                        end: CGPoint(x: rollerRect.midX, y: rollerRect.maxY),
                        options: []
                    )
                }
                ctx.endTransparencyLayer()
                ctx.restoreGState()
            }
        }

        /// Apple's revert bubble's undo arrow, after the word.
        private func drawRevertArrow(at point: CGPoint, ink: UIColor) {
            let config = UIImage.SymbolConfiguration(pointSize: Self.revertArrowSize, weight: .medium)
            guard let arrow = UIImage(systemName: "arrow.uturn.backward", withConfiguration: config)?
                .withTintColor(ink, renderingMode: .alwaysOriginal) else { return }
            arrow.draw(at: CGPoint(x: point.x, y: point.y - arrow.size.height / 2))
        }

        private static func mix(_ a: UIColor, _ b: UIColor, _ f: CGFloat) -> UIColor {
            if f <= 0 { return a }
            if f >= 1 { return b }
            var (r1, g1, b1, a1): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            var (r2, g2, b2, a2): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            a.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
            b.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
            return UIColor(red: r1 + (r2 - r1) * f, green: g1 + (g2 - g1) * f, blue: b1 + (b2 - b1) * f, alpha: a1 + (a2 - a1) * f)
        }
    }
}

/// A zero-bounce spring's curve (Kit's motion tokens), from one value to another, that can start
/// late and be retargeted from wherever it is.
private struct Tween {
    var a0: CGFloat
    var a1: CGFloat
    var y0: CGFloat = 0
    var y1: CGFloat = 0
    var start: CFTimeInterval = 0
    var length: CFTimeInterval = 0

    static func at(_ alpha: CGFloat) -> Tween { Tween(a0: alpha, a1: alpha) }

    private static let tail = 1 - (1 + 2 * CGFloat.pi) * exp(-2 * CGFloat.pi)

    private func progress(_ t: CFTimeInterval) -> CGFloat {
        guard length > 0 else { return 1 }
        let x = CGFloat((t - start) / length)
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        let w = 2 * CGFloat.pi * x
        return (1 - (1 + w) * exp(-w)) / Self.tail
    }

    func value(_ t: CFTimeInterval) -> (alpha: CGFloat, y: CGFloat) {
        let p = progress(t)
        return (a0 + (a1 - a0) * p, y0 + (y1 - y0) * p)
    }

    func done(_ t: CFTimeInterval) -> Bool { t >= start + length }

    mutating func retarget(to alpha: CGFloat, y: CGFloat = 0, at t: CFTimeInterval, delay: CFTimeInterval = 0, length: CFTimeInterval) {
        let now = value(t)
        self = Tween(a0: now.alpha, a1: alpha, y0: now.y, y1: y, start: t + delay, length: length)
    }
}

/// A critically damped spring on one coordinate (settle, 0.3 s) that keeps its velocity when
/// it is sent somewhere new.
private struct Glide {
    var target: CGFloat
    var offset: CGFloat = 0
    var velocity0: CGFloat = 0
    var start: CFTimeInterval = 0

    private static let omega = 2 * CGFloat.pi / CGFloat(StripMotion.settle)

    static func at(_ x: CGFloat) -> Glide { Glide(target: x) }

    func value(_ t: CFTimeInterval) -> CGFloat {
        let s = CGFloat(max(0, t - start))
        let w = Self.omega
        return target + (offset + (velocity0 + w * offset) * s) * exp(-w * s)
    }

    func velocity(_ t: CFTimeInterval) -> CGFloat {
        let s = CGFloat(max(0, t - start))
        let w = Self.omega
        let b = velocity0 + w * offset
        return (b - w * (offset + b * s)) * exp(-w * s)
    }

    func settled(_ t: CFTimeInterval) -> Bool { abs(value(t) - target) < 0.05 && abs(velocity(t)) < 1 }

    mutating func retarget(to x: CGFloat, at t: CFTimeInterval) {
        let p = value(t)
        let v = velocity(t)
        self = Glide(target: x, offset: p - x, velocity0: v, start: t)
    }
}

/// A two-line message that replaces the strip for a few seconds, in the Full Access hint's shape:
/// "Couldn't translate, pasted as spoken" over its fix.
struct KeyboardStripNotice: Equatable {
    let title: String
    let detail: String
    /// The chip for something the keyboard does itself (Paste); empty for none.
    var button = ""
    /// An ✕ at the end away from the chip that puts the notice away for good (`onDismissNotice`).
    var dismissible = false
}

/// A header pill button whose touch target extends vertically to cover the full bar height
/// (≥ 44 pt) while keeping a crisp capsule visual.
@MainActor
private final class BarActionButton: UIButton {
    var hitOutsets: UIEdgeInsets = .zero

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.inset(by: UIEdgeInsets(
            top: -hitOutsets.top,
            left: -hitOutsets.left,
            bottom: -hitOutsets.bottom,
            right: -hitOutsets.right
        )).contains(point)
    }
}

/// What the Hex key shows without Full Access: dictation needs Allow Full Access and where
/// to turn it on.
@MainActor
final class FullAccessHintView: UIView {
    static let title = String(localized: "Allow Full Access to dictate")
    static let path = String(localized: "Settings › Apps › Tell › Keyboards")
    static let spokenPath = String(localized: "Settings, Apps, Tell, Keyboards")

    var palette = FullKeyboardPalette(isDark: false) { didSet { applyPalette() } }
    var chipHeight: CGFloat = 32 { didSet { setNeedsLayout() } }
    /// The Hex key is on the left: a notice's chip sits at the leading end, the text after it.
    var chipLeads = false { didSet { if chipLeads != oldValue { setNeedsLayout() } } }
    var onButton: (() -> Void)?
    var onDismiss: (() -> Void)?

    private let titleLabel = UILabel()
    private let pathLabel = UILabel()
    private let openButton = BarActionButton(type: .custom)
    /// A dismissible notice's ✕, drawn as Home's cards draw theirs, its touch area the notice's
    /// height and `dismissWidth` wide at the end away from the chip, so a miss lands on the words.
    private let dismissButton = BarActionButton(type: .custom)
    private static let dismissWidth: CGFloat = 34
    private static let buttonFont = UIFont.systemFont(ofSize: 14, weight: .semibold)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        titleLabel.text = Self.title
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        pathLabel.text = Self.path
        pathLabel.font = .systemFont(ofSize: 11.5)
        pathLabel.accessibilityLabel = Self.spokenPath
        for label in [titleLabel, pathLabel] {
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.8
            label.lineBreakMode = .byTruncatingTail
            addSubview(label)
        }
        // A title beside a ✕ (the translation note's) fits whole.
        titleLabel.minimumScaleFactor = 0.7
        var open = UIButton.Configuration.plain()
        open.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 15, bottom: 0, trailing: 15)
        open.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = Self.buttonFont
            return attributes
        }
        open.titleLineBreakMode = .byClipping
        open.background.cornerRadius = chipHeight / 2
        openButton.configuration = open
        openButton.isHidden = true
        openButton.addTarget(self, action: #selector(handleOpen), for: .touchUpInside)
        addSubview(openButton)
        dismissButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)), for: .normal)
        dismissButton.accessibilityLabel = String(localized: "Dismiss")
        dismissButton.isHidden = true
        dismissButton.addTarget(self, action: #selector(handleDismiss), for: .touchUpInside)
        addSubview(dismissButton)
        applyPalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func handleOpen() {
        onButton?()
    }

    @objc private func handleDismiss() {
        onDismiss?()
    }

    /// Shows `notice` in place of the Full Access words.
    func show(_ notice: KeyboardStripNotice) {
        titleLabel.text = notice.title
        // A notice without a second line may take two for its one.
        titleLabel.numberOfLines = notice.detail.isEmpty ? 2 : 1
        pathLabel.text = notice.detail
        pathLabel.accessibilityLabel = nil
        var open = openButton.configuration
        open?.title = notice.button
        openButton.configuration = open
        // A notice that can't offer anything (no button) keeps only its ✕.
        openButton.isHidden = notice.button.isEmpty
        dismissButton.isHidden = !notice.dismissible
        setNeedsLayout()
    }

    private func applyPalette() {
        titleLabel.textColor = palette.textBase
        pathLabel.textColor = palette.textMuted
        var open = openButton.configuration
        open?.baseForegroundColor = palette.textBase
        open?.background.backgroundColor = palette.chipFill
        openButton.configuration = open
        dismissButton.tintColor = palette.textMuted
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if super.point(inside: point, with: event) { return true }
        if !openButton.isHidden, openButton.alpha > 0.01, openButton.isUserInteractionEnabled,
           openButton.point(inside: convert(point, to: openButton), with: event) {
            return true
        }
        if !dismissButton.isHidden, dismissButton.alpha > 0.01, dismissButton.isUserInteractionEnabled,
           dismissButton.point(inside: convert(point, to: dismissButton), with: event) {
            return true
        }
        return false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let cornerRadius = chipHeight / 2
        if openButton.configuration?.background.cornerRadius != cornerRadius {
            var open = openButton.configuration
            open?.background.cornerRadius = cornerRadius
            openButton.configuration = open
        }
        let buttonWidth = openButton.isHidden ? 0 : openButton.sizeThatFits(CGSize(width: bounds.width, height: chipHeight)).width
        openButton.frame = CGRect(
            x: chipLeads ? 0 : bounds.width - buttonWidth,
            y: (bounds.height - chipHeight) / 2,
            width: buttonWidth,
            height: chipHeight
        )
        let untransformedTop = center.y - bounds.height / 2
        let untransformedBottom = center.y + bounds.height / 2
        let barTopRoom = max(0, untransformedTop)
        let barBottomRoom = max(0, (superview?.bounds.height ?? bounds.maxY) - untransformedBottom)
        let openBottom = max(0, (bounds.height - openButton.frame.maxY) + barBottomRoom)
        let openTop = max(openButton.frame.minY + barTopRoom, max(0, 44 - chipHeight - openBottom))
        openButton.hitOutsets = UIEdgeInsets(top: openTop, left: 0, bottom: openBottom, right: 0)

        let dismiss = dismissButton.isHidden ? 0 : Self.dismissWidth
        dismissButton.frame = CGRect(x: chipLeads ? bounds.width - dismiss : 0, y: 0, width: dismiss, height: bounds.height)
        dismissButton.hitOutsets = UIEdgeInsets(top: max(barTopRoom, max(0, 44 - bounds.height - barBottomRoom)), left: 0, bottom: barBottomRoom, right: 0)

        let buttonGap: CGFloat = openButton.isHidden ? 0 : 12
        let textX = chipLeads ? openButton.frame.maxX + buttonGap : dismiss
        let textWidth = chipLeads ? max(0, bounds.width - textX - dismiss) : max(0, openButton.frame.minX - buttonGap - textX)
        // A notice without a second line (`KeyboardDictationBlock`): its one line on the words' line.
        if pathLabel.text?.isEmpty ?? true {
            titleLabel.frame = CGRect(x: textX, y: 0, width: textWidth, height: bounds.height)
            pathLabel.frame = .zero
            return
        }
        // Two lines with comfortable breathing room, centred on the strip's words' line.
        let titleHeight: CGFloat = min(17, bounds.height * 0.52)
        let detailHeight: CGFloat = min(15, max(0, bounds.height - titleHeight))
        let lineGap: CGFloat = bounds.height >= titleHeight + detailHeight + 1 ? 1 : 0
        let totalHeight = titleHeight + lineGap + detailHeight
        let top = (bounds.height - totalHeight) / 2
        titleLabel.frame = CGRect(x: textX, y: top, width: textWidth, height: titleHeight)
        pathLabel.frame = CGRect(x: textX, y: top + titleHeight + lineGap, width: textWidth, height: detailHeight)
    }
}

/// The strip's geometry: the compact bar on an iPhone (`appleBar`), the 38 pt strip before iOS 26,
/// and the iPad's bar.
nonisolated extension KeyboardMetrics {
    /// The suggestion strip is Apple's predictive bar from the top of its suggestion pill down.
    /// Apple's bar is 44 pt from its panel's edge, the pill around a suggested word starts 6 pt
    /// down, and row 1's keycaps start about 8 pt under the bar (51.7 pt down, iPhone 17 Pro,
    /// iOS 27.2). So the strip is 38 pt, then the same 8 pt gap, and row 1 starts 46 pt down.
    /// iOS 26 and later draw about 17 pt of their own panel above a third-party keyboard in some
    /// presentations and nothing in others (Hex, Gboard and SwiftKey alike on an iPhone 17 Pro,
    /// iOS 27.2: Notes has it, a Safari form's first focus doesn't), and a keyboard can't tell
    /// which, so the strip carries its own room above the words. It was 27 pt, the part of
    /// Apple's bar below that band: without the band the words sat 9 pt under the keyboard's top
    /// edge and a chip touched it. Everything the strip shows (suggestions, Undo dictation, the
    /// Full Access hint, the recording bar, the emoji panel's top row) lives in those 38 pt,
    /// centred on the words' line (`stripTextCenter`).
    static let stripBarHeight: CGFloat = 38
    static let stripGap: CGFloat = 8
    /// The iPad's strip: Apple's whole 44 pt bar.
    static let insetStripHeight: CGFloat = 44

    /// How far below the strip's top its pills (the Hex key, the recording bar) start: they
    /// centre on the words' line.
    var stripInset: CGFloat { stripTextCenter - stripPillHeight / 2 }
    /// Apple's pill starts 6 pt below its panel's edge (iOS 27.2, iPhone 17 Pro); Hex's pills
    /// start as far below the keyboard's own top edge, which is the panel's edge whenever iOS
    /// draws nothing above the keyboard.
    static let barPillTop: CGFloat = 6
    /// The pills' height. In the phone's portrait strip, even above and below the words' line
    /// from `barPillTop` down (28 pt), inside the strip. Elsewhere it's the strip less half a
    /// point above and below, at most 36 pt.
    var stripPillHeight: CGFloat {
        if appleBar { return min(Self.appleBubbleHeight, 2 * min(stripTextCenter, stripHeight - stripTextCenter)) }
        guard stripHeight == Self.stripBarHeight else { return min(stripHeight - 1, 36) }
        return 2 * min(stripTextCenter - Self.barPillTop, stripHeight - stripTextCenter)
    }

    /// Where the strip's words, dividers, chips and Hex mark centre. Apple's words sit midway
    /// between the panel's edge and row 1's keycaps (25.3 pt down, keycaps at 52 pt, iPhone 17
    /// Pro, iOS 27.2), so in the phone's portrait strip they're 26 pt above row 1, 20 pt below
    /// the keyboard's top edge. Elsewhere the strip is Apple's bar and they centre in it.
    static let barTextAboveKeys: CGFloat = 26
    var stripTextCenter: CGFloat {
        if appleBar { return stripHeight - Self.appleBarTextAboveBottom }
        return stripHeight == Self.stripBarHeight ? stripHeight + stripBottom - Self.barTextAboveKeys : stripHeight / 2
    }
    /// A suggestion's chip (an autocorrection, a pressed word, a revert) and the dividers: in
    /// the phone's portrait strip a small chip around the word, 18 pt, even above and below the
    /// words' line (not Apple's slot-wide 38 pt pill). Elsewhere the pill height.
    static let barChipHeight: CGFloat = 18
    var stripChipHeight: CGFloat {
        !appleBar && stripHeight == Self.stripBarHeight ? Self.barChipHeight : stripPillHeight
    }

    /// Tell's balanced header bar on an iPhone: 46 pt from the keyboard's top edge, then 12 pt
    /// to row 1 (58 pt total), upright and turned. Words, dividers, pills, the Hex mark and the
    /// recording bar centre on a line 20 pt above the bar's bottom, 26 pt below the keyboard's top
    /// edge, matching Apple's words under its panel edge (~25.3 pt). Pills are 32 pt tall
    /// (`y = 10...42`), keeping 10 pt clear of iOS 26/27's rounded top corners and leaving 16 pt
    /// of clean breathing room above row 1. Dividers are 1 × 20 pt.
    static let appleBarHeight: CGFloat = 46
    static let appleBarGap: CGFloat = 12
    static let appleBarTextAboveBottom: CGFloat = 20
    static let appleBubbleHeight: CGFloat = 32
    /// The dividers between filled slots in the compact bar.
    static let appleBarDividerHeight: CGFloat = 20
    /// The mark centres on the same baseline as the word suggestions.
    static let barHexKeyHeight: CGFloat = 32
    /// Apple's bar was measured on iOS 26 and 27 (`KeyboardLanguage.systemMajorVersion`); iOS 18
    /// is unmeasured (no simulator runtime) and keeps the 38 pt strip it always had.
    static var appleBarIsMeasured: Bool { KeyboardLanguage.systemMajorVersion >= 26 }

    /// These metrics with the balanced bar for a strip: 46 pt, then 12 pt to row 1, upright and
    /// turned alike.
    func withAppleBar() -> KeyboardMetrics {
        var m = rebuilt(stripHeight: Self.appleBarHeight, stripBottom: Self.appleBarGap)
        m.appleBar = true
        return m
    }
    /// The tallest band of the strip that is even above and below the words' line, from the
    /// strip's top: what fills the strip (the Full Access hint, the emoji panel's top row, the
    /// emoji search field) centres in it, so it sits on the line too. The whole strip where the
    /// words centre in it.
    var stripLineBand: (top: CGFloat, height: CGFloat) {
        let half = min(stripTextCenter, stripHeight - stripTextCenter)
        return (stripTextCenter - half, 2 * half)
    }
}
