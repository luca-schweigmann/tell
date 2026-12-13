import Foundation

/// App-eigener Textspeicher (`<home>/data/dictations.jsonl`, 0600, 200 Einträge + 20 Puffer).
/// Jeder erkannte Text landet hier, bevor eingefügt wird; ⌃⌥V und „Letztes Diktat“ lesen ihn auch nach einem Neustart.
public final class DictationStore: @unchecked Sendable {
    public static let shared = DictationStore()
    public static let cap = 200

    public struct Entry: Codable, Sendable, Equatable {
        public var ts: Double
        public var raw: String
        public var text: String
        public var app: String?
        public var mode: String?
        public var stt: String?
        public var recording: String?
        /// pending = gleich wird eingefügt, secure = Passwortfeld (nicht eingefügt), polish_failed = Rohtext
        public var status: String
        public init(ts: Double, raw: String, text: String, app: String? = nil, mode: String? = nil, stt: String? = nil,
                    recording: String? = nil, status: String) {
            self.ts = ts; self.raw = raw; self.text = text; self.app = app; self.mode = mode; self.stt = stt
            self.recording = recording; self.status = status
        }
    }

    public let url: URL
    // Auch ein neu geöffneter Store darf nicht gleichzeitig dieselbe Datei ersetzen.
    private static let lock = NSLock()
    private static let maintenance = DispatchQueue(label: "tell.dictations.trim", qos: .utility)
    private var untilCheck = 0
    private var scheduled = false

    public init(url: URL = TellHome.url.appendingPathComponent("data/dictations.jsonl")) { self.url = url }

    public func append(_ e: Entry) {
        Self.lock.lock(); defer { Self.lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard var line = try? JSONEncoder().encode(e) else { return }
        line.append(0x0A)
        if !fm.fileExists(atPath: url.path) {
            _ = fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        do {
            let h = try FileHandle(forWritingTo: url)
            defer { try? h.close() }
            try h.seekToEnd()
            try h.write(contentsOf: line)
            try h.synchronize()
        } catch { return }
        chmod(url.path, 0o600)

        untilCheck -= 1
        guard untilCheck <= 0, !scheduled else { return }
        scheduled = true
        Self.maintenance.async { [self] in
            Self.lock.withLock {
                scheduled = false
                trimIfNeeded()
            }
        }
    }

    public func all() -> [Entry] {
        Self.maintenance.sync { Self.lock.withLock { readAll() } }
    }

    public func last() -> Entry? { all().last }

    private func readAll() -> [Entry] {
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return s.split(whereSeparator: \.isNewline).compactMap { try? JSONDecoder().decode(Entry.self, from: Data($0.utf8)) }
    }

    /// JSONL enthält keine unmaskierten LF in Strings. Die letzten Zeilen
    /// bytegenau erhalten, auch bei unbekannten Feldern einer neueren Version.
    private func trimIfNeeded() {
        guard let data = try? Data(contentsOf: url), data.last == 0x0A else { return }
        let limit = Self.cap + 20
        var count = 0
        var start = data.startIndex
        for i in data.indices.reversed() where data[i] == 0x0A {
            count += 1
            if count == Self.cap + 1 { start = i + 1 }
            if count > limit { break }
        }
        guard count > limit else { untilCheck = limit + 1 - count; return }

        let tmp = url.appendingPathExtension(UUID().uuidString)
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { return }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try h.write(contentsOf: data[start...])
            try h.synchronize()
            try h.close()
            guard rename(tmp.path, url.path) == 0 else { unlink(tmp.path); return }
            untilCheck = limit + 1 - Self.cap
        } catch {
            try? h.close()
            unlink(tmp.path)
        }
    }
}
