#if os(macOS)
import Foundation
import TellCore

extension MeetingArchive {
    // A process exit releases the advisory lock even when stop() could not finish.
    public struct ProcessingLease {
        fileprivate let file: FileHandle
        fileprivate let url: URL
        public func finish() {
            unlink(url.path)
            try? file.close()
        }
    }

    public func processingLease(_ id: String) -> ProcessingLease? {
        guard MeetingID.isSafe(id) else { return nil }
        let url = dir.appendingPathComponent(".processing-\(id)")
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return nil }
        return ProcessingLease(file: FileHandle(fileDescriptor: fd, closeOnDealloc: true), url: url)
    }

    public func isProcessing(_ id: String) -> Bool {
        guard MeetingID.isSafe(id) else { return false }
        let fd = open(dir.appendingPathComponent(".processing-\(id)").path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_SHLOCK | O_NONBLOCK)
        guard fd >= 0 else { return errno != ENOENT }
        close(fd)
        return false
    }
}
#endif
