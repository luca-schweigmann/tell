@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os
import TellCore

/// Ein langlebiges Mikrofon-Objekt für alle Diktate (ersetzt den Recorder pro Diktat).
/// - liefert 16 kHz mono Int16, egal welches Eingabeformat; wechselt das Format mitten in der Aufnahme
///   (Gerätewechsel, Rate/Format des Geräts), wird der alte Konverter geleert und ein neuer gebaut,
///   es geht nichts verloren
/// - Ringpuffer der letzten 1 s: läuft die Engine schon (Vorpuffer), beginnt das Diktat 300 ms vor dem Tastendruck.
///   Im Leerlauf nur Roh-Kopie (mono Float32, Hardware-Rate, fest vorbelegt): kein Konverter, keine Allokation je
///   Callback; umgerechnet wird einmal beim Tastendruck, nur der 300-ms-Schnitt
/// - schreibt jede Aufnahme parallel in einen Spool auf der SSD (siehe RecordingSpool), keine Höchstdauer
final class AudioCapture: NSObject, @unchecked Sendable {
    enum PreRoll: String, CaseIterable, Identifiable, Sendable {
        case off, warm, always
        var id: String { rawValue }
        var title: String {
            switch self {
            case .off: return "Aus"
            case .warm: return "1 min am Netzteil"
            case .always: return "Immer"
            }
        }
    }

    static let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    static let preRollMs = 300
    /// Nachlauf nach dem Loslassen (35 ms reichen für Endkonsonanten, jede ms zählt bis zum Einfügen)
    static let tailMs = 35

    private let lock = NSLock()
    /// laufender AUHAL-Eingang (nil = keiner)
    private var unit: Active?
    private let controlQueue = DispatchQueue(label: "superwispr.capture")
    private var converter: AVAudioConverter?
    /// Roh-Ring (Leerlauf und Aufnahme): mono Float32 in Hardware-Rate, 1 s, neu nur bei Ratenwechsel
    private var raw = RawRing()
    #if DEBUG
    /// Selftest: AVAudioConverter-Läufe im Aufnahme-Pfad bzw. für den Vorpuffer-Schnitt (im Leerlauf bleiben beide 0)
    private var liveConversions = 0
    private var preRollConversions = 0
    #endif
    private var recording = false
    private var samples: [Int16] = []
    private var spool: RecordingSpool?
    private var coldStartAt: UInt64?
    private var blocks = BlockSizes()
    /// jede Aufnahme hat eine Generation; startet eine neue während des Nachlaufs der alten, wird die alte geparkt
    private var generation = 0
    private var parked: [Int: [Int16]] = [:]
    #if DEBUG || TELL_DEV
    /// nur Selftest und Tempo-Messung: so tun, als liefe die Engine schon (ohne Mikrofon)
    var simulateRunning = false
    #endif
    #if DEBUG
    /// nur Selftest: statt einer echten Engine (zählt Neuaufbauten)
    var buildOverride: (() throws -> Void)?
    #endif
    /// Gerät, auf dem die laufende Engine aufnimmt (nil = keine Engine)
    private var _activeDevice: AudioDevices.Device?
    var activeDevice: AudioDevices.Device? { lock.withLock { _activeDevice } }
    /// Gewähltes Gerät kam während einer Aufnahme zurück: nach der Aufnahme umschalten, nicht mittendrin
    private var switchAfterRecording = false
    /// Gerät gewechselt (für die Statuszeile)
    var onDeviceChange: (@Sendable () -> Void)?

    /// Bündelt Pegel und Spitzenwert auf 30 Hz: `level` ist der neueste Wert, `peak` das Maximum seit dem letzten
    /// Update, damit der Watchdog auch einen kurzen Ausschlag zwischen zwei Ticks nie verliert.
    struct LevelBatch: Sendable {
        static let minInterval: Double = 1.0 / 30.0
        private var pendingLevel: Float?
        private var pendingPeak: Int16 = -1
        private var lastEmit: Double = -.infinity

        init() {}

        mutating func record(level: Float, peak: Int16, now: Double) -> (level: Float, peak: Int16)? {
            pendingLevel = level
            if peak > pendingPeak { pendingPeak = peak }
            guard now - lastEmit >= Self.minInterval, let level = pendingLevel else { return nil }
            let frame = (level: level, peak: max(0, pendingPeak))
            pendingLevel = nil
            pendingPeak = -1
            lastEmit = now
            return frame
        }

        mutating func reset() {
            pendingLevel = nil
            pendingPeak = -1
            lastEmit = -.infinity
        }
    }

    private struct MeterState: Sendable {
        var onMeter: (@Sendable (_ level: Float, _ peak: Int16) -> Void)? = nil
        var batch = LevelBatch()
    }
    private let meterLock = OSAllocatedUnfairLock(initialState: MeterState())
    private let meterClock: @Sendable () -> Double

    override convenience init() { self.init(observeDevices: true) }

    /// Synthetische Puffer ohne Beobachter für echte Geräte prüfen. `now` ist nur für Tests austauschbar.
    init(observeDevices: Bool, now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        meterClock = now
        super.init()
        if observeDevices { AudioDevices.observe(queue: controlQueue) { [weak self] in self?.devicesChanged() } }
    }

    deinit { teardown() }

    /// Gebündelter Pegel 0…1 und Spitzenwert (Int16-Betrag) während einer Aufnahme, höchstens alle 33 ms:
    /// `level` für Waveform und Mikrofontest, `peak` als Maximum seit dem letzten Update für `AudioWatchdog`.
    /// Die Callbacks werden lock-geschützt gespeichert und nie unter dem Lock aufgerufen.
    var onMeter: (@Sendable (_ level: Float, _ peak: Int16) -> Void)? {
        get { meterLock.withLock { $0.onMeter } }
        set { meterLock.withLock { $0.onMeter = newValue } }
    }
    /// Eingang weg (kein Gerät mehr): Aufnahme stoppen und verarbeiten, was da ist
    var onInputLost: (@Sendable () -> Void)?
    /// Kaltstart: ms vom Tastendruck bis zum ersten Puffer
    var onColdStart: (@Sendable (Double) -> Void)?
    /// Ende einer Aufnahme mit ungleichen Blöcken: nur Anzahl und Größen, nie Ton
    var onUnevenBlocks: (@Sendable (BlockSizes) -> Void)?
    /// Nach Geräte-/Formatwechsel ohne laufende Aufnahme: weiter warm halten? (nein bei Bluetooth / Vorpuffer aus)
    var stayWarm: (@Sendable () -> Bool)?

    var isRunning: Bool { lock.withLock { unit != nil } }
    /// Liefert der Eingang Puffer (echte Engine oder Selftest-Simulation)? Entscheidet über Nachlauf und Vorpuffer.
    private var engineRunningLocked: Bool {
        #if DEBUG || TELL_DEV
        if simulateRunning { return true }
        #endif
        return unit != nil
    }
    private var engineLive: Bool { lock.withLock { engineRunningLocked } }
    var isRecording: Bool { lock.withLock { recording } }
    /// Wie viel Vorpuffer gerade bereitliegt (ms)
    var availablePreRollMs: Int { lock.withLock { raw.milliseconds } }
    #if DEBUG
    /// Selftest: wie oft AVAudioConverter lief (Aufnahme-Puffer, Vorpuffer-Schnitte beim Start)
    var conversionCounts: (live: Int, preRoll: Int) { lock.withLock { (liveConversions, preRollConversions) } }
    #endif

    /// Wie ungleich liefert das Mikrofon in der Praxis? Am Studio hängt weder ein internes noch ein Bluetooth-Mikrofon.
    struct BlockSizes: Equatable, Sendable {
        private(set) var count = 0, changes = 0, smallest = 0, largest = 0
        private var last = 0
        var transport = AudioDevices.Transport.unknown

        mutating func add(_ frames: Int) {
            if count > 0, frames != last { changes += 1 }
            smallest = count == 0 ? frames : min(smallest, frames)
            largest = max(largest, frames)
            count += 1; last = frames
        }
    }

    enum CaptureError: Error, LocalizedError {
        case noInput
        var errorDescription: String? { "Kein Mikrofon-Eingang" }
    }

    // MARK: Aufnahme

    /// Startet ein Diktat. Läuft die Engine schon und ist `usePreRoll` an, werden die letzten 300 ms vorangestellt;
    /// sonst Kaltstart (Latenz Tastendruck -> erster Puffer geht an `onColdStart`).
    @discardableResult
    func begin(spool: RecordingSpool?, keyDown: UInt64 = mach_absolute_time(), usePreRoll: Bool,
               startEngine: Bool = true) throws -> Int {
        lock.lock()
        if recording {
            // Vorgänger steckt noch im Nachlauf: sein Konverter-Filterrest (≈ 15 ms Endkonsonant) gehört ihm, nicht
            // der neuen Aufnahme. Erst leeren und anhängen (Samples und Spool), dann parken; die neue startet frisch.
            if let c = converter {
                let rest = Self.drain(c)
                converter = nil
                if !rest.isEmpty { samples.append(contentsOf: rest); self.spool?.append(rest) }
            }
            parked[generation] = samples
        } else { converter?.reset() }                   // kein Filter-Rest der letzten Aufnahme in der neuen
        generation += 1
        samples = []
        blocks = BlockSizes()
        self.spool = spool
        recording = true
        var pre = 0
        let running = engineRunningLocked
        if running && usePreRoll {
            let p = preRollSlice()
            samples.append(contentsOf: p)
            spool?.append(p)
            pre = p.count
        } else if !running {
            coldStartAt = keyDown
        }
        // Der Vorlauf gehört genau einer Aufnahme. Auch den Filtervorlauf (20 ms)
        // nie beim nächsten Tastendruck wiederverwenden, selbst nach Abbruch.
        raw.clear()
        meterLock.withLock { $0.batch.reset() }
        lock.unlock()
        if startEngine {
            // auch wenn die Engine eben noch lief: ein Gerätewechsel im Leerlauf kann sie gerade abgebaut haben
            do { try ensureEngine() } catch {
                lock.withLock { recording = false; self.spool = nil; coldStartAt = nil }
                throw error
            }
        }
        return pre
    }

    /// Hängt einen erst nach der schnellen Passwortfeld-Prüfung angelegten Spool an die laufende Aufnahme und schreibt
    /// die bis dahin nur im RAM gepufferten Samples hinein. Ist die Aufnahme schon vorbei oder eine andere Generation
    /// aktiv, wird nichts angehängt (false).
    @discardableResult
    func attachSpool(_ spool: RecordingSpool, generation explicitGen: Int? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let gen = explicitGen ?? generation
        guard recording, gen == generation, self.spool == nil else { return false }
        self.spool = spool
        let buffered = samples
        if !buffered.isEmpty { spool.append(buffered) }
        return true
    }

    /// Trennt den Spool vor einem sicheren Verwerfen (Passwortfeld erkannt): keine weiteren Samples mehr hinein,
    /// der Aufrufer löscht die Datei. Falsche Generation -> nil.
    func detachSpool(generation explicitGen: Int? = nil) -> RecordingSpool? {
        lock.lock(); defer { lock.unlock() }
        let gen = explicitGen ?? generation
        guard gen == generation else { return nil }
        let old = spool
        spool = nil
        return old
    }

    /// Beendet das Diktat nach ~35 ms Nachlauf und gibt alle Samples zurück (Spool ist dann vollständig gefüttert).
    /// `generation`: die beim Start gemerkte Aufnahme (`recordingGeneration`). Ohne sie gilt die gerade laufende; eine
    /// verspätete Stopp-Aufgabe würde dann das Audio der nächsten Aufnahme nehmen.
    func end(tailMs: Int = AudioCapture.tailMs, generation explicitGen: Int? = nil) async -> [Int16] {
        let gen = explicitGen ?? lock.withLock { generation }
        if tailMs > 0, engineLive { try? await Task.sleep(for: .milliseconds(tailMs)) }
        return take(gen)
    }

    /// Wie `end`, aber ohne Nachlauf, wenn hinter dem Sprechende schon 250 ms Stille liegen (Hebel 3, `needsTail`):
    /// Dann erkennt der reguläre Durchgang am festen Schnitt, der Nachlauf läge dahinter. Gibt Samples und Nachlauf.
    /// `streaming`: langes Diktat mit laufendem Streaming-Turbo; der Rest endet dann bei Stille am festen Schnitt
    /// (Sprechende + 250 ms), der Nachlauf läge dahinter (`StreamTurbo.needsTail`).
    func endAdaptive(tailMs: Int = AudioCapture.tailMs, streaming: Bool = false,
                     profile: SpeculationProfile = .standard,
                     generation explicitGen: Int? = nil,
                     observed: (activity: SpeechActivity, fed: Int)? = nil,
                     keyUp: TimeInterval = ProcessInfo.processInfo.systemUptime) async -> (samples: [Int16], tailMs: Int) {
        let gen = explicitGen ?? lock.withLock { generation }
        var tail = tailMs
        if tail > 0, SpeechActivity.adaptiveTailEnabled {
            // Alltagsdiktate bis 25 s ganz, lange (Streaming) nur die letzten ~30 s, rahmengenau ab Aufnahmebeginn:
            // eine Kopie unter dem Lock, gerechnet wird außerhalb
            let (recent, total) = lock.withLock { () -> ([Int16], Int) in
                guard gen == generation, recording else { return ([], 0) }
                if samples.count <= SpeculationPolicy.maxSamples { return (samples, samples.count) }
                guard streaming else { return ([], samples.count) }
                return (Array(samples[StreamTurbo.alignedSuffixStart(count: samples.count)...]), samples.count)
            }
            if !recent.isEmpty, total <= SpeculationPolicy.maxSamples {
                var activity = observed?.activity ?? SpeechActivity()
                let fed = observed?.fed ?? 0
                if fed <= total {
                    activity.append(recent[fed...])
                    if SpeculationPolicy.finalCut(activity, profile: profile) != nil { tail = 0 }
                }
            } else if !recent.isEmpty, SpeechActivity(recent).cut() != nil {
                tail = 0 // Streaming verwendet unabhängig vom Backend 250 ms.
            }
        }
        // enge Toleranz: der Standard-Timer schlägt 5–10 ms zu spät an (gemessen 41–45 ms statt 35 ms)
        let live = lock.withLock { generation == gen && recording && (engineRunningLocked) }
        tail = live ? AudioStop.remainingMilliseconds(tail: tail, keyUp: keyUp, now: ProcessInfo.processInfo.systemUptime) : 0
        if tail > 0 { try? await Task.sleep(for: .milliseconds(tail), tolerance: StreamTurbo.tailTolerance) }
        return (take(gen), tail)
    }

    /// Generation der laufenden Aufnahme (nil = keine). Für Leser, die während der Aufnahme mitlesen.
    var recordingGeneration: Int? { lock.withLock { recording ? generation : nil } }

    /// Sekunden der laufenden Aufnahme: dieselbe Uhr wie die Wortzeiten der Erkennung (App-Shot-Verweise)
    var recordedSeconds: Double { lock.withLock { recording ? Double(samples.count) / 16_000 : 0 } }

    /// Nur lesen: Samples der laufenden Aufnahme ab `offset` (gleiche Indizes wie das Ergebnis von `end()`, nur
    /// angehängt, nie umsortiert). `generation` gesetzt und inzwischen eine andere Aufnahme -> leer.
    func snapshotSamples(from offset: Int = 0, generation gen: Int? = nil) -> [Int16] {
        snapshotSamples(in: offset..<Int.max, generation: gen)
    }

    /// Exakter Ausschnitt `[range.lowerBound, range.upperBound)` unter demselben Lock. Kopiert nur den angefragten
    /// Bereich (z. B. das 100-ms-Delta ab `fed` oder das Streaming-Fenster ohne überstehenden Rest).
    func snapshotSamples(in range: Range<Int>, generation gen: Int? = nil) -> [Int16] {
        lock.lock(); defer { lock.unlock() }
        guard recording, gen == nil || gen == generation else { return [] }
        let lo = max(0, range.lowerBound), hi = min(samples.count, range.upperBound)
        guard lo < hi else { return [] }
        return Array(samples[lo..<hi])
    }

    /// Grenze der freiwilligen Sprachprobe im laufenden Mikrofontest. Kein Vorlauf, kein Rest des
    /// Konverters vom Pegeltest. Weder eine neue Aufnahme noch einen SSD-Spool anfassen.
    func meterBoundary(generation id: Int, discard: Bool) -> [Int16]? {
        lock.withLock {
            guard recording, generation == id, spool == nil else { return nil }
            if !discard, let converter { samples.append(contentsOf: Self.drain(converter)) }
            converter = nil
            raw.clear()
            let audio = discard ? [] : samples
            samples = []
            return audio
        }
    }

    /// Nur lesen: Anzahl der bereits aufgenommenen Samples (ohne Audio zu kopieren), z. B. für die
    /// Mindestlängen-Prüfung vor einem Streaming-Snapshot.
    func sampleCount(generation gen: Int? = nil) -> Int {
        lock.withLock { recording && (gen == nil || gen == generation) ? samples.count : 0 }
    }

    /// Sofort beenden (Esc, Abbruch).
    func cancel() -> [Int16] { takeDetailed(lock.withLock { generation }).samples }

    /// Aufnahme für das Beenden sichern, ohne sie zu verwerfen: liefert alle Samples und ob sie schon in einem
    /// anhängenden Spool stecken. Der Aufrufer schließt/finalisiert den Spool bzw. schreibt die Samples in einen
    /// Rettungs-Spool. `cancel()` bleibt ausschließlich für gewollte Abbrüche (Esc, Mikrofontest).
    func finishForRecovery(generation explicitGen: Int? = nil) -> (samples: [Int16], spooled: Bool) {
        let gen = explicitGen ?? lock.withLock { generation }
        return takeDetailed(gen)
    }

    private func take(_ gen: Int) -> [Int16] { takeDetailed(gen).samples }

    private func takeDetailed(_ gen: Int) -> (samples: [Int16], spooled: Bool) {
        lock.lock()
        if gen != generation {
            let out = parked.removeValue(forKey: gen) ?? []   // inzwischen läuft schon die nächste
            lock.unlock()
            return (out, false)
        }
        recording = false
        let hadSpool = spool != nil
        // Filter-Rest des Konverters (≈ 15 ms Endkonsonant) gehört noch zu dieser Aufnahme: leeren, anhängen, verwerfen.
        // Im Leerlauf rechnet kein Konverter mehr mit, die nächste Aufnahme beginnt mit einem frischen.
        if let c = converter {
            let rest = Self.drain(c)
            converter = nil
            if !rest.isEmpty { samples.append(contentsOf: rest); spool?.append(rest) }
        }
        spool = nil
        coldStartAt = nil
        if blocks.changes > 0, let onUnevenBlocks {
            blocks.transport = _activeDevice?.transport ?? .unknown
            let report = blocks
            controlQueue.async { onUnevenBlocks(report) }   // schreibt auf die Platte, nicht unter dem Lock
        }
        let out = samples
        samples = []
        let bluetooth = _activeDevice?.bluetooth == true
        if switchAfterRecording {
            switchAfterRecording = false
            controlQueue.async { [weak self] in self?.devicesChanged() }
        }
        lock.unlock()
        // Nach dem letzten take(gen) Bluetooth/AirPods sofort asynchron freigeben: kein unnötiges HFP-Halten.
        if Self.shouldReleaseBluetoothAfterTake(bluetooth: bluetooth) {
            controlQueue.async { [weak self] in
                guard let self, !self.isRecording else { return }
                self.teardown()
            }
        }
        return (out, hadSpool)
    }

    nonisolated static func shouldReleaseBluetoothAfterTake(bluetooth: Bool) -> Bool { bluetooth }

    /// Pegel für die Waveform, wahrgenommen statt linear: −46 dB (Raumrauschen) → 0, −10 dB (nah und laut) → 1,
    /// leicht angehoben (^0,82). Zurückgelehnt am RØDE PodMic (−34 … −24 dB) gibt das lebendige 35–75 %-Balken.
    static func perceptualLevel(rms: Float) -> Float {
        let db = 20 * log10(max(rms, 1e-5))
        let norm = max(0, min(1, (db + 46) / 36))
        return pow(norm, 0.82)
    }

    // MARK: Puffer verarbeiten (Audio-Thread, im Test direkt aufrufbar)

    func ingest(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        guard recording else {
            // Nur Ton aus dem Leerlauf gehört zum nächsten Satz. Während der Aufnahme
            // reicht der Live-Konverter, auch wenn eine neue Aufnahme den Nachlauf ablöst.
            raw.append(buffer)
            lock.unlock()
            return
        }
        var level: Float = -1
        var peak: Int16 = -1
        var cold: Double?
        do {   // Aufnahme: in 16 kHz Int16 umrechnen, Pegel/Spitze für Waveform und Watchdog
            blocks.add(Int(buffer.frameLength))
            let converted = convert(buffer)
            samples.append(contentsOf: converted)
            spool?.append(converted)
            if !converted.isEmpty {
                var sum: Float = 0
                var m: Int32 = 0
                for s in converted {
                    let f = Float(s) / 32768; sum += f * f
                    let a = abs(Int32(s)); if a > m { m = a }
                }
                level = Self.perceptualLevel(rms: (sum / Float(converted.count)).squareRoot())
                peak = Int16(min(m, Int32(Int16.max)))
            }
            if let t0 = coldStartAt { cold = Self.ms(from: t0, to: mach_absolute_time()); coldStartAt = nil }
        }
        lock.unlock()
        if level >= 0, peak >= 0 { deliverMeter(level: level, peak: peak) }
        if let cold { onColdStart?(cold) }
    }

    private func deliverMeter(level: Float, peak: Int16) {
        let now = meterClock()
        let delivery: (callback: (@Sendable (Float, Int16) -> Void)?, frame: (level: Float, peak: Int16)?) =
            meterLock.withLock { state in
                let frame = state.batch.record(level: level, peak: peak, now: now)
                return (frame == nil ? nil : state.onMeter, frame)
            }
        if let callback = delivery.callback, let frame = delivery.frame {
            callback(frame.level, frame.peak)
        }
    }

    /// Formatwechsel: alten Konverter leeren (sein Filter hält noch Samples), neuen bauen.
    private func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        var out: [Int16] = []
        if let c = converter, c.inputFormat != buffer.format {
            out += Self.drain(c)
            converter = nil
        }
        if converter == nil { converter = AVAudioConverter(from: buffer.format, to: Self.targetFormat) }
        guard let converter else { return out }
    #if DEBUG
        liveConversions += 1
    #endif
        let ratio = Self.targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        for dst in converter.convertAll(OneShotInput(buffer), capacity: capacity).outputs { out += Self.samples(of: dst) }
        return out
    }

    /// Die letzten 300 ms des Roh-Rings einmal nach 16 kHz Int16 (unter dem Lock, beim Tastendruck). 20 ms Vorlauf
    /// füllen das Filter, zurück kommen genau die letzten `preRollMs` (weniger, wenn der Ring noch kürzer ist).
    private func preRollSlice() -> [Int16] {
        let want = Self.preRollMs * 16
        let rate = raw.rate
        guard rate > 0, raw.count > 0 else { return [] }
        let frames = min(raw.count, Int((rate * Double(Self.preRollMs) / 1000).rounded()) + Int(rate * 0.02))
        let slice = raw.last(frames)
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let src = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(slice.count)),
              let dst = AVAudioPCMBuffer(pcmFormat: Self.targetFormat,
                                         frameCapacity: AVAudioFrameCount(Double(slice.count) * Self.targetFormat.sampleRate / rate) + 256),
              let conv = AVAudioConverter(from: fmt, to: Self.targetFormat) else { return [] }
        src.frameLength = AVAudioFrameCount(slice.count)
        slice.withUnsafeBufferPointer { src.floatChannelData![0].update(from: $0.baseAddress!, count: slice.count) }
    #if DEBUG
        preRollConversions += 1
    #endif
        var out: [Int16] = []
        nonisolated(unsafe) var given = false
        nonisolated(unsafe) let input = src
        for _ in 0..<4 {
            dst.frameLength = 0
            var error: NSError?
            let st = conv.convert(to: dst, error: &error) { _, status in
                if given { status.pointee = .endOfStream; return nil }
                given = true
                status.pointee = .haveData
                return input
            }
            out += Self.samples(of: dst)
            if error != nil || st == .endOfStream || st == .error || dst.frameLength == 0 { break }
        }
        return out.count > want ? Array(out.suffix(want)) : out
    }

    private static func drain(_ c: AVAudioConverter) -> [Int16] {
        var out: [Int16] = []
        for _ in 0..<8 {
            guard let dst = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4096) else { break }
            var error: NSError?
            let st = c.convert(to: dst, error: &error) { _, status in status.pointee = .endOfStream; return nil }
            out += samples(of: dst)
            if error != nil || dst.frameLength == 0 || st == .endOfStream { break }
        }
        return out
    }

    private static func samples(of b: AVAudioPCMBuffer) -> [Int16] {
        guard b.frameLength > 0, let p = b.int16ChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: p, count: Int(b.frameLength)))
    }

    // MARK: Engine

    func startEngine() throws {
        try controlQueue.sync { try build() }
    }

    /// Nicht blockierender Kaltstart: der AUHAL-Aufbau läuft auf `controlQueue`, der Main-Thread/HUD wird nie
    /// aufgehalten. Completion kommt auf `controlQueue`; Aufrufer hüpfen für UI-Änderungen auf den Main-Actor.
    func startEngineAsync(completion: (@Sendable (Error?) -> Void)? = nil) {
        controlQueue.async { [weak self] in
            guard let self else { completion?(CaptureError.noInput); return }
            do {
                if !(self.lock.withLock { self.unit != nil }) { try self.build() }
                completion?(nil)
            } catch {
                completion?(error)
            }
        }
    }

    /// Nach `begin()`: läuft keine Engine, neu bauen (seriell mit Konfigurationswechseln).
    private func ensureEngine() throws {
        try controlQueue.sync {
            if !(lock.withLock { unit != nil }) { try build() }
        }
    }

    private func build() throws {
    #if DEBUG
        if let buildOverride { try buildOverride(); return }
    #endif
        try buildEngine()
    }

    func stopEngine() {
        controlQueue.sync { teardown() }
    }

    /// AUHAL darf beim Schließen auf seinen Callback warten, ohne die Übergabe
    /// zu blockieren. Ein neuer Start benutzt dieselbe serielle controlQueue.
    func stopEngineWhenIdle() {
        controlQueue.async { [weak self] in
            guard let self, !self.isRecording else { return }
            self.teardown()
        }
    }

    /// Reiner CoreAudio-Eingang (AUHAL, nur Input): fasst ausschließlich das gewählte Mikrofon an.
    /// AVAudioEngine öffnete beim ersten `inputNode`-Zugriff den Systemstandard-Eingang (z. B. AirPods)
    /// und schaltete sie so ins Telefonprofil, auch wenn danach auf das USB-Mikrofon umgestellt wurde.
    private func buildEngine() throws {
        teardown()
        let choice = CaptureRoute.current(for: .dictation)
        guard let device = choice.device else { throw CaptureError.noInput }
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw CaptureError.noInput }
        var maybeUnit: AudioUnit?
        guard AudioComponentInstanceNew(comp, &maybeUnit) == noErr, let au = maybeUnit else { throw CaptureError.noInput }
        var ctx: Unmanaged<InputContext>?
        func fail(_ what: String, _ st: OSStatus) -> Error {
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            ctx?.release()
            NSLog("SuperWispr: Mikrofon %@: %@ fehlgeschlagen (%d)", device.name, what, st)
            return CaptureError.noInput
        }
        let u32 = UInt32(MemoryLayout<UInt32>.size)
        // Eingang an (Element 1), Ausgang aus (Element 0): Ausgabegeräte wie AirPods bleiben unberührt
        var on: UInt32 = 1, off: UInt32 = 0
        var st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, u32)
        if st != noErr { throw fail("EnableIO in", st) }
        st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, u32)
        if st != noErr { throw fail("EnableIO out", st) }
        // Gerät setzen, bevor irgendetwas initialisiert wird
        var devID = device.id
        st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                  &devID, UInt32(MemoryLayout<AudioDeviceID>.size))
        if st != noErr { throw fail("CurrentDevice", st) }
        // Hardware-Format des Eingangs lesen, gleiche Rate/Kanäle als Float32 non-interleaved abnehmen
        var hw = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        st = AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw, &size)
        if st != noErr { throw fail("StreamFormat lesen", st) }
        guard hw.mSampleRate > 0, hw.mChannelsPerFrame > 0,
              let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hw.mSampleRate,
                                      channels: hw.mChannelsPerFrame, interleaved: false) else { throw fail("Format", -1) }
        var client = fmt.streamDescription.pointee
        st = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, size)
        if st != noErr { throw fail("StreamFormat setzen", st) }
        let c = Unmanaged.passRetained(InputContext(unit: au, format: fmt, owner: self))
        ctx = c
        var cb = AURenderCallbackStruct(inputProc: Self.inputProc, inputProcRefCon: c.toOpaque())
        st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                  &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        if st != noErr { throw fail("InputCallback", st) }
        st = AudioUnitInitialize(au)
        if st != noErr { throw fail("Initialize", st) }
        // Alles vorbelegen, bevor CoreAudio den ersten Callback schickt: Arbeitspuffer für die größte mögliche
        // Slice und den Roh-Ring für diese Rate. So allokiert schon der erste Leerlauf-Callback 0 Bytes.
        var maxFrames: UInt32 = 0
        var mfSize = u32
        if AudioUnitGetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &mfSize) != noErr
            || maxFrames == 0 { maxFrames = InputContext.minFrames }
        c.takeUnretainedValue().preallocate(frames: maxFrames)
        lock.withLock { raw.prepare(rate: hw.mSampleRate) }
        st = AudioOutputUnitStart(au)
        if st != noErr { throw fail("Start", st) }
        lock.withLock { unit = Active(unit: au, context: c, device: device.id, sampleRate: hw.mSampleRate,
                                      channels: hw.mChannelsPerFrame); _activeDevice = device }
        addDeviceListeners(device.id)
        onDeviceChange?()
    }

    /// Kontext für den Audio-Thread (unabhängig vom Lock, lebt bis nach dem Dispose)
    private final class InputContext {
        let unit: AudioUnit
        let format: AVAudioFormat
        weak var owner: AudioCapture?
        static let minFrames: UInt32 = 4_096
        /// vorbelegter Puffer, nur vom Audio-Thread benutzt; neu nur, wenn CoreAudio mehr Frames als bisher liefert
        private var buffer: AVAudioPCMBuffer?
        init(unit: AudioUnit, format: AVAudioFormat, owner: AudioCapture) {
            self.unit = unit; self.format = format; self.owner = owner
            buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.minFrames)
        }
        /// Vor `AudioOutputUnitStart` (noch kein Audio-Thread): auf `kAudioUnitProperty_MaximumFramesPerSlice` vergrößern
        func preallocate(frames: UInt32) {
            let want = max(frames, Self.minFrames)
            if let buffer, buffer.frameCapacity >= want { return }
            buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: want)
        }
        func buffer(frames: UInt32) -> AVAudioPCMBuffer? {
            if let buffer, buffer.frameCapacity >= frames { return buffer }
            buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frames, Self.minFrames))
            return buffer
        }
    }

    private struct Active {
        let unit: AudioUnit
        let context: Unmanaged<InputContext>
        let device: AudioDeviceID
        let sampleRate: Float64
        let channels: UInt32
    }

    /// Eingangs-Callback (Audio-Thread): Frames abholen und wie bisher in `ingest` geben.
    private static let inputProc: AURenderCallback = { refCon, flags, timeStamp, bus, frames, _ in
        let ctx = Unmanaged<InputContext>.fromOpaque(refCon).takeUnretainedValue()
        guard frames > 0, let buf = ctx.buffer(frames: frames) else { return noErr }
        buf.frameLength = frames
        let abl = UnsafeMutableAudioBufferListPointer(buf.mutableAudioBufferList)
        for i in 0..<abl.count { abl[i].mDataByteSize = frames * UInt32(MemoryLayout<Float32>.size) }
        let st = AudioUnitRender(ctx.unit, flags, timeStamp, bus, frames, buf.mutableAudioBufferList)
        guard st == noErr else { return st }
        ctx.owner?.ingest(buf)
        return noErr
    }

    // MARK: Geräte-Listener (Rate/Format geändert, Gerät abgezogen)

    private var deviceListeners: [(AudioDeviceID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    private func addDeviceListeners(_ dev: AudioDeviceID) {
        let watch: [(AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
            (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
            (kAudioDevicePropertyStreamFormat, kAudioDevicePropertyScopeInput),
            (kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput),
            (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal),
        ]
        for (sel, scope) in watch {
            var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.deviceFormatMaybeChanged(dev) }
            if AudioObjectAddPropertyListenerBlock(dev, &addr, controlQueue, block) == noErr { deviceListeners.append((dev, addr, block)) }
        }
    }

    private func removeDeviceListeners() {
        for (dev, a, block) in deviceListeners {
            var addr = a
            AudioObjectRemovePropertyListenerBlock(dev, &addr, controlQueue, block)
        }
        deviceListeners = []
    }

    /// Läuft auf der controlQueue. Nur bei echter Änderung neu bauen (keine Schleife durch eigene Umbauten).
    private func deviceFormatMaybeChanged(_ dev: AudioDeviceID) {
        guard let a = lock.withLock({ unit }), a.device == dev else { return }
        var alive: UInt32 = 1
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let aliveOK = AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &alive) == noErr
        var hw = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let fmtOK = AudioUnitGetProperty(a.unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw, &size) == noErr
        if !aliveOK || alive == 0 || !fmtOK || hw.mSampleRate != a.sampleRate || hw.mChannelsPerFrame != a.channels {
            configurationChanged()
        }
    }

    private func teardown() {
        removeDeviceListeners()
        let a = lock.withLock { () -> Active? in let a = unit; unit = nil; _activeDevice = nil; return a }
        if let a { AudioOutputUnitStop(a.unit) }   // wartet, bis der laufende Callback fertig ist
        // Kein Callback läuft mehr: alter Vorpuffer (vor Ruhezustand/Gerätewechsel) darf nie einer späteren Aufnahme
        // vorangestellt werden, auch nicht nach Neustart mit gleicher Rate. Ohne Aufnahme auch kein Konverter-Rest.
        lock.withLock {
            raw.clear()
            if !recording { converter = nil }
        }
        guard let a else { return }
        AudioUnitUninitialize(a.unit)
        AudioComponentInstanceDispose(a.unit)
        a.context.release()
        onDeviceChange?()
    }

    /// Gerät oder Format geändert (auch mitten im Diktat): neue Engine, Samples bleiben; ohne Eingang stoppen.
    private func configurationChanged() {
        AudioDevices.invalidate()
        controlQueue.async { [weak self] in
            guard let self else { return }
            let wasRecording = self.isRecording
            if !wasRecording, !(self.stayWarm?() ?? false) {
                self.teardown()
                if self.isRecording { try? self.buildEngine() }   // begin() kam dazwischen
                return
            }
            do { try self.buildEngine() } catch {
                self.teardown()
                if wasRecording { self.onInputLost?() }
            }
        }
    }

    /// Mikrofon-Wahl in den Einstellungen geändert
    func preferenceChanged() { controlQueue.async { [weak self] in self?.devicesChanged() } }

    /// Geräte angesteckt/abgezogen, Systemstandard geändert (läuft auf der controlQueue).
    /// Läuft eine Engine auf dem falschen Gerät: ohne Aufnahme sofort umbauen, sonst nach der Aufnahme.
    private func devicesChanged() {
        onDeviceChange?()
        let (running, active, rec) = lock.withLock { (unit != nil, _activeDevice, recording) }
        switch Self.switchAction(running: running, recording: rec, activeUID: active?.uid,
                                 wantUID: CaptureRoute.current(for: .dictation).device?.uid, stayWarm: stayWarm?() ?? false) {
        case .none: break
        case .afterRecording: lock.withLock { switchAfterRecording = true }   // laufende Aufnahme nie unterbrechen
        case .rebuild: try? buildEngine()
        case .stop: teardown()
        }
    }

    enum SwitchAction: Equatable { case none, afterRecording, rebuild, stop }

    /// Rein, testbar: was tun, wenn sich Geräte oder die Wahl ändern.
    static func switchAction(running: Bool, recording: Bool, activeUID: String?, wantUID: String?, stayWarm: Bool) -> SwitchAction {
        guard running, wantUID != activeUID else { return .none }
        if recording { return .afterRecording }
        return stayWarm ? .rebuild : .stop
    }

    /// Vor dem Ruhezustand stoppen, danach (falls gewünscht) neu bauen.
    func rebuildAfterWake() {
        AudioDevices.invalidate()
        controlQueue.async { [weak self] in try? self?.buildEngine() }
    }

    // MARK: Hilfen

    static func ms(from a: UInt64, to b: UInt64) -> Double {
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        return Double(b &- a) * Double(tb.numer) / Double(tb.denom) / 1_000_000
    }

    /// Rein, testbar: Diktat nutzt wie Meetings und Clips exakt den gemeinsamen `CaptureRoute`-Entscheider.
    static func microphoneChoice(preferredUID: String?, devices: [AudioDevices.Device], systemDefault: AudioDevices.Device?,
                                 avoidBluetooth: Bool = true) -> AudioDevices.Choice {
        CaptureRoute.resolve(for: .dictation, preferredUID: preferredUID, devices: devices,
                             systemDefault: systemDefault, avoidBluetooth: avoidBluetooth)
    }

    /// Bluetooth-Eingänge nie warm halten (sonst schaltet das Headset auf das schlechte Telefonprofil).
    /// Zählt das Gerät, das wirklich benutzt wird (gewähltes oder Rückfall auf den Systemstandard).
    static func activeInputIsBluetooth() -> Bool { CaptureRoute.current(for: .dictation).device?.bluetooth ?? false }

    static func defaultInputIsBluetooth() -> Bool { AudioDevices.systemDefaultInput()?.bluetooth ?? false }
}

/// Fester Roh-Ringpuffer: mono Float32 in Hardware-Rate, 1 s. Mehrkanal wird gemittelt. Bei Ratenwechsel neu
/// angelegt (und geleert), sonst keine Allokation je Puffer.
struct RawRing {
    private var buf: [Float] = []
    private var head = 0
    private(set) var count = 0
    private(set) var rate: Double = 0
    var capacity: Int { buf.count }
    var milliseconds: Int { rate > 0 ? Int(Double(count) * 1000 / rate) : 0 }

    mutating func append(_ b: AVAudioPCMBuffer) {
        guard let ch = b.floatChannelData else { return }
        let n = Int(b.frameLength), chans = Int(b.format.channelCount), sr = b.format.sampleRate
        guard n > 0, chans > 0, sr > 0 else { return }
        if sr != rate || buf.isEmpty { prepare(rate: sr) }
        let cap = buf.count, stride = b.stride, interleaved = b.format.isInterleaved
        let first = max(0, n - cap), inv = 1 / Float(chans)
        var h = head
        buf.withUnsafeMutableBufferPointer { dst in
            for i in first..<n {
                var v: Float = 0
                if interleaved {
                    for c in 0..<chans { v += ch[0][i * stride + c] }
                } else {
                    for c in 0..<chans { v += ch[c][i] }
                }
                dst[h] = chans == 1 ? v : v * inv
                h += 1
                if h == cap { h = 0 }
            }
        }
        head = h
        count = min(cap, count + (n - first))
    }

    /// Vorbelegen für eine Rate (vor dem Start der Engine): gleiche Rate und schon belegt -> nichts tun.
    /// Andere Rate -> neu anlegen und leeren.
    mutating func prepare(rate sr: Double) {
        guard sr > 0, sr != rate || buf.isEmpty else { return }
        rate = sr
        buf = [Float](repeating: 0, count: max(1, Int(sr.rounded(.up))))
        head = 0; count = 0
    }

    mutating func clear() { head = 0; count = 0 }

    func last(_ n: Int) -> [Float] {
        let k = min(n, count)
        guard k > 0 else { return [] }
        let cap = buf.count
        let start = (head - k + cap) % cap
        if start + k <= cap { return Array(buf[start..<start + k]) }
        return Array(buf[start..<cap] + buf[0..<(k - (cap - start))])
    }
}
