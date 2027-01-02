import Foundation

/// Schreibt eine laufende Aufnahme abseits des Audio-Threads auf die interne SSD (`<home>/data/recordings`).
/// Datei `rec-….wav.part` mit WAV-Kopf; Puffer wird jede Sekunde geschrieben und alle 5 s auf die Platte gezwungen.
/// `finalize()` setzt die Kopf-Längen und benennt in `.wav` um, bevor irgendetwas verarbeitet wird.
public final class RecordingSpool: @unchecked Sendable {
    /// Ergebnis von `finish()`: die Datei und wie viele Samples nie auf die Platte kamen (Platte voll).
    public struct Finalized: Sendable, Equatable {
        public var url: URL?
        public var lostSamples: Int
        /// Datei steht und enthält die ganze Aufnahme (nur dann darf irgendwo „gesichert“ stehen)
        public var complete: Bool { url != nil && lostSamples == 0 }
        public init(url: URL?, lostSamples: Int) {
            self.url = url
            self.lostSamples = lostSamples
        }
    }

    /// Höchstens so viel ungeschriebenes Audio im RAM (60 s, knapp 2 MB). Bleibt die Platte voll, wird Neues
    /// verworfen und gezählt, statt den Speicher eines 8-GB-Macs zu füllen.
    public static let maxPendingSamples = 60 * 16_000
    /// so viele gescheiterte Schreibtakte in Folge gelten als dauerhaft (die Aufnahme sollte dann stoppen)
    public static let persistentFailureTicks = 3

    public let partURL: URL
    private let lock = NSLock()
    private var pending: [Int16] = []
    /// verworfen, weil der RAM-Deckel erreicht war (nur unter `lock`)
    private var dropped = 0
    /// Deckel für `pending` (Selftests setzen kleiner, vor dem ersten `append`)
    public var pendingCap = RecordingSpool.maxPendingSamples
    private var handle: FileHandle?
    private var written = 0
    private var failed = false
    private var failedTicks = 0
    /// ein `synchronize()` ist gescheitert: was davor stand, ist nicht sicher auf der Platte (ein späteres gelingendes
    /// Sync beweist das nicht mehr), `finish()` meldet dann nie „vollständig“
    private var syncFailed = false
    private var finished: Finalized?
    private var lastSync = Date()
    /// Schreiben auf die Platte (Selftests setzen einen Fehler wie ENOSPC ein, vor dem ersten `append`)
    public var writeChunk: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
    /// WAV-Kopf beim Abschließen schreiben (Selftests setzen einen Fehler wie EIO ein)
    public var writeHeader: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
    /// Auf die Platte zwingen (Selftests setzen einen Fehler wie EIO ein)
    public var synchronizeFile: (FileHandle) throws -> Void = { try $0.synchronize() }
    private let queue = DispatchQueue(label: "superwispr.spool", qos: .utility)
    private var timer: DispatchSourceTimer?
    private(set) var finalURL: URL?

    public init(directory: URL, date: Date = Date(), requireBackupExclusion: Bool = false) throws {
        try RecordingStore.ensureDir(directory, requireBackupExclusion: requireBackupExclusion)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        let stamp = f.string(from: date)
        // 12 Hex-Zeichen aus der UUID plus exklusives Anlegen (`O_EXCL`): zwei Aufnahmen in derselben Sekunde
        // (oder zwei Tell-Prozesse) überschreiben sich nie, bei Kollision wird neu gewürfelt
        var opened: (URL, Int32)?
        for _ in 0..<8 {
            let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
            let url = directory.appendingPathComponent("rec-\(stamp)-\(id).wav.part")
            let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
            if fd >= 0 { opened = (url, fd); break }
            if errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        guard let (url, fd) = opened else { throw CocoaError(.fileWriteFileExists) }
        partURL = url
        // Sperre, solange die Aufnahme läuft: ein zweiter Tell-Start (`recoverOrphans`) versiegelt oder löscht sie nie
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd); unlink(url.path)
            throw POSIXError(.EWOULDBLOCK)
        }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do { try h.write(contentsOf: WavWriter.data(samples: [])) } catch {
            try? h.close(); unlink(url.path)
            throw error
        }
        handle = h
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.flush(sync: false) }
        t.resume()
        timer = t
    }

    /// Vom Audio-Thread: nur anhängen, nie schreiben.
    public func append(_ samples: UnsafeBufferPointer<Int16>) {
        lock.lock(); keep(samples.count) { pending.append(contentsOf: samples) }; lock.unlock()
    }
    public func append(_ samples: [Int16]) {
        lock.lock(); keep(samples.count) { pending.append(contentsOf: samples) }; lock.unlock()
    }

    /// Unter `lock`: anhängen, solange der Deckel es erlaubt, sonst zählen
    private func keep(_ n: Int, _ add: () -> Void) {
        if pending.count + n <= pendingCap { add() } else { dropped += n }
    }

    private func flush(sync force: Bool) {
        lock.lock()
        let chunk = pending
        pending.removeAll(keepingCapacity: true)
        lock.unlock()
        guard let handle else { return }
        if !chunk.isEmpty {
            do {
                try chunk.withUnsafeBufferPointer { try writeChunk(handle, Data(buffer: $0)) }
                written += chunk.count
                failed = false
                failedTicks = 0
            } catch {
                // Platte voll o. ä.: nichts als geschrieben zählen, halb geschriebene Bytes abschneiden, Samples zurück
                // in den Puffer (nächster Takt versucht es erneut, `finalize` schließt mit dem ab, was wirklich steht)
                failed = true
                failedTicks += 1
                let end = UInt64(44 + written * 2)
                try? handle.truncate(atOffset: end)
                try? handle.seek(toOffset: end)
                lock.lock()
                // zurück an den Anfang; was über den Deckel ginge, fällt hinten weg (neueste zuerst verworfen)
                pending.insert(contentsOf: chunk, at: 0)
                if pending.count > pendingCap { dropped += pending.count - pendingCap; pending.removeLast(pending.count - pendingCap) }
                lock.unlock()
            }
        }
        if force || Date().timeIntervalSince(lastSync) >= 5 {
            do { try synchronizeFile(handle) } catch { syncFailed = true }
            lastSync = Date()
        }
    }

    public var sampleCount: Int { queue.sync { written } + lock.withLock { pending.count } }
    /// Samples, die wirklich in der Datei stehen
    public var writtenSamples: Int { queue.sync { written } }
    /// Der letzte Schreibversuch ist gescheitert (Platte voll): die Datei ist kürzer als die Aufnahme
    public var writeFailed: Bool { queue.sync { failed } }
    /// Platte bleibt voll (mehrere Takte in Folge) oder der RAM-Deckel hat schon Audio verworfen: Aufnahme stoppen
    public var persistentlyFailing: Bool { queue.sync { failedTicks >= Self.persistentFailureTicks } || lock.withLock { dropped > 0 } }
    /// ungeschriebene Samples im RAM (höchstens `maxPendingSamples`)
    public var pendingSamples: Int { lock.withLock { pending.count } }
    /// wegen des RAM-Deckels verworfene Samples
    public var droppedSamples: Int { lock.withLock { dropped } }

    /// Jetzt schreiben (sonst jede Sekunde vom Timer)
    public func flushNow() { queue.sync { flush(sync: true) } }

    /// Rest schreiben, Kopf setzen, in `.wav` umbenennen. Idempotent. Die Datei wird auch bei Platte voll abgeschlossen
    /// (sie rettet, was steht); ob sie vollständig ist, sagt `finish()`.
    @discardableResult
    public func finalize() -> URL? { finish().url }

    /// Wie `finalize()`, mit ehrlichem Ergebnis: Samples, die nicht mehr auf die Platte kamen, gelten als verloren.
    public func finish() -> Finalized {
        queue.sync {
            if let finished { return finished }
            timer?.cancel(); timer = nil
            flush(sync: false)
            // genau ein geprüftes Sync; scheitert es oder schon ein früheres Sync, bleibt die `.part` liegen (der Start
            // rettet sie) statt einer kaputten `.wav`
            var synced = handle != nil && !syncFailed
            if let handle {
                do { try synchronizeFile(handle) } catch { synced = false }
            }
            let lost = lock.withLock { () -> Int in
                let n = pending.count + dropped
                pending.removeAll()
                return n
            }
            // erst versiegeln, dann schließen: die Sperre hält, bis die `.wav` steht (kein zweiter Start dazwischen)
            let url = synced ? try? RecordingStore.sealPart(partURL, writeHeader: writeHeader) : nil
            try? handle?.close()
            handle = nil
            finalURL = url
            let r = Finalized(url: url, lostSamples: lost)
            finished = r
            return r
        }
    }

    /// Selftests: Absturz nachstellen. Takt und Datei schließen (Sperre fällt wie beim echten Prozessende), nichts
    /// versiegeln; die `.part` bleibt für `recoverOrphans` liegen.
    public func simulateCrash() {
        queue.sync {
            timer?.cancel(); timer = nil
            flush(sync: true)
            try? handle?.close(); handle = nil
            finished = Finalized(url: nil, lostSamples: 0)
        }
    }

    /// Verwerfen (z. B. Esc nach < 3 s).
    public func discard() {
        queue.sync {
            timer?.cancel(); timer = nil
            lock.withLock { pending.removeAll() }
            try? handle?.close(); handle = nil
            try? FileManager.default.removeItem(at: partURL)
            if let finalURL { try? FileManager.default.removeItem(at: finalURL) }
        }
    }
}

/// Nur erledigte Aufnahmen laufen ab. Eine offene WAV kann die einzige Kopie sein.
public enum RecordingStore {
    public static var dir: URL { TellHome.url.appendingPathComponent("data/recordings", isDirectory: true) }
    public static let keepDoneNewest = 5
    public static let maxAge: TimeInterval = 7 * 24 * 3600
    public static let keepAbortedAbove: TimeInterval = 3

    public struct Recording: Identifiable, Equatable, Sendable {
        public var url: URL
        public var date: Date
        public var seconds: Double
        public var done: Bool
        public var id: String { url.lastPathComponent }
        public init(url: URL, date: Date, seconds: Double, done: Bool) { self.url = url; self.date = date; self.seconds = seconds; self.done = done }
    }

    /// Normale Aufnahmen gehen vor: Dort ist die Backup-Kennung ein Versuch. `requireBackupExclusion` wirft ohne sie.
    public static func ensureDir(_ d: URL, requireBackupExclusion: Bool = false) throws {
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(d.path, 0o700)
        if requireBackupExclusion { try BackupExclusion.require(on: d) } else { BackupExclusion.apply(to: d) }
    }

    /// Kopf an die Dateigröße anpassen und `.wav.part` -> `.wav`. nil = Kopf, Sync oder Schließen gescheitert; die
    /// `.part` bleibt dann unverändert liegen.
    public static func finalizePart(_ part: URL) -> URL? { try? sealPart(part) }

    /// Wie `finalizePart`, wirft aber: umbenannt wird erst, wenn Kopf, `synchronize()` und `close()` bestätigt sind.
    static func sealPart(_ part: URL, writeHeader: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }) throws -> URL {
        let h = try FileHandle(forUpdating: part)
        do {
            let end = try h.seekToEnd()
            let dataBytes = (end > 44 ? end - 44 : 0) & ~1
            // RIFF-Längen sind 32 Bit: eine übergroße Teildatei darf den Start-Rettungspfad nie abstürzen lassen,
            // sie bleibt dann unverändert als `.part` liegen
            guard dataBytes <= UInt64(UInt32.max - 36) else { throw CocoaError(.fileReadTooLarge) }
            for (value, offset) in [(UInt32(36 + dataBytes), UInt64(4)), (UInt32(dataBytes), UInt64(40))] {
                var x = value.littleEndian
                try h.seek(toOffset: offset)
                try writeHeader(h, Data(bytes: &x, count: 4))
            }
            try h.synchronize()
        } catch {
            try? h.close()
            throw error
        }
        try h.close()
        let wav = try moveExclusive(part, to: part.deletingPathExtension())   // rec-….wav
        chmod(wav.path, 0o600)
        return wav
    }

    /// Umbenennen ohne Überschreiben (`RENAME_EXCL`): steht das Ziel schon, bekommt die neue Datei `-2`, `-3`, …,
    /// damit keine der beiden Aufnahmen verloren geht.
    static func moveExclusive(_ src: URL, to dst: URL) throws -> URL {
        let dir = dst.deletingLastPathComponent(), ext = dst.pathExtension
        let base = dst.deletingPathExtension().lastPathComponent
        for n in 1...1_000 {
            let target = n == 1 ? dst : dir.appendingPathComponent("\(base)-\(n).\(ext)")
            if renamex_np(src.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            if errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// Nach einem Absturz liegengebliebene Spools fertigstellen; gibt die geretteten Dateien zurück.
    public static func recoverOrphans(in d: URL = dir) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasSuffix(".wav.part") }.compactMap { part in
            let fd = open(part.path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            // läuft die Aufnahme noch (dieser oder ein zweiter Tell-Prozess hält die Sperre): nicht anfassen
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
            // gelöscht wird nur eine nachweislich leere Datei; scheitert das Lesen der Größe, bleibt sie liegen
            var st = stat()
            guard fstat(fd, &st) == 0 else { return nil }
            if st.st_size <= 44 { try? FileManager.default.removeItem(at: part); return nil }
            return finalizePart(part)
        }
    }

    /// Menü „Aufnahmen retten“: alle nicht zugestellten (nie nach Anzahl gekürzt, sie sind die Rettung), dahinter die
    /// neuesten `doneLimit` eingefügten.
    public static func menuList(_ recs: [Recording], doneLimit: Int = 5) -> [Recording] {
        recs.filter { !$0.done } + recs.filter(\.done).prefix(doneLimit)
    }

    /// „Letzte Aufnahme erneut umwandeln“: die neueste nicht zugestellte, sonst die neueste überhaupt
    public static func retranscribeCandidate(_ recs: [Recording]) -> Recording? {
        recs.first { !$0.done } ?? recs.first
    }

    public static func list(in d: URL = dir) -> [Recording] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: d, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey])) ?? []
        // unlesbare Größe oder unlesbares Datum: auslassen statt „0 s“ oder „uralt“ anzunehmen (sonst löschte
        // `prune` eine womöglich wichtige Aufnahme); die Datei bleibt unangetastet liegen
        return files.filter { $0.pathExtension == "wav" }.compactMap { u -> Recording? in
            guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .creationDateKey]),
                  let size = v.fileSize, let date = v.creationDate else { return nil }
            let bytes = max(0, size - 44)
            return Recording(url: u, date: date, seconds: Double(bytes / 2) / 16_000,
                             done: u.lastPathComponent.hasSuffix(".done.wav"))
        }.sorted { $0.date == $1.date ? $0.url.lastPathComponent > $1.url.lastPathComponent : $0.date > $1.date }
    }

    /// Text wurde erfolgreich eingefügt: markieren (Umbenennen), gelöscht wird später beim Aufräumen.
    @discardableResult
    public static func markDone(_ url: URL) -> URL {
        guard !url.lastPathComponent.hasSuffix(".done.wav") else { return url }
        let done = url.deletingPathExtension().appendingPathExtension("done.wav")
        do { try FileManager.default.moveItem(at: url, to: done); return done } catch { return url }
    }

    /// Welche Dateien weg dürfen (rein, testbar).
    public static func toDelete(_ recs: [Recording], now: Date = Date()) -> [Recording] {
        recs.enumerated().compactMap { index, recording in
            guard recording.done else { return nil }
            return index >= keepDoneNewest || now.timeIntervalSince(recording.date) > maxAge ? recording : nil
        }
    }

    /// Den Bestand fürs Menü direkt weitergeben, ohne den Ordner ein zweites Mal zu lesen.
    @discardableResult
    public static func prune(in d: URL = dir, now: Date = Date()) -> [Recording] {
        let records = list(in: d)
        let expired = toDelete(records, now: now)
        guard !expired.isEmpty else { return records }
        var removed = Set<URL>()
        for r in expired {
            do {
                try FileManager.default.removeItem(at: r.url)
                removed.insert(r.url)
            } catch { continue }
        }
        return records.filter { !removed.contains($0.url) }
    }

    public static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s >= 60 ? String(format: "%d:%02d min", s / 60, s % 60) : "\(s) s"
    }
}

/// Grenzen einer Aufnahme: ein vergessenes Toggle wächst sonst ewig (RAM + Spool), und der Daemon-Rückfall nimmt
/// höchstens 30 min. Bei 25 min oder knapper Platte wird gestoppt und umgewandelt, was da ist.
public enum RecordingLimits {
    public static let maxSeconds: TimeInterval = 25 * 60
    public static let minFreeBytes: Int64 = 500 * 1024 * 1024

    public static func stopReason(elapsed: TimeInterval, freeBytes: Int64) -> String? {
        if elapsed >= maxSeconds { return "25 min erreicht" }
        if freeBytes < minFreeBytes { return "Platte fast voll" }
        return nil
    }

    public static func freeBytes(at url: URL = TellHome.url) -> Int64 {
        let available = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        return freeBytes(available: available) {
            try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        }
    }

    static func freeBytes(available: Int?, important: () -> Int64?) -> Int64 {
        if let available, available >= minFreeBytes { return Int64(available) }
        if let reclaimable = important(), reclaimable > 0 { return reclaimable }
        return Int64(available ?? Int.max)
    }
}
