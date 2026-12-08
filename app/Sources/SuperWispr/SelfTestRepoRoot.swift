import Foundation

/// Repo-Wurzel für Quelltext-Prüfungen der Selftests, ohne `#filePath` (der Bauort landet sonst im Release-Binary).
/// Reihenfolge: `TELL_REPO_ROOT`, dann vom Arbeitsordner aufwärts bis zu einem Ordner mit `app/Package.swift`.
/// nil außerhalb eines Quell-Checkouts: Quelltext-Prüfungen werden dann übersprungen.
enum SelfTestRepoRoot {
    static func find() -> URL? {
        let fm = FileManager.default
        func isRoot(_ u: URL) -> Bool { fm.fileExists(atPath: u.appendingPathComponent("app/Package.swift").path) }
        if let env = ProcessInfo.processInfo.environment["TELL_REPO_ROOT"], !env.isEmpty {
            let u = URL(fileURLWithPath: env).standardizedFileURL
            if isRoot(u) { return u }
        }
        var u = URL(fileURLWithPath: fm.currentDirectoryPath).standardizedFileURL
        while true {
            if isRoot(u) { return u }
            let up = u.deletingLastPathComponent()
            if up.path == u.path { return nil }
            u = up
        }
    }

    /// `app/` im Repo
    static var app: URL? { find()?.appendingPathComponent("app") }
    /// `app/Sources/SuperWispr/` im Repo
    static var sources: URL? { app?.appendingPathComponent("Sources/SuperWispr") }
}
