import Darwin
import Foundation

/// Serialisiert Dateiänderungen zwischen Prozessen. Das Lock bleibt beim atomaren Ersetzen der Nutzdatei bestehen.
public enum StoreFileLock {
    public static func withExclusiveLock<Result>(for dataURL: URL, _ body: () throws -> Result) throws -> Result {
        let lockURL = dataURL.deletingPathExtension().appendingPathExtension("lock")
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(lockURL.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }

        while flock(descriptor, LOCK_EX) != 0 {
            let code = errno
            guard code == EINTR else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        }
        return try body()
    }
}
