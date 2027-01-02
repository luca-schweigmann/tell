#if os(macOS)
import AudioToolbox
import AVFoundation
import CoreAudio
import Darwin
import Foundation

/// Monotone Meeting-Uhr auf Basis der Host-Zeit (mach_absolute_time). Beide Spuren stempeln ihre Puffer mit der
/// Host-Zeit des Geräts; so liegen Mikrofon und Systemaudio auf derselben Zeitachse, unabhängig von Puffergrößen.
public struct MeetingClock: Sendable {
    public let startHostTime: UInt64
    private let numer: Double
    private let denom: Double
    private let initialSleep: UInt64

    // CoreAudio stempelt in Host-Zeit ohne Suspend. Notizen und Marker laufen währenddessen weiter.
    private static var sleptTicks: UInt64 {
        let host = mach_absolute_time()
        return mach_continuous_time() - host
    }

    public init(startHostTime: UInt64 = mach_absolute_time()) {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        self.startHostTime = startHostTime
        initialSleep = Self.sleptTicks
        numer = Double(tb.numer); denom = Double(tb.denom)
    }

    public func seconds(hostTime: UInt64) -> Double {
        guard hostTime >= startHostTime else { return 0 }
        let sleep = max(initialSleep, Self.sleptTicks) - initialSleep
        return (Double(hostTime - startHostTime) + Double(sleep)) * numer / denom / 1_000_000_000
    }
}

public enum CaptureError: Error, CustomStringConvertible {
    case osStatus(String, OSStatus)
    case unsupportedFormat(String)
    case alreadyRunning

    public var description: String {
        switch self {
        case .osStatus(let what, let s): "\(what) fehlgeschlagen (OSStatus \(s))"
        case .unsupportedFormat(let f): "Format nicht unterstützt: \(f)"
        case .alreadyRunning: "Aufnahme läuft schon"
        }
    }
}

/// CoreAudio-Hilfen: Prozessobjekte (für Tap und Call-Erkennung), Standard-Ausgabegerät.
public enum CoreAudioProcesses {
    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// Prozessobjekt zu einer PID (eigener Prozess wird so vom globalen Tap ausgeschlossen)
    public static func processObject(pid: pid_t) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                             UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return err == noErr && obj != kAudioObjectUnknown ? obj : nil
    }

    public static func allProcessObjects() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    public static func bundleID(_ obj: AudioObjectID) -> String? {
        var addr = address(kAudioProcessPropertyBundleID)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        let err = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
        guard err == noErr, let v = value?.takeRetainedValue() else { return nil }
        let s = v as String
        return s.isEmpty ? nil : s
    }

    public static func isRunningInput(_ obj: AudioObjectID) -> Bool {
        var addr = address(kAudioProcessPropertyIsRunningInput)
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &v) == noErr && v != 0
    }

    /// Für die Call-Erkennung: (Bundle-ID, nutzt gerade das Mikrofon). Öffnet kein Gerät.
    public static func inputUsage() -> [(bundleID: String, runningInput: Bool)] {
        allProcessObjects().compactMap { o in bundleID(o).map { ($0, isRunningInput(o)) } }
    }

    static func defaultDevice(input: Bool) -> AudioDeviceID? {
        var addr = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
        var dev = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return err == noErr && dev != kAudioObjectUnknown ? dev : nil
    }

    /// Anzeigename des Standardgeräts („MacBook Pro-Mikrofon“, „AirPods“), nil = keins vorhanden
    public static func defaultDeviceName(input: Bool) -> String? {
        guard let dev = defaultDevice(input: input) else { return nil }
        var addr = address(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let err = withUnsafeMutablePointer(to: &name) { AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, $0) }
        guard err == noErr, let n = name?.takeRetainedValue() else { return nil }
        return n as String
    }

    /// Lauscht auf Systemeigenschaften (Standardgerät, Geräteliste). Rückgabe: Abmelden.
    static func listen(_ selectors: [AudioObjectPropertySelector], queue: DispatchQueue,
                       _ block: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let listener: AudioObjectPropertyListenerBlock = { _, _ in block() }
        var registered: [AudioObjectPropertyAddress] = []
        for sel in selectors {
            var a = address(sel)
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, listener) == noErr { registered.append(a) }
        }
        nonisolated(unsafe) let block = listener
        let list = registered
        return {
            for var a in list { AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, block) }
        }
    }

    static func defaultOutputUID() throws -> String {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var dev = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        guard err == noErr else { throw CaptureError.osStatus("Standard-Ausgabe lesen", err) }
        var uidAddr = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var usize = UInt32(MemoryLayout<CFString?>.size)
        err = withUnsafeMutablePointer(to: &uid) { AudioObjectGetPropertyData(dev, &uidAddr, 0, nil, &usize, $0) }
        guard err == noErr, let u = uid?.takeRetainedValue() else { throw CaptureError.osStatus("Geräte-UID lesen", err) }
        return u as String
    }
}

/// Spur 2 „Gegenüber“: Systemausgabe über einen CoreAudio Process Tap (macOS 14.2+), privates Aggregat-Gerät, IOProc.
/// Kein BlackHole, kein Bot, kein virtuelles Gerät für den Nutzer sichtbar. Tell selbst wird immer ausgeschlossen.
@available(macOS 14.2, *)
public final class SystemAudioTap: @unchecked Sendable {
    public enum Target: Sendable {
        /// Alles, was der Mac ausgibt, außer Tell selbst
        case global
        /// Nur diese Prozesse (z. B. Zoom); bei Browsern ggf. auch andere Tabs desselben Prozesses
        case processes([AudioObjectID])
    }

    private let target: Target
    private let queue = DispatchQueue(label: "tell.meetings.tap", qos: .userInteractive)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let lock = NSLock()
    public private(set) var format = AudioStreamBasicDescription()
    private var handler: (@Sendable ([Int16], UInt64) -> Void)?
    private var outputUID: String?
    private var unlisten: (@Sendable () -> Void)?
    private var recovering = false
    private let recoverQueue = DispatchQueue(label: "tell.meetings.tap.recover")
    /// Hot-Swap (P0 #2): Ausgabegerät weg oder gewechselt, Tap wird auf dem neuen Standardgerät neu gebaut
    public var onInterrupted: (@Sendable () -> Void)?
    public var onRetry: (@Sendable (String) -> Void)?
    public var onReconnected: (@Sendable (String?) -> Void)?

    public init(target: Target = .global) { self.target = target }

    deinit { stop() }

    public var isRunning: Bool { lock.withLock { procID != nil } }

    /// `onSamples(mono16k, hostTime)` läuft auf der Tap-Queue.
    public func start(onSamples: @escaping @Sendable ([Int16], UInt64) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard procID == nil, handler == nil else { throw CaptureError.alreadyRunning }
        try startLocked(onSamples)
        handler = onSamples
        unlisten = CoreAudioProcesses.listen([kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices],
                                             queue: recoverQueue) { [weak self] in self?.recover() }
    }

    /// Standardausgabe gewechselt oder Gerät verschwunden: Aggregat neu bauen, bis es klappt (alle 0,5 s).
    fileprivate func restartStalled() {
        recoverQueue.async { [weak self] in self?.recover(stalled: true) }
    }

    func recover(stalled: Bool = false) {
        lock.lock()
        guard let h = handler, !recovering else { lock.unlock(); return }
        let current = try? CoreAudioProcesses.defaultOutputUID()
        if !stalled, current == outputUID, procID != nil { lock.unlock(); return }   // anderes Gerät kam dazu, unseres läuft weiter
        recovering = true
        cleanupLocked()
        lock.unlock()
        onInterrupted?()
        attemptRestart(h)
    }

    private func attemptRestart(_ h: @escaping @Sendable ([Int16], UInt64) -> Void) {
        lock.lock()
        guard handler != nil else { recovering = false; lock.unlock(); return }   // inzwischen gestoppt
        do {
            try startLocked(h)
            recovering = false
            lock.unlock()
            onReconnected?(CoreAudioProcesses.defaultDeviceName(input: false))
        } catch {
            lock.unlock()
            onRetry?("\(error)")
            recoverQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.attemptRestart(h) }
        }
    }

    private func startLocked(_ onSamples: @escaping @Sendable ([Int16], UInt64) -> Void) throws {
        let ownObject = CoreAudioProcesses.processObject(pid: getpid()).map { [$0] } ?? []
        let desc: CATapDescription
        switch target {
        case .global: desc = CATapDescription(stereoGlobalTapButExcludeProcesses: ownObject)
        case .processes(let p): desc = CATapDescription(stereoMixdownOfProcesses: p)
        }
        desc.uuid = UUID()
        desc.name = "Tell Meetings"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        var err = AudioHardwareCreateProcessTap(desc, &tap)
        guard err == noErr else { throw CaptureError.osStatus("Process Tap anlegen (Freigabe „Systemaudio aufnehmen“?)", err) }
        tapID = tap

        var addr = CoreAudioProcesses.address(kAudioTapPropertyFormat)
        var fmt = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        err = AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &fmt)
        guard err == noErr else { cleanupLocked(); throw CaptureError.osStatus("Tap-Format lesen", err) }
        guard fmt.mFormatID == kAudioFormatLinearPCM, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0, fmt.mBitsPerChannel == 32 else {
            cleanupLocked(); throw CaptureError.unsupportedFormat("\(fmt)")
        }
        format = fmt

        let outputUID: String
        do { outputUID = try CoreAudioProcesses.defaultOutputUID() } catch { cleanupLocked(); throw error }
        self.outputUID = outputUID
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Tell Meetings Tap",
            kAudioAggregateDeviceUIDKey: "tell-meetings-\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &agg)
        guard err == noErr else { cleanupLocked(); throw CaptureError.osStatus("Aggregat-Gerät anlegen", err) }
        aggregateID = agg

        let channels = Int(fmt.mChannelsPerFrame)
        let interleaved = fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let rate = fmt.mSampleRate
        var proc: AudioDeviceIOProcID?
        err = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, queue) { _, inInputData, inInputTime, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            var mono: [Float] = []
            if interleaved, let b = list.first, let data = b.mData {
                let n = Int(b.mDataByteSize) / MemoryLayout<Float>.size
                mono = AudioConvert.downmix(interleaved: UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: n),
                                            channels: max(1, channels))
            } else if !list.isEmpty {
                let frames = Int(list[0].mDataByteSize) / MemoryLayout<Float>.size
                mono = [Float](repeating: 0, count: frames)
                for b in list {
                    guard let data = b.mData else { continue }
                    let p = data.assumingMemoryBound(to: Float.self)
                    for i in 0..<min(frames, Int(b.mDataByteSize) / MemoryLayout<Float>.size) { mono[i] += p[i] / Float(list.count) }
                }
            }
            guard !mono.isEmpty else { return }
            let host = inInputTime.pointee.mFlags.contains(.hostTimeValid) ? inInputTime.pointee.mHostTime : mach_absolute_time()
            onSamples(AudioConvert.int16(AudioConvert.resample(mono, from: rate)), host)
        }
        guard err == noErr, let proc else { cleanupLocked(); throw CaptureError.osStatus("IOProc anlegen", err) }
        procID = proc
        err = AudioDeviceStart(agg, proc)
        guard err == noErr else { cleanupLocked(); throw CaptureError.osStatus("Tap starten", err) }
    }

    /// Idempotent: stoppt IOProc, zerstört Aggregat und Tap. Danach bleibt kein Gerät im System zurück.
    public func stop() {
        lock.lock()
        handler = nil
        let u = unlisten; unlisten = nil
        cleanupLocked()
        lock.unlock()
        u?()
    }

    private func cleanupLocked() {
        if let p = procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, p)
            AudioDeviceDestroyIOProcID(aggregateID, p)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = AudioObjectID(kAudioObjectUnknown) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
    }
}

/// Spur 1 „Mikrofon“ über AVAudioEngine mit Apple-Voice-Processing (AEC gegen Lautsprecher-Echo, ohne andere Apps zu ducken).
/// Ein gesetzter Voice-Processing-Schalter belegt keinen Echoabzug für fremde Prozessausgabe; deshalb markiert der
/// `TurnMerger` zusätzlich, statt zu löschen.
public final class MicrophoneTrack: @unchecked Sendable {
    private var engine = AVAudioEngine()
    private let lock = NSLock()
    private var running = false
    private var handler: (@Sendable ([Int16], UInt64) -> Void)?
    private var observer: NSObjectProtocol?
    private var unlisten: (@Sendable () -> Void)?
    private var recovering = false
    /// Standardeingang, an den die laufende Engine gebunden ist
    private var boundDevice: AudioDeviceID?
    private let recoverQueue = DispatchQueue(label: "tell.meetings.mic.recover")
    public let voiceProcessing: Bool
    /// true, wenn Voice Processing auf dem aktuellen Gerät nicht initialisierbar war (z. B. macOS 26 Error -10875)
    /// und automatisch auf reines Mikrofon-Capture ohne VP ausgewichen wurde.
    public private(set) var usedVoiceProcessingFallback = false
    /// Hot-Swap (P0 #2): Eingang weg oder gewechselt; neue Engine auf dem neuen Standardgerät, gleiche Sitzung
    public var onInterrupted: (@Sendable () -> Void)?
    public var onRetry: (@Sendable (String) -> Void)?
    public var onReconnected: (@Sendable (String?) -> Void)?

    public init(voiceProcessing: Bool = true) { self.voiceProcessing = voiceProcessing }

    deinit { stop() }

    public func start(onSamples: @escaping @Sendable ([Int16], UInt64) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard !running else { throw CaptureError.alreadyRunning }
        usedVoiceProcessingFallback = false
        try startEngineLocked(onSamples)
        handler = onSamples
        running = true
        unlisten = CoreAudioProcesses.listen([kAudioHardwarePropertyDefaultInputDevice], queue: recoverQueue) { [weak self] in
            self?.recover()
        }
    }

    /// Frische Engine: Nach einem Gerätewechsel ist die alte an das verschwundene Gerät gebunden.
    /// Fällt automatisch auf `voiceProcessing = false` zurück, wenn VoiceProcessingIO auf dem Gerät nicht startet
    /// (z. B. AVAudioEngine -10875 `kAUInitialize` auf macOS 26 bei mehrkanaligen/divergenten Ein-/Ausgängen).
    private func startEngineLocked(_ onSamples: @escaping @Sendable ([Int16], UInt64) -> Void) throws {
        try Self.startEngine(voiceProcessing: voiceProcessing, fallback: { usedVoiceProcessingFallback = true }) {
            try startEngineOnceLocked(useVoiceProcessing: $0, onSamples: onSamples)
        }
    }

    static func startEngine(voiceProcessing: Bool, fallback: () -> Void, start: (Bool) throws -> Void) throws {
        if voiceProcessing {
            do { try start(true); return }
            catch { fallback() }
        }
        try start(false)
    }

    private func startEngineOnceLocked(useVoiceProcessing: Bool, onSamples: @escaping @Sendable ([Int16], UInt64) -> Void) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if useVoiceProcessing {
            try input.setVoiceProcessingEnabled(true)
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            // Voice Processing braucht einen laufenden Ausgabegraphen; stumm, damit nichts hörbar wird
            engine.mainMixerNode.outputVolume = 0
        }
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { throw CaptureError.unsupportedFormat("kein Eingangsgerät") }
        let rate = fmt.sampleRate
        let firstChannelOnly = useVoiceProcessing   // mit VP trägt Kanal 0 die bearbeitete Stimme, die übrigen sind Referenz/leer
        input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { buffer, time in
            guard let ch = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            let channels = firstChannelOnly ? 1 : Int(buffer.format.channelCount)
            var mono = [Float](repeating: 0, count: frames)
            for c in 0..<channels { for i in 0..<frames { mono[i] += ch[c][i] / Float(channels) } }
            let host = time.isHostTimeValid ? time.hostTime : mach_absolute_time()
            onSamples(AudioConvert.int16(AudioConvert.resample(mono, from: rate)), host)
        }
        engine.prepare()
        do { try engine.start() } catch { input.removeTap(onBus: 0); engine.stop(); throw error }
        self.engine = engine
        boundDevice = CoreAudioProcesses.defaultDevice(input: true)
        // Gerät verschwindet oder Format wechselt: AVAudioEngine stoppt sich selbst und meldet das hier
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let owner = self else { return }
            owner.recoverQueue.async { [weak owner] in owner?.recover() }
        }
    }

    private func teardownLocked() {
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// Läuft auf der Recovery-Queue. Mehrfache Meldungen während einer Neuverbindung zählen einmal.
    fileprivate func restartStalled() {
        recoverQueue.async { [weak self] in self?.recover(stalled: true) }
    }

    func recover(stalled: Bool = false) {
        lock.lock()
        guard running, let h = handler, !recovering else { lock.unlock(); return }
        // Meldung ohne echten Wechsel (z. B. Voice Processing direkt nach dem eigenen Start): Engine läuft, Gerät gleich.
        // Ohne diese Prüfung könnte jeder Neustart den nächsten auslösen.
        if !stalled, engine.isRunning && CoreAudioProcesses.defaultDevice(input: true) == boundDevice { lock.unlock(); return }
        recovering = true
        teardownLocked()
        lock.unlock()
        onInterrupted?()
        attemptRestart(h)
    }

    private func attemptRestart(_ h: @escaping @Sendable ([Int16], UInt64) -> Void) {
        lock.lock()
        guard running else { recovering = false; lock.unlock(); return }
        do {
            try startEngineLocked(h)
            recovering = false
            lock.unlock()
            onReconnected?(CoreAudioProcesses.defaultDeviceName(input: true))
        } catch {
            lock.unlock()
            onRetry?("\(error)")
            recoverQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.attemptRestart(h) }
        }
    }

    public func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        handler = nil
        teardownLocked()
        let u = unlisten; unlisten = nil
        lock.unlock()
        u?()
    }
}

/// Beide Spuren zusammen: getrennte Senken (Mikrofon / Gegenüber), gemeinsame monotone Uhr, Marker für Start/Stopp.
/// Startet nur über `MeetingSessionState.userStarted` (kein Autostart).
@available(macOS 14.2, *)
public final class DualTrackCapture: @unchecked Sendable {
    public let clock: MeetingClock
    public let mic: MicrophoneTrack
    public let system: SystemAudioTap
    private let micSink: any TrackSink
    private let systemSink: any TrackSink
    private let lock = NSLock()
    public private(set) var markers: [TimelineMarker] = []
    public private(set) var micSamples = 0
    public private(set) var systemSamples = 0
    /// Gesetzt, wenn der Systemaudio-Tap beim Start fehlgeschlagen ist (z. B. fehlende Freigabe „Systemaudio aufnehmen“),
    /// das Meeting aber dennoch sauber über das Mikrofon gestartet werden konnte.
    public private(set) var systemUnavailableReason: String?
    /// Hot-Swap-Ereignisse je Spur (beliebiger Thread). Die gesunde Spur läuft dabei unverändert weiter.
    public var onRouteEvent: (@Sendable (CaptureRouteEvent) -> Void)?
    /// Ende des letzten Audios je Spur (Meeting-Sekunde) und ob nach einem Wechsel noch das erste neue Audio fehlt
    private var routes = CaptureRoutes()

    public init(micSink: any TrackSink, systemSink: any TrackSink, target: SystemAudioTap.Target = .global,
                voiceProcessing: Bool = true, clock: MeetingClock = MeetingClock()) {
        self.micSink = micSink; self.systemSink = systemSink; self.clock = clock
        mic = MicrophoneTrack(voiceProcessing: voiceProcessing)
        system = SystemAudioTap(target: target)
    }

    /// `session` muss vorher per Klick in `.recording` gewechselt sein.
    /// Schlägt der Systemaudio-Tap fehl (z. B. fehlende Freigabe oder kein Ausgabegerät), startet das Meeting
    /// dennoch sofort mit dem Mikrofon und meldet `systemUnavailableReason`, statt den Start komplett zu blockieren.
    public func start(session: MeetingSessionState) throws {
        guard session.isRecording else { throw MeetingSessionState.StartError.consentMissing }
        let clock = clock
        systemUnavailableReason = nil
        wire(.system, interrupted: &system.onInterrupted, retry: &system.onRetry, reconnected: &system.onReconnected)
        wire(.microphone, interrupted: &mic.onInterrupted, retry: &mic.onRetry, reconnected: &mic.onReconnected)
        var systemError: Error?
        do {
            try system.start { [weak self] s, host in
                guard let self else { return }
                let t = clock.seconds(hostTime: host)
                self.systemSink.append(s, t: t)
                self.arrived(.system, t: t, count: s.count)
            }
        } catch {
            systemError = error
            systemUnavailableReason = "\(error)"
        }
        do {
            try mic.start { [weak self] s, host in
                guard let self else { return }
                let t = clock.seconds(hostTime: host)
                self.micSink.append(s, t: t)
                self.arrived(.microphone, t: t, count: s.count)
            }
        } catch {
            system.stop()
            throw error
        }
        lock.withLock {
            let micDetail = mic.usedVoiceProcessingFallback ? "Mikrofon (ohne Voice-Processing)" : "Mikrofon"
            let detail = systemError == nil
                ? "\(micDetail) + Systemaudio (Process Tap)"
                : "\(micDetail) (Systemaudio nicht verfügbar)"
            markers.append(TimelineMarker(kind: .trackStarted, t: 0, detail: detail))
        }
    }

    private func wire(_ track: CaptureRouteEvent.Track, interrupted: inout (@Sendable () -> Void)?,
                      retry: inout (@Sendable (String) -> Void)?, reconnected: inout (@Sendable (String?) -> Void)?) {
        interrupted = { [weak self] in
            guard let self else { return }
            let event = self.lock.withLock { self.routes.interrupt(track) }
            (track == .microphone ? self.micSink : self.systemSink).routeChanged()
            self.onRouteEvent?(event)
        }
        retry = { [weak self] why in
            guard let self else { return }
            self.onRouteEvent?(CaptureRouteEvent(track: track, phase: .retrying(why), t: self.clock.seconds(hostTime: mach_absolute_time())))
        }
        // „wieder da“ erst mit dem ersten echten Audio vom neuen Gerät melden: dort endet die Lücke
        reconnected = { [weak self] name in
            guard let self else { return }
            self.lock.withLock { self.routes.connected(track, device: name) }
        }
    }

    public func restartStalledTrack(_ track: CaptureRouteEvent.Track) {
        if track == .microphone { mic.restartStalled() } else { system.restartStalled() }
    }

    private func arrived(_ track: CaptureRouteEvent.Track, t: Double, count: Int) {
        let event = lock.withLock {
            if track == .microphone { micSamples += count } else { systemSamples += count }
            return routes.arrived(track, t: t, count: count)
        }
        if let event { onRouteEvent?(event) }
    }

    public func stop() {
        mic.stop()
        system.stop()
        let t = clock.seconds(hostTime: mach_absolute_time())
        lock.withLock { markers.append(TimelineMarker(kind: .trackStopped, t: t, detail: "beide Spuren")) }
    }
}
#endif
