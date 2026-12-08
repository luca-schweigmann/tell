import Darwin
import Foundation

/// Local diagnostic metadata only. Opens the parent directory via a verified directory FD
/// (owned by current user, not group/world-writable), acquires a cross-process `flock` on a
/// companion lock file with inode verification, opens both lock and log with `openat` + `O_NOFOLLOW`,
/// rejects hardlinks (`st_nlink != 1`), enforces `0600`, and truncates fresh on rotation.
public struct MCPValidationLog: Sendable {
    public let url: URL
    private let maxBytes: Int
    private static let lock = NSLock()

    public init(url: URL, maxBytes: Int = 256 * 1024) {
        self.url = url
        self.maxBytes = max(1024, maxBytes)
    }

    func record(tool: String, category: String, param: String? = nil, keys: [String] = []) {
        let allowed = MCPValidation.logKeys
        let safeTool = MCPValidation.toolNames.contains(tool) || tool == "rpc" ? tool : "unknown"
        let categories: Set<String> = ["parse_error", "invalid_request", "method_not_found", "unknown_tool",
                                      "missing_param", "invalid_type", "invalid_enum", "invalid_date", "invalid_playback", "out_of_range"]
        guard categories.contains(category) else { return }
        let entry: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "tool": safeTool, "category": category,
            "param": param.flatMap { allowed.contains($0) ? $0 : nil } as Any? ?? NSNull(),
            "arg_keys": Set(keys.map { allowed.contains($0) ? $0 : "<unknown>" }).sorted(),
        ]
        guard var line = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        line.append(0x0A)
        guard line.count <= maxBytes else { return }

        let filename = url.lastPathComponent
        guard !filename.isEmpty, filename != ".", filename != "..", !filename.contains("/") else { return }
        let lockName = ".\(filename).lock"
        let dir = url.deletingLastPathComponent()

        Self.lock.lock()
        defer { Self.lock.unlock() }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let dirFD = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard dirFD >= 0 else { return }
            defer { close(dirFD) }
            guard Self.verifyTrustedDirectory(dirFD) else { return }

            let lockFD = openat(dirFD, lockName, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard lockFD >= 0 else { return }
            defer {
                _ = flock(lockFD, LOCK_UN)
                close(lockFD)
            }
            guard let lockStat = Self.verifyPrivateSingleLinkFile(lockFD),
                  fchmod(lockFD, 0o600) == 0,
                  flock(lockFD, LOCK_EX) == 0,
                  Self.verifySamePathEntry(dirFD: dirFD, name: lockName, expected: lockStat) else { return }

            let fd = openat(dirFD, filename, O_CREAT | O_RDWR | O_APPEND | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return }
            defer { close(fd) }
            guard let logStat = Self.verifyPrivateSingleLinkFile(fd),
                  fchmod(fd, 0o600) == 0 else { return }

            if logStat.st_size < 0 || UInt64(logStat.st_size) + UInt64(line.count) > UInt64(maxBytes) {
                // Start a fresh log on rotation so untrusted/foreign bytes are never carried forward.
                guard ftruncate(fd, 0) == 0, lseek(fd, 0, SEEK_SET) == 0 else { return }
            }
            _ = Self.writeAll(fd, data: line)
        } catch {
            // Diagnostics must never affect the RPC reply.
        }
    }

    /// Parent directory must be a real directory owned by the current user and not writable by group or others.
    private static func verifyTrustedDirectory(_ dirFD: Int32) -> Bool {
        var st = stat()
        guard fstat(dirFD, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
            && st.st_uid == getuid()
            && (st.st_mode & 0o022) == 0
    }

    /// Target file must be a regular file owned by the current user with `st_nlink == 1` (rejects hardlinks).
    private static func verifyPrivateSingleLinkFile(_ fd: Int32) -> stat? {
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              st.st_nlink == 1 else { return nil }
        return st
    }

    /// Confirm after `flock` that the directory entry still points to the exact locked inode.
    private static func verifySamePathEntry(dirFD: Int32, name: String, expected: stat) -> Bool {
        var current = stat()
        guard fstatat(dirFD, name, &current, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        return current.st_dev == expected.st_dev && current.st_ino == expected.st_ino
    }

    private static func writeAll(_ fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n > 0 { written += n }
                else if n == -1 && errno == EINTR { continue }
                else { return false }
            }
            return true
        }
    }
}
