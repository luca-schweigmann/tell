import Foundation
import IOKit.ps

/// Akku-/Standby-Regel für den Vorpuffer. Ein offener AUHAL-Eingang hält über `coreaudiod` eine
/// `PreventUserIdleSystemSleep`-Zusicherung: der Mac schläft im Leerlauf nie ein. Deshalb:
/// - Akku oder Stromsparmodus: `.warm` wirkt wie `.off` (Engine direkt nach dem Diktat aus)
/// - Stromsparmodus: auch `.always` aus
/// - am Netzteil: `.warm` nur noch `warmWindowAC` (60 s) nach dem Diktat
/// - Bluetooth-Eingang nie warm (Telefonprofil)
/// - Bildschirm aus, Sitzung inaktiv (gesperrt, Benutzerwechsel) oder Ruhezustand: alles aus, auch `.always`
/// Rein und testbar bis auf `onBattery()` / `lowPowerMode()` (echte Systemabfragen).
enum PreRollPolicy {
    /// Warm-Fenster nach einem Diktat am Netzteil (früher 600 s)
    static let warmWindowAC: TimeInterval = 60

    /// Was die Einstellung bei dieser Stromlage wirklich bedeutet. `displayInactive`: Bildschirm aus, Sitzung
    /// inaktiv oder Ruhezustand (`IdleState.any`).
    static func effectiveMode(_ mode: AudioCapture.PreRoll, onBattery: Bool, lowPowerMode: Bool,
                              displayInactive: Bool = false) -> AudioCapture.PreRoll {
        if lowPowerMode || displayInactive { return .off }
        if mode == .warm && onBattery { return .off }
        return mode
    }

    /// Warm-Fenster nach einem Diktat (0 = sofort aus).
    static func warmWindow(mode: AudioCapture.PreRoll, onBattery: Bool, lowPowerMode: Bool) -> TimeInterval {
        effectiveMode(mode, onBattery: onBattery, lowPowerMode: lowPowerMode) == .warm ? warmWindowAC : 0
    }

    /// Darf ein Geräte-/Formatwechsel ohne Aufnahme den Eingang wieder aufbauen? Nur wenn kein Bluetooth, kein
    /// Stromsparmodus, Bildschirm und Sitzung aktiv und (`.always` oder `.warm` am Netzteil innerhalb des Warm-Fensters).
    static func shouldStayWarm(mode: AudioCapture.PreRoll, isBluetooth: Bool, onBattery: Bool, lowPowerMode: Bool,
                               displayInactive: Bool = false, now: Date, warmUntil: Date) -> Bool {
        guard !isBluetooth, !lowPowerMode, !displayInactive else { return false }
        switch mode {
        case .always: return true
        case .warm: return !onBattery && now < warmUntil
        case .off: return false
        }
    }

    /// Läuft der Mac gerade auf Akku? (IOKit Power Sources; ohne Akku/Info: nein)
    static func onBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPSBatteryPowerValue
    }

    /// Stromsparmodus an?
    static func lowPowerMode() -> Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

    /// Bildschirm-/Sitzungs-/Ruhezustand aus den NSWorkspace-Notifications. Jeder Grund zählt einzeln, damit z. B.
    /// `didWake` bei noch schlafendem Bildschirm den Vorpuffer nicht wieder öffnet.
    struct IdleState: Equatable, Sendable {
        var screenAsleep = false
        var sessionInactive = false
        var systemAsleep = false
        var any: Bool { screenAsleep || sessionInactive || systemAsleep }

        enum Reason: Sendable { case screen, session, system }

        mutating func set(_ reason: Reason, _ on: Bool) {
            switch reason {
            case .screen: screenAsleep = on
            case .session: sessionInactive = on
            case .system: systemAsleep = on
            }
        }
    }
}

/// Netzteil ab/an (IOKit `IOPSNotificationCreateRunLoopSource` auf der Main-Run-Loop). Ruft `onChange` auf dem
/// Main-Thread; `invalidate()` (oder deinit) nimmt die Quelle wieder heraus.
final class PowerSourceObserver: @unchecked Sendable {
    private var source: CFRunLoopSource?
    private let onChange: @MainActor @Sendable () -> Void

    init(onChange: @escaping @MainActor @Sendable () -> Void) {
        self.onChange = onChange
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let me = Unmanaged<PowerSourceObserver>.fromOpaque(ctx).takeUnretainedValue()
            if Thread.isMainThread { MainActor.assumeIsolated { me.onChange() } }
        }, ctx)?.takeRetainedValue() else { return }
        source = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    }

    func invalidate() {
        guard let source else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        CFRunLoopSourceInvalidate(source)
        self.source = nil
    }

    deinit { invalidate() }
}
