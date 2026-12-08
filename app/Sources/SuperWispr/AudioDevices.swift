import CoreAudio
import Foundation

/// CoreAudio-Eingabegeräte. Gespeichert wird die stabile Geräte-UID (überlebt Abstecken und Neustart),
/// nicht die AudioDeviceID (die vergibt macOS bei jedem Anstecken neu).
enum AudioDevices {
    struct Device: Equatable, Hashable, Sendable, Identifiable {
        var id: AudioDeviceID
        var uid: String
        var name: String
        var bluetooth: Bool
        /// CoreAudio-Transporttyp (`tell mic list`); Standard `.unknown` für feste Beispielgeräte
        var transport: Transport = .unknown
    }

    /// Transporttyp als stabiler, maschinenlesbarer Name (`built-in`, `usb`, `bluetooth`, `virtual`, …)
    enum Transport: String, Sendable, CaseIterable {
        case builtIn = "built-in", usb, bluetooth, virtual, aggregate, thunderbolt, hdmi, displayport, airplay,
             continuity, pci, firewire, avb, unknown

        init(coreAudio t: UInt32) {
            switch t {
            case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
            case kAudioDeviceTransportTypeUSB: self = .usb
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: self = .bluetooth
            case kAudioDeviceTransportTypeVirtual: self = .virtual
            case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: self = .aggregate
            case kAudioDeviceTransportTypeThunderbolt: self = .thunderbolt
            case kAudioDeviceTransportTypeHDMI: self = .hdmi
            case kAudioDeviceTransportTypeDisplayPort: self = .displayport
            case kAudioDeviceTransportTypeAirPlay: self = .airplay
            case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless: self = .continuity
            case kAudioDeviceTransportTypePCI: self = .pci
            case kAudioDeviceTransportTypeFireWire: self = .firewire
            case kAudioDeviceTransportTypeAVB: self = .avb
            default: self = .unknown
            }
        }
    }

    /// Welches Gerät wird benutzt: gewähltes, falls angeschlossen, sonst Systemstandard (`fellBack` = true).
    struct Choice: Equatable, Sendable {
        var device: Device?
        var fellBack: Bool
        /// AirPods-Schutz: dieses Bluetooth-Gerät wäre Systemstandard gewesen, Tell nimmt stattdessen `device`
        var avoidedBluetooth: Device? = nil
        /// nil = Systemstandard (AVAudioEngine nicht umstellen). Der AirPods-Schutz stellt immer um, auch im Rückfall.
        var overrideID: AudioDeviceID? { fellBack && avoidedBluetooth == nil ? nil : device.map(\.id) }
    }

    /// Rein, testbar: `preferredUID` nil/leer = Systemstandard.
    /// `avoidBluetooth` (AirPods-Schutz): Ist der Systemstandard ein Bluetooth-Headset und steht Tell auf Systemstandard
    /// oder fehlt das gewählte Mikrofon, nimmt Tell das eingebaute, sonst ein USB-Mikrofon. Sonst schaltet macOS die
    /// AirPods beim Diktieren vom Stereo-Profil (A2DP) ins Telefonprofil (HFP) und Musik oder Serie stocken.
    /// Eine ausdrückliche Wahl gilt immer, auch ein Bluetooth-Mikrofon. Eine Logik für App, Onboarding und `tell mic`.
    static func resolve(preferredUID: String?, devices: [Device], systemDefault: Device?, avoidBluetooth: Bool = false) -> Choice {
        let fallback = avoidBluetooth ? avoidingBluetooth(systemDefault, devices: devices) : systemDefault
        let avoided = fallback != systemDefault ? systemDefault : nil
        guard let uid = preferredUID, !uid.isEmpty else { return Choice(device: fallback, fellBack: false, avoidedBluetooth: avoided) }
        if let d = devices.first(where: { $0.uid == uid }) { return Choice(device: d, fellBack: false) }
        return Choice(device: fallback, fellBack: true, avoidedBluetooth: avoided)
    }

    /// Ersatz für einen Bluetooth-Systemstandard: eingebaut, dann USB, dann ein anderes echtes (nicht virtuelles) Gerät.
    /// Gibt es keins, bleibt der Systemstandard (lieber Telefonprofil als gar kein Mikrofon).
    static func avoidingBluetooth(_ systemDefault: Device?, devices: [Device]) -> Device? {
        guard let sd = systemDefault, sd.bluetooth else { return systemDefault }
        let real = devices.filter { !$0.bluetooth && $0.transport != .virtual && $0.transport != .aggregate }
        return real.first { $0.transport == .builtIn } ?? real.first { $0.transport == .usb } ?? real.first ?? sd
    }

    static let defaultsKey = "inputDeviceUID"
    /// AirPods-Schutz an/aus (Standard an), geteilt von Einstellungen, Onboarding und `tell config`/`tell mic`
    static let avoidBluetoothKey = "avoidBluetoothMic"
    /// Aus den UserDefaults (läuft auch auf der Capture-Queue, daher nicht über Settings)
    static var preferredUID: String? { UserDefaults.standard.string(forKey: defaultsKey).flatMap { $0.isEmpty ? nil : $0 } }
    static var avoidBluetooth: Bool { UserDefaults.standard.object(forKey: avoidBluetoothKey) as? Bool ?? true }

    static func current() -> Choice {
        resolve(preferredUID: preferredUID, devices: inputs(), systemDefault: systemDefaultInput(), avoidBluetooth: avoidBluetooth)
    }

    // MARK: CoreAudio

    static func inputs() -> [Device] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter(hasInput).compactMap(device)
    }

    static func systemDefaultInput() -> Device? {
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr,
              dev != 0 else { return nil }
        return device(dev)
    }

    static func device(_ id: AudioDeviceID) -> Device? {
        guard let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = string(id, kAudioObjectPropertyName) ?? uid
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &transport)
        let kind = Transport(coreAudio: transport)
        return Device(id: id, uid: uid, name: name, bluetooth: kind == .bluetooth, transport: kind)
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private static func string(_ id: AudioDeviceID, _ sel: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    /// Geräteliste oder Systemstandard ändert sich (Anstecken, Abziehen, AirPods): `onChange` auf einer eigenen Queue.
    static func observe(queue: DispatchQueue, _ onChange: @escaping @Sendable () -> Void) {
        for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue) { _, _ in onChange() }
        }
    }
}
