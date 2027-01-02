import Combine
import UIKit

/// The suggestion strip and recording surface share one band. The key plane stays active.
/// During recording the keyboard can collapse to a 52 pt mini bar: the chat stays readable
/// and the WebKit page stays attached and recording in the root view.
@MainActor
extension FullKeyboardView {
    /// Reveal the capsule from the trigger. Reduce Motion crossfades in place.
    func setRecording(_ recording: Bool) {
        showsRecording = recording
        recordingTransition &+= 1
        let transition = recordingTransition
        stripView.accessibilityElementsHidden = recording
        hexKey.isAccessibilityElement = !recording
        if !recording { syncStripPopupVisibility() }
        // The reveal masks don't limit hit testing: a leaving panel must let go of the Hex key and
        // the words under it now, not when its animation ends. A restart mid-way takes it back.
        recordingPanel?.isUserInteractionEnabled = recording
        recordingPanel?.accessibilityElementsHidden = !recording
        if !recording {
            if isRecordingCollapsed { setRecordingCollapsed(false) }
            hideRecordingMiniBar()
            recordingMinimizeButton.isHidden = true
        }
        dismissStyleMenu()
        if recording { closeEmojiPanel(); hideModelNotice() }
        let animated = window != nil
        let travels = animated && !StripMotion.reduced && engine.layout.key(.hex).map { $0.row < 0 } == true
        stripView.holdsStill = recording || recordingPanel != nil
        if recording {
            plane.cancelAllTouches()
            endCalloutLinger(syncStrip: false)
            callout.show(nil, label: "")
            accentCallout.show(nil)
            syncStripPopupVisibility()
            hideUndo()
            configureRecordingMinimizeButtonIfNeeded()
            let panel = recordingPanel ?? makeRecordingPanel()
            panel.palette = palette
            panel.frame = recordingPanelFrame
            refreshRecordingPanel()
            panel.isHidden = false
            panel.layoutIfNeeded()
            recordingMinimizeButton.isHidden = false
            guard travels else {
                endReveal(panel)
                panel.setControls(shown: true)
                fade(in: [panel], out: [stripView, hexKey], duration: animated ? StripMotion.reducedFade : 0)
                layoutRecordingMinimizeButton()
                return
            }
            panel.alpha = 1
            let fresh = beginReveal(panel)
            if fresh {
                UIView.performWithoutAnimation { panel.setControls(shown: false) }
            }
            StripMotion.animate(StripMotion.grow, fresh: fresh, {
                self.placeReveal(open: true, panel: panel)
            }, completion: { [weak self] _ in
                // Masked away, the words would still take touches.
                guard let self, self.recordingTransition == transition, self.showsRecording else { return }
                self.stripView.isHidden = true
                // Neither the idle strip nor a full-width mask needs compositing while listening.
                self.endReveal(panel)
            })
            StripMotion.animate(StripMotion.settle, fresh: fresh) { panel.setControls(shown: true) }
            StripMotion.animate(StripMotion.settleExit, {
                self.hexKey.alpha = 0
                self.hexKey.transform = self.hexKeyTucked
            }, completion: { [weak self] _ in
                // A Hex key still held for push to talk stays in the window (at alpha 0), so its
                // touch keeps arriving and lifting the finger finishes the dictation.
                guard let self, self.recordingTransition == transition, self.showsRecording, !self.hexKey.isTracking else { return }
                self.hexKey.isHidden = true
            })
            layoutRecordingMinimizeButton()
        } else if let panel = recordingPanel {
            let finish = { [weak self, weak panel] in
                guard let self, self.recordingTransition == transition, !self.showsRecording, let panel, panel === self.recordingPanel else { return }
                self.finishRecordingPresentation()
            }
            guard travels else {
                endReveal(panel)
                fade(in: [stripView, hexKey], out: [panel], duration: animated ? StripMotion.reducedFade : 0, after: finish)
                return
            }
            stripView.isHidden = false
            stripView.alpha = 1
            let fresh = beginReveal(panel)
            if fresh {
                UIView.performWithoutAnimation { placeReveal(open: true, panel: panel) }
            }
            if hexKey.isHidden || hexKey.alpha == 0 {
                hexKey.isHidden = false
                hexKey.transform = hexKeyTucked
            }
            StripMotion.animate(StripMotion.shrink, fresh: fresh, {
                self.placeReveal(open: false, panel: panel)
            }, completion: { _ in finish() })
            StripMotion.animate(StripMotion.settleExit) { panel.setControls(shown: false) }
            StripMotion.animate(StripMotion.settle) {
                self.hexKey.alpha = 1
                self.hexKey.transform = .identity
            }
        }
    }

    // MARK: - Collapsed mini bar

    /// At least 52 pt, scaled with Dynamic Type so the time and controls stay readable.
    /// Applies pending `traitOverrides` first, so a Dynamic Type change counts at once.
    var recordingCollapsedHeight: CGFloat {
        updateTraitsIfNeeded()
        return max(52, UIFontMetrics(forTextStyle: .body).scaledValue(for: 52, compatibleWith: traitCollection))
    }

    /// Collapse the keyboard to the compact recording bar, or expand it to its real layout
    /// height again. Only the host's height constraint changes: the root view and the
    /// WebKit capture page stay attached, so no `keyboardWillHide`, `detach` or `releaseHold`.
    func setRecordingCollapsed(_ collapsed: Bool, notifyParent: Bool = true) {
        let next = collapsed && showsRecording && recordingPanel != nil
        guard next != isRecordingCollapsed else { return }
        isRecordingCollapsed = next
        if next {
            // The 52 pt bar has no room for the style menu, and its Hex key is gone.
            dismissStyleMenu()
            ensureRecordingMiniBar()
            recordingMiniBar?.isHidden = false
            recordingMiniBar?.horizontalInset = engine.layout.horizontalInset
            recordingPanel?.isHidden = true
            recordingMinimizeButton.isHidden = true
        } else {
            recordingMiniBar?.isHidden = true
            recordingPanel?.isHidden = false
            recordingMinimizeButton.isHidden = !(showsRecording && recordingPanel != nil)
        }
        setNeedsLayout()
        if notifyParent {
            onPreferredHeightChange?()
        }
    }

    func layoutCollapsedRecording() {
        if recordingMiniBar == nil { ensureRecordingMiniBar() }
        recordingPanel?.isHidden = true
        recordingMinimizeButton.isHidden = true
        guard let bar = recordingMiniBar else { return }
        bar.isHidden = false
        bar.palette = palette
        bar.horizontalInset = engine.layout.horizontalInset
        bar.frame = bounds
        bar.update(phase: model.dotScopePhase)
        bar.layoutIfNeeded()
    }

    private func ensureRecordingMiniBar() {
        if let existing = recordingMiniBar {
            existing.palette = palette
            return
        }
        let bar = RecordingMiniBar(loudness: { [weak model] in model?.liveLoudnessDB ?? -62 })
        bar.palette = palette
        bar.bindClock(model.clock)
        bar.cancelButton.bind(model.cancelConfirmation)
        bar.update(phase: model.dotScopePhase)
        bar.onExpand = { [weak self] in
            self?.setRecordingCollapsed(false)
        }
        bar.onCancel = { [weak self] in
            guard let self, self.model.cancelTapped() else { return }
            self.typingLog?.ui("dictation_cancel")
            self.setRecordingCollapsed(false)
        }
        bar.onDone = { [weak self] in
            self?.typingLog?.ui("dictation_stop")
            self?.setRecordingCollapsed(false)
            self?.model.stopTapped()
        }
        addSubview(bar)
        recordingMiniBar = bar
    }

    private func hideRecordingMiniBar() {
        recordingMiniBar?.tearDown()
        recordingMiniBar?.removeFromSuperview()
        recordingMiniBar = nil
    }

    // MARK: - Minimize button

    private func configureRecordingMinimizeButtonIfNeeded() {
        guard !didConfigureRecordingMinimizeButton else { return }
        didConfigureRecordingMinimizeButton = true
        recordingMinimizeButton.symbol = "chevron.down"
        recordingMinimizeButton.accessibilityLabel = String(localized: "Tastatur einklappen")
        recordingMinimizeButton.accessibilityIdentifier = "tell.recording.minimize"
        recordingMinimizeButton.cornerRadius = 22
        recordingMinimizeButton.palette = palette
        recordingMinimizeButton.stageFill = TellRecordingCapsule.controlFill(dark: palette.isDark, primary: false)
        recordingMinimizeButton.addTarget(self, action: #selector(minimizeRecordingTapped), for: .touchUpInside)
        addSubview(recordingMinimizeButton)
    }

    func layoutRecordingMinimizeButton() {
        guard showsRecording, !isRecordingCollapsed, recordingPanel != nil else {
            recordingMinimizeButton.isHidden = true
            return
        }
        configureRecordingMinimizeButtonIfNeeded()
        recordingMinimizeButton.isHidden = false
        recordingMinimizeButton.palette = palette
        recordingMinimizeButton.stageFill = TellRecordingCapsule.controlFill(dark: palette.isDark, primary: false)
        let size: CGFloat = 44
        guard let panel = recordingPanel else { return }
        // The panel keeps a slot left of Done free, so the running time and the wave sit beside
        // the button, never under it (Build 39 drew the button over the „2“ of „0:12“).
        panel.trailingAccessorySize = size
        panel.layoutIfNeeded()
        let slot = panel.convert(panel.trailingAccessorySlot, to: self)
        let edge = engine.layout.horizontalInset + HexKeyRecordingPanel.cornerClearance
        recordingMinimizeButton.frame = CGRect(x: max(edge, slot.minX), y: slot.minY, width: size, height: size)
        recordingMinimizeButton.cornerRadius = size / 2
    }

    @objc private func minimizeRecordingTapped() {
        setRecordingCollapsed(true)
    }

    /// Ends the recording presentation exactly once, clearing the held-still flag and both
    /// reveal masks. Shared by the normal animation completion and `handleMemoryWarning()` so
    /// memory pressure can never leave the strip frozen or masked.
    func finishRecordingPresentation() {
        guard let panel = recordingPanel else {
            stripView.holdsStill = false
            stripView.mask = nil
            wordsMask = nil
            recordingMinimizeButton.isHidden = true
            syncStripPopupVisibility()
            return
        }
        stripView.holdsStill = false
        endReveal(panel)
        panel.tearDown()
        panel.removeFromSuperview()
        recordingPanel = nil
        recordingMinimizeButton.isHidden = true
        syncStripPopupVisibility()
    }

    /// The Hex key a little smaller about its keycap's centre, as it leaves and returns.
    private var hexKeyTucked: CGAffineTransform {
        let s = StripMotion.controlScale
        let cap = hexKey.keycapFrame
        let dx = cap.midX - hexKey.bounds.midX
        let dy = cap.midY - hexKey.bounds.midY
        return CGAffineTransform(translationX: dx, y: dy).scaledBy(x: s, y: s).translatedBy(x: -dx, y: -dy)
    }

    /// Masks the words and the dots on the two sides of one soft edge. True when they were
    /// unmasked, so the edge starts at home in the Hex key; false mid-flight, where it carries on.
    private func beginReveal(_ panel: HexKeyRecordingPanel) -> Bool {
        let dotsAfter = !engine.layout.hexOnLeading
        if let wordsMask, wordsMask.opaqueAfter == !dotsAfter, panel.dotsMask?.opaqueAfter == dotsAfter {
            return false
        }
        let words = StripRevealMask(opaqueAfter: !dotsAfter)
        let dots = StripRevealMask(opaqueAfter: dotsAfter)
        stripView.mask = words
        wordsMask = words
        panel.dotsMask = dots
        UIView.performWithoutAnimation { placeReveal(open: false, panel: panel) }
        return true
    }

    private func endReveal(_ panel: HexKeyRecordingPanel) {
        stripView.mask = nil
        wordsMask = nil
        panel.dotsMask = nil
    }

    /// Place the two soft edges next to each other. Sharing the same gradient
    /// band draws the incoming dots through the outgoing letters mid-transition.
    private func placeReveal(open: Bool, panel: HexKeyRecordingPanel) {
        let well = panel.convert(panel.wellFrame, to: self)
        let words = stripView.frame
        let feather = StripRevealMask.feather
        let band: CGFloat = if engine.layout.hexOnLeading {
            open ? max(well.maxX, words.maxX) + feather : min(well.minX, words.minX) - feather
        } else {
            open ? min(well.minX, words.minX) - 2 * feather : max(well.maxX, words.maxX)
        }
        wordsMask?.place(bandStart: band - words.minX)
        let dotsBand = band + (engine.layout.hexOnLeading ? -feather : feather)
        panel.dotsMask?.place(bandStart: dotsBand - well.minX)
    }

    /// Where the recording panel sits: the suggestion strip, full width and its height, so
    /// neither the keyboard nor the keys move.
    var recordingPanelFrame: CGRect {
        let m = engine.layout.metrics
        let height = min(TellRecordingCapsule.height, max(44, m.stripHeight + m.stripBottom - 4))
        let top = max(0, (m.stripHeight + m.stripBottom - height) / 2)
        return CGRect(x: 0, y: m.stripTop + appliedLift + top, width: bounds.width, height: height)
    }

    private func fade(
        in shown: [UIView],
        out hidden: [UIView],
        duration requested: TimeInterval = 0.2,
        delay: TimeInterval = 0,
        after: (() -> Void)? = nil
    ) {
        shown.forEach { $0.isHidden = false }
        let transition = recordingTransition
        let duration = window == nil ? 0 : requested
        if duration == 0 {
            shown.forEach { $0.alpha = 1 }
            hidden.forEach {
                $0.alpha = 0
                $0.isHidden = true
            }
            if engine.layout.key(.globe) == nil { globeButton.isHidden = true }
            if engine.activeAccentMenu == nil { accentCallout.isHidden = true }
            after?()
            return
        }
        UIView.animate(springDuration: duration, bounce: 0, initialSpringVelocity: 0, delay: delay, options: [.beginFromCurrentState, .allowUserInteraction]) {
            shown.forEach { $0.alpha = 1 }
            hidden.forEach { $0.alpha = 0 }
        } completion: { _ in
            guard self.recordingTransition == transition else { return }
            // A Hex key still held for push to talk stays in the window (at alpha 0), so its
            // touch keeps arriving and lifting the finger finishes the dictation.
            for view in hidden where view.alpha == 0 && (view as? UIControl)?.isTracking != true {
                view.isHidden = true
            }
            if self.engine.layout.key(.globe) == nil { self.globeButton.isHidden = true }
            if self.engine.activeAccentMenu == nil { self.accentCallout.isHidden = true }
            after?()
        }
    }
}

/// The compact 52 pt bar shown while a recording is collapsed: red pulse and voice level,
/// running time, expand, cancel and done. The keyboard's WebKit capture keeps running.
@MainActor
final class RecordingMiniBar: UIView {
    var palette = FullKeyboardPalette(isDark: false) { didSet { if palette != oldValue { applyPalette() } } }
    var horizontalInset: CGFloat = 0 { didSet { if oldValue != horizontalInset { setNeedsLayout() } } }
    var onExpand: (() -> Void)?
    var onCancel: (() -> Void)?
    var onDone: (() -> Void)?

    private let pulse = UIView()
    /// The red dot's breath. Its low point stays clearly red, on the dark keyboard too
    /// (Astra audit, Build 47: at 0.25 it all but vanished there).
    nonisolated static let pulseOpacity: ClosedRange<Float> = 0.55...1.0
    private let scope: TellVoiceWaveView
    private let elapsed = UILabel()
    let expandButton = PanelKeyButton()
    let cancelButton = CancelKeyButton()
    let doneButton = PanelKeyButton()
    private var clockSubscription: AnyCancellable?
    private var currentPhase: DotScopePhase = .hidden

    init(loudness: @escaping () -> Float) {
        scope = TellVoiceWaveView()
        super.init(frame: .zero)
        backgroundColor = .clear
        isUserInteractionEnabled = true
        pulse.isUserInteractionEnabled = false
        pulse.isAccessibilityElement = false
        pulse.layer.cornerRadius = 5
        scope.look = .ios
        scope.edgeFade = TellRecordingCapsule.edgeFade
        scope.loudnessProvider = loudness
        scope.reduceMotion = StripMotion.reduced
        scope.hostFades = true
        scope.onKeyboard = true
        scope.useDemoVoice = ProcessInfo.processInfo.arguments.contains("--snap-state")

        elapsed.font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        )
        elapsed.adjustsFontForContentSizeCategory = true
        elapsed.textAlignment = .center
        elapsed.adjustsFontSizeToFitWidth = true
        elapsed.minimumScaleFactor = 0.7
        elapsed.text = "0:00"
        elapsed.accessibilityLabel = String(localized: "Recording")
        elapsed.isUserInteractionEnabled = false

        expandButton.symbol = "chevron.up"
        expandButton.accessibilityLabel = String(localized: "Tastatur ausklappen")
        expandButton.accessibilityIdentifier = "tell.recording.expand"
        expandButton.cornerRadius = 22
        expandButton.addTarget(self, action: #selector(expandTapped), for: .touchUpInside)

        cancelButton.symbol = "xmark"
        cancelButton.accessibilityLabel = String(localized: "Cancel dictation")
        cancelButton.accessibilityIdentifier = "tell.recording.mini.cancel"
        cancelButton.cornerRadius = 22
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)

        doneButton.symbol = "checkmark"
        doneButton.isPrimary = true
        doneButton.accessibilityLabel = String(localized: "Done")
        doneButton.accessibilityIdentifier = "tell.recording.mini.done"
        doneButton.cornerRadius = 22
        doneButton.addTarget(self, action: #selector(doneTapped), for: .touchUpInside)

        for view in [pulse, scope, elapsed, expandButton, cancelButton, doneButton] {
            addSubview(view)
        }
        applyPalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func bindClock(_ clock: KeyboardClockModel) {
        clockSubscription = clock.$recordingText.removeDuplicates().sink { [weak self] value in
            self?.elapsed.text = value
        }
    }

    func update(phase: DotScopePhase) {
        currentPhase = phase
        scope.reduceMotion = StripMotion.reduced
        scope.phase = phase
        let active = phase == .starting || phase == .recording
        doneButton.isEnabled = phase == .recording
        doneButton.alpha = phase == .recording ? 1 : 0.45
        doneButton.accessibilityLabel = switch phase {
        case .starting: String(localized: "Starting microphone")
        case .processing: String(localized: "Transcribing")
        default: String(localized: "Done")
        }
        updatePulse(active: active)
        applyPalette()
    }

    /// Tests: the running pulse's opacities (from, to), nil while it doesn't pulse.
    var debugPulseOpacities: (from: Float, to: Float)? {
        guard !pulse.isHidden, let animation = pulse.layer.animation(forKey: "pulse") as? CABasicAnimation,
              let from = animation.fromValue as? Float, let to = animation.toValue as? Float else { return nil }
        return (from, to)
    }

    /// Proof renders: holds the dot at the pulse's low point, as a frame there draws it.
    func debugHoldPulseAtLowPoint() {
        guard debugPulseOpacities != nil else { return }
        pulse.layer.removeAnimation(forKey: "pulse")
        pulse.alpha = CGFloat(Self.pulseOpacity.lowerBound)
    }

    func tearDown() {
        pulse.layer.removeAnimation(forKey: "pulse")
        scope.phase = .hidden
        scope.tearDown()
    }

    private func updatePulse(active: Bool) {
        pulse.layer.removeAnimation(forKey: "pulse")
        pulse.isHidden = !active
        pulse.backgroundColor = active ? TellRecordingCapsule.action : palette.textMuted
        pulse.alpha = 1
        guard active, !StripMotion.reduced else { return }
        let pulseAnimation = CABasicAnimation(keyPath: "opacity")
        pulseAnimation.fromValue = Self.pulseOpacity.upperBound
        pulseAnimation.toValue = Self.pulseOpacity.lowerBound
        pulseAnimation.duration = 0.65
        pulseAnimation.autoreverses = true
        pulseAnimation.repeatCount = .infinity
        pulseAnimation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.layer.add(pulseAnimation, forKey: "pulse")
    }

    private func applyPalette() {
        scope.isDark = palette.isDark
        elapsed.textColor = palette.textBase
        let active = currentPhase == .starting || currentPhase == .recording
        pulse.backgroundColor = active ? TellRecordingCapsule.action : palette.textMuted
        expandButton.palette = palette
        cancelButton.palette = palette
        doneButton.palette = palette
        expandButton.stageFill = TellRecordingCapsule.controlFill(dark: palette.isDark, primary: false)
        cancelButton.stageFill = TellRecordingCapsule.controlFill(dark: palette.isDark, primary: false)
        doneButton.stageFill = TellRecordingCapsule.action
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let edge = horizontalInset + 10
        let size: CGFloat = 44
        let radius = size / 2
        var right = bounds.width - edge
        for button in [doneButton, cancelButton, expandButton] {
            let width = button === cancelButton && cancelButton.showsPrompt ? CancelConfirmation.promptWidth : size
            button.bounds = CGRect(x: 0, y: 0, width: width, height: size)
            button.center = CGPoint(x: right - width / 2, y: bounds.midY)
            button.cornerRadius = radius
            right -= width + 4
        }
        let pulseSize: CGFloat = 10
        pulse.bounds = CGRect(x: 0, y: 0, width: pulseSize, height: pulseSize)
        pulse.center = CGPoint(x: edge + pulseSize / 2, y: bounds.midY)
        pulse.layer.cornerRadius = pulseSize / 2
        let timeWidth = min(64, max(44, elapsed.intrinsicContentSize.width))
        let scopeMinX = edge + pulseSize + 8
        let scopeMaxX = max(scopeMinX, right - timeWidth - 4)
        elapsed.frame = CGRect(x: scopeMaxX, y: 0, width: timeWidth, height: bounds.height)
        scope.frame = CGRect(x: scopeMinX, y: 0, width: max(0, scopeMaxX - scopeMinX - 4), height: bounds.height)
        scope.contentScaleFactor = min(2, max(1, traitCollection.displayScale))
    }

    @objc private func expandTapped() { onExpand?() }
    @objc private func cancelTapped() { onCancel?() }
    @objc private func doneTapped() { onDone?() }
}
