import CoreText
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
    var needsNoticeSpace: Bool {
        showsFullAccessHint || notice?.keepsDictationKeyWidth == false || statusText != nil
    }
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
        NotificationCenter.default.addObserver(
            self, selector: #selector(motionChanged),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil
        )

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

    @objc private func motionChanged() {
        guard StripMotion.reduced else { return }
        for slot in slotButtons where slot.hasActiveRollAnimation { slot.snap() }
    }

    /// A caller that already resolved the strip (or a test): adopt its content as the only state.
    func update(content: KeyboardStripContent) {
        if StripMotion.reduced { motionChanged() }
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
            button.clearImmediately()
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
                fade.duration = StripMotion.reducedFade
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(fade, forKey: "opacity")
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = target
            CATransaction.commit()
        }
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

    func purgeGlyphCache() { SlotButton.purgeGlyphCache() }

    /// Settled glyph frames of a slot for kerning & pixel-alignment verification (tests).
    func debugSlotGlyphFrames(at index: Int) -> [(text: String, frame: CGRect)] {
        guard slotButtons.indices.contains(index) else { return [] }
        return slotButtons[index].debugGlyphFrames
    }

    /// Whether any suggestion slot currently has a GPU roll animation in flight (for tests).
    var debugHasActiveSlotRollAnimation: Bool {
        slotButtons.contains { $0.hasActiveRollAnimation }
    }

    /// The `preferredFrameRateRange` of an active suggestion roll animation, if any (for tests).
    var debugActiveSlotRollPreferredFPS: Float? {
        slotButtons.compactMap(\.activeRollPreferredFPS).first
    }

    /// One suggestion slot with 120 Hz GPU-composited mechanical letter rolling:
    /// - Shared prefix and suffix letters stay outside the roller mask and glide smoothly in x.
    /// - Changed letters roll vertically inside a static feathered aperture whose fade zone sits
    ///   strictly outside the text ink (zero umlaut/descender clipping, zero end-of-roll pop).
    /// - Zero `CADisplayLink` and zero per-frame CPU `draw(_:)`; Reduce Motion snaps instantly.
    private final class SlotButton: UIControl {
        var inSystemPlatter = true { didSet { if inSystemPlatter != oldValue { updateBubbleAppearance(animated: false) } } }
        var pillInset: CGFloat = 0.5 { didSet { if pillInset != oldValue { layoutContent(animated: false) } } }
        var textCenterY: CGFloat? { didSet { if textCenterY != oldValue { layoutContent(animated: false) } } }
        var chipHeight: CGFloat? { didSet { if chipHeight != oldValue { layoutContent(animated: false) } } }
        /// Apple's bar: the bubble fills the slot across, from `pillInset` down `chipHeight`.
        var fillsCell = false { didSet { if fillsCell != oldValue { layoutContent(animated: false) } } }

        private(set) var suggestion: KeyboardSuggestion?
        /// What this slot shows now, for `debugStripVisibility`.
        var debugText: String? { suggestion?.displayText }
        private var palette = FullKeyboardPalette(isDark: false)
        private var settledSize: CGSize = .zero
        private var currentWord: Word?

        private let bubbleLayer = CALayer()
        private let revertArrowLayer = CALayer()
        private let staticGlyphContainer = CALayer()
        private let rollerContainer = CALayer()
        private let rollerMask = CAGradientLayer()

        private struct ActiveGlyph {
            let text: String
            let layer: CALayer
            var inRoller: Bool
        }
        private var activeGlyphs: [ActiveGlyph] = []
        private var leavingLayers: [CALayer] = []
        private var animationGeneration = 0

        /// One frame between glyphs at 120 Hz, at most three across a long word.
        static let proMotion120 = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        static let rollCurve = CAMediaTimingFunction(controlPoints: 0.22, 0.80, 0.30, 1.0)
        static let letterIn: CFTimeInterval = 0.140
        static let letterOut: CFTimeInterval = 0.075
        static let glideDuration: CFTimeInterval = 0.140
        static let maxStaggerSpan: CFTimeInterval = 3 / 120
        static let perLetterStagger: CFTimeInterval = 1 / 120
        static let replaceLead: CFTimeInterval = 4 / 120
        /// Extra height above/below lineHeight so settled umlauts & descenders never touch the fade band.
        static let rollerFeather: CGFloat = 6
        static let bubbleDuration: CFTimeInterval = 0.13
        static let chipPadding: CGFloat = 12
        static let revertArrowSize: CGFloat = 13
        static let revertArrowGap: CGFloat = 5

        private struct GlyphCacheKey: Hashable {
            let text: String
            let fontSize: CGFloat
            let isEmoji: Bool
            let red: Int
            let green: Int
            let blue: Int
            let alpha: Int
            let scale: Int
        }
        private static var glyphImageCache: [GlyphCacheKey: (image: CGImage, size: CGSize)] = [:]

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            isAccessibilityElement = false
            isUserInteractionEnabled = false
            accessibilityTraits = .button

            bubbleLayer.opacity = 0
            revertArrowLayer.opacity = 0
            revertArrowLayer.contentsGravity = .center
            rollerMask.colors = [
                UIColor.clear.cgColor,
                UIColor.black.cgColor,
                UIColor.black.cgColor,
                UIColor.clear.cgColor,
            ]
            rollerMask.startPoint = CGPoint(x: 0.5, y: 0)
            rollerMask.endPoint = CGPoint(x: 0.5, y: 1)
            rollerContainer.mask = rollerMask

            layer.addSublayer(bubbleLayer)
            layer.addSublayer(revertArrowLayer)
            layer.addSublayer(staticGlyphContainer)
            layer.addSublayer(rollerContainer)
            registerForTraitChanges([UITraitDisplayScale.self]) { (slot: SlotButton, _) in
                slot.layoutContent(animated: false)
            }

            addTarget(self, action: #selector(highlightChanged), for: [.touchDown, .touchDragEnter, .touchDragExit, .touchCancel, .touchUpInside, .touchUpOutside])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var isHighlighted: Bool {
            didSet {
                if isHighlighted != oldValue { updateBubbleAppearance(animated: false) }
            }
        }

        @objc private func highlightChanged() {
            updateBubbleAppearance(animated: false)
        }

        var hasActiveRollAnimation: Bool {
            if !leavingLayers.isEmpty { return true }
            return activeGlyphs.contains { $0.layer.animationKeys()?.isEmpty == false }
        }

        var activeRollPreferredFPS: Float? {
            for layer in leavingLayers + activeGlyphs.map(\.layer) {
                for key in layer.animationKeys() ?? [] {
                    if let anim = layer.animation(forKey: key) {
                        return anim.preferredFrameRateRange.preferred
                    }
                }
            }
            return nil
        }

        /// Clears hidden slots immediately so they never roll out a stale ghost word later.
        func clearImmediately() {
            suggestion = nil
            currentWord = nil
            isAccessibilityElement = false
            isUserInteractionEnabled = false
            accessibilityLabel = nil
            accessibilityHint = nil
            animationGeneration += 1
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            removeAllGlyphLayers()
            bubbleLayer.removeAllAnimations()
            bubbleLayer.opacity = 0
            revertArrowLayer.removeAllAnimations()
            revertArrowLayer.opacity = 0
            CATransaction.commit()
        }

        func configure(with suggestion: KeyboardSuggestion?, palette: FullKeyboardPalette, animated: Bool) {
            let old = self.suggestion
            let paletteChanged = self.palette != palette
            self.suggestion = suggestion
            self.palette = palette
            isAccessibilityElement = suggestion != nil
            isUserInteractionEnabled = suggestion != nil
            accessibilityLabel = suggestion?.displayText
            accessibilityHint = suggestion?.kind == .revert ? String(localized: "Undoes the autocorrection") : nil

            let sameWord = old?.displayText == suggestion?.displayText && old?.kind == suggestion?.kind
            let oldBubbled = old.map(Self.bubbled) ?? false
            let newBubbled = suggestion.map(Self.bubbled) ?? false
            let shouldAnimate = animated && window != nil && !StripMotion.reduced

            if sameWord && !paletteChanged {
                if oldBubbled != newBubbled {
                    updateBubbleAppearance(animated: shouldAnimate)
                }
                return
            }

            guard bounds.width > 1, bounds.height > 1 else {
                currentWord = nil
                return
            }

            let newWord = suggestion.map(layout)
            let oldWord = currentWord
            currentWord = newWord

            if !shouldAnimate || paletteChanged {
                settle(with: newWord)
                return
            }

            animateTransition(from: oldWord, to: newWord, oldBubbled: oldBubbled, newBubbled: newBubbled)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard abs(bounds.width - settledSize.width) > 0.5 || abs(bounds.height - settledSize.height) > 0.5 else {
                return
            }
            settledSize = bounds.size
            layoutContent(animated: false)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                settle(with: currentWord)
            }
        }

        private func layoutContent(animated: Bool) {
            guard bounds.width > 1, bounds.height > 1 else { return }
            let word = suggestion.map(layout)
            currentWord = word
            settle(with: word)
            if animated {
                updateBubbleAppearance(animated: false)
            }
        }

        func snap() { settle(with: currentWord) }

        private func settle(with word: Word?) {
            animationGeneration += 1
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            staticGlyphContainer.frame = bounds
            updateRollerGeometry(lineHeight: word?.font.lineHeight ?? 20.3)
            removeAllGlyphLayers()

            let ink = currentInkColor()
            if let word {
                var built: [ActiveGlyph] = []
                built.reserveCapacity(word.glyphs.count)
                for glyph in word.glyphs {
                    let layer = makeGlyphLayer(glyph, origin: word.origin, ink: ink, isEmoji: suggestion?.kind == .emoji)
                    staticGlyphContainer.addSublayer(layer)
                    built.append(ActiveGlyph(text: glyph.text, layer: layer, inRoller: false))
                }
                activeGlyphs = built
            }
            updateBubbleGeometry(for: word)
            updateBubbleOpacity(animated: false)
            CATransaction.commit()
        }

        private func animateTransition(from oldWord: Word?, to newWord: Word?, oldBubbled: Bool, newBubbled: Bool) {
            animationGeneration += 1
            let generation = animationGeneration

            let oldRollerOrigin = rollerContainer.frame.origin
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            staticGlyphContainer.frame = bounds
            updateRollerGeometry(lineHeight: newWord?.font.lineHeight ?? oldWord?.font.lineHeight ?? 20.3)
            let newRollerOrigin = rollerContainer.frame.origin

            // Purge any prior leaving layers so rapid typing never piles up trailing letters.
            for stale in leavingLayers {
                stale.removeAllAnimations()
                stale.removeFromSuperlayer()
            }
            leavingLayers.removeAll(keepingCapacity: true)

            let oldCount = activeGlyphs.count
            let newGlyphs = newWord?.glyphs ?? []
            let newCount = newGlyphs.count

            // Match shared prefix & suffix only when font size & bubble color match cleanly;
            // if font stepped (17→15→14 pt) or ink changed, roll the whole word cleanly.
            var prefixCount = 0
            var suffixCount = 0
            let canReuseMatched = oldWord != nil && newWord != nil
                && oldWord?.font.pointSize == newWord?.font.pointSize
                && oldBubbled == newBubbled
                && suggestion?.kind != .emoji
            if canReuseMatched {
                while prefixCount < min(oldCount, newCount),
                      activeGlyphs[prefixCount].text == newGlyphs[prefixCount].text {
                    prefixCount += 1
                }
                let remOld = oldCount - prefixCount
                let remNew = newCount - prefixCount
                if remOld > 0, remNew > 0 {
                    while suffixCount < min(remOld, remNew),
                          activeGlyphs[oldCount - 1 - suffixCount].text == newGlyphs[newCount - 1 - suffixCount].text {
                        suffixCount += 1
                    }
                }
            }

            let now = rollerContainer.convertTime(CACurrentMediaTime(), from: nil)
            let scale = max(1, traitCollection.displayScale)
            let line = max(oldWord?.font.lineHeight ?? 0, newWord?.font.lineHeight ?? 0)
            let travel = Self.pixelRound(line, scale: scale)
            let direction: CGFloat = newCount < oldCount ? -1 : 1
            let rise = travel * direction

            // 1. Leaving glyphs: move into rollerContainer preserving visible presentation y-translation & opacity.
            let leaveRange = prefixCount..<(oldCount - suffixCount)
            let leavingSlice = activeGlyphs[leaveRange]
            let peelRightToLeft = newWord == nil || (prefixCount + suffixCount == newCount)
            let leaveOrder = peelRightToLeft ? Array(leavingSlice.indices.reversed()) : Array(leavingSlice.indices)
            let leaveStep = Self.stagger(leavingSlice.count) * 0.5

            for (order, idx) in leaveOrder.enumerated() {
                let item = leavingSlice[idx]
                let layer = item.layer
                // A second update before the first frame must not resurrect an
                // incoming layer at its fully opaque model position.
                if item.inRoller, layer.animation(forKey: "rollIn") != nil, layer.presentation() == nil {
                    layer.removeFromSuperlayer()
                    continue
                }
                let presented = layer.presentation() ?? layer
                let visiblePosition = presented.position
                let visibleTY = presented.transform.m42
                let visibleOpacity = presented.opacity
                let inSelf = item.inRoller
                    ? CGPoint(x: visiblePosition.x + oldRollerOrigin.x, y: visiblePosition.y + oldRollerOrigin.y)
                    : visiblePosition
                layer.removeAllAnimations()
                layer.removeFromSuperlayer()
                layer.position = CGPoint(x: inSelf.x - newRollerOrigin.x, y: inSelf.y - newRollerOrigin.y)
                layer.opacity = 0
                layer.transform = CATransform3DMakeTranslation(0, -rise, 0)
                rollerContainer.addSublayer(layer)
                leavingLayers.append(layer)

                let delay = Double(order) * leaveStep
                let group = CAAnimationGroup()
                let move = CABasicAnimation(keyPath: "transform.translation.y")
                move.fromValue = visibleTY
                move.toValue = -rise
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = visibleOpacity
                fade.toValue = 0
                group.animations = [move, fade]
                group.duration = Self.letterOut
                group.beginTime = now + delay
                group.fillMode = .backwards
                group.timingFunction = Self.rollCurve
                group.preferredFrameRateRange = Self.proMotion120
                layer.add(group, forKey: "rollOut")
            }

            // 2. Matched prefix & suffix glyphs: anchor outside the mask and smoothly continue from presentation().
            var nextActive: [ActiveGlyph] = []
            nextActive.reserveCapacity(newCount)

            func placeMatched(_ item: ActiveGlyph, dest: GlyphSpec, in word: Word) -> ActiveGlyph {
                let layer = item.layer
                let presented = layer.presentation() ?? layer
                let visiblePosition = presented.position
                let visibleTY = presented.transform.m42
                let visibleOpacity = presented.opacity
                let fromInSelf = item.inRoller
                    ? CGPoint(x: visiblePosition.x + oldRollerOrigin.x, y: visiblePosition.y + oldRollerOrigin.y)
                    : visiblePosition
                let destOriginX = Self.pixelRound(word.origin.x + dest.offset - Self.glyphPadX, scale: scale)
                let destOriginY = Self.pixelRound(word.origin.y, scale: scale)
                let destCenter = CGPoint(
                    x: destOriginX + layer.bounds.width * 0.5,
                    y: destOriginY + layer.bounds.height * 0.5
                )
                layer.removeAllAnimations()
                if item.inRoller {
                    layer.removeFromSuperlayer()
                    staticGlyphContainer.addSublayer(layer)
                }
                layer.transform = CATransform3DIdentity
                layer.opacity = 1
                layer.position = destCenter
                var anims: [CAAnimation] = []
                if abs(fromInSelf.x - destCenter.x) > 0.25 || abs(fromInSelf.y - destCenter.y) > 0.25 {
                    let glide = CABasicAnimation(keyPath: "position")
                    glide.fromValue = NSValue(cgPoint: fromInSelf)
                    glide.toValue = NSValue(cgPoint: destCenter)
                    anims.append(glide)
                }
                if abs(visibleTY) > 0.25 {
                    let settleY = CABasicAnimation(keyPath: "transform.translation.y")
                    settleY.fromValue = visibleTY
                    settleY.toValue = 0
                    anims.append(settleY)
                }
                if visibleOpacity < 0.99 {
                    let fadeIn = CABasicAnimation(keyPath: "opacity")
                    fadeIn.fromValue = visibleOpacity
                    fadeIn.toValue = 1
                    anims.append(fadeIn)
                }
                if !anims.isEmpty {
                    let group = CAAnimationGroup()
                    group.animations = anims
                    group.duration = Self.glideDuration
                    group.timingFunction = Self.rollCurve
                    group.preferredFrameRateRange = Self.proMotion120
                    layer.add(group, forKey: "glide")
                }
                return ActiveGlyph(text: dest.text, layer: layer, inRoller: false)
            }

            if let newWord {
                for k in 0..<prefixCount {
                    nextActive.append(placeMatched(activeGlyphs[k], dest: newGlyphs[k], in: newWord))
                }

                // 3. Insertions roll up, deletions roll down.
                let enterStart = prefixCount
                let enterEnd = max(enterStart, newCount - suffixCount)
                let entering = newGlyphs[enterStart..<enterEnd]
                let enterStep = Self.stagger(entering.count)
                let lead = !leavingSlice.isEmpty ? Self.replaceLead : 0
                let ink = currentInkColor()

                for (n, spec) in entering.enumerated() {
                    let layer = makeGlyphLayer(spec, origin: newWord.origin, ink: ink, isEmoji: suggestion?.kind == .emoji)
                    layer.position = CGPoint(
                        x: layer.position.x - newRollerOrigin.x,
                        y: layer.position.y - newRollerOrigin.y
                    )
                    rollerContainer.addSublayer(layer)
                    nextActive.append(ActiveGlyph(text: spec.text, layer: layer, inRoller: true))

                    let delay = lead + Double(n) * enterStep
                    let group = CAAnimationGroup()
                    let move = CABasicAnimation(keyPath: "transform.translation.y")
                    move.fromValue = rise
                    move.toValue = 0
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 0
                    fade.toValue = 1
                    group.animations = [move, fade]
                    group.duration = Self.letterIn
                    group.beginTime = now + delay
                    group.fillMode = .backwards
                    group.timingFunction = Self.rollCurve
                    group.preferredFrameRateRange = Self.proMotion120
                    layer.add(group, forKey: "rollIn")
                }

                for k in 0..<suffixCount {
                    let oldIdx = oldCount - suffixCount + k
                    let newIdx = newCount - suffixCount + k
                    nextActive.append(placeMatched(activeGlyphs[oldIdx], dest: newGlyphs[newIdx], in: newWord))
                }
            }

            activeGlyphs = nextActive
            updateBubbleGeometry(for: newWord)
            updateBubbleOpacity(animated: oldBubbled != newBubbled)
            CATransaction.commit()

            // Clean up ephemeral leaving layers and move settled entering layers outside the mask.
            let cleanupDelay = max(
                Self.letterOut + Double(max(0, leavingSlice.count - 1)) * leaveStep,
                Self.replaceLead + Self.letterIn + Self.maxStaggerSpan
            ) + 0.025
            DispatchQueue.main.asyncAfter(deadline: .now() + cleanupDelay) { [weak self] in
                guard let self, self.animationGeneration == generation else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for layer in self.leavingLayers {
                    layer.removeAllAnimations()
                    layer.removeFromSuperlayer()
                }
                self.leavingLayers.removeAll(keepingCapacity: true)
                let offset = self.rollerContainer.frame.origin
                for i in self.activeGlyphs.indices where self.activeGlyphs[i].inRoller {
                    let layer = self.activeGlyphs[i].layer
                    layer.removeAllAnimations()
                    layer.removeFromSuperlayer()
                    layer.position = CGPoint(x: layer.position.x + offset.x, y: layer.position.y + offset.y)
                    self.staticGlyphContainer.addSublayer(layer)
                    self.activeGlyphs[i].inRoller = false
                }
                CATransaction.commit()
            }
        }

        /// Debug helper for kerning & pixel-alignment tests (exposes settled glyph layer frames).
        var debugGlyphFrames: [(text: String, frame: CGRect)] {
            activeGlyphs.map { ($0.text, $0.layer.frame) }
        }

        private func updateRollerGeometry(lineHeight: CGFloat) {
            let scale = max(1, traitCollection.displayScale)
            let midY = textCenterY ?? bounds.height * 0.5
            let solidH = ceil(lineHeight + 2)
            let totalH = min(bounds.height, solidH + 2 * Self.rollerFeather)
            let rect = CGRect(
                x: 0,
                y: Self.pixelRound(max(0, min(bounds.height - totalH, midY - totalH * 0.5)), scale: scale),
                width: bounds.width,
                height: totalH
            )
            rollerContainer.frame = rect
            rollerMask.frame = rollerContainer.bounds
            // Keep the feather strictly outside the settled glyph ink so there is zero clipping or pop.
            let above = max(0, midY - solidH / 2 - rect.minY)
            let below = max(0, rect.maxY - midY - solidH / 2)
            let height = max(1, totalH)
            rollerMask.locations = [0, NSNumber(value: Double(above / height)),
                                    NSNumber(value: Double(1 - below / height)), 1]
        }

        private func updateBubbleAppearance(animated: Bool) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            updateBubbleGeometry(for: currentWord)
            updateBubbleOpacity(animated: animated)
            if let word = currentWord {
                let ink = currentInkColor()
                let isEmoji = suggestion?.kind == .emoji
                for (i, spec) in word.glyphs.enumerated() where i < activeGlyphs.count {
                    let rendered = Self.cachedGlyphImage(spec.text, font: spec.font, ink: ink, isEmoji: isEmoji, scale: traitCollection.displayScale)
                    activeGlyphs[i].layer.contents = rendered?.image
                }
            }
            CATransaction.commit()
        }

        private func updateBubbleGeometry(for word: Word?) {
            let midY = textCenterY ?? bounds.height * 0.5
            guard let suggestion, let word, Self.bubbled(suggestion) || isHighlighted else { return }
            let arrowRoom = suggestion.kind == .revert ? Self.revertArrowSize + Self.revertArrowGap : 0
            let chipH = chipHeight ?? max(22, bounds.height - 2 * pillInset)
            let chipW = min(bounds.width, word.width + arrowRoom + 2 * Self.chipPadding)
            let chip = fillsCell
                ? CGRect(x: 0, y: midY - chipH / 2, width: bounds.width, height: chipH)
                : CGRect(
                    x: max(0, min(bounds.width - chipW, word.origin.x - (chipW - word.width - arrowRoom) / 2)),
                    y: midY - chipH / 2,
                    width: chipW,
                    height: chipH
                )
            bubbleLayer.frame = chip
            bubbleLayer.cornerRadius = chip.height / 2
            bubbleLayer.backgroundColor = (isHighlighted ? palette.stripPillPressedFill : palette.stripPillFill).cgColor

            if suggestion.kind == .revert {
                let config = UIImage.SymbolConfiguration(pointSize: Self.revertArrowSize, weight: .medium)
                if let arrow = UIImage(systemName: "arrow.uturn.backward", withConfiguration: config)?
                    .withTintColor(currentInkColor(), renderingMode: .alwaysOriginal) {
                    revertArrowLayer.contents = arrow.cgImage
                    revertArrowLayer.contentsScale = arrow.scale
                    revertArrowLayer.frame = CGRect(
                        x: word.origin.x + word.width + Self.revertArrowGap,
                        y: midY - arrow.size.height / 2,
                        width: arrow.size.width,
                        height: arrow.size.height
                    )
                }
            } else {
                revertArrowLayer.contents = nil
            }
        }

        private func updateBubbleOpacity(animated: Bool) {
            let showBubble = suggestion.map { Self.bubbled($0) || isHighlighted } ?? false
            let target: Float = showBubble ? 1 : 0
            let showArrow = showBubble && suggestion?.kind == .revert
            let arrowTarget: Float = showArrow ? 1 : 0
            if animated, bubbleLayer.opacity != target {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = (bubbleLayer.presentation() ?? bubbleLayer).opacity
                fade.toValue = target
                fade.duration = Self.bubbleDuration
                fade.timingFunction = Self.rollCurve
                fade.preferredFrameRateRange = Self.proMotion120
                bubbleLayer.add(fade, forKey: "bubbleFade")
            } else {
                bubbleLayer.removeAnimation(forKey: "bubbleFade")
            }
            bubbleLayer.opacity = target
            revertArrowLayer.opacity = arrowTarget
        }

        private func currentInkColor() -> UIColor {
            let bubbled = suggestion.map { Self.bubbled($0) || isHighlighted } ?? false
            return bubbled ? palette.stripPillText : palette.stripText
        }

        private func removeAllGlyphLayers() {
            for item in activeGlyphs {
                item.layer.removeAllAnimations()
                item.layer.removeFromSuperlayer()
            }
            activeGlyphs.removeAll(keepingCapacity: true)
            for layer in leavingLayers {
                layer.removeAllAnimations()
                layer.removeFromSuperlayer()
            }
            leavingLayers.removeAll(keepingCapacity: true)
        }

        /// Horizontal padding per glyph bitmap so wide overhangs (`î`, `ï`, `f`) never clip.
        static let glyphPadX: CGFloat = 2

        private static func pixelRound(_ value: CGFloat, scale: CGFloat) -> CGFloat {
            let s = max(1, scale)
            return (value * s).rounded() / s
        }

        private func makeGlyphLayer(_ spec: GlyphSpec, origin: CGPoint, ink: UIColor, isEmoji: Bool) -> CALayer {
            let scale = max(1, traitCollection.displayScale)
            let rendered = Self.cachedGlyphImage(spec.text, font: spec.font, ink: ink, isEmoji: isEmoji, scale: scale)
            let layer = CALayer()
            layer.contents = rendered?.image
            layer.contentsScale = scale
            let size = rendered?.size ?? CGSize(width: 1, height: 1)
            layer.frame = CGRect(
                x: Self.pixelRound(origin.x + spec.offset - Self.glyphPadX, scale: scale),
                y: Self.pixelRound(origin.y, scale: scale),
                width: size.width,
                height: size.height
            )
            return layer
        }

        static func purgeGlyphCache() { glyphImageCache.removeAll() }

        private static func cachedGlyphImage(
            _ text: String,
            font: UIFont,
            ink: UIColor,
            isEmoji: Bool,
            scale: CGFloat
        ) -> (image: CGImage, size: CGSize)? {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            if !ink.getRed(&r, green: &g, blue: &b, alpha: &a) {
                var w: CGFloat = 0
                if ink.getWhite(&w, alpha: &a) { r = w; g = w; b = w }
            }
            let key = GlyphCacheKey(
                text: text,
                fontSize: font.pointSize,
                isEmoji: isEmoji,
                red: Int((r * 255).rounded()),
                green: Int((g * 255).rounded()),
                blue: Int((b * 255).rounded()),
                alpha: Int((a * 255).rounded()),
                scale: Int(scale.rounded())
            )
            if let hit = glyphImageCache[key] { return hit }

            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
            let rawSize = (text as NSString).size(withAttributes: attrs)
            let size = CGSize(
                width: max(1, ceil(rawSize.width) + 2 * glyphPadX),
                height: max(1, ceil(rawSize.height))
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.preferredRange = .standard
            format.opaque = false
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                (text as NSString).draw(at: CGPoint(x: glyphPadX, y: 0), withAttributes: attrs)
            }
            guard let cg = image.cgImage else { return nil }
            if glyphImageCache.count >= 256 { glyphImageCache.removeAll(keepingCapacity: true) }
            let entry = (cg, size)
            glyphImageCache[key] = entry
            return entry
        }

        private static func bubbled(_ suggestion: KeyboardSuggestion) -> Bool {
            suggestion.willAutoReplace || suggestion.kind == .revert
        }

        private static func stagger(_ count: Int) -> CFTimeInterval {
            guard count > 1 else { return 0 }
            return min(perLetterStagger, maxStaggerSpan / Double(count - 1))
        }

        private struct GlyphSpec {
            let text: String
            let font: UIFont
            let offset: CGFloat
        }

        private struct Word {
            let text: String
            let font: UIFont
            let origin: CGPoint
            let width: CGFloat
            let glyphs: [GlyphSpec]
        }

        /// Steps font size down for long German words (17 pt → 15 pt → 14 pt → ellipsis).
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

            // Shape once. UTF-16 offsets preserve pair kerning and one layer per
            // grapheme, including composed accents and multi-scalar emoji.
            let text = NSAttributedString(string: renderedText, attributes: [.font: chosenFont, .ligature: 0])
            let line = CTLineCreateWithAttributedString(text)
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let scale = max(1, traitCollection.displayScale)
            let origin = CGPoint(
                x: Self.pixelRound(textMidX - width / 2, scale: scale),
                y: Self.pixelRound(midY - textSize.height / 2, scale: scale)
            )
            var out: [GlyphSpec] = []
            out.reserveCapacity(renderedText.count)
            var index = 0
            for character in renderedText {
                let glyph = String(character)
                let offset = CTLineGetOffsetForStringIndex(line, index, nil)
                out.append(GlyphSpec(text: glyph, font: chosenFont, offset: offset))
                index += glyph.utf16.count
            }
            return Word(text: renderedText, font: chosenFont, origin: origin, width: width, glyphs: out)
        }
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
    // On iPhone 13 a microphone countdown moved Dictate's centre
    // by 32 pt, putting the previous centre outside the new button.
    var keepsDictationKeyWidth = false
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
