#if DEBUG || TELL_DEV
import Foundation

extension TellCLIBridge {
    /// `--cli-listen <sekunden> <anzahl>` (Selftest-Beweis): hört wie die App auf die CLI, lädt `Settings` der Suite
    /// `TELL_DEFAULTS_SUITE` neu und druckt je Meldung eine JSON-Zeile mit den geänderten Feldnamen (keine Werte).
    /// Braucht den echten Main-Run-Loop, den der Selftest unter `dispatchMain` nicht hat.
    @MainActor
    static func listenProbe(seconds: Double, expected: Int) -> Int32 {
        guard let suite = ProcessInfo.processInfo.environment["TELL_DEFAULTS_SUITE"], !suite.isEmpty,
              let defaults = UserDefaults(suiteName: suite) else {
            print("TELL_DEFAULTS_SUITE fehlt (nie gegen echte Einstellungen lauschen)")
            return 2
        }
        let settings = Settings(defaults: defaults)
        final class Count: @unchecked Sendable { var n = 0 }
        let count = Count()
        let observers = observe(queue: nil, onChange: { scope in
            MainActor.assumeIsolated {
                let changed = settings.reloadFromDefaults()
                count.n += 1
                print(TellCLI.jsonString(["scope": scope, "reloaded": changed]).replacingOccurrences(of: "\n", with: ""))
                fflush(stdout)
            }
        }, onStatusRequest: {})
        _ = CFRunLoopRunInMode(.defaultMode, 0.2, false)   // Anmeldung bei distnoted abschließen
        print("ready")
        fflush(stdout)
        let end = Date().addingTimeInterval(seconds)
        while count.n < expected && Date() < end { _ = CFRunLoopRunInMode(.defaultMode, 0.05, false) }
        stop(observers)
        return count.n >= expected ? 0 : 1
    }
}
#endif
