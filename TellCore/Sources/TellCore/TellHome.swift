import Foundation

/// Datenordner von Tell, plattformunabhängig. macOS: `~/Library/Application Support/SuperWispr/` (interne SSD, nie eine
/// externe Platte). iOS: Application Support im App-Container. Override auf beiden: `SUPERWISPR_HOME` (Selftests, Benches).
/// Modell- und Daemon-Pfade bleiben in der Mac-App (`SuperWisprHome`), weil sie FluidAudio bzw. Python kennen.
public enum TellHome {
    public static var url: URL {
        if let env = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SuperWispr", isDirectory: true)
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("Tell", isDirectory: true)
        #endif
    }
}
