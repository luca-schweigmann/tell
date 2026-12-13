#if DEBUG || TELL_DEV
import Foundation

enum DevCheckout {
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
}
#endif
