import Foundation
import notify

/// Tells the other process, the app or the keyboard, that something in the App Group changed, so
/// it reads it at once instead of at its next look. A Darwin notification: it carries no data,
/// and a suspended process misses it.
nonisolated enum KeyboardSignal: String {
    /// Keyboard to app: a start, stop or cancel (`KeyboardBridge.send`).
    case command = "app.usetell.Tell.keyboard.command"
    /// App to keyboard: its state or a dictation's text (`KeyboardBridge.publish`).
    case snapshot = "app.usetell.Tell.keyboard.snapshot"
    /// Keyboard to app: Full Access, which only a keyboard can see.
    case fullAccess = "app.usetell.Tell.keyboard.fullAccess"

    func post() {
        notify_post(rawValue)
    }
}

/// Runs `receive` for each signal until it's released.
nonisolated final class KeyboardSignalObserver: Sendable {
    private let token: Int32

    init(_ signal: KeyboardSignal, receive: @escaping @MainActor @Sendable () -> Void) {
        var token = NOTIFY_TOKEN_INVALID
        notify_register_dispatch(signal.rawValue, &token, .main) { _ in
            MainActor.assumeIsolated { receive() }
        }
        self.token = token
    }

    deinit {
        notify_cancel(token)
    }
}
