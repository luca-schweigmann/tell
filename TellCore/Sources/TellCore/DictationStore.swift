import Foundation

/// App-eigener Textspeicher (`<home>/data/dictations.jsonl`, 0600, höchstens 200 Einträge).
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
    private let lock = NSLock()

    public init(url: URL = TellHome.url.appendingPathComponent("data/dictations.jsonl")) { self.url = url }

    public func append(_ e: Entry) {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard var line = try? JSONEncoder().encode(e) else { return }
        line.append(0x0A)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        if let h = try? FileHandle(forWritingTo: url) {
            _ = try? h.seekToEnd(); try? h.write(contentsOf: line); try? h.synchronize(); try? h.close()
        }
        chmod(url.path, 0o600)
        trimIfNeeded()
    }

    public func all() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return readAll()
    }

    public func last() -> Entry? { all().last }

    private func readAll() -> [Entry] {
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return s.split(whereSeparator: \.isNewline).compactMap { try? JSONDecoder().decode(Entry.self, from: Data($0.utf8)) }
    }

    private func trimIfNeeded() {
        let entries = readAll()
        guard entries.count > Self.cap + 20 else { return }
        let keep = entries.suffix(Self.cap)
        let enc = JSONEncoder()
        var data = Data()
        for e in keep { if let l = try? enc.encode(e) { data.append(l); data.append(0x0A) } }
        let tmp = url.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
        chmod(url.path, 0o600)
    }
}
