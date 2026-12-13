#if DEBUG || TELL_DEV
import AVFoundation
import TellCore
import AppKit
import Combine

/// `Tell --idle-probe <legacy|current> <sekunden>`: Leerlauf-Quellen beider Stände nachgestellt, ohne Tap, Mikrofon und
/// Fenster (darf neben der installierten App laufen). Gemessen wird von außen mit `top -pid`.
/// - legacy (d7bd0d7): 1-s-Berechtigungs-Takt (AX, Mikrofon-Status, @Published-Writes), 5-s-Takt (früher Health per HTTP zum Daemon, hier leer),
///   180-s-Warmhalten (Neural-Engine-Lauf; in kurzen Messungen ohne Wirkung, deshalb ohne Modell)
/// - current: keine Dauer-Takte, nur Ereignis-Beobachter (App-Wechsel, Aufwachen)
@MainActor
enum IdleProbe {
    final class State: ObservableObject {
        @Published var hotkeyActive = false
        @Published var tapActive = false
        @Published var accessibility = false
        @Published var micAuthorized: Bool?
    }
    static let state = State()
    static var timers: [Timer] = []
    static var observers: [NSObjectProtocol] = []
    static var sink: AnyCancellable?
    static var ticks = 0

    /// dieselbe Arbeit wie `tickPermissions` in d7bd0d7
    static func check() {
        let ax = AXIsProcessTrusted()
        state.hotkeyActive = true
        state.tapActive = ax
        state.accessibility = Paster.accessibilityTrusted
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if state.micAuthorized != mic { state.micAuthorized = mic }
    }

    static func setup(mode: String) {
        sink = state.objectWillChange.sink { _ in ticks += 1 }   // wie eine beobachtende Ansicht
        if mode == "legacy" {
            timers.append(Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in MainActor.assumeIsolated { check() } })
            timers.append(Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in })
            timers.append(Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { _ in })
        } else {
            let ws = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didWakeNotification] {
                observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { check() } })
            }
        }
        print("idle-probe \(mode) pid \(ProcessInfo.processInfo.processIdentifier)")
    }
}
#endif
