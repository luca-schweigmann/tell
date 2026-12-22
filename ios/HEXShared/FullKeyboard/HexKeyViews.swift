import Combine
import UIKit

/// The Tell key stays monochrome even when the microphone is ready.
/// A tap dictates, a still long press opens the last three dictations, and sliding opens the
/// style menu (`HexKeyGesture`).
@MainActor
final class HexKeyControl: UIControl {
    var palette = FullKeyboardPalette(isDark: false) { didSet { if palette != oldValue { setNeedsDisplay() } } }
    /// Sits in the suggestion strip instead of the bottom row (prototype).
    var inStrip = false { didSet { if inStrip != oldValue { setNeedsDisplay() } } }
    var isWarm = false { didSet { if isWarm != oldValue { updateAccessibility() } } }
    /// Dictations paste translated into this target (BCP 47): the key wears its code ("EN")
    /// in the corner, so a dictation never comes out in another language by surprise.
    var translatingTo: String? { didSet { if translatingTo != oldValue { setNeedsDisplay(); updateAccessibility() } } }
    var cornerRadius: CGFloat = FullKeyboardPalette.cornerRadius { didSet { if cornerRadius != oldValue { setNeedsDisplay() } } }
    /// The drawn keycap inside the control's (larger) touch target.
    var keycapFrame: CGRect = .zero { didSet { if keycapFrame != oldValue { setNeedsDisplay() } } }
    /// In the strip, the suggestions' line in this view's coordinates
    /// (`KeyboardMetrics.stripTextCenter`): the mark centres on it, beside the words.
    var markCenterY: CGFloat? { didSet { if markCenterY != oldValue { setNeedsDisplay() } } }

    /// The finger landed on the key, with when (wall clock, from the touch's own timestamp).
    var onPress: ((TimeInterval) -> Void)?
    /// The press became a slide (the menu) or was cancelled before it was a tap or a hold.
    var onPressAbandoned: (() -> Void)?
    /// A tap or confirmed hold keeps the capture prepared at touch-down.
    var onHold: (() -> Void)?
    var onRecentDictations: (() -> Void)?
    /// Only lifting a confirmed hold stops the recording.
    var onHoldRelease: (() -> Void)?
    /// Points are in this control's coordinates.
    var onMenuOpen: ((CGPoint) -> Void)?
    var onMenuDrag: ((CGPoint) -> Void)?
    var onMenuRelease: ((CGPoint) -> Void)?

    private var gesture = HexKeyGesture()
    var isHolding: Bool { gesture.state == .fired }
    private var holdWork: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .button
        updateAccessibility()
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "Recent dictations")) { [weak self] _ in
                guard let action = self?.onRecentDictations else { return false }
                action()
                return true
            },
            UIAccessibilityCustomAction(name: String(localized: "Dictation styles")) { [weak self] _ in
                guard let self else { return false }
                self.onMenuOpen?(CGPoint(x: self.bounds.midX, y: self.bounds.midY))
                return true
            },
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { setNeedsDisplay() } }
    }

    private func updateAccessibility() {
        let label = String(localized: "Dictate with Tell")
        accessibilityLabel = translatingTo.map { "\(label), \(TranslationPasteChoice.translatingLabel(target: $0))" } ?? label
        accessibilityValue = isWarm ? String(localized: "Ready") : nil
        accessibilityHint = String(localized: "Tap to dictate, hold to talk, release to stop, swipe for styles and recent dictations")
    }

    override func accessibilityActivate() -> Bool {
        onHold?()
        return true
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let age = max(0, ProcessInfo.processInfo.systemUptime - touch.timestamp)
        beginPress(at: touch.location(in: self), pressedAt: Date().timeIntervalSince1970 - age)
        return true
    }

    func beginPress(at point: CGPoint, pressedAt: TimeInterval) {
        gesture.touchDown(at: point)
        isHighlighted = true
        holdWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.holdElapsed() }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + HexKeyGesture.holdDuration, execute: work)
        onPress?(pressedAt)
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        movePress(to: touch.location(in: self))
        return true
    }

    func movePress(to point: CGPoint) {
        switch gesture.touchMoved(to: point) {
        case .openMenu:
            stopTimer()
            isHighlighted = false
            onPressAbandoned?()
            onMenuOpen?(point)
        case .dragMenu:
            onMenuDrag?(point)
        default:
            break
        }
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        endPress(at: touch?.location(in: self))
    }

    func endPress(at point: CGPoint?) {
        stopTimer()
        isHighlighted = false
        switch gesture.touchUp() {
        case .releaseMenu:
            if let point { onMenuRelease?(point) }
        case .tap:
            onHold?()
        case .release:
            onHoldRelease?()
        default:
            break
        }
    }

    override func cancelTracking(with event: UIEvent?) {
        stopTimer()
        isHighlighted = false
        switch gesture.cancel() {
        case .abandon: onPressAbandoned?()
        case .release: onHoldRelease?()
        default: break
        }
    }

    func holdElapsed() {
        stopTimer()
        guard gesture.holdElapsed() == .hold else { return }
        isHighlighted = false
        onHold?()
    }

    private func stopTimer() {
        holdWork?.cancel()
        holdWork = nil
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let cap = keycapFrame == .zero ? bounds : keycapFrame
        if inStrip {
            drawTrigger(in: context, cap: cap)
            return
        }
        context.fillKeycap(cap, fill: isHighlighted ? palette.keyPressedFill : palette.keyFill,
                           shadow: palette.keyShadow, radius: cornerRadius)
        let side = min(19, cap.height * 0.56)
        let mark = CGRect(x: cap.midX - side / 2, y: cap.midY - side / 2, width: side, height: side)
        HexMarkPath.draw(in: context, rect: mark, color: ink, coreColor: nil)
        if let translatingTo {
            drawTranslationBadge(TranslationPasteChoice.badge(target: translatingTo), keycap: cap, mark: mark)
        }
    }

    private func drawTrigger(in context: CGContext, cap: CGRect) {
        let midY = markCenterY ?? cap.midY
        let height = min(TellRecordingCapsule.control, 2 * min(midY, bounds.height - midY))
        let pill = CGRect(x: cap.minX, y: midY - height / 2, width: cap.width, height: height)
        // iOS already provides the glass underneath the extension. The key is
        // a single ink-bearing surface, with no second blur or nested material.
        let fill = palette.triggerFill
        (isHighlighted ? palette.systemPressedFill : fill).setFill()
        UIBezierPath(roundedRect: pill, cornerRadius: height / 2).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: ink,
        ]
        let title = String(localized: "Dictate") as NSString
        let size = title.size(withAttributes: attributes)
        let showTitle = translatingTo == nil && size.width + 20 + 5 + 10 <= pill.width
        let side: CGFloat = min(20, height - 4)
        let contentWidth = side + (showTitle ? size.width + 5 : 0)
        let mark = CGRect(x: pill.midX - contentWidth / 2, y: midY - side / 2, width: side, height: side)
        HexMarkPath.draw(in: context, rect: mark, color: ink, coreColor: nil)
        if showTitle {
            title.draw(at: CGPoint(x: mark.maxX + 5, y: midY - size.height / 2), withAttributes: attributes)
        } else if let translatingTo {
            drawTranslationBadge(TranslationPasteChoice.badge(target: translatingTo), keycap: pill, mark: mark)
        }
    }

    /// The mark's colour: a key's label on its keycap, the glass's ink in the strip.
    private var ink: UIColor { inStrip ? palette.textBase : palette.keyText }

    /// "EN" in a small capsule at the keycap's top trailing corner, over the mark's edge.
    private func drawTranslationBadge(_ code: String, keycap cap: CGRect, mark: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 8.5, weight: .bold),
            .foregroundColor: (inStrip ? palette.isDark : palette.keysAreDark) ? UIColor.black : UIColor.white,
        ]
        let size = (code as NSString).size(withAttributes: attributes)
        let height: CGFloat = 12
        let width = max(height, ceil(size.width) + 6)
        // Inside the keycap, clear of its corner radius; in the strip (no keycap) beside the mark.
        let x = inStrip ? mark.maxX - width / 2 : min(cap.maxX - width - 2, mark.maxX - 3)
        let y = inStrip ? mark.minY - height / 2 : cap.minY + 2
        let badge = CGRect(x: x, y: y, width: width, height: height)
        ink.setFill()
        UIBezierPath(roundedRect: badge, cornerRadius: height / 2).fill()
        (code as NSString).draw(
            at: CGPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2),
            withAttributes: attributes
        )
    }
}

/// Launch arguments for the snapshot stage's motion scenes (`ios/scripts/motion-capture.sh`):
/// `--motion-slow 4` plays the strip at a quarter speed, `--motion-trace` writes per-frame
/// samples, and `--reduce-motion` plays it as Reduce Motion would.
enum MotionDebug {
    nonisolated static let slow: Double = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--motion-slow"), i + 1 < args.count else { return 1 }
        return max(1, Double(args[i + 1]) ?? 1)
    }()
    nonisolated static let tracing = ProcessInfo.processInfo.arguments.contains("--motion-trace")
    nonisolated static let reduceMotion = ProcessInfo.processInfo.arguments.contains("--reduce-motion")
}

/// The recording strip's one spring family (Kit's motion tokens, no bounce): the bar, its
/// dots, ✕ and ✓, and the spinner all move on these, so nothing in the strip runs on its own clock.
enum StripMotion {
    /// Things arriving: ✕ and ✓, the Hex key coming back, the spinner, the dots cooling.
    static let settle: TimeInterval = 0.3
    /// Things leaving, a fifth quicker.
    static let settleExit: TimeInterval = 0.24
    /// The soft edge the dots come out of the Hex key behind, across the bar, and home again.
    static let grow: TimeInterval = 0.4
    static let shrink: TimeInterval = 0.32
    /// ✓'s mark handing its spot to the spinner.
    static let markExit: TimeInterval = 0.15
    /// Reduce Motion: a fade and nothing else.
    static let reducedFade: TimeInterval = 0.18
    /// ✕, ✓ and the Hex key start this much smaller and grow into place as they fade in.
    static let controlScale: CGFloat = 0.86

    @MainActor static var reduceMotionOverrideForTesting: Bool?
    @MainActor static var reduced: Bool {
        if let override = reduceMotionOverrideForTesting { return override }
        return UIAccessibility.isReduceMotionEnabled || MotionDebug.reduceMotion
    }

    /// A no-bounce spring. Durations stretch with `--motion-slow` through the window's layer
    /// speed; UIKit counts delays in real time, so those are stretched here. `fresh`: the values
    /// were only just set (nothing on screen yet), so the spring starts from them, not from what
    /// the layer last showed.
    @MainActor static func animate(
        _ duration: TimeInterval,
        delay: TimeInterval = 0,
        fresh: Bool = false,
        _ changes: @escaping @MainActor @Sendable () -> Void,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        UIView.animate(
            springDuration: duration, bounce: 0, initialSpringVelocity: 0, delay: delay * MotionDebug.slow,
            options: fresh ? [.allowUserInteraction] : [.beginFromCurrentState, .allowUserInteraction],
            animations: changes, completion: completion
        )
    }
}

/// Replaces the suggestion strip only. Cancel and Done have the same positions as
/// in Home, independent of the side chosen for the dictation trigger.
@MainActor
final class HexKeyRecordingPanel: UIView {
    var palette = FullKeyboardPalette(isDark: false) { didSet { if palette != oldValue { applyPalette() } } }
    var onDone: (() -> Void)?
    var onCancel: (() -> Void)?

    let scope: TellVoiceWaveView
    private let well = UIView()
    let cancelButton = CancelKeyButton()
    private let doneButton = PanelKeyButton()
    private let doneSpinner = UIActivityIndicatorView(style: .medium)
    private let elapsed = UILabel()
    private let emblem = UIImageView()
    private var clockSubscription: AnyCancellable?

    func bindClock(_ clock: KeyboardClockModel) {
        clockSubscription = clock.$recordingText.removeDuplicates().sink { [weak self] value in
            self?.elapsed.text = value
        }
    }

    private func updateEmblem() {
        let active = currentPhase == .recording
        let color = palette.textBase
        emblem.image = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { output in
            HexMarkPath.draw(in: output.cgContext, rect: CGRect(x: 0, y: 0, width: 20, height: 20),
                             color: color, coreColor: active ? palette.warmCore : nil)
        }
    }
    private var currentPhase: DotScopePhase?
    private var showsSpinner = false
    var horizontalInset: CGFloat = 0 { didSet { if oldValue != horizontalInset { setNeedsLayout() } } }
    static let cornerClearance: CGFloat = 14
    /// Space between Done and a control the keyboard lays over the panel.
    static let accessoryGap: CGFloat = 4
    /// A square slot left of Done kept free for the keyboard's collapse button (`⌄`), so the
    /// running time and the wave make room for it instead of lying under it. 0: no slot.
    var trailingAccessorySize: CGFloat = 0 { didSet { if oldValue != trailingAccessorySize { setNeedsLayout() } } }
    /// The reserved slot in panel coordinates, `.null` without one.
    private(set) var trailingAccessorySlot: CGRect = .null
    /// Where the running time is drawn, in panel coordinates.
    var elapsedFrame: CGRect { elapsed.frame }

    init(loudness: @escaping () -> Float) {
        scope = TellVoiceWaveView(style: TellVoiceWaveStyle.resolved())
        super.init(frame: .zero)
        scope.look = .ios
        scope.edgeFade = TellRecordingCapsule.edgeFade
        scope.loudnessProvider = loudness
        scope.reduceMotion = StripMotion.reduced
        scope.hostFades = true
        scope.onKeyboard = true
        scope.useDemoVoice = ProcessInfo.processInfo.arguments.contains("--snap-state")

        // The well is a layer fill, with no keyboard-width backing bitmap.
        elapsed.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        elapsed.textAlignment = .center
        elapsed.adjustsFontSizeToFitWidth = true
        elapsed.accessibilityLabel = String(localized: "Recording")
        elapsed.isUserInteractionEnabled = false
        emblem.isAccessibilityElement = false
        well.layer.borderWidth = 0
        well.isUserInteractionEnabled = false
        well.addSubview(scope)

        cancelButton.symbol = "xmark"
        cancelButton.accessibilityLabel = String(localized: "Cancel dictation")
        cancelButton.addTarget(self, action: #selector(cancel), for: .touchUpInside)
        doneButton.title = String(localized: "Done")
        doneButton.isPrimary = true
        doneButton.accessibilityLabel = String(localized: "Done")
        doneButton.addTarget(self, action: #selector(done), for: .touchUpInside)

        doneSpinner.hidesWhenStopped = true
        doneSpinner.color = palette.keyText
        doneSpinner.isUserInteractionEnabled = false
        for view in [well, cancelButton, doneButton, doneSpinner, emblem, elapsed] {
            addSubview(view)
        }
        applyPalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func tearDown() {
        scope.phase = .hidden
        scope.tearDown()
    }

    func update(phase: DotScopePhase) {
        scope.reduceMotion = StripMotion.reduced
        guard phase != currentPhase else { return }
        let wasShowingSpinner = showsSpinner
        let firstUpdate = currentPhase == nil
        currentPhase = phase
        elapsed.isHidden = phase != .recording
        updateEmblem()
        showsSpinner = phase == .processing
        scope.phase = phase
        // A stop is valid only after the first real buffer. Cancel remains available.
        doneButton.isEnabled = phase == .recording
        if doneButton.alpha > 0 {
            doneButton.alpha = phase == .starting ? 0.45 : 1
        }
        doneButton.accessibilityLabel = switch phase {
        case .starting: String(localized: "Starting microphone")
        case .processing: String(localized: "Transcribing")
        default: String(localized: "Done")
        }
        if firstUpdate {
            doneButton.title = showsSpinner ? nil : String(localized: "Done")
            if showsSpinner {
                doneSpinner.alpha = 1
                doneSpinner.transform = .identity
                doneSpinner.startAnimating()
            } else {
                doneSpinner.alpha = 0
                doneSpinner.stopAnimating()
            }
        } else if showsSpinner != wasShowingSpinner {
            swapDone(toSpinner: showsSpinner)
        } else {
            doneButton.title = showsSpinner ? nil : String(localized: "Done")
        }
    }

    func setControls(shown: Bool) {
        let moves = !StripMotion.reduced
        let s = StripMotion.controlScale
        let small = CGAffineTransform(scaleX: s, y: s)
        doneButton.alpha = shown ? (currentPhase == .starting ? 0.45 : 1) : 0
        cancelButton.alpha = shown ? 1 : 0
        elapsed.alpha = cancelButton.alpha
        emblem.alpha = cancelButton.alpha
        doneButton.transform = shown || !moves ? .identity : small
        cancelButton.transform = shown || !moves ? .identity : small
        // The spinner in Done’s spot leaves with it, into the Hex key's spot.
        doneSpinner.alpha = shown && showsSpinner ? 1 : 0
        doneSpinner.transform = shown || !moves ? .identity : small
    }

    /// The well's frame in the panel: where the dots are.
    var wellFrame: CGRect { well.frame }

    /// Reveal the well from the side of the dictation trigger.
    var dotsMask: StripRevealMask? {
        get { well.mask as? StripRevealMask }
        set { well.mask = newValue }
    }

    /// Done hands its spot to the spinner (and back) on the scope's own spring: the mark fades
    /// and shrinks a little as the spinner grows in, so the button never stands empty.
    private func swapDone(toSpinner: Bool) {
        let animated = window != nil
        let moves = animated && !StripMotion.reduced
        let small = CGAffineTransform(scaleX: 0.6, y: 0.6)
        if toSpinner {
            doneSpinner.alpha = 0
            doneSpinner.transform = moves ? small : .identity
            doneSpinner.startAnimating()
        }
        let changes = {
            self.doneSpinner.alpha = toSpinner ? 1 : 0
            self.doneSpinner.transform = toSpinner || !moves ? .identity : small
        }
        guard animated else {
            doneButton.title = toSpinner ? nil : String(localized: "Done")
            changes()
            if !toSpinner { doneSpinner.stopAnimating() }
            return
        }
        UIView.transition(
            with: doneButton,
            duration: toSpinner ? StripMotion.markExit : StripMotion.settle,
            options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState]
        ) {
            self.doneButton.title = toSpinner ? nil : String(localized: "Done")
        }
        UIView.animate(
            springDuration: StripMotion.settle, bounce: 0, initialSpringVelocity: 0,
            delay: (toSpinner ? 0.06 : 0) * MotionDebug.slow,
            options: [.beginFromCurrentState, .allowUserInteraction], animations: changes
        ) { _ in
            if !toSpinner, !self.showsSpinner { self.doneSpinner.stopAnimating() }
        }
    }

    private func applyPalette() {
        scope.isDark = palette.isDark
        well.backgroundColor = .clear
        elapsed.textColor = palette.textBase
        updateEmblem()
        cancelButton.palette = palette
        doneButton.palette = palette
        cancelButton.stageFill = TellRecordingCapsule.controlFill(dark: palette.isDark, primary: false)
        doneButton.stageFill = TellRecordingCapsule.action
        doneSpinner.color = .white
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let edge = horizontalInset + Self.cornerClearance
        let height = min(bounds.height, TellRecordingCapsule.height)
        let inset = min(TellRecordingCapsule.inset, max(2, (height - TellRecordingCapsule.control) / 2))
        let diameter = height - 2 * inset
        let width = TellRecordingCapsule.doneWidth
        let surface = CGRect(x: edge, y: bounds.midY - height / 2, width: max(0, bounds.width - 2 * edge), height: height)
        well.frame = surface
        well.layer.cornerRadius = height / 2
        // Draw only the signal between the controls. Keep the text and icons at
        // native resolution, and bound the animated backing store on 3× phones.
        let cancelWidth = cancelButton.showsPrompt ? CancelConfirmation.promptWidth : diameter
        let leading = inset + cancelWidth + TellRecordingCapsule.waveGap
        let accessory = trailingAccessorySize
        let reserved = accessory > 0 ? accessory + Self.accessoryGap : 0
        let trailing = inset + width + reserved + TellRecordingCapsule.waveGap
        trailingAccessorySlot = accessory > 0
            ? CGRect(x: surface.maxX - inset - width - Self.accessoryGap - accessory, y: bounds.midY - accessory / 2,
                     width: accessory, height: accessory)
            : .null
        let room = max(0, surface.width - leading - trailing)
        let markWidth: CGFloat = room >= 120 && !cancelButton.showsPrompt ? 26 : 0
        let clockWidth: CGFloat = room >= 88 ? 54 : (cancelButton.showsPrompt ? min(room, 44) : 0)
        emblem.isHidden = markWidth == 0
        emblem.frame = CGRect(x: surface.minX + leading, y: bounds.midY - 10, width: 20, height: 20)
        elapsed.frame = CGRect(x: surface.maxX - trailing - clockWidth, y: surface.minY, width: clockWidth, height: height)
        scope.frame = CGRect(x: leading + markWidth, y: 0, width: room - markWidth - clockWidth, height: height)
        scope.contentScaleFactor = min(2, max(1, traitCollection.displayScale))

        // Keep the entire height tappable even during the short scale transition.
        for (button, w, x) in [(cancelButton, cancelWidth, surface.minX + inset),
                               (doneButton, width, surface.maxX - inset - width)] {
            button.bounds = CGRect(x: 0, y: 0, width: w, height: diameter)
            button.center = CGPoint(x: x + w / 2, y: bounds.midY)
            button.cornerRadius = diameter / 2
            let dy = (bounds.height - diameter) / 2
            button.hitOutsets = UIEdgeInsets(top: dy, left: inset, bottom: dy, right: inset)
        }
        doneSpinner.center = doneButton.center
    }

    @objc private func done() { onDone?() }
    @objc private func cancel() { onCancel?() }

    func debugMotionSample() -> [String: Double] {
        func layer(_ view: UIView) -> CALayer { view.layer.presentation() ?? view.layer }
        let pose = scope.debugPose
        return [
            "cancel": view(cancelButton),
            "cancelX": layer(cancelButton).frame.midX,
            "cancelScale": Double(layer(cancelButton).transform.m11),
            "done": view(doneButton),
            "doneScale": Double(layer(doneButton).transform.m11),
            "spinner": doneSpinner.isAnimating ? view(doneSpinner) : 0,
            "doneSymbol": showsSpinner ? 0 : 1,
            "doneEnabled": doneButton.isEnabled ? 1 : 0,
            "scopeOpacity": Double(pose.opacity),
            "scopeLive": Double(pose.live),
            "scopeCool": Double(pose.cool),
            "scopeGrid": Double(pose.grid),
            "scopeGlow": Double(pose.glow),
        ]
    }

    private func view(_ v: UIView) -> Double {
        v.isHidden ? 0 : Double((v.layer.presentation() ?? v.layer).opacity)
    }
}

/// A keycap-styled button for the recording panel.
@MainActor
class PanelKeyButton: UIControl {
    var palette = FullKeyboardPalette(isDark: false) { didSet { setNeedsDisplay() } }
    var title: String? { didSet { setNeedsDisplay() } }
    var symbol: String? { didSet { setNeedsDisplay() } }
    var stageFill: UIColor? { didSet { setNeedsDisplay() } }
    var isPrimary = false { didSet { setNeedsDisplay() } }
    var cornerRadius: CGFloat = FullKeyboardPalette.cornerRadius { didSet { setNeedsDisplay() } }
    /// Draws its title and symbol as the letter keys' 123 and delete do (the emoji panel's
    /// ABC and delete), not the recording panel's bolder ones.
    var drawsLikeKeys = false { didSet { setNeedsDisplay() } }
    /// Only the title or symbol, with a keycap only while pressed (the emoji panel's ABC and
    /// delete, which the system emoji keyboard draws without keys).
    var isPlain = false { didSet { setNeedsDisplay() } }
    /// How far past its edges a touch still counts as on the key (the emoji panel's bar).
    var hitOutsets: UIEdgeInsets = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .button
        addTarget(self, action: #selector(redraw), for: [.touchDown, .touchDragEnter, .touchDragExit, .touchCancel, .touchUpInside, .touchUpOutside])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isEnabled: Bool { didSet { setNeedsDisplay() } }
    @objc private func redraw() { setNeedsDisplay() }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.inset(by: UIEdgeInsets(top: -hitOutsets.top, left: -hitOutsets.left, bottom: -hitOutsets.bottom, right: -hitOutsets.right)).contains(point)
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        if let stageFill {
            let pressed = isPrimary ? palette.primaryPressedFill : palette.systemPressedFill
            (isHighlighted ? pressed : stageFill).setFill()
            UIBezierPath(roundedRect: bounds, cornerRadius: cornerRadius).fill()
        } else if isHighlighted {
            // A plain one (the emoji panel's ABC and delete) is on the glass, not a key.
            context.fillKeycap(bounds, fill: isPlain ? palette.systemPressedFill : palette.keyPressedFill, radius: cornerRadius)
        } else if !isPlain {
            context.fillKeycap(bounds, fill: isPrimary ? palette.keyFill : palette.functionFill, radius: cornerRadius)
        }
        // A label on a key's own fill takes the keys' label colour; on the glass, or the
        // secondary fill over it, the glass's ink.
        let onKey = !isPlain && (isHighlighted || isPrimary)
        let ink: UIColor
        if stageFill != nil {
            ink = isPrimary ? .white : palette.textBase
        } else {
            ink = isEnabled ? (onKey ? palette.keyText : palette.textBase)
                : (onKey ? palette.keyTextMuted : palette.textMuted)
        }
        if let symbol {
            let config = drawsLikeKeys
                ? UIImage.SymbolConfiguration(pointSize: bounds.height < 34 ? 16 : 18, weight: .regular)
                : UIImage.SymbolConfiguration(pointSize: 16.5, weight: .medium)
            if let image = UIImage(systemName: symbol, withConfiguration: config)?
                .withTintColor(ink, renderingMode: .alwaysOriginal) {
                image.draw(at: CGPoint(x: bounds.midX - image.size.width / 2, y: bounds.midY - image.size.height / 2))
            }
        } else if let title {
            let font: UIFont = drawsLikeKeys
                ? .systemFont(ofSize: bounds.height < 34 ? 14.5 : 15.5)
                : .systemFont(ofSize: 16.5, weight: .semibold)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: ink,
            ]
            let size = (title as NSString).size(withAttributes: attributes)
            (title as NSString).draw(
                at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
                withAttributes: attributes
            )
        }
    }
}

@MainActor
final class CancelKeyButton: PanelKeyButton {
    private let prompt = UILabel()
    var showsPrompt: Bool { prompt.superview != nil }

    func bind(_ confirmation: CancelConfirmation) {
        let armed = withObservationTracking {
            confirmation.isArmed
        } onChange: { [weak self, weak confirmation] in
            Task { @MainActor in
                guard let confirmation else { return }
                self?.bind(confirmation)
            }
        }
        accessibilityLabel = confirmation.accessibilityLabel
        guard armed != showsPrompt else { return }
        symbol = armed ? nil : "xmark"
        if armed {
            prompt.font = .systemFont(ofSize: 13, weight: .semibold)
            prompt.text = String(localized: "Tap again")
            prompt.textAlignment = .center
            prompt.numberOfLines = 2
            prompt.isAccessibilityElement = false
            addSubview(prompt)
        } else {
            prompt.removeFromSuperview()
        }
        superview?.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        prompt.frame = bounds
        prompt.textColor = palette.textBase
    }
}

/// Holding the Hex key: dictation styles, then the dictation language when there are choices,
/// then Translate to <language> (on or off) and the target to translate into.
/// The language page takes a language off with a long press and Remove, and adds one from More
/// languages….
@MainActor
final class HexStyleMenuView: UIView {
    enum Page { case styles, profiles, languages, moreLanguages, translation }

    var palette = FullKeyboardPalette(isDark: false) { didSet { rebuild() } }
    var style: DictationStyle = .polished { didSet { if style != oldValue { rebuild() } } }
    /// Settings › Dictation language (nil for Automatic), what Automatic resolves to, and the
    /// quick choices; with no choices the menu has no Language row.
    var dictationLanguage: String? { didSet { if dictationLanguage != oldValue { rebuild() } } }
    var automaticLanguage: String? { didSet { if automaticLanguage != oldValue { rebuild() } } }
    var languageChoices: [String] = [] { didSet { if languageChoices != oldValue { rebuild() } } }
    /// Every other language Apple Speech has (`KeyboardViewModel.moreLanguages`).
    var moreLanguages: [String] = [] { didSet { if moreLanguages != oldValue { rebuild() } } }
    /// Translate what I say's target, on or off; nil hides its rows
    /// (`KeyboardViewModel.showsTranslationSwitch`).
    var translationTarget: String? { didSet { if translationTarget != oldValue { rebuild() } } }
    var isTranslating = false { didSet { if isTranslating != oldValue { rebuild() } } }
    /// The targets the Translate to page lists; with one or none it has no row.
    var translationTargets: [String] = [] { didSet { if translationTargets != oldValue { rebuild() } } }
    var onRecentDictations: (() -> Void)?
    var onStyle: ((DictationStyle) -> Void)?
    var onLanguage: ((String?) -> Void)?
    var onRemoveLanguage: ((String) -> Void)?
    /// Translate to <language> switched on (true) or off.
    var onTranslationToggle: ((Bool) -> Void)?
    var onTranslationTarget: ((String) -> Void)?
    var onDismiss: (() -> Void)?
    var onHoverChanged: (() -> Void)?
    /// The Hex key's keycap, in this view's coordinates; the panel opens above it.
    var anchor: CGRect = .zero { didSet { setNeedsLayout() } }

    private var page: Page = .styles
    private let panel = UIView()
    /// Keep style and history actions at least 44 pt tall, even in landscape.
    private var scrolls: Bool { page == .styles || page == .profiles || page == .moreLanguages }
    private let scroller = MenuScrollView()
    private var rows: [MenuRow] = []
    private var hoveredIndex: Int?
    /// The language a long press offered to remove, with Remove on its row.
    private var removingLanguage: String?
    private static let rowHeight: CGFloat = 44
    private static let padding: CGFloat = 5
    private static let width: CGFloat = 224

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        panel.layer.cornerRadius = 13
        panel.layer.cornerCurve = .continuous
        panel.layer.borderWidth = 1 / 3.0
        panel.layer.shadowOffset = CGSize(width: 0, height: 4)
        panel.layer.shadowRadius = 12
        panel.layer.shadowOpacity = 1
        addSubview(panel)
        scroller.showsVerticalScrollIndicator = false
        scroller.delaysContentTouches = false
        scroller.alwaysBounceVertical = true
        panel.addSubview(scroller)
        accessibilityViewIsModal = true
        rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(page: Page) {
        self.page = page
        hoveredIndex = nil
        removingLanguage = nil
        flashedIndicators = false
        scroller.contentOffset = .zero
        rebuild()
    }

    /// Fixtures: the language page with Remove on a language's row.
    func debugOfferRemove(_ language: String) {
        show(page: .languages)
        removingLanguage = language
        rebuild()
    }

    /// Updates row highlight while the user holds the Hex key and slides into the menu.
    func updateDrag(at point: CGPoint) {
        let nextIndex = rowIndex(at: point)
        guard nextIndex != hoveredIndex else { return }
        hoveredIndex = nextIndex
        for (idx, row) in rows.enumerated() {
            row.isSlideHovered = (idx == nextIndex)
        }
        if nextIndex != nil {
            onHoverChanged?()
        }
    }

    private func rowIndex(at point: CGPoint) -> Int? {
        // The finger still on the Hex key (under a panel that reaches over it) picks nothing.
        guard panel.frame.contains(point), !anchor.contains(point) else { return nil }
        return rows.firstIndex { $0.bounds.contains(convert(point, to: $0)) }
    }

    /// Commits a hovered row if the hold-and-slide ended inside the panel; otherwise leaves the menu open for a tap.
    func finishDrag(at point: CGPoint) {
        if let idx = rowIndex(at: point) {
            hoveredIndex = nil
            rows[idx].trigger()
        } else {
            hoveredIndex = nil
            rows.forEach { $0.isSlideHovered = false }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        // A tap outside the panel closes the menu.
        if let touch = touches.first, !panel.frame.contains(touch.location(in: self)) {
            onDismiss?()
        }
    }

    private func rebuild() {
        // Apple Speech's languages here, for labels: More languages holds every one the
        // switch doesn't, so the two together name a language's region where it has several.
        let supported = languageChoices + moreLanguages
        panel.backgroundColor = palette.popupFill
        panel.layer.borderColor = palette.popupBorder.cgColor
        panel.layer.borderWidth = 1 / max(1, traitCollection.displayScale)
        panel.layer.shadowColor = palette.popupShadow.cgColor
        rows.forEach { $0.removeFromSuperview() }
        rows = []
        switch page {
        case .styles:
            let recent = makeRow(title: String(localized: "Recent dictations"), selected: false) { [weak self] in
                self?.onRecentDictations?()
            }
            recent.accessibilityIdentifier = "tell.menu.recent"
            rows.append(recent)
            for option in DictationStyle.allCases {
                rows.append(makeRow(title: option.label, selected: option == style) { [weak self] in
                    self?.onStyle?(option)
                })
            }
            // After the styles, with the language: the panel may show only four whole rows, and
            // the styles stay where a hold-and-slide expects them.
            let profiles = MobileProfiles()
            if !profiles.profiles.isEmpty {
                let current = profiles.active?.name ?? String(localized: "Default profile")
                let row = makeRow(title: String(localized: "Dictation profile"), detail: current,
                                  chevron: true, selected: false, showsTopDivider: true) { [weak self] in
                    self?.show(page: .profiles)
                }
                row.accessibilityIdentifier = "tell.menu.profile"
                rows.append(row)
            }
            if !languageChoices.isEmpty || !moreLanguages.isEmpty {
                let current = (dictationLanguage ?? automaticLanguage).map {
                    DictationLanguageSwitch.nativeName(for: $0, supported: supported)
                }
                rows.append(makeRow(title: String(localized: "Language"), detail: current ?? String(localized: "Automatic"), chevron: true, selected: false, showsTopDivider: profiles.profiles.isEmpty) { [weak self] in
                    self?.show(page: .languages)
                })
            }
            if let translationTarget {
                // A switch: lit with a checkmark while on, like a picked style.
                let on = isTranslating
                let toggle = makeRow(title: TranslationPasteChoice.toggleTitle(target: translationTarget), selected: on, showsTopDivider: true) { [weak self] in
                    self?.onTranslationToggle?(!on)
                }
                toggle.accessibilityValue = on ? String(localized: "On") : String(localized: "Off")
                toggle.accessibilityTraits = on ? [.button, .selected] : .button
                rows.append(toggle)
                if translationTargets.count > 1 {
                    rows.append(makeRow(title: String(localized: "Translation language"), chevron: true, selected: false) { [weak self] in
                        self?.show(page: .translation)
                    })
                }
            }
        case .profiles:
            let profiles = MobileProfiles()
            let active = profiles.active?.id
            rows.append(makeRow(title: String(localized: "Default profile"), selected: active == nil) { [weak self] in
                profiles.select(nil)
                self?.onDismiss?()
            })
            for profile in profiles.profiles {
                rows.append(makeRow(title: profile.name, selected: active == profile.id) { [weak self] in
                    profiles.select(profile.id)
                    self?.onDismiss?()
                })
            }
        case .languages:
            let automatic = automaticLanguage.map {
                DictationLanguageSwitch.nativeName(for: $0, supported: supported)
            }
            rows.append(makeRow(title: String(localized: "Automatic"), detail: automatic, selected: dictationLanguage == nil) { [weak self] in
                self?.onLanguage?(nil)
            })
            let names = DictationLanguageSwitch.nativeNames(for: languageChoices, supported: supported)
            for id in languageChoices {
                let name = names[id] ?? id
                let removing = id == removingLanguage
                let row = makeRow(title: name, selected: id == dictationLanguage) { [weak self] in
                    guard let self else { return }
                    if removing {
                        // A tap on the row, beside Remove, keeps the language.
                        self.removingLanguage = nil
                        self.rebuild()
                    } else {
                        self.onLanguage?(id)
                    }
                }
                if removing {
                    row.addRemoveButton(title: String(localized: "Remove"), accessibilityLabel: String(localized: "Remove \(name)")) { [weak self] in
                        self?.removingLanguage = nil
                        self?.onRemoveLanguage?(id)
                    }
                }
                row.onLongPress = { [weak self] in
                    guard let self, self.removingLanguage != id else { return }
                    self.onHoverChanged?()
                    self.removingLanguage = id
                    self.rebuild()
                }
                row.accessibilityCustomActions = [
                    UIAccessibilityCustomAction(name: String(localized: "Remove")) { [weak self] _ in
                        self?.onRemoveLanguage?(id)
                        return true
                    },
                ]
                rows.append(row)
            }
            if !moreLanguages.isEmpty {
                rows.append(makeRow(title: String(localized: "More languages…"), chevron: true, selected: false, showsTopDivider: true) { [weak self] in
                    self?.show(page: .moreLanguages)
                })
            }
        case .moreLanguages:
            let names = DictationLanguageSwitch.nativeNames(for: languageChoices + moreLanguages, supported: supported)
            for id in moreLanguages {
                rows.append(makeRow(title: names[id] ?? id, selected: false) { [weak self] in
                    self?.onLanguage?(id)
                })
            }
        case .translation:
            // Picking a target turns translation on: that's why you'd pick one here.
            for id in translationTargets {
                let name = TranslationPasteChoice.name(of: id)
                let current = translationTarget.map { Locale.Language(identifier: $0).minimalIdentifier }
                rows.append(makeRow(title: name, selected: id == current) { [weak self] in
                    self?.onTranslationTarget?(id)
                })
            }
        }
        let container: UIView = scrolls ? scroller : panel
        scroller.isHidden = !scrolls
        rows.forEach(container.addSubview)
        setNeedsLayout()
    }

    private func makeRow(
        title: String,
        detail: String? = nil,
        chevron: Bool = false,
        selected: Bool,
        showsTopDivider: Bool = false,
        action: @escaping () -> Void
    ) -> MenuRow {
        let row = MenuRow(
            palette: palette,
            title: title,
            detail: detail,
            chevron: chevron,
            selected: selected,
            showsTopDivider: showsTopDivider,
            onTrigger: action
        )
        return row
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let padding = Self.padding
        let frame = Self.panelFrame(anchor: anchor, in: bounds, rows: rows.count, scrolls: scrolls)
        panel.frame = frame.panel
        let width = frame.panel.width
        let rowH = frame.rowHeight
        if scrolls {
            // The rows scroll inside the padding, so at rest the panel shows only whole rows
            // and nothing peeks into its rounded edges. When they don't all fit, the
            // indicator flashes once to say there is more.
            let contentHeight = CGFloat(rows.count) * rowH
            scroller.frame = panel.bounds.insetBy(dx: 0, dy: padding)
            scroller.contentSize = CGSize(width: width, height: contentHeight)
            let overflows = contentHeight > scroller.bounds.height + 0.5
            scroller.alwaysBounceVertical = overflows
            scroller.showsVerticalScrollIndicator = overflows
            if overflows, !flashedIndicators {
                flashedIndicators = true
                scroller.flashScrollIndicators()
            }
            for (i, row) in rows.enumerated() {
                row.frame = CGRect(x: padding, y: CGFloat(i) * rowH, width: width - 2 * padding, height: rowH)
            }
        } else {
            for (i, row) in rows.enumerated() {
                row.frame = CGRect(x: padding, y: padding + CGFloat(i) * rowH, width: width - 2 * padding, height: rowH)
            }
        }
    }

    /// Where the panel goes and how tall its rows are (Astra audit, Build 47: below the strip
    /// the keyboard had room for four 44 pt rows, so „Wörtlich“ was cut through its letters).
    /// The panel sits beside the Hex key, toward the keyboard's middle, and uses the keyboard's
    /// height from the key's edge: down from a key in the strip, up from a key in the bottom
    /// row. Style and language rows keep 44 pt; the panel shows only whole rows and scrolls
    /// the rest.
    static let minimumWidth: CGFloat = 188

    /// Whether the keyboard has room for one whole row at all; a keyboard shorter than that
    /// (the 52 pt recording bar while it resizes) closes the menu instead of cutting it.
    static func fits(anchor: CGRect, in bounds: CGRect) -> Bool {
        let frame = panelFrame(anchor: anchor, in: bounds, rows: 1, scrolls: true)
        return bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame.panel)
    }

    static func panelFrame(anchor: CGRect, in bounds: CGRect, rows: Int, scrolls: Bool) -> (panel: CGRect, rowHeight: CGFloat) {
        let padding = Self.padding
        let gap: CGFloat = 6
        let edge: CGFloat = 4
        let opensDown = anchor.midY < bounds.midY
        let towardRight = anchor.midX < bounds.midX
        // Beside the key the panel may narrow to `minimumWidth`, still wide enough for its
        // longest row title with its checkmark or chevron.
        let besideRoom = towardRight ? bounds.width - edge - (anchor.maxX + gap) : anchor.minX - gap - edge
        let beside = besideRoom >= minimumWidth
        let width = beside ? min(Self.width, besideRoom) : Self.width
        let besideX = towardRight ? anchor.maxX + gap : anchor.minX - gap - width
        let x = beside ? besideX : min(bounds.width - gap - width, max(gap, towardRight ? anchor.minX : anchor.maxX - width))
        // Without room beside it the panel may reach over the key: a release on the key
        // itself picks nothing (`rowIndex(at:)`).
        let top = opensDown ? max(edge, anchor.minY) : edge
        let bottom = opensDown ? bounds.height - edge : min(bounds.height - edge, anchor.maxY)
        let room = max(0, bottom - top - 2 * padding)
        let count = CGFloat(max(1, rows))
        let rowH: CGFloat
        let height: CGFloat
        if scrolls {
            rowH = rowHeight
            let whole = max(1, min(count, (room / rowH + 0.001).rounded(.down)))
            height = whole * rowH + 2 * padding
        } else {
            // A few rows share the room, at most 44 pt each.
            rowH = min(rowHeight, max(1, room) / count)
            height = count * rowH + 2 * padding
        }
        let y = opensDown ? top : max(edge, bottom - height)
        return (CGRect(x: x, y: y, width: width, height: height), rowH)
    }

    private var flashedIndicators = false

    /// Tests: the panel in this view's coordinates.
    var debugPanelFrame: CGRect { panel.frame }
    /// Tests: whether the rows overflow the panel and scroll.
    var debugScrolls: Bool { scrolls && scroller.contentSize.height > panel.bounds.height + 0.5 }
    /// Tests: every row's title and frame in this view's coordinates, the frame of its drawn
    /// title, and the part of the panel the row shows in (the scroller's visible window).
    var debugRows: [(title: String, frame: CGRect, titleFrame: CGRect)] {
        rows.map { row in
            (row.title, row.convert(row.bounds, to: self), row.convert(row.titleFrame, to: self))
        }
    }
    /// Tests: the visible window rows are drawn in, in this view's coordinates.
    var debugVisibleRowArea: CGRect {
        scrolls ? scroller.convert(scroller.bounds, to: self) : panel.frame
    }

    /// Lets a drag that starts on a row scroll the list, as a table does.
    private final class MenuScrollView: UIScrollView {
        override func touchesShouldCancel(in view: UIView) -> Bool { true }
    }

    private final class MenuRow: UIControl {
        private let palette: FullKeyboardPalette
        let title: String
        private let detail: String?
        private let chevron: Bool
        private let isChosen: Bool
        private let showsTopDivider: Bool
        private let onTrigger: () -> Void
        private var removeButton: UIButton?
        var isSlideHovered = false { didSet { if isSlideHovered != oldValue { setNeedsDisplay() } } }
        /// A long press on the row (a language's: Remove shows on it).
        var onLongPress: (() -> Void)? {
            didSet {
                guard onLongPress != nil, longPress == nil else { return }
                let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
                recognizer.minimumPressDuration = 0.45
                addGestureRecognizer(recognizer)
                longPress = recognizer
            }
        }
        private var longPress: UILongPressGestureRecognizer?

        init(
            palette: FullKeyboardPalette,
            title: String,
            detail: String?,
            chevron: Bool,
            selected: Bool,
            showsTopDivider: Bool,
            onTrigger: @escaping () -> Void
        ) {
            self.palette = palette
            self.title = title
            self.detail = detail
            self.chevron = chevron
            self.isChosen = selected
            self.showsTopDivider = showsTopDivider
            self.onTrigger = onTrigger
            super.init(frame: .zero)
            isOpaque = false
            backgroundColor = .clear
            contentMode = .redraw
            isAccessibilityElement = true
            accessibilityLabel = detail.map { "\(title), \($0)" } ?? title
            accessibilityTraits = isChosen ? [.button, .selected] : .button
            addAction(UIAction { [weak self] _ in self?.onTrigger() }, for: .touchUpInside)
            addTarget(self, action: #selector(redraw), for: [.touchDown, .touchDragEnter, .touchDragExit, .touchCancel, .touchUpInside, .touchUpOutside])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func trigger() { onTrigger() }

        @objc private func longPressed(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began else { return }
            onLongPress?()
        }

        /// Remove, at the row's trailing end, in place of its checkmark.
        func addRemoveButton(title: String, accessibilityLabel: String, action: @escaping () -> Void) {
            var config = UIButton.Configuration.plain()
            config.attributedTitle = AttributedString(title, attributes: AttributeContainer([
                .font: UIFont.systemFont(ofSize: 14.5, weight: .medium),
                .foregroundColor: palette.danger,
            ]))
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)
            config.background.backgroundColor = palette.functionFill
            config.background.cornerRadius = 7
            let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
            button.accessibilityLabel = accessibilityLabel
            addSubview(button)
            removeButton = button
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let removeButton else { return }
            let size = removeButton.sizeThatFits(bounds.size)
            let height = min(bounds.height, 44)
            removeButton.frame = CGRect(x: bounds.maxX - 4 - size.width, y: bounds.midY - height / 2, width: size.width, height: height)
        }

        @objc private func redraw() { setNeedsDisplay() }

        /// Below this a shortened detail says nothing („S…“), so the row shows only its title.
        static let minimumDetailRoom: CGFloat = 36

        /// The width a row's detail may take between its title and its trailing mark.
        static func detailRoom(trailing: CGFloat, titleWidth: CGFloat) -> CGFloat {
            max(0, trailing - (12 + titleWidth + 8))
        }

        private var titleFont: UIFont { .systemFont(ofSize: 15.5, weight: isChosen ? .medium : .regular) }

        /// Where the title draws, in the row's coordinates.
        var titleFrame: CGRect {
            let size = (title as NSString).size(withAttributes: [.font: titleFont])
            return CGRect(x: 12, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
        }

        override var isHighlighted: Bool {
            didSet { if isHighlighted != oldValue { setNeedsDisplay() } }
        }

        override func draw(_ rect: CGRect) {
            if showsTopDivider {
                let hairline = 1 / max(1, traitCollection.displayScale)
                palette.separator.setFill()
                UIRectFill(CGRect(x: 10, y: 0, width: bounds.width - 20, height: hairline))
            }
            let activeHover = isHighlighted || isSlideHovered
            let lit = isChosen || activeHover
            if lit {
                // The menu is on the system look, so its pressed row is the system's grey.
                let fill = activeHover ? palette.systemPressedFill : palette.selectFill
                fill.setFill()
                UIBezierPath(roundedRect: bounds, cornerRadius: 8.5).fill()
            }
            let ink = isChosen ? palette.selectText : palette.textBase
            let attributes: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: ink]
            let size = titleFrame.size
            let available = bounds.width - 24 - (isChosen || chevron ? 24 : 0)
            if size.width > available {
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                var clipped = attributes
                clipped[.paragraphStyle] = style
                (title as NSString).draw(in: CGRect(x: 12, y: titleFrame.minY, width: max(0, available),
                                                   height: ceil(size.height)), withAttributes: clipped)
            } else {
                (title as NSString).draw(at: titleFrame.origin, withAttributes: attributes)
            }

            var trailing = bounds.maxX - 12
            if removeButton != nil { return }
            if isChosen || chevron {
                let config = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
                let name = chevron ? "chevron.right" : "checkmark"
                if let image = UIImage(systemName: name, withConfiguration: config)?
                    .withTintColor(chevron ? palette.textMuted : ink, renderingMode: .alwaysOriginal) {
                    trailing -= image.size.width
                    image.draw(at: CGPoint(x: trailing, y: bounds.midY - image.size.height / 2))
                    trailing -= 6
                }
            }
            if let detail {
                let detailAttributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 14),
                    .foregroundColor: palette.textMuted,
                ]
                let detailSize = (detail as NSString).size(withAttributes: detailAttributes)
                let room = Self.detailRoom(trailing: trailing, titleWidth: size.width)
                // „Standardprofil“ beside „Diktierprofil“ is wider than the room on a 224 pt panel:
                // shorten it with an ellipsis rather than hide which profile is on.
                guard room >= Self.minimumDetailRoom else { return }
                let width = min(detailSize.width, room)
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                style.alignment = .right
                var clipped = detailAttributes
                clipped[.paragraphStyle] = style
                (detail as NSString).draw(
                    in: CGRect(x: trailing - width, y: bounds.midY - detailSize.height / 2,
                               width: width, height: ceil(detailSize.height)),
                    withAttributes: clipped
                )
            }
        }
    }
}
/// A mask with one soft vertical edge: clear on one side, opaque on the other, and a
/// `feather`-wide ramp between, so whatever it uncovers comes in behind a soft edge, never a
/// hard crop. Move the edge with `place(bandStart:)` inside an animation.
final class StripRevealMask: UIView {
    static let feather: CGFloat = 44
    /// How far the mask reaches either side of its edge, past anything it covers.
    static let reach: CGFloat = 2000
    let opaqueAfter: Bool

    override class var layerClass: AnyClass { CAGradientLayer.self }

    init(opaqueAfter: Bool) {
        self.opaqueAfter = opaqueAfter
        super.init(frame: CGRect(x: 0, y: -200, width: Self.reach * 2 + Self.feather, height: 600))
        let gradient = layer as! CAGradientLayer
        let clear = UIColor.clear.cgColor
        let solid = UIColor.black.cgColor
        gradient.colors = opaqueAfter ? [clear, clear, solid, solid] : [solid, solid, clear, clear]
        let w = bounds.width
        gradient.locations = [0, NSNumber(value: Double(Self.reach / w)), NSNumber(value: Double((Self.reach + Self.feather) / w)), 1]
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Puts the ramp's start at `x` in the masked view's coordinates.
    func place(bandStart x: CGFloat) {
        center = CGPoint(x: x - Self.reach + bounds.width / 2, y: center.y)
    }
}
