import AppKit

/// Wie ein fertiges Diktat ankommt: Einfügen, Zwischenablage und Rettung nach den Einstellungen im Moment der Übergabe.
/// „Diktat in Zwischenablage behalten“ gilt für jedes nicht private Diktat, auch wenn es nicht eingefügt werden konnte.
/// Nie dort: Inkognito, Passwortfeld, ausgeschlossene Apps.
@MainActor
struct DictationDelivery {
    var restoreDelayMs: Int
    var pasteEnabled: Bool
    var keepInClipboard: Bool
    /// „Nur auf diesem Gerät“: wie eingestellt, aber ohne Universal Clipboard
    var deviceOnly: Bool
    var front: @MainActor () -> FrontApp? = { FrontApp.current() }

    init(_ settings: Settings, deviceOnly: Bool = false) {
        restoreDelayMs = settings.restoreDelayMs
        pasteEnabled = settings.pasteEnabled
        keepInClipboard = settings.keepInClipboard
        self.deviceOnly = deviceOnly
    }

    func paste(_ text: String, isPrivate: Bool = false, verify: Bool = true) async -> PasteResult {
        await Paster.paste(text, restoreDelayMs: restoreDelayMs, pasteEnabled: pasteEnabled, keepInClipboard: keepInClipboard && !isPrivate,
                           incognito: isPrivate, hostOnly: deviceOnly, verify: verify, app: front())
    }

    /// Nicht eingefügt: im Tell-Menü sichern und wie eingestellt in die Zwischenablage
    func rescue(_ text: String, isPrivate: Bool, reason: RescueReason, queuedAt: Date? = nil, in buffer: RescueBuffer) {
        buffer.keep(text, isPrivate: isPrivate, reason: reason, queuedAt: queuedAt)
        // Bei den anderen Gründen gab es einen Einfügeversuch: Der Text liegt schon dort.
        if !isPrivate, reason.beforeAnyPaste { keep(text) }
    }

    func keep(_ text: String) {
        if keepInClipboard { Paster.write(text, to: Paster.system.board, transient: false, hostOnly: deviceOnly) }
    }

    func copy(_ text: String, _ isPrivate: Bool) -> Bool { Paster.copyRescue(text, isPrivate: isPrivate, hostOnly: deviceOnly) }

    func wire(_ p: inout DictationPipeline, rescues buffer: RescueBuffer) {
        p.paste = { await paste($0) }
        p.pastePrivately = { await paste($0, isPrivate: true) }
        p.rescue = { [weak buffer] text, isPrivate, reason in
            if let buffer { rescue(text, isPrivate: isPrivate, reason: reason, in: buffer) }
        }
    }
}
