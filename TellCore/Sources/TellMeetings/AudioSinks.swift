import Foundation
import TellCore

/// Ziel für 16-kHz-Mono-Samples einer Spur. Die Capture-Schicht kennt nur dieses Protokoll, nie Dateien.
public protocol TrackSink: AnyObject, Sendable {
    /// Vom Audio-Thread: nur anhängen. `t` = Meeting-Sekunde des ersten Samples (monotone Uhr).
    func append(_ samples: [Int16], t: Double)
    /// Die nächste Lieferung stammt von einer neuen Route, auch bei kurzem Abstand.
    func routeChanged()
}

public extension TrackSink {
    func routeChanged() {}
}

/// „Nur Text“-Modus: Audio liegt ausschließlich im RAM, in Blöcken von höchstens `blockSeconds`. `takeBlock()` gibt einen
/// vollen Block zur Erkennung heraus und überschreibt den Speicher sofort mit Nullen. Kein Dateisystem-Zugriff in diesem Typ.
public final class MemoryOnlyAudioBuffer: TrackSink, @unchecked Sendable {
    public static let rate = 16_000
    public let blockSeconds: Double
    private struct FrameRMSRing {
        private var storage: [Float] = []
        private var head = 0
        private(set) var count = 0

        mutating func append(_ value: Float) {
            if count == storage.count { grow() }
            storage[(head + count) % storage.count] = value
            count += 1
        }

        subscript(index: Int) -> Float {
            storage[(head + index) % storage.count]
        }

        mutating func removeFirst(_ n: Int) {
            let k = min(n, count)
            guard k > 0 else { return }
            for i in 0..<k { storage[(head + i) % storage.count] = 0 }
            head = (head + k) % storage.count
            count -= k
            if count == 0 { head = 0 }
        }

        mutating func removeAll(keepingCapacity: Bool) {
            for i in 0..<storage.count { storage[i] = 0 }
            head = 0
            count = 0
            if !keepingCapacity { storage.removeAll(keepingCapacity: false) }
        }

        private mutating func grow() {
            let newCap = max(256, storage.count * 2)
            var next = [Float](repeating: 0, count: newCap)
            for i in 0..<count { next[i] = storage[(head + i) % storage.count] }
            for i in 0..<storage.count { storage[i] = 0 }
            storage = next
            head = 0
        }
    }

    private let lock = NSLock()
    private var samples: [Int16] = []
    /// Laufend beim `append` nachgeführte 10-ms-Frame-RMS-Werte (synchron zu `samples[0..<(frameRMS.count * 160)]`)
    private var frameRMS = FrameRMSRing()
    private var startT: Double?
    private var newRoute = false
    public func routeChanged() { lock.withLock { newRoute = true } }
    /// Gesamtzahl je verworfener Samples (zum Prüfen, dass nichts liegen bleibt)
    public private(set) var discardedSamples = 0

    /// Zeitsprünge im Puffer (Gerätewechsel, P0 #2): ab `index` gehört das Audio zur Meeting-Sekunde `t`.
    /// Ohne sie würde Audio nach einer Lücke um die Lückenlänge zu früh gestempelt.
    private var breaks: [(index: Int, t: Double)] = []
    /// Ab dieser Abweichung zwischen gezählter und gemeldeter Zeit beginnt ein neuer Abschnitt (echte Lücke, kein Jitter)
    public static let breakThreshold = 0.5

    private let capacity: Int

    public init(blockSeconds: Double = 25, capacitySeconds: Double? = nil) {
        self.blockSeconds = blockSeconds
        capacity = Int(max(blockSeconds, capacitySeconds ?? 2 * blockSeconds) * Double(Self.rate))
    }

    /// Meeting-Sekunde direkt hinter dem letzten gepufferten Sample
    private var endT: Double? {
        guard let s = startT else { return nil }
        let base = breaks.last?.t ?? s, from = breaks.last?.index ?? 0
        return base + Double(samples.count - from) / Double(Self.rate)
    }

    public func append(_ s: [Int16], t: Double) {
        lock.lock(); defer { lock.unlock() }
        guard !s.isEmpty else { return }
        if startT == nil { startT = t }
        else if let e = endT, newRoute || t - e > Self.breakThreshold { breaks.append((samples.count, t)) }
        newRoute = false
        samples.append(contentsOf: s)
        if samples.count > capacity {
            let drop = samples.count - capacity
            // Nur tatsächlich verdrängtes Audio melden, keine Ausfallzeit zwischen Geräten.
            var from = startT ?? t, index = 0
            for b in breaks.prefix(while: { $0.index < drop }) {
                if b.index > index { evict(from: from, count: b.index - index) }
                from = b.t
                index = b.index
            }
            evict(from: from, count: drop - index)
            removeFront(drop)
        } else {
            syncFrameRMSTailLocked()
        }
    }

    /// Berechnet nur neu vervollständigte 10-ms-Frames (kein vollständiger Puffer-Scan).
    private func syncFrameRMSTailLocked() {
        let targetFrames = samples.count / PauseCutter.frame
        guard targetFrames > frameRMS.count else { return }
        samples.withUnsafeBufferPointer { buf in
            for f in frameRMS.count..<targetFrames {
                frameRMS.append(PauseCutter.rmsOfFrame(buf, offset: f * PauseCutter.frame))
            }
        }
    }

    /// Vorne `n` Samples überschreiben und entfernen; Startzeit, Zeitsprünge und Frame-RMS nachführen.
    private func removeFront(_ n: Int) {
        wipe(0..<n)
        samples.removeFirst(n)
        discardedSamples += n
        if samples.isEmpty {
            frameRMS.removeAll(keepingCapacity: true)
        } else if n % PauseCutter.frame == 0 {
            frameRMS.removeFirst(n / PauseCutter.frame)
            syncFrameRMSTailLocked()
        } else {
            frameRMS.removeAll(keepingCapacity: true)
            syncFrameRMSTailLocked()
        }
        guard let s = startT else { return }
        if samples.isEmpty { startT = nil; breaks = []; return }
        var start = s + Double(n) / Double(Self.rate)
        var rest: [(index: Int, t: Double)] = []
        for b in breaks {
            if b.index <= n { start = b.t + Double(n - b.index) / Double(Self.rate) } else { rest.append((b.index - n, b.t)) }
        }
        breaks = rest
        startT = start
    }

    /// Zeiträume, deren Audio verdrängt wurde, bevor die Erkennung es abholen konnte (für „Text fehlt von … bis …“).
    private var evictions: [(Double, Double)] = []
    private func evict(from: Double, count: Int) {
        let end = from + Double(count) / Double(Self.rate)
        if let last = evictions.last, abs(last.1 - from) < 1 / Double(Self.rate) {
            evictions[evictions.count - 1].1 = end
        } else {
            evictions.append((from, end))
        }
    }

    public func takeEvictions() -> [(t0: Double, t1: Double)] {
        lock.lock(); defer { lock.unlock() }
        let e = evictions.map { (t0: $0.0, t1: $0.1) }
        evictions.removeAll()
        return e
    }

    public var bufferedSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(samples.count) / Double(Self.rate)
    }

    /// Ein voller Block (oder mit `force` der Rest) zur Erkennung. Danach ist der RAM-Inhalt überschrieben und weg.
    /// Ein Block endet spätestens an einem Zeitsprung (nie Audio von vor und nach einem Gerätewechsel in einem Stück).
    public func takeBlock(force: Bool = false) -> (samples: [Int16], t: Double)? {
        lock.lock(); defer { lock.unlock() }
        let n = Int(blockSeconds * Double(Self.rate))
        guard let t = startT, !samples.isEmpty else { return nil }
        let run = breaks.first?.index ?? samples.count
        guard samples.count >= n || run < samples.count || force else { return nil }
        let take = min(n, run)
        let block = Array(samples[0..<take])
        removeFront(take)
        return (block, t)
    }

    /// Live-Transkript: `cut` sucht im gepufferten Audio einen Schnitt (Pause, siehe `PauseCutter`). Gibt das Audio bis
    /// dorthin heraus und überschreibt es sofort im RAM. nil = weiter sammeln. Vor einem Zeitsprung ist der Abschnitt
    /// abgeschlossen und wird auch ohne Pause herausgegeben.
    public func takeChunk(cut: ([Int16]) -> Int?) -> (samples: [Int16], t: Double)? {
        lock.lock(); defer { lock.unlock() }
        guard let t = startT, !samples.isEmpty else { return nil }
        let take: Int
        if let b = breaks.first?.index {
            take = min(cut(Array(samples[0..<b])) ?? b, b)
        } else {
            guard let n = cut(samples), n > 0 else { return nil }
            take = min(n, samples.count)
        }
        guard take > 0 else { return nil }
        let chunk = Array(samples[0..<take])
        removeFront(take)
        return (chunk, t)
    }

    /// Live-Transkript mit inkrementellem Frame-RMS: prüft `cutter` direkt auf dem beim `append` mitgeführten
    /// 10-ms-RMS-Ringpuffer ohne erneuten Sample-Scan und ohne `[Float]`-Allokation unter dem Lock.
    public func takeChunk(using cutter: PauseCutter) -> (samples: [Int16], t: Double)? {
        lock.lock(); defer { lock.unlock() }
        guard let t = startT, !samples.isEmpty else { return nil }
        let take: Int
        if let b = breaks.first?.index {
            let bFrames = min(frameRMS.count, b / PauseCutter.frame)
            let cutIndex = cutter.cut(frameCount: bFrames) { frameRMS[$0] }
            take = min(cutIndex ?? b, b)
        } else {
            guard let n = cutter.cut(frameCount: frameRMS.count, rmsAt: { frameRMS[$0] }), n > 0 else { return nil }
            take = min(n, samples.count)
        }
        guard take > 0 else { return nil }
        let chunk = Array(samples[0..<take])
        removeFront(take)
        return (chunk, t)
    }

    /// Kopie der aktuell zwischengespeicherten 10-ms-Frame-RMS-Werte (für Paritäts-Tests).
    func snapshotFrameRMS() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return (0..<frameRMS.count).map { frameRMS[$0] }
    }

    /// Alles sofort verwerfen (Stopp, Abbruch, Profilwechsel).
    public func purge() {
        lock.lock(); defer { lock.unlock() }
        wipe(0..<samples.count)
        discardedSamples += samples.count
        samples.removeAll(keepingCapacity: false)
        frameRMS.removeAll(keepingCapacity: false)
        startT = nil
        breaks = []
    }

    private func wipe(_ r: Range<Int>) {
        samples.withUnsafeMutableBufferPointer { p in for i in r { p[i] = 0 } }
    }
}

/// „Mit Audio“-Modus: schreibt über den bestehenden Crash-sicheren `RecordingSpool` (TellCore) auf die interne SSD.
/// Nur konstruierbar mit gültiger Einwilligung.
///
/// Die WAV-Datei ist lückenlos, die Aufnahme nicht: fällt ein Gerät aus, kommt eine Weile nichts an. Damit die
/// Nachtranskription die Meeting-Zeit exakt trifft, steht neben der Datei `<name>.timeline.json` (`AudioTimeline`):
/// je zusammenhängendem Abschnitt das erste Sample und seine Meeting-Sekunde `t`.
public final class ConsentAudioSink: TrackSink, @unchecked Sendable {
    public let spool: RecordingSpool
    public let consent: ConsentRecord
    /// Sidecar neben der WAV (überlebt Absturz und Umbenennen `.wav.part` → `.wav`)
    public let timelineURL: URL

    public enum Failure: Error { case noConsent }

    public init(directory: URL, consent: ConsentRecord) throws {
        guard consent.mode.keepsAudio, consent.isValid else { throw Failure.noConsent }
        self.consent = consent
        spool = try RecordingSpool(directory: directory)
        timelineURL = AudioTimeline.url(for: spool.partURL)
    }

    private let lock = NSLock()
    private var halted = false
    private var timelineFailed = false
    public var timelineWriteFailed: Bool { lock.withLock { timelineFailed } }
    private var newRoute = false
    public func routeChanged() { lock.withLock { newRoute = true } }
    /// an den Spool übergebene Samples (minus vom RAM-Deckel verworfene = Position in der Datei)
    private var appended = 0
    private var timeline = AudioTimeline(sections: [])
    /// Sidecar schreiben, nie auf dem Audio-Thread
    private let io = DispatchQueue(label: "tell.meetings.timeline", qos: .utility)

    /// Speicher fast voll (P0 #8): Audio ab jetzt verwerfen, bisherige Datei sauber abschließen. Text läuft weiter.
    public func haltWriting() {
        lock.withLock { halted = true }
        finalize()
    }
    public var isHalted: Bool { lock.withLock { halted } }

    public func append(_ samples: [Int16], t: Double) {
        guard !samples.isEmpty else { return }
        let changed: Bool = lock.withLock {
            guard !halted else { return false }
            let position = appended - spool.droppedSamples
            let isNew = timeline.begin(sample: position, t: t, newRoute: newRoute)
            newRoute = false
            spool.append(samples)
            appended += samples.count
            return isNew
        }
        if changed { io.async { [self] in writeTimeline() } }
    }

    /// Vor dem Ruhezustand die Zeitachse und offene PCM-Blöcke sichern, ohne den Spool zu schließen.
    public func checkpoint() {
        io.sync { writeTimeline() }
        spool.flushNow()
    }

    /// Datei abschließen und die Zeitachse synchron sichern (Stopp)
    @discardableResult
    public func finalize() -> URL? { finish().url }

    /// Auch ein nur teilweise geschriebenes WAV hat eine URL. Der Stopp braucht das ganze Ergebnis.
    public func finish() -> RecordingSpool.Finalized {
        let result = spool.finish()
        io.sync { writeTimeline() }
        return result
    }

    /// Verwerfen (Start gescheitert): Datei und Zeitachse weg
    public func discard() {
        spool.discard()
        io.sync { try? FileManager.default.removeItem(at: timelineURL) }
    }

    public var currentTimeline: AudioTimeline { lock.withLock { timeline } }

    private func writeTimeline() {
        let t = lock.withLock { timeline }
        guard !t.sections.isEmpty else { return }
        do {
            try JSONEncoder().encode(t).write(to: timelineURL, options: .atomic)
            lock.withLock { timelineFailed = false }
        } catch {
            lock.withLock { timelineFailed = true }
        }
    }
}

/// Zeitachse einer Spur-Datei: wo jeder zusammenhängende Abschnitt auf der Meeting-Uhr beginnt.
public struct AudioTimeline: Codable, Sendable, Equatable {
    public struct Section: Codable, Sendable, Equatable {
        /// erstes Sample des Abschnitts in der Datei
        public var sample: Int
        /// Meeting-Sekunde dieses Samples
        public var t: Double
        public init(sample: Int, t: Double) { self.sample = sample; self.t = t }
    }
    public var sections: [Section]
    public init(sections: [Section]) { self.sections = sections }

    public static let rate = 16_000.0
    /// weicht `t` mehr als das von der erwarteten Fortsetzung ab, beginnt ein neuer Abschnitt (Ausfall, Uhrdrift)
    public static let tolerance = 0.2

    /// Block bei `sample` mit Meeting-Sekunde `t` eintragen. true = neuer Abschnitt.
    @discardableResult
    public mutating func begin(sample: Int, t: Double, newRoute: Bool = false) -> Bool {
        if let last = sections.last {
            let expected = last.t + Double(sample - last.sample) / Self.rate
            if !newRoute && abs(expected - t) <= Self.tolerance { return false }
            // verworfener Block (RAM-Deckel): gleiche Position, neuer Zeitpunkt ersetzt den alten
            if last.sample == sample { sections[sections.count - 1].t = t; return true }
        }
        sections.append(Section(sample: sample, t: t))
        return true
    }

    /// `rec-….wav` oder `rec-….wav.part` → `rec-….timeline.json`
    public static func url(for wav: URL) -> URL {
        var name = wav.lastPathComponent
        for suffix in [".part", ".wav"] where name.hasSuffix(suffix) { name.removeLast(suffix.count) }
        return wav.deletingLastPathComponent().appendingPathComponent(name + ".timeline.json")
    }

    /// nil = kein Sidecar (Altdaten vor Welle 1b) oder unlesbar
    public static func read(for wav: URL) -> AudioTimeline? {
        guard let d = try? Data(contentsOf: url(for: wav)), let t = try? JSONDecoder().decode(AudioTimeline.self, from: d),
              !t.sections.isEmpty else { return nil }
        return t
    }
}

/// Eine Spur an zwei Senken („Mit Audio“: RAM-Puffer fürs Live-Transkript plus Spool auf der SSD).
public final class TeeSink: TrackSink, @unchecked Sendable {
    public let first: any TrackSink
    public let second: any TrackSink
    public init(_ first: any TrackSink, _ second: any TrackSink) { self.first = first; self.second = second }
    public func routeChanged() { first.routeChanged(); second.routeChanged() }
    public func append(_ samples: [Int16], t: Double) {
        first.append(samples, t: t)
        second.append(samples, t: t)
    }
}

/// Löschfrist für Einwilligungs-Audio je Profil. Protokoll ohne Inhalt („3 Audiodateien von Meeting X gelöscht“).
public enum AudioRetention {
    public struct Deletion: Sendable, Equatable {
        public var files: Int
        public var at: Date
        public var logLine: String
    }

    /// Löscht `.wav`/`.wav.part` unter `directory`, die älter als die Profilfrist sind.
    public static func sweep(directory: URL, profile: MeetingPrivacyProfile, meetingTitle: String, now: Date = Date()) -> Deletion {
        let fm = FileManager.default
        let limit = profile.capabilities.audioRetention
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var n = 0
        for f in files where f.lastPathComponent.hasSuffix(".wav") || f.lastPathComponent.hasSuffix(".wav.part") {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(m) >= limit, (try? fm.removeItem(at: f)) != nil {
                n += 1
                try? fm.removeItem(at: AudioTimeline.url(for: f))   // Zeitachse geht mit ihrer Datei
            }
        }
        let f = DateFormatter(); f.dateFormat = "HH:mm"; f.locale = Locale(identifier: "de_DE")
        return Deletion(files: n, at: now, logLine: "\(n) Audiodatei\(n == 1 ? "" : "en") von Meeting „\(meetingTitle)“ gelöscht \(f.string(from: now))")
    }
}

/// Formatwandlung der Capture-Spuren: beliebige Kanäle/Rate (Float32) → 16 kHz Mono Int16 für Parakeet.
public enum AudioConvert {
    /// Interleaved Float32 → Mono (Mittelwert der Kanäle).
    public static func downmix(interleaved: UnsafeBufferPointer<Float>, channels: Int) -> [Float] {
        guard channels > 1 else { return Array(interleaved) }
        let frames = interleaved.count / channels
        var out = [Float](repeating: 0, count: frames)
        for f in 0..<frames {
            var acc: Float = 0
            for c in 0..<channels { acc += interleaved[f * channels + c] }
            out[f] = acc / Float(channels)
        }
        return out
    }

    /// Lineare Interpolation auf `to` Hz. Für Sprache bis 8 kHz Bandbreite ausreichend; für 48 → 16 kHz vorher Mittelung
    /// über das Verhältnis (einfacher Tiefpass gegen Aliasing).
    public static func resample(_ x: [Float], from: Double, to: Double = 16_000) -> [Float] {
        guard !x.isEmpty, from > 0, from != to else { return x }
        let ratio = from / to
        let n = Int((Double(x.count) / ratio).rounded(.down))
        guard n > 0 else { return [] }
        var out = [Float](repeating: 0, count: n)
        let box = max(1, Int(ratio.rounded(.down)))
        for i in 0..<n {
            let pos = Double(i) * ratio
            if box > 1 {
                let s = Int(pos)
                let e = min(x.count, s + box)
                var acc: Float = 0
                for j in s..<e { acc += x[j] }
                out[i] = acc / Float(max(1, e - s))
            } else {
                let j = Int(pos)
                let frac = Float(pos - Double(j))
                let a = x[min(j, x.count - 1)], b = x[min(j + 1, x.count - 1)]
                out[i] = a + (b - a) * frac
            }
        }
        return out
    }

    public static func int16(_ x: [Float]) -> [Int16] {
        x.map { Int16(max(-1, min(1, $0)) * 32_767) }
    }
}
