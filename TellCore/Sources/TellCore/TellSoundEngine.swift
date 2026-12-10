// SPDX-License-Identifier: Apache-2.0
// TellSoundEngine: procedural tactile UI sounds for Tell. No assets, no weights, AVFoundation only.
// TellDSP.render is bit-identical to tell_dsp.py: only + - * / sqrt floor, own exp/cos, xorshift32.
import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

public enum TellSound: Int, CaseIterable, Sendable { case recordStart, recordStop, polishDone, rewriteDone, pasteTick }
public enum TellTheme: Int, CaseIterable, Sendable { case studio, ceramic, timber }

public enum TellDSP {
    public static let sampleRate = 44100.0
    public static let lengths = [5292, 6174, 10584, 12348, 3528]
    static let levels = [-6.0, -7.0, -8.0, -8.0, -10.0]
    // base Hz, ratios, amps, T60 s, body Hz, body T60, body gain, pulse width, noise gain, noise len, click gain
    typealias Theme = (f: Double, r: [Double], a: [Double], t: [Double], bf: Double, bt: Double, bg: Double, w: Double, ng: Double, nl: Double, cg: Double)
    static let themes: [Theme] = [
        (1180, [1, 2.32, 4.25, 6.63], [1, 0.5, 0.28, 0.12], [0.05, 0.032, 0.02, 0.012], 210, 0.03, 0.35, 8, 0.25, 66, 0.5),
        (1560, [1, 2.76, 5.4, 8.93], [1, 0.6, 0.35, 0.2], [0.09, 0.06, 0.035, 0.02], 320, 0.02, 0.15, 5, 0.18, 44, 0.6),
        (820, [1, 2.9, 5.1, 8.0], [1, 0.35, 0.15, 0.06], [0.035, 0.018, 0.01, 0.006], 170, 0.045, 0.55, 14, 0.3, 110, 0.3),
    ]
    // offset samples, semitones, gain, decay multiplier
    static let taps: [[(Int, Double, Double, Double)]] = [
        [(0, 0, 1, 1), (794, 7, 0.45, 0.8)],
        [(0, 5, 0.4, 0.8), (794, -2, 1, 1)],
        [(0, 12, 0.8, 2), (3749, 15, 0.7, 2.4)],
        [(8379, 10, 1, 1.2), (8732, 17, 0.3, 0.6)],
        [(0, 19, 1, 0.35)],
    ]
    static let pi = 3.141592653589793, lnT60 = 6.907755278982137, db = 0.11512925464970229, semi = 0.05776226504666211

    static func ex(_ x: Double) -> Double {
        var v = x, k = 0, term = 1.0, s = 1.0
        while abs(v) > 0.5 { v *= 0.5; k += 1 }
        for i in 1...20 { term *= v / Double(i); s += term }
        for _ in 0..<k { s *= s }
        return s
    }

    static func cs(_ v: Double) -> Double {
        let x2 = v * v
        var term = 1.0, s = 1.0
        for i in 1...24 { term *= -x2 / Double((2 * i - 1) * (2 * i)); s += term }
        return s
    }

    struct Rng {
        var x: UInt32
        mutating func next() -> Double {
            x ^= x << 13; x ^= x >> 17; x ^= x << 5
            return Double(x) / 2147483648.0 - 1.0
        }
    }

    static func resonate(_ buf: inout [Double], _ off: Int, _ exc: [Double], _ f: Double, _ t60: Double, _ amp: Double) {
        if f >= 0.45 * sampleRate { return }
        let c = cs(2.0 * pi * f / sampleRate)
        let g = amp * (1.0 - c * c).squareRoot()
        let r = ex(-lnT60 / (t60 * sampleRate))
        let a1 = 2.0 * r * c, a2 = r * r
        var y1 = 0.0, y2 = 0.0
        for n in off..<buf.count {
            let k = n - off
            let y = (k < exc.count ? exc[k] * g : 0.0) + a1 * y1 - a2 * y2
            y2 = y1; y1 = y
            buf[n] += y
            if k >= exc.count && abs(y1) + abs(y2) < 1e-9 { break }
        }
    }

    /// Renders one sound as 44.1 kHz mono Float32. `timecode` adds a -30 dB state-specific PN signature.
    public static func render(_ sound: TellSound, _ theme: TellTheme, timecode: Bool = false) -> [Float] {
        let st = sound.rawValue, n = lengths[st], th = themes[theme.rawValue]
        var buf = [Double](repeating: 0, count: n)
        var rng = Rng(x: UInt32(0x1234567 + 7919 * (st * 3 + theme.rawValue + 1)))
        if st == 3 {
            let len = 7500, r = ex(-lnT60 / (0.004 * sampleRate))
            let c0 = cs(2.0 * pi * 600.0 / sampleRate), c1 = cs(2.0 * pi * 3200.0 / sampleRate)
            var y1 = 0.0, y2 = 0.0
            for k in 0..<(len + 400) {
                let u = Double(min(k, len)) / Double(len)
                let c = c0 + (c1 - c0) * u
                var env = 4.0 * u * (1.0 - u)
                env *= env
                let xin = rng.next() * env * 0.15 * (1.0 - c * c).squareRoot()
                let y = xin + 2.0 * r * c * y1 - r * r * y2
                y2 = y1; y1 = y
                buf[k] += y
            }
        }
        for (off, sm, gain, dm) in taps[st] {
            let el = Int(max(th.w, th.nl))
            var noise = [Double](repeating: 0, count: el), exc = noise
            for k in 0..<el {
                var p = 0.0
                if Double(k) < th.w { let u = (Double(k) + 0.5) / th.w; p = 4.0 * u * (1.0 - u) }
                if Double(k) < th.nl { let q = 1.0 - Double(k) / th.nl; noise[k] = rng.next() * th.ng * q * q }
                exc[k] = p + noise[k]
            }
            let pitch = th.f * ex(sm * semi)
            for m in 0..<th.r.count { resonate(&buf, off, exc, pitch * th.r[m], th.t[m] * dm, th.a[m] * gain) }
            resonate(&buf, off, exc, th.bf, th.bt, th.bg * gain)
            var prev = 0.0
            for k in 0..<el {
                if off + k < n { buf[off + k] += (noise[k] - prev) * th.cg * gain }
                prev = noise[k]
            }
        }
        var x1 = 0.0, y1 = 0.0
        for i in 0..<n {
            let x = buf[i], y: Double
            if st == 4 { y = x - x1 } else { y = x - x1 + 0.995 * y1 }
            x1 = x; y1 = y; buf[i] = y
        }
        for i in (n - 441)..<n { buf[i] *= Double(n - 1 - i) / 441.0 }
        var peak = 0.0
        for v in buf { peak = max(peak, abs(v)) }
        let target = ex(levels[st] * db), scale = target / peak
        for i in 0..<n { buf[i] *= scale }
        if timecode {
            var tag = Rng(x: 0x9E37_79B9 ^ UInt32(truncatingIfNeeded: UInt64(st + 1) &* 2_654_435_761))
            var prev = 0.0
            let amp = target * 0.0316227766
            for k in 0..<1024 {
                let v = tag.next(), u = (Double(k) + 0.5) / 1024.0
                buf[k] += (v - prev) * 4.0 * u * (1.0 - u) * amp
                prev = v
            }
        }
        return buf.map { Float($0) }
    }
}

#if canImport(AVFoundation)
/// Pre-rendered, thread-safe player. All buffers live in memory; play() only schedules.
///
/// Idle-Regel (Akku/Standby): Die Engine läuft nur in einem kurzen Wiedergabefenster. `init` prüft nur, ob ein
/// Ausgabegerät da ist, startet aber nichts. `play()` startet bei Bedarf, `idleStopDelay` Sekunden nach dem letzten Ton
/// stoppen Player und Engine. So hält `coreaudiod` im Leerlauf keine `PreventUserIdleSystemSleep`-Zusicherung.
public final class TellSoundEngine: @unchecked Sendable {
    public enum EngineError: Error { case noOutput }

    private let engine = AVAudioEngine()
    private let format = AVAudioFormat(standardFormatWithSampleRate: TellDSP.sampleRate, channels: 1)!
    private let lock = NSLock()
    private var players: [AVAudioPlayerNode] = []
    private var cache: [TellTheme: [AVAudioPCMBuffer]] = [:]
    private var next = 0
    private let timecode: Bool
    private var muted = false
    private var observer: NSObjectProtocol?
    public private(set) var theme: TellTheme
    /// Ruhezeit nach dem letzten `play()`, dann Stopp (Standard 1,5 s; Tests kürzer)
    public let idleStopDelay: TimeInterval
    private let idleQueue = DispatchQueue(label: "tell.sound.idle")
    private var idleWork: DispatchWorkItem?
    /// monoton: jede neue Wiedergabe und jedes `stop()` entwertet einen älteren Idle-Stopp
    private var idleGeneration: UInt64 = 0
    /// Wiedergabefenster offen (zwischen `play()` und Idle-Stopp)
    private var active = false

    public init(theme: TellTheme = .studio, timecode: Bool = false, voices: Int = 4, idleStopDelay: TimeInterval = 1.5) throws {
        self.theme = theme; self.timecode = timecode; self.idleStopDelay = max(0, idleStopDelay)
        cache[theme] = buffers(theme)
        for _ in 0..<max(1, voices) {
            let p = AVAudioPlayerNode()
            engine.attach(p); engine.connect(p, to: engine.mainMixerNode, format: format)
            players.append(p)
        }
        // Ausgabegerät vorhanden? (wirft wie bisher ohne Audio-Hardware), aber nichts streamen
        let out = engine.outputNode.outputFormat(forBus: 0)
        guard out.sampleRate > 0, out.channelCount > 0 else { throw EngineError.noOutput }
        engine.prepare()
        // Die Notification kommt auf AVAudioEngines interner Queue. Dort nie `lock` oder `engine` anfassen: hält
        // `play()`/`stop()` gerade `lock` und wartet in `engine.start()`/`stop()` auf genau diese Queue, wäre das ein
        // ABBA-Deadlock. Deshalb nur asynchron auf die serielle `idleQueue` weiterreichen.
        let queue = idleQueue
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            queue.async { [weak self] in self?.configurationChanged() }
        }
    }

    /// Kein `idleQueue.sync` hier: der letzte Verweis kann in einem Block auf der `idleQueue` fallen.
    /// Noch wartende Blöcke halten nur `weak self` und laufen danach ins Leere.
    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        idleWork?.cancel()
        for p in players { p.stop() }
        engine.stop()
    }

    /// Gerätewechsel (z. B. AirPods): im Leerlauf nie neu starten, nur sauber stoppen; der nächste Ton startet auf dem
    /// neuen Gerät. Nur ein offenes Wiedergabefenster wird wieder aufgenommen (der Idle-Stopp beendet es).
    /// Läuft immer auf der `idleQueue` (seriell mit dem Idle-Stopp), nie auf dem Notification-Thread der Engine.
    private func configurationChanged() {
        lock.lock(); defer { lock.unlock() }
        if active {
            do { try startLocked() } catch { stopLocked() }
        } else {
            stopLocked()
        }
    }

    private func startLocked() throws {
        if !engine.isRunning { try engine.start() }
        for p in players where !p.isPlaying { p.play() }
    }

    private func stopLocked() {
        active = false
        for p in players { p.stop() }
        if engine.isRunning { engine.stop() }
    }

    private func scheduleIdleStopLocked() {
        idleGeneration &+= 1
        let gen = idleGeneration
        idleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.idleFired(gen) }
        idleWork = work
        idleQueue.asyncAfter(deadline: .now() + idleStopDelay, execute: work)
    }

    private func idleFired(_ gen: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard gen == idleGeneration else { return }   // inzwischen neuer Ton oder stop()
        idleWork = nil
        stopLocked()
    }

    private func buffers(_ t: TellTheme) -> [AVAudioPCMBuffer] {
        TellSound.allCases.map { s in
            let x = TellDSP.render(s, t, timecode: timecode)
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(x.count))!
            b.frameLength = b.frameCapacity
            x.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: x.count) }
            return b
        }
    }

    public func play(_ s: TellSound) {
        lock.lock(); defer { lock.unlock() }
        guard !muted, let b = cache[theme]?[s.rawValue] else { return }
        do { try startLocked() } catch { stopLocked(); return }
        active = true
        let p = players[next]
        next = (next + 1) % players.count
        p.scheduleBuffer(b, at: nil, options: .interrupts)
        scheduleIdleStopLocked()
    }

    /// Sofort stoppen (Ruhezustand, Bildschirm aus): offenen Idle-Stopp verwerfen, Player und Engine aus.
    public func stop() {
        lock.lock(); defer { lock.unlock() }
        idleGeneration &+= 1
        idleWork?.cancel(); idleWork = nil
        stopLocked()
    }

    /// Läuft die Audio-Engine gerade (nur innerhalb eines Wiedergabefensters)?
    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return engine.isRunning
    }

    /// Nur Tests: echte `.AVAudioEngineConfigurationChange` für diese Engine auslösen und warten, bis die Behandlung
    /// auf der `idleQueue` durch ist (nicht von der `idleQueue` aus aufrufen).
    public func postConfigurationChangeForTesting() {
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        idleQueue.sync {}
    }

    public func setTheme(_ t: TellTheme) {
        lock.lock(); defer { lock.unlock() }
        if cache[t] == nil { cache[t] = buffers(t) }
        theme = t
    }

    public var isMuted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return muted }
        set { lock.lock(); muted = newValue; lock.unlock() }
    }

    public var volume: Float {
        get { engine.mainMixerNode.outputVolume }
        set { engine.mainMixerNode.outputVolume = min(max(newValue, 0), 1) }
    }
}
#endif
