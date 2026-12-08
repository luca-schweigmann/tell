import CryptoKit
import Darwin
import Foundation
import TellCore

/// Index über das Meeting-Journal für langlebige Leser (`tell-mcp`): jede `.sealed`-Datei wird nur entschlüsselt, wenn sie
/// neu ist oder sich geändert hat. Ein weiterer `list`/`search` kostet je Datei nur ein `stat`, kein AES-GCM und kein JSON.
///
/// Schlüssel je Datei ist ihr Stempel (Gerät, Inode, Größe, mtime und ctime in Nanosekunden): Sichern schreibt atomar über
/// eine neue Datei (neuer Inode), Schützen und Bearbeiten ändern damit immer den Stempel, Löschen entfernt den Eintrag.
/// Wechselt der Journal-Schlüssel (anderer Fingerabdruck) oder fehlt er, wird alles verworfen; ohne Schlüssel liest der
/// Index wie `MeetingArchive.loadAll` direkt (maßgebliche Prüfung, nichts im Cache), mit `only` aber nur die genannten IDs.
///
/// Der Index liegt nur im Speicher dieses Prozesses: keine Index-Datei, also auch kein Klartext von POINT- oder
/// Kunde-Meetings auf der Platte und kein beschädigter Index, der etwas freigeben könnte. Unlesbare Dateien (manipuliert,
/// falscher Schlüssel) zählen wie in `loadAll` nicht und werden erst nach einer Änderung erneut geprüft.
///
/// Ändert sich der Stempel einer Datei, während sie gelesen wird (gerade auf POINT geschützt, bearbeitet oder gelöscht),
/// wird das Gelesene verworfen und neu gelesen; bleibt sie unruhig oder ist sie weg, fehlt sie in dieser Antwort.
///
/// Schwache Macs: `load(only:)` öffnet nur die genannten IDs (für `tell-mcp` die Einträge der Freigabeliste), ungeteilte
/// Journale werden gar nicht entschlüsselt. Höchstens `cacheLimit` volle Meetings bleiben im Speicher (zuletzt genutzte,
/// bei Gleichstand neueste); ältere werden beim nächsten Bedarf wieder von der Platte gelesen.
public final class MeetingIndex: @unchecked Sendable {
    public struct Stats: Sendable, Equatable {
        /// so oft wurde eine Datei geöffnet und entschlüsselt
        public var opened = 0
        /// so oft kam ein unveränderter Eintrag aus dem Index
        public var hits = 0
    }

    struct Stamp: Equatable {
        var dev: Int64, ino: UInt64, size: Int64, mtime: Int64, ctime: Int64
    }

    private struct Entry {
        var file: URL
        var stamp: Stamp
        /// nil und `readable` = aus dem Speicher verdrängt (wird bei Bedarf neu gelesen)
        var meeting: Meeting?
        /// false = Datei ließ sich nicht öffnen (bleibt draußen, bis sie sich ändert)
        var readable: Bool
        var lastUse: UInt64
    }

    /// Standardgrenze voller Meetings im Speicher (auch 4-h-Meetings bleiben so auf einem 8-GB-Mac klein)
    public static let defaultCacheLimit = 48

    public let archive: MeetingArchive
    public let cacheLimit: Int
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var keyPrint: Data?
    private var counters = Stats()
    private var tick: UInt64 = 0
    /// Tests: läuft zwischen Lesen und Nachstempel (simuliert ein Schützen oder Löschen genau in diesem Moment)
    var afterReadForTesting: (@Sendable (URL) -> Void)?

    public init(archive: MeetingArchive, cacheLimit: Int = MeetingIndex.defaultCacheLimit) {
        self.archive = archive
        self.cacheLimit = max(1, cacheLimit)
    }

    public var stats: Stats { lock.withLock { counters } }

    /// Zahl der vollen Meetings, die gerade im Speicher liegen (Tests)
    public var cachedMeetings: Int { lock.withLock { entries.values.filter { $0.meeting != nil }.count } }

    /// Wie `MeetingArchive.load()`: alle lesbaren Meetings, neueste zuerst. `only` = nur diese IDs öffnen (alle anderen
    /// Dateien werden weder entschlüsselt noch gehalten).
    public func load(only: Set<String>? = nil) -> [Meeting] {
        lock.withLock {
            guard let key = archive.cipher.keys.key() else {
                entries.removeAll()
                keyPrint = nil
                guard let only else { return archive.load() }
                // auch ohne Schlüssel nur die genannten IDs öffnen (maßgebliches Journal wie in `loadAll`)
                return only.compactMap { id -> Meeting? in
                    counters.opened += 1
                    return archive.meeting(id).flatMap { $0.id == id ? $0 : nil }
                }.sorted { $0.startedAt > $1.startedAt }
            }
            let print = Data(SHA256.hash(data: key.withUnsafeBytes { Data($0) }))
            if print != keyPrint {
                entries.removeAll()
                keyPrint = print
            }
            tick &+= 1
            let files = (try? FileManager.default.contentsOfDirectory(at: archive.dir, includingPropertiesForKeys: nil)) ?? []
            var ids = Set(files.filter { !$0.lastPathComponent.hasPrefix(".") && [MeetingArchive.sealedExtension, "json"].contains($0.pathExtension) }
                .map { $0.deletingPathExtension().lastPathComponent })
            if let only { ids.formIntersection(only) }
            var fresh: [String: Entry] = [:]
            for id in ids {
                // wie `loadAll`: ein vorhandenes `.sealed` gewinnt, ein nicht prüfbares lässt die ID ganz weg
                let sealed = archive.url(id)
                let file: URL, stamp: Stamp
                switch Self.stamp(sealed) {
                case .some(.some(let s)): (file, stamp) = (sealed, s)
                case .some(.none):
                    guard case .some(.some(let s)) = Self.stamp(archive.legacyURL(id)) else { continue }
                    (file, stamp) = (archive.legacyURL(id), s)
                case .none: continue
                }
                if var old = entries[id], old.file == file, old.stamp == stamp, old.meeting != nil || !old.readable {
                    counters.hits += 1
                    old.lastUse = tick
                    fresh[id] = old
                    continue
                }
                // stabil lesen: nur ein Stand, dessen Stempel vor und nach dem Lesen gleich ist, kommt in die Antwort
                guard let read = readStable(file, stamp: stamp) else { continue }
                fresh[id] = Entry(file: file, stamp: read.stamp, meeting: read.meeting, readable: read.meeting != nil, lastUse: tick)
            }
            let out = fresh.values.compactMap(\.meeting).sorted { $0.startedAt > $1.startedAt }
            entries = evicted(fresh)
            return out
        }
    }

    /// Liest `file`, bis der Stempel vor und nach dem Lesen übereinstimmt (höchstens dreimal). `nil` = Datei weg,
    /// nicht prüfbar oder ändert sich dauernd: für diesen Aufruf auslassen, nichts merken.
    private func readStable(_ file: URL, stamp: Stamp) -> (stamp: Stamp, meeting: Meeting?)? {
        var expected = stamp
        for _ in 0..<3 {
            counters.opened += 1
            let m = archive.read(file).flatMap { MeetingID.isSafe($0.id) ? $0 : nil }
            afterReadForTesting?(file)
            guard case .some(.some(let after)) = Self.stamp(file) else { return nil }
            if after == expected { return (after, m) }
            expected = after
        }
        return nil
    }

    /// Höchstens `cacheLimit` volle Meetings behalten: zuletzt genutzte zuerst, bei Gleichstand die neuesten
    private func evicted(_ all: [String: Entry]) -> [String: Entry] {
        let cached = all.filter { $0.value.meeting != nil }
        guard cached.count > cacheLimit else { return all }
        var out = all
        let order = cached.sorted { a, b in
            a.value.lastUse != b.value.lastUse ? a.value.lastUse > b.value.lastUse
                : (a.value.meeting?.startedAt ?? .distantPast) > (b.value.meeting?.startedAt ?? .distantPast)
        }
        for (id, _) in order.dropFirst(cacheLimit) { out[id]?.meeting = nil }
        return out
    }

    /// `.some(stamp)` = Datei da, `.some(nil)` = sicher nicht da (ENOENT), `nil` = Zustand nicht prüfbar
    static func stamp(_ url: URL) -> Stamp?? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return errno == ENOENT ? .some(nil) : nil }
        func ns(_ t: timespec) -> Int64 { Int64(t.tv_sec) * 1_000_000_000 + Int64(t.tv_nsec) }
        return .some(Stamp(dev: Int64(st.st_dev), ino: UInt64(st.st_ino), size: Int64(st.st_size),
                           mtime: ns(st.st_mtimespec), ctime: ns(st.st_ctimespec)))
    }
}
