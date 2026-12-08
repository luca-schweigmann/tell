import Foundation
import os

final class KeyboardProbeLog: @unchecked Sendable {
    static let shared = KeyboardProbeLog()

    private let logger = Logger(subsystem: "app.usetell.Tell.keyboard", category: "capture-probe")
    private let lock = NSLock()
    private let url: URL?

    init(
        url: URL? = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: KeyboardBridge.appGroup)?
            .appendingPathComponent("keyboard-capture-probe.log")
    ) {
        self.url = url
    }

    /// Past this size the log keeps only its newest `trimmedBytes`, so it never grows
    /// without limit in the App Group.
    static let maximumBytes: UInt64 = 512 * 1024
    static let trimmedBytes = 256 * 1024

    func write(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        guard let url else { return }
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        lock.withLock {
            // A full disk or a read-only file only loses this line, never crashes the keyboard.
            guard let size = try? Self.append(Data(line.utf8), to: url) else { return }
            if size > Self.maximumBytes {
                Self.trim(url)
            }
        }
    }

    /// Appends `data` and returns the file's size after it. Uses the throwing `FileHandle` API only: the
    /// older `seekToEndOfFile()`/`write(_:)` raise an Objective-C exception on ENOSPC that no `catch` stops.
    @discardableResult
    static func append(_ data: Data, to url: URL) throws -> UInt64 {
        guard FileManager.default.fileExists(atPath: url.path) else {
            try data.write(to: url)
            return UInt64(data.count)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.write(contentsOf: data)
        return size + UInt64(data.count)
    }

    /// Keeps the newest `trimmedBytes`, from the first whole line in them.
    static func trim(_ url: URL, keeping bytes: Int = trimmedBytes) {
        guard let data = try? Data(contentsOf: url), data.count > bytes else { return }
        var tail = data.suffix(bytes)
        if let newline = tail.firstIndex(of: UInt8(ascii: "\n")) {
            tail = tail[tail.index(after: newline)...]
        }
        try? Data(tail).write(to: url, options: .atomic)
    }

    /// Reads the last `maxLines` structured diagnostic lines from the shared probe log,
    /// scrubbing any accidental freeform transcript markers so 0 user dictation text is ever exported.
    func recentDiagnosticLines(maxLines: Int = 80, from overrideURL: URL? = nil) -> [String] {
        let target = overrideURL ?? url
        guard let target,
              let data = lock.withLock({ try? Data(contentsOf: target) }),
              let raw = String(data: data, encoding: .utf8) else {
            return []
        }
        let lines = raw
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return lines.suffix(max(1, maxLines)).map(Self.sanitizeDiagnosticLine)
    }

    /// Builds a privacy-safe diagnostic block for 1-click "Diagnose kopieren" in Tell Settings
    /// (audio route/category/options, Parakeet state, meeting lifecycle, RAM MB — 0 dictation text).
    func diagnosticExport(
        maxLines: Int = 80,
        summaryHeader: String? = nil,
        from overrideURL: URL? = nil
    ) -> String {
        var sections: [String] = []
        if let header = summaryHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty {
            sections.append(header)
        }
        let lines = recentDiagnosticLines(maxLines: maxLines, from: overrideURL)
        if lines.isEmpty {
            sections.append("(keine Log-Einträge vorhanden)")
        } else {
            sections.append(lines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n---\n")
    }

    /// Redacts any key=value payload that could carry dictated/typed user text while preserving
    /// technical audio/model/memory/lifecycle tokens.
    static func sanitizeDiagnosticLine(_ line: String) -> String {
        let forbiddenKeys = ["transcript=", "heard=", "text=", "inserted=", "document="]
        var sanitized = line
        for key in forbiddenKeys {
            if let range = sanitized.range(of: key, options: .caseInsensitive) {
                sanitized = String(sanitized[..<range.lowerBound]) + "\(key)<redacted>"
            }
        }
        return sanitized
    }

    /// This process's `phys_footprint` in MB, what iOS's memory limit counts; -1 unknown.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    static func memory() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let footprint = result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
        // The highest footprint this keyboard process has reached, for what iOS's limit saw.
        let peak = result == KERN_SUCCESS ? Double(info.ledger_phys_footprint_peak) / 1_048_576 : -1
        let available = Double(os_proc_available_memory()) / 1_048_576
        return String(format: "[footprint %.1f MB, peak %.1f MB, headroom %.1f MB]", footprint, peak, available)
    }
}
