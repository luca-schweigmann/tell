import CoreAudio
import Foundation

/// Ein einziger gemeinsamer, deterministischer Mikrofon-Entscheider für Diktat (`AudioCapture`),
/// Meetings-Mikrospur (`RoutedMeetingCapture`) und Clips (`ClipRecorder`).
///
/// Prioritätskette bei aktivem AirPods-Schutz (`avoidBluetooth == true`, Standard):
/// 1. Explizit vom Nutzer gewähltes Mikrofon (sofern angeschlossen, auch ein Bluetooth-Mikrofon)
/// 2. Bewährtes kabelgebundenes / USB-Mikrofon
/// 3. Eingebautes Mac-Mikrofon (Built-in) – vor Bluetooth, solange eine Bluetooth-Ausgabe (AirPods) aktiv ist
/// 4. Bluetooth-Mikrofon erst als allerletzter Ausweg (nur wenn kein anderes Mikrofon existiert) – nie warm gehalten
///
/// Ist der AirPods-Schutz ausdrücklich aus, bleibt der Systemstandard wie bisher erhalten; eine explizite Wahl gilt immer.
enum CaptureRoute {
    /// Wer den Entscheider fragt – alle drei Wege nutzen exakt dieselbe Funktion und dasselbe Ergebnis.
    enum Consumer: Sendable, CaseIterable { case dictation, meetings, clips }

    /// Kabelgebundene Transporttypen vor eingebautem Mikrofon (und vor Bluetooth).
    private static func isWiredTransport(_ t: AudioDevices.Transport) -> Bool {
        switch t {
        case .usb, .thunderbolt, .pci, .firewire, .avb, .hdmi, .displayport: return true
        default: return false
        }
    }

    /// Ein echtes, kabelgebundenes Gerät (kein virtuelles Aggregat, kein Bluetooth).
    static func isRealWired(_ d: AudioDevices.Device) -> Bool {
        !d.bluetooth && isRealNonBluetooth(d) && isWiredTransport(d.transport)
    }

    static func isRealNonBluetooth(_ d: AudioDevices.Device) -> Bool {
        !d.bluetooth && d.transport != .virtual && d.transport != .aggregate
    }

    /// Automatische Wahl nach der Prioritätskette (ohne explizite Nutzerwahl).
    static func automaticDevice(devices: [AudioDevices.Device], systemDefault: AudioDevices.Device?) -> AudioDevices.Device? {
        guard !devices.isEmpty else { return systemDefault }
        let real = devices.filter(isRealNonBluetooth)
        let wired = real.filter(isRealWired)
        let builtIn = real.filter { $0.transport == .builtIn }

        // 2. Bewährtes kabelgebundenes / USB-Mikrofon (Systemstandard bevorzugt, falls er selbst kabelgebunden ist)
        if let sd = systemDefault, wired.contains(where: { $0.uid == sd.uid }) { return sd }
        if let w = wired.first { return w }
        // 3. Eingebautes Mikrofon vor Bluetooth
        if let sd = systemDefault, builtIn.contains(where: { $0.uid == sd.uid }) { return sd }
        if let b = builtIn.first { return b }
        // ein anderes echtes, nicht virtuelles Gerät
        if let sd = systemDefault, real.contains(where: { $0.uid == sd.uid }) { return sd }
        if let other = real.first { return other }
        // 4. Bluetooth erst als letzter Ausweg
        if let sd = systemDefault, sd.bluetooth { return sd }
        if let bt = devices.first(where: { $0.bluetooth }) { return bt }
        if let sd = systemDefault { return sd }
        return devices.first
    }

    /// Gemeinsame Entscheidung. Gleiche Signatur wie `AudioDevices.resolve`, aber mit der Prioritätskette oben.
    static func resolve(preferredUID: String?, devices: [AudioDevices.Device], systemDefault: AudioDevices.Device?,
                        avoidBluetooth: Bool = true) -> AudioDevices.Choice {
        let fallback = avoidBluetooth ? automaticDevice(devices: devices, systemDefault: systemDefault)
                                      : systemDefault
        let avoided: AudioDevices.Device? = {
            guard let sd = systemDefault, sd.bluetooth, let chosen = fallback, chosen.uid != sd.uid else { return nil }
            return sd
        }()
        if let uid = preferredUID, !uid.isEmpty {
            if let d = devices.first(where: { $0.uid == uid }) {
                return AudioDevices.Choice(device: d, fellBack: false)
            }
            return AudioDevices.Choice(device: fallback, fellBack: true, avoidedBluetooth: avoided)
        }
        return AudioDevices.Choice(device: fallback, fellBack: false, avoidedBluetooth: avoided)
    }

    /// Alias mit sprechendem Namen für Tests und neue Aufrufer.
    static func decide(preferredUID: String?, devices: [AudioDevices.Device], systemDefault: AudioDevices.Device?,
                       avoidBluetooth: Bool = true) -> AudioDevices.Choice {
        resolve(preferredUID: preferredUID, devices: devices, systemDefault: systemDefault, avoidBluetooth: avoidBluetooth)
    }

    /// Nur das gewählte Gerät.
    static func choose(preferredUID: String?, devices: [AudioDevices.Device], systemDefault: AudioDevices.Device?,
                       avoidBluetooth: Bool = true) -> AudioDevices.Device? {
        resolve(preferredUID: preferredUID, devices: devices, systemDefault: systemDefault, avoidBluetooth: avoidBluetooth).device
    }

    /// Konsumenten-spezifische Fassade – absichtlich ohne eigene Logik, damit Diktat, Meetings und Clips
    /// nachweislich dieselbe Entscheidung erhalten.
    static func resolve(for consumer: Consumer, preferredUID: String?, devices: [AudioDevices.Device],
                        systemDefault: AudioDevices.Device?, avoidBluetooth: Bool = true) -> AudioDevices.Choice {
        _ = consumer
        return resolve(preferredUID: preferredUID, devices: devices, systemDefault: systemDefault, avoidBluetooth: avoidBluetooth)
    }

    /// Aktueller Hardware-Stand + Einstellungen → gemeinsame Entscheidung für einen Konsumenten.
    static func current(for consumer: Consumer) -> AudioDevices.Choice {
        let snapshot = AudioDevices.hardwareSnapshot()
        return resolve(for: consumer, preferredUID: AudioDevices.preferredUID, devices: snapshot.inputs,
                       systemDefault: snapshot.systemDefault, avoidBluetooth: AudioDevices.avoidBluetooth)
    }

    /// Aktueller Stand ohne Konsumentenangabe (Kompatibilität mit `AudioDevices.current()`).
    static func current() -> AudioDevices.Choice { current(for: .dictation) }

    // MARK: CoreAudio-Systemstandard (nur von der Meetings-Mikrospur für die Dauer der Aufnahme gesetzt)

    static func systemDefaultDeviceID() -> AudioDeviceID? {
        var dev = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return st == noErr && dev != kAudioObjectUnknown ? dev : nil
    }

    @discardableResult
    static func setSystemDefaultInput(_ id: AudioDeviceID) -> OSStatus {
        var dev = id
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &dev)
    }
}
