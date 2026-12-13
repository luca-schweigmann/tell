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
        // Heißeste Schleife: Zeiger statt Array-Zugriff, Anregung und Ausklang getrennt. Rechenfolge und Ergebnis bleiben
        // bitgleich (Prüfsummen in TellSoundEngineTests).
        exc.withUnsafeBufferPointer { e in
            buf.withUnsafeMutableBufferPointer { b in
                guard let exc = e.baseAddress, let buf = b.baseAddress else { return }
                let end = b.count, driven = min(end, off + e.count)
                var y1 = 0.0, y2 = 0.0, n = off
                while n < driven {
                    let y = exc[n - off] * g + a1 * y1 - a2 * y2
                    y2 = y1; y1 = y
                    buf[n] += y
                    n += 1
                }
                while n < end {
                    let y = a1 * y1 - a2 * y2
                    y2 = y1; y1 = y
                    buf[n] += y
                    if y1.magnitude + y2.magnitude < 1e-9 { break }
                    n += 1
                }
            }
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
/// Der Aufrufer übergibt nur den Ton. Auch der erste Aufbau, Theme-Wechsel, Neustarts
/// nach 1,5 s Ruhe und Gerätewechsel laufen seriell außerhalb des Main-Threads.
public final class TellSoundEngine: @unchecked Sendable {
    public enum EngineError: Error { case noOutput }

    private let playback = DispatchQueue(label: "tell.sound.playback", qos: .userInitiated)
    private let settings = NSLock()
    private var selectedTheme: TellTheme
    private var muted = false
    private var level: Float = 1
    private let voices: Int
    private let timecode: Bool
    public let idleStopDelay: TimeInterval

    // Ab hier nur auf playback. Hardware erst beim ersten hörbaren Auftrag anlegen.
    private lazy var engine = AVAudioEngine()
    private lazy var format = AVAudioFormat(standardFormatWithSampleRate: TellDSP.sampleRate, channels: 1)!
    private var players: [AVAudioPlayerNode] = []
    private var cache: [TellTheme: [AVAudioPCMBuffer]] = [:]
    private var next = 0
    private var observer: NSObjectProtocol?
    private var idleWork: DispatchWorkItem?
    private var idleGeneration: UInt64 = 0
    private var active = false
    /// Zuletzt gestarteter Ton, damit ein Gerätewechsel ihn nicht verschluckt
    private var latest: (buffer: AVAudioPCMBuffer, start: TimeInterval)?
    private var retryAfter: Date = .distantPast

    public init(theme: TellTheme = .studio, timecode: Bool = false, voices: Int = 4, idleStopDelay: TimeInterval = 1.5, offline: Bool = false) throws {
        self.selectedTheme = theme
        self.timecode = timecode
        self.voices = max(1, voices)
        self.idleStopDelay = max(0, idleStopDelay)
        if offline {
            try playback.sync {
                try engine.enableManualRenderingMode(.offline, format: format,
                    maximumFrameCount: AVAudioFrameCount(TellDSP.lengths.max()!))
            }
        }
    }

    private func prepareOutput() -> Bool {
        guard retryAfter <= Date() else { return false }
        if players.isEmpty {
            for _ in 0..<voices {
                let p = AVAudioPlayerNode()
                engine.attach(p)
                engine.connect(p, to: engine.mainMixerNode, format: format)
                players.append(p)
            }
        }
        let out = engine.outputNode.outputFormat(forBus: 0)
        guard out.sampleRate > 0, out.channelCount > 0 else {
            retryAfter = Date().addingTimeInterval(30)
            return false
        }
        engine.prepare()
        // Nie AVAudioEngine auf dem Notification-Thread aufrufen (ABBA mit start/stop).
        let queue = playback
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            queue.async { [weak self] in self?.configurationChanged() }
        }
        return true
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        idleWork?.cancel()
        for p in players { p.stop() }
        if !players.isEmpty { engine.stop() }
    }

    /// Ein Gerätewechsel hält die Engine an und verwirft ihre Puffer (AirPods schalten genau beim Startton um).
    /// Ein Ton, der noch liefe, beginnt auf dem neuen Gerät von vorn.
    private func configurationChanged() {
        guard active else { return stopPlayback() }
        do {
            if !engine.isRunning { try engine.start() }
            if let latest, ProcessInfo.processInfo.systemUptime - latest.start < Double(latest.buffer.frameLength) / TellDSP.sampleRate {
                start(latest.buffer)
            }
        } catch { stopPlayback() }
    }

    /// Erst den Puffer setzen, dann starten: Ein schon laufender Player übernimmt ihn versetzt, der Anfang bliebe stumm.
    private func start(_ buffer: AVAudioPCMBuffer) {
        let p = players[next]
        next = (next + 1) % players.count
        p.stop()
        p.scheduleBuffer(buffer, at: nil)
        p.play()
    }

    private func stopPlayback() {
        active = false
        for p in players { p.stop() }
        if !players.isEmpty, engine.isRunning { engine.stop() }
    }

    private func scheduleIdleStop() {
        idleGeneration &+= 1
        let gen = idleGeneration
        idleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.idleFired(gen) }
        idleWork = work
        playback.asyncAfter(deadline: .now() + idleStopDelay, execute: work)
    }

    private func idleFired(_ gen: UInt64) {
        guard gen == idleGeneration else { return }   // inzwischen neuer Ton oder stop()
        idleWork = nil
        stopPlayback()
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
        settings.withLock {
            guard !muted else { return }
            playback.async { [self, selectedTheme, level] in
                guard observer != nil || prepareOutput() else { return }
                if cache[selectedTheme] == nil { cache[selectedTheme] = buffers(selectedTheme) }
                guard let buffer = cache[selectedTheme]?[s.rawValue] else { return }
                engine.mainMixerNode.outputVolume = level
                do { if !engine.isRunning { try engine.start() } } catch { stopPlayback(); return }
                active = true
                latest = (buffer, ProcessInfo.processInfo.systemUptime)
                start(buffer)
                scheduleIdleStop()
            }
        }
    }

    public func stop() {
        playback.sync {
            idleGeneration &+= 1
            idleWork?.cancel()
            idleWork = nil
            stopPlayback()
        }
    }

    public var isRunning: Bool { playback.sync { !players.isEmpty && engine.isRunning } }

    var pendingIdleStop: DispatchWorkItem? { playback.sync { idleWork } }

    func renderOffline(_ frames: AVAudioFrameCount) throws -> [Float] {
        try playback.sync {
            guard engine.isInManualRenderingMode, engine.isRunning,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                  try engine.renderOffline(frames, to: buffer) == .success,
                  buffer.frameLength == frames else { throw EngineError.noOutput }
            return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(frames)))
        }
    }

    /// Wie ein echter Gerätewechsel: Das System hält die Engine an und meldet es danach.
    public func postConfigurationChangeForTesting() {
        playback.sync {
            if observer != nil {
                engine.stop()
                NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
            }
        }
        playback.sync {}
    }

    @_spi(Testing) public func enqueueForTesting(_ work: @escaping @Sendable () -> Void) {
        playback.async(execute: work)
    }

    public var theme: TellTheme { settings.withLock { selectedTheme } }
    public func setTheme(_ t: TellTheme) { settings.withLock { selectedTheme = t } }

    public var isMuted: Bool {
        get { settings.withLock { muted } }
        set { settings.withLock { muted = newValue } }
    }

    public var volume: Float {
        get { settings.withLock { level } }
        set {
            settings.withLock {
                level = min(max(newValue, 0), 1)
                playback.async { [self, level] in
                    if observer != nil { engine.mainMixerNode.outputVolume = level }
                }
            }
        }
    }
}
#endif
