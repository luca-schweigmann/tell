import Darwin
import Foundation

/// Fremder Ordner als BYO-Transport (USB-Stick, Syncthing-/Nextcloud-Ordner, NAS-Freigabe). Kein iCloud Drive mehr
/// (D-017). Liest gehärtet: nur gültige Namen, keine Symlinks, keine FIFOs, höchstens 8 MiB, Verzeichnis per `O_NOFOLLOW`.
/// Gekoppelt wird ausschließlich über den Sync-Key (12 Wörter / QR), nie über Dateien im Ordner.
public struct FolderSyncTransport: SyncTransport {
    public enum Failure: Error, Equatable { case invalidName, tooLarge, notRegularFile }

    public let folder: FolderTransport
    public var dir: URL { folder.dir }

    public init(dir: URL) { folder = FolderTransport(dir: dir) }

    public var durableCursor: Bool { false }

    public func list(after cursor: String?) throws -> (items: [BlobMeta], nextCursor: String?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return ([], nil) }
        return (try fm.contentsOfDirectory(atPath: dir.path).filter(SyncBlobName.isValid).sorted().map { BlobMeta(name: $0) }, nil)
    }

    public func list() throws -> [String] { try list(after: nil).items.map(\.name) }

    public func download(_ name: String) throws -> Data {
        guard SyncBlobName.isValid(name) else { throw Failure.invalidName }
        let directory = try openDirectory()
        defer { close(directory) }
        return try Self.read(name, in: directory, limit: SyncBlobName.maxBytes)
    }

    public func upload(_ name: String, _ data: Data) throws {
        guard SyncBlobName.isValid(name) else { throw Failure.invalidName }
        guard data.count <= SyncBlobName.maxBytes else { throw Failure.tooLarge }
        try folder.upload(name, data)
    }

    public func delete(names: [String]) throws {
        let directory: Int32
        do { directory = try openDirectory() } catch let e as POSIXError where e.code == .ENOENT { return }
        defer { close(directory) }
        var firstError: POSIXError?
        for n in names where SyncBlobName.isValid(n) {
            if unlinkat(directory, n, 0) != 0 {
                let err = errno
                if err == ENOENT { continue }
                if firstError == nil { firstError = POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO) }
            }
        }
        if let firstError { throw firstError }
    }

    private func openDirectory() throws -> Int32 {
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError() }
        return fd
    }

    static func read(_ name: String, in directory: Int32, limit: Int) throws -> Data {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw Failure.notRegularFile }
        guard info.st_size <= limit else { throw Failure.tooLarge }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while data.count <= limit {
            let count = min(buffer.count, limit + 1 - data.count)
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, count) }
            if n == 0 { return data }
            if n < 0 {
                if errno == EINTR { continue }
                throw posixError()
            }
            data.append(contentsOf: buffer.prefix(n))
        }
        throw Failure.tooLarge
    }

    static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
