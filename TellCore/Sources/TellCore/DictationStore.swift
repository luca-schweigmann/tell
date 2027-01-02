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
    private let excludedFromBackup: Bool
    // Auch ein neu geöffneter Store darf nicht gleichzeitig dieselbe Datei ersetzen.
    private static let lock = NSLock()
    private static let maintenance = DispatchQueue(label: "tell.dictations.trim", qos: .utility)
    private var untilCheck = 0
    private var scheduled = false

    /// `excludedFromBackup`: Ohne nachgewiesene Backup-Kennung schreibt der Store nichts, `append` gibt dann `false` zurück.
    public init(url: URL = TellHome.url.appendingPathComponent("data/dictations.jsonl"), excludedFromBackup: Bool = false) {
        self.url = url
        self.excludedFromBackup = excludedFromBackup
    }

    /// Erst nach Schreiben, Synchronisieren und Schließen darf die WAV als erledigt gelten.
    @discardableResult
    public func append(_ e: Entry) -> Bool {
        guard var line = try? JSONEncoder().encode(e) else { return false }
        line.append(0x0A)
        Self.lock.lock(); defer { Self.lock.unlock() }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(url.path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC, mode_t(0o600))
            guard fd >= 0 else { return false }
            let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard fchmod(fd, 0o600) == 0 else { return false }
            let end = try h.seekToEnd()
            if excludedFromBackup {
                do { try BackupExclusion.require(on: url) } catch {
                    if end == 0 { unlink(url.path) }
                    return false
                }
            }
            if end > 0 {
                var last: UInt8 = 0
                guard pread(fd, &last, 1, off_t(end - 1)) == 1 else { return false }
                if last != 0x0A { line.insert(0x0A, at: line.startIndex) }
            }
            do {
                try h.write(contentsOf: line)
            } catch {
                // Eine halbe JSON-Zeile würde auch den nächsten Text unlesbar machen.
                try? h.truncate(atOffset: end)
                return false
            }
            try h.synchronize()
            try h.close()
        } catch { return false }

        untilCheck -= 1
        if untilCheck <= 0, !scheduled {
            scheduled = true
            Self.maintenance.async { [self] in
                Self.lock.withLock {
                    scheduled = false
                    trimIfNeeded()
                }
            }
        }
        return true
    }

    public func all() -> [Entry] {
        Self.maintenance.sync { Self.lock.withLock { readAll() } }
    }

    /// Beim Start und beim erneuten Einfügen genügt die letzte lesbare Zeile.
    /// Auch nach einem abgebrochenen Schreibvorgang gilt dieselbe Auswahl wie bei all().last.
    public func last() -> Entry? {
        Self.maintenance.sync {
            Self.lock.withLock {
                guard let data = try? Data(contentsOf: url) else { return nil }
                var rest = data[...]
                let decoder = JSONDecoder()
                while !rest.isEmpty {
                    let separator = rest.lastIndex(of: 0x0A)
                    let line = separator.map { rest[rest.index(after: $0)...] } ?? rest
                    if !line.isEmpty, let entry = try? decoder.decode(Entry.self, from: line) {
                        return entry
                    }
                    guard let separator else { break }
                    rest = rest[..<separator]
                }
                return nil
            }
        }
    }

    private func readAll() -> [Entry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(Entry.self, from: $0) }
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
            if excludedFromBackup { try BackupExclusion.require(on: tmp) }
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
