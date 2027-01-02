import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Auslöser: eine Modifier-Taste allein (Seite zählt), eine normale Taste mit Modifiern, oder eine Maustaste 2…31.
enum Trigger: Codable, Hashable, Sendable {
    case modifierOnly(keyCode: Int)
    case key(keyCode: Int, modifiers: UInt64)
    case mouse(button: Int, modifiers: UInt64)

    /// Geräteunabhängige Modifier, die für Tastenkombinationen zählen
    static let relevantMods: UInt64 = CGEventFlags.maskCommand.rawValue | CGEventFlags.maskAlternate.rawValue
        | CGEventFlags.maskControl.rawValue | CGEventFlags.maskShift.rawValue
    static let shift = CGEventFlags.maskShift.rawValue

    /// Modifier-Keycodes und ihr seitenspezifisches Flag-Bit (NX_DEVICE…KEYMASK)
    static let modifierKeys: [Int: (mask: UInt64, name: String)] = [
        54: (0x10, "Rechte ⌘ Command"), 55: (0x08, "Linke ⌘ Command"),
        56: (0x02, "Linke ⇧ Shift"), 60: (0x04, "Rechte ⇧ Shift"),
        58: (0x20, "Linke ⌥ Option"), 61: (0x40, "Rechte ⌥ Option"),
        59: (0x01, "Linke ⌃ Control"), 62: (0x2000, "Rechte ⌃ Control"),
        63: (CGEventFlags.maskSecondaryFn.rawValue, "Fn / Globus"),
    ]

    static let rightOption = Trigger.modifierOnly(keyCode: 61)

    var isModifierOnly: Bool { if case .modifierOnly = self { return true }; return false }
    var isShiftKey: Bool { if case .modifierOnly(let k) = self { return k == 56 || k == 60 }; return false }

    /// Standard-Aktivierung: Modifier halten, Maus/Tasten „auto“ (Klick = an/aus, Halten = Push-to-talk)
    var defaultMode: ActivationMode { isModifierOnly ? .hold : .auto }

    var title: String {
        switch self {
        case .modifierOnly(let k): return Self.modifierKeys[k]?.name ?? "Modifier \(k)"
        case .key(let k, let m): return Self.modString(m) + Self.keyName(k)
        case .mouse(let b, let m):
            let mod = Self.modString(m)
            return mod.isEmpty ? "Maustaste \(b)" : "\(mod) Maustaste \(b)"   // CG-Nummer wie in LinearMouse (2 = Mitte, 3/4 = Seite)
        }
    }

    static func modString(_ m: UInt64) -> String {
        var s = ""
        if m & CGEventFlags.maskControl.rawValue != 0 { s += "⌃" }
        if m & CGEventFlags.maskAlternate.rawValue != 0 { s += "⌥" }
        if m & CGEventFlags.maskShift.rawValue != 0 { s += "⇧" }
        if m & CGEventFlags.maskCommand.rawValue != 0 { s += "⌘" }
        return s
    }

    static func keyName(_ k: Int) -> String {
        let named: [Int: String] = [36: "↩︎ Return", 76: "⌤ Enter", 48: "⇥ Tab", 49: "Leertaste", 51: "⌫", 53: "Esc",
                                    122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
                                    101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
                                    106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
                                    123: "←", 124: "→", 125: "↓", 126: "↑"]
        if let n = named[k] { return n }
        if let c = layoutCharacter(k) { return c.uppercased() }
        return "Taste \(k)"
    }

    /// Bauform der zuletzt benutzten Tastatur (unabhängig vom eingestellten Layout): ANSI, sonst ISO oder JIS
    static var keyboardIsANSI: Bool { UInt32(KBGetLayoutType(Int16(LMGetKbdType()))) == UInt32(kKeyboardANSI) }

    /// Zeichen der Taste im aktuellen Tastaturlayout (z. B. Keycode 10 = „^“ bzw. „§“).
    static func layoutCharacter(_ keyCode: Int) -> String? {
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var dead: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var len = 0
        let st = data.withUnsafeBytes { raw -> OSStatus in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return -1 }
            return UCKeyTranslate(layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &len, &chars)
        }
        guard st == noErr, len > 0 else { return nil }
        let s = String(utf16CodeUnits: chars, count: len).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
}

/// hold: halten = sprechen, Doppeltipp = Lock, kurzer Tipp verwirft. toggle: drücken = an/aus.
/// auto: drücken startet sofort; nach ≥ 0,35 s loslassen = Push-to-talk, kürzerer Klick = läuft bis zum nächsten Druck.
enum ActivationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case hold, toggle, auto
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hold: return "Halten (Doppeltipp = Dauer)"
        case .toggle: return "Drücken = an/aus"
        case .auto: return "Automatisch (Klick oder Halten)"
        }
    }
}

struct DictationBinding: Codable, Hashable, Sendable {
    var trigger: Trigger
    var mode: ActivationMode
}

/// Alle Tastenbelegungen, als JSON in den UserDefaults.
struct TriggerConfig: Codable, Equatable, Sendable {
    var primary = DictationBinding(trigger: .rightOption, mode: .hold)
    var secondary: DictationBinding?
    var send: Trigger?
    /// Shift beim Stoppen = einfügen + Enter
    var shiftSends = true
    /// Return/Enter während der Aufnahme = stoppen + einfügen + Enter
    var enterSends = true
    /// „Direkt an T3“: Sprachnachricht an einen offenen T3-Code-Chat statt an den Cursor (nil = aus).
    /// Standard ⌘ + Maustaste 3, Drücken = an/aus. Unterscheidet sich von Maustaste 3 nur durch ⌘ (exakter Abgleich).
    var t3Quick: DictationBinding? = TriggerConfig.defaultT3Quick

    /// Video aufnehmen: öffnet die Aufnahme-Leiste, während der Aufnahme stoppt sie (nil = keine Taste, ab Werk aus).
    /// Läuft unabhängig von Diktat und App-Shot.
    var video: Trigger?

    static let defaultT3Quick = DictationBinding(trigger: .mouse(button: 3, modifiers: CGEventFlags.maskCommand.rawValue), mode: .toggle)

    /// App-Shot wandert mit der Diktiertaste: ⌘ + Haupttaste (`^` wird `⌘^`, Maustaste 3 wird `⌘ Maustaste 3`).
    /// Modifier allein (Standard rechte ⌥) und Kombinationen, die ⌘ schon enthalten, behalten den Standard ⌘ + Maustaste 3.
    static func derivedAppShot(for primary: Trigger) -> Trigger {
        let cmd = CGEventFlags.maskCommand.rawValue
        switch primary {
        case .key(let k, let m) where m & cmd == 0: return .key(keyCode: k, modifiers: m | cmd)
        case .mouse(let b, let m) where m & cmd == 0: return .mouse(button: b, modifiers: m | cmd)
        default: return defaultT3Quick.trigger
        }
    }

    /// Haupt-Diktiertaste setzen. Der App-Shot zieht mit, solange er noch der abgeleitete oder der Standard-Auslöser
    /// war; eine eigene App-Shot-Taste (oder „aus“) bleibt unangetastet. Kollidiert die neue Ableitung, bleibt er stehen.
    mutating func setPrimary(_ binding: DictationBinding) {
        let follows = t3Quick.map { [Self.derivedAppShot(for: primary.trigger), Self.defaultT3Quick.trigger].contains($0.trigger) } ?? false
        primary = binding
        guard follows, var quick = t3Quick else { return }
        let next = Self.derivedAppShot(for: binding.trigger)
        guard next != quick.trigger else { return }
        var probe = self
        probe.t3Quick = nil
        guard probe.collision(next, for: .t3Quick) == nil else { return }
        quick.trigger = next
        t3Quick = quick
    }

    var dictation: [DictationBinding] { [primary] + (secondary.map { [$0] } ?? []) }
    /// Verhalten des Zweitauslösers (Picker-Bindung; ohne Zweitauslöser wirkungslos)
    var secondaryMode: ActivationMode {
        get { secondary?.mode ?? .auto }
        set { secondary?.mode = newValue }
    }

    enum Role: Equatable { case primary, secondary, send, t3Quick, video }

    /// Belegt von anderen: Talk-to-Mac (rechte Command allein, ⌃⌥Leertaste) und SuperWispr selbst (⌃⌥V, Esc, Return).
    static let ctrlOpt = CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue

    /// nil = erlaubt, sonst Grund auf Deutsch
    func collision(_ t: Trigger, for role: Role) -> String? {
        switch t {
        case .modifierOnly where role == .video: return "Für Videos eine Taste mit Kürzel oder eine Maustaste wählen"
        case .modifierOnly(54): return "Rechte Command gehört Talk-to-Mac"
        case .modifierOnly(let k) where Trigger.modifierKeys[k] == nil: return "Keine Modifier-Taste"
        case .key(49, let m) where m == Self.ctrlOpt: return "⌃⌥Leertaste gehört Talk-to-Mac"
        case .key(9, let m) where m == Self.ctrlOpt: return "⌃⌥V fügt das letzte Diktat ein"
        case .key(53, _): return "Esc bricht die Aufnahme ab"
        case .key(36, 0), .key(76, 0): return enterSends ? "Return sendet schon während der Aufnahme" : nil
        case .mouse(let b, _) where b < 2: return "Linke und rechte Maustaste gehen nicht"
        case .mouse(let b, _) where b > 31: return "Maustaste \(b) wird nicht unterstützt"
        default: break
        }
        let others: [Trigger] = {
            switch role {
            case .primary: return [secondary?.trigger, send, t3Quick?.trigger, video].compactMap { $0 }
            case .secondary: return [primary.trigger, send, t3Quick?.trigger, video].compactMap { $0 }
            case .send: return dictation.map(\.trigger) + [t3Quick?.trigger, video].compactMap { $0 }
            case .t3Quick: return dictation.map(\.trigger) + [send, video].compactMap { $0 }
            case .video: return dictation.map(\.trigger) + [send, t3Quick?.trigger].compactMap { $0 }
            }
        }()
        if others.contains(t) { return "Schon für eine andere Aktion belegt" }
        return nil
    }

    init() {}

    private enum CodingKeys: String, CodingKey { case primary, secondary, send, shiftSends, enterSends, t3Quick, video }

    /// Abwärtskompatibel: fehlende Schlüssel bekommen den Standard. `t3Quick` fehlt (gespeichert vor 3.4) -> ⌘ + Maustaste 3;
    /// ausdrücklich `null` -> bleibt aus (der Nutzer hat es entfernt).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TriggerConfig()
        primary = try c.decodeIfPresent(DictationBinding.self, forKey: .primary) ?? d.primary
        secondary = try c.decodeIfPresent(DictationBinding.self, forKey: .secondary)
        send = try c.decodeIfPresent(Trigger.self, forKey: .send)
        shiftSends = try c.decodeIfPresent(Bool.self, forKey: .shiftSends) ?? d.shiftSends
        enterSends = try c.decodeIfPresent(Bool.self, forKey: .enterSends) ?? d.enterSends
        t3Quick = c.contains(.t3Quick) ? try c.decodeIfPresent(DictationBinding.self, forKey: .t3Quick) : Self.defaultT3Quick
        video = try c.decodeIfPresent(Trigger.self, forKey: .video)
    }

    /// `t3Quick` wird immer geschrieben (auch als `null`), damit „entfernt“ beim nächsten Laden nicht wieder zum Standard wird.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(primary, forKey: .primary)
        try c.encodeIfPresent(secondary, forKey: .secondary)
        try c.encodeIfPresent(send, forKey: .send)
        try c.encode(shiftSends, forKey: .shiftSends)
        try c.encode(enterSends, forKey: .enterSends)
        if let t3Quick { try c.encode(t3Quick, forKey: .t3Quick) } else { try c.encodeNil(forKey: .t3Quick) }
        try c.encodeIfPresent(video, forKey: .video)
    }

    static let defaultsKey = "triggers.v1"

    static func load(_ d: UserDefaults = .standard) -> TriggerConfig {
        if let data = d.data(forKey: defaultsKey), let c = try? JSONDecoder().decode(TriggerConfig.self, from: data) { return c }
        // Migration der alten Auswahl (rechte Option / rechte Command / Fn)
        var c = TriggerConfig()
        switch d.string(forKey: "hotkey") {
        case "fn": c.primary = DictationBinding(trigger: .modifierOnly(keyCode: 63), mode: .hold)
        default: break   // rechte Command gehört jetzt Talk-to-Mac -> rechte Option
        }
        return c
    }

    func save(_ d: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { d.set(data, forKey: Self.defaultsKey) }
    }
}
