import UIKit

/// The strip's Full Access hints in the full keyboard: the Hex key tapped without Allow Full
/// Access says what dictation needs and where to turn it on, and a paste iOS asked about or
/// refused says where to stop it asking. Each is a strip notice for a few seconds.
extension FullKeyboardView {

    // MARK: - Without Full Access

    /// The Hex key without Full Access: the keys keep typing, and the strip says, for a few
    /// seconds, that dictation needs Allow Full Access and where to turn it on.
    func showFullAccessHint() {
        dismissStyleMenu()
        showsFullAccessHint = true
        refreshStrip()
        UIAccessibility.post(
            notification: .announcement,
            argument: "\(FullAccessHintView.title). \(FullAccessHintView.spokenPath)."
        )
        fullAccessHintHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideFullAccessHint() }
        fullAccessHintHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.fullAccessHintDuration, execute: work)
    }

    func hideFullAccessHint() {
        fullAccessHintHideWork?.cancel()
        fullAccessHintHideWork = nil
        guard showsFullAccessHint else { return }
        showsFullAccessHint = false
        refreshStrip()
    }

    func pasteFromClipboard() {
        if stripOffer == .dictation {
            keyFeedback()
            typingLog?.ui("paste_dictation")
            if activeNoticeSource == .lastDictation {
                performActiveNoticeAction()
            } else {
                model.onPasteDictation?()
                refreshStrip()
            }
            return
        }
        let pasteboard = UIPasteboard.general
        // The read blocks while iOS asks Allow Paste, so its length tells whether it asked.
        let start = ProcessInfo.processInfo.systemUptime
        let read = KeyboardClipboardTracker.read(pasteboard)
        let readDuration = ProcessInfo.processInfo.systemUptime - start
        let text = read.flatMap { $0.isEmpty ? nil : $0 }
        let refused = text == nil && (pasteboard.hasStrings || pasteboard.hasURLs)
        let pointsToSetting = clipboard.shouldPointToAllowPaste(readDuration: readDuration, refused: refused)
        guard let text else {
            if pointsToSetting { showAllowPasteHint() }
            return
        }
        keyFeedback()
        clipboard.markPasted()
        if !pointsToSetting && readDuration < KeyboardClipboardTracker.askedReadDuration {
            clipboard.recordSilentPaste(pasteboard: pasteboard)
        }
        // Only the length: pasted text can be anything (a password manager, an address) and never lands in a log,
        // neither now nor in a later `context` line of this field.
        typingLog?.paste(characters: text.count)
        engine.forgetTextAroundKeys()
        engine.target.insertText(text)
        engine.textDidChange()
        if pointsToSetting { showAllowPasteHint() }
        refreshStrip()
        onTextEdit?()
    }

    /// Two-line notice after iOS asks Allow Paste or refuses a read.
    var allowPasteNotice: KeyboardStripNotice? {
        showsAllowPasteHint ? KeyboardClipboardTracker.allowPasteNotice : nil
    }

    /// For a few seconds after a paste iOS asked about (or refused), the strip
    /// names the setting that stops iOS asking.
    func showAllowPasteHint() {
        showsAllowPasteHint = true
        refreshStrip()
        UIAccessibility.post(notification: .announcement, argument: KeyboardClipboardTracker.allowPasteHintAnnouncement)
        allowPasteHintHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideAllowPasteHint() }
        allowPasteHintHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.allowPasteHintDuration, execute: work)
    }

    /// Typing takes the strip back before the hint's time is up.
    func hideAllowPasteHint() {
        allowPasteHintHideWork?.cancel()
        allowPasteHintHideWork = nil
        guard showsAllowPasteHint else { return }
        showsAllowPasteHint = false
        refreshStrip()
    }

    // MARK: New speech model

    /// Two-line notice while the model the keyboard would dictate with
    /// isn't downloaded (`KeyboardParakeetNotice`).
    var modelNotice: KeyboardStripNotice? {
        guard showsModelNotice, !isDictating else { return nil }
        return KeyboardStripNotice(
            title: String(localized: "New speech model"),
            detail: String(localized: "Open Tell on Wi-Fi to download it"),
            dismissible: true
        )
    }

    /// When the keyboard appears: only with Full Access (the App Group, where the model and the
    /// counts are, needs it), never in a password or one-time-code field, never
    /// while dictating, and as often as `KeyboardParakeetNotice` allows.
    func offerModelNotice(now: Date = Date(), awaitsDownload: Bool = KeyboardParakeetPlan.current().awaitsV2Download) {
        let notice = KeyboardParakeetNotice()
        guard !showsModelNotice, model.hasFullAccess, !isDictating,
              engine.target.isSecureTextEntry != true, engine.target.textContentType != .oneTimeCode,
              awaitsDownload, notice.mayShow(now: now) else { return }
        notice.recordShown(now: now)
        showsModelNotice = true
        typingLog?.ui("model_notice")
        refreshStrip()
    }

    private var isDictating: Bool {
        model.stagePhase == .starting || model.stagePhase == .recording || model.stagePhase == .transcribing
    }

    /// The notice's ✕: gone at once and never shown again on this iPhone.
    func dismissModelNotice() {
        KeyboardParakeetNotice().recordDismissed()
        hideModelNotice()
    }

    /// Typing or dictating takes the strip back.
    func hideModelNotice() {
        guard showsModelNotice else { return }
        showsModelNotice = false
        refreshStrip()
    }
}
