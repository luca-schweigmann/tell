import AppKit
import Carbon.HIToolbox

/// Globaler Shortcut ⌃⌥V = „Letztes Diktat nochmal einfügen“ (Carbon-Hotkey, braucht keine Zusatzrechte).
@MainActor
final class RepasteHotkey {
    nonisolated(unsafe) private static var handler: (() -> Void)?
    private var ref: EventHotKeyRef?
    private var installed = false

    func register(_ action: @escaping () -> Void) {
        Self.handler = action
        if !installed {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr else {
                    return OSStatus(eventNotHandledErr)
                }
                if id.signature == MacProfiles.signature {
                    DispatchQueue.main.async { [serial = id.id] in MacProfiles.shared.press(serial) }
                } else if id.signature == 0x53575250 {
                    DispatchQueue.main.async { RepasteHotkey.handler?() }
                } else { return OSStatus(eventNotHandledErr) }
                return noErr
            }, 1, &spec, nil, nil)
            installed = true
        }
        let id = EventHotKeyID(signature: OSType(0x53575250), id: 1)  // 'SWRP'
        RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &ref)
    }
}
