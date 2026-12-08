import Darwin
import Foundation

/// Kindprozesse eines Prozesses (libproc), für den Beleg „kein Python-Daemon, kein Subprozess“
enum ProcessCheck {
    struct Child: Sendable { var pid: pid_t; var path: String }

    static func children(of pid: pid_t) -> [Child] {
        let n = proc_listchildpids(pid, nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 16)
        let got = pids.withUnsafeMutableBufferPointer { proc_listchildpids(pid, $0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size)) }
        guard got > 0 else { return [] }
        return pids.prefix(Int(got)).filter { $0 > 0 }.map { child in
            var buf = [CChar](repeating: 0, count: 4096)
            let len = proc_pidpath(child, &buf, UInt32(buf.count))
            return Child(pid: child, path: len > 0 ? String(cString: buf) : "?")
        }
    }
}
