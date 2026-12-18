//! Windows 11: globale Tasten per Low-Level-Hook (`SetWindowsHookExW(WH_KEYBOARD_LL)`, für Maustasten-Auslöser zusätzlich
//! `WH_MOUSE_LL`) und Text-Einfügen per
//! `SendInput` mit `KEYEVENTF_UNICODE`. Die reinen Teile (Tastennamen, Tipp-Plan) sind plattformneutral und werden überall
//! getestet; die Win32-Aufrufe stehen unter `cfg(windows)` und werden per `cargo check --target x86_64-pc-windows-gnu` geprüft.

use super::chord::{is_modifier, Chord, ChordMatcher, KeyEvent};
use super::hotkey::TriggerId;

/// Windows-Tastencode (VK) für einen Normalnamen (`leftctrl`, `a`, `f5`, `space` …)
pub fn vk_for(name: &str) -> Option<u16> {
    let fixed = match name {
        "ctrl" | "leftctrl" => 0xA2,
        "rightctrl" => 0xA3,
        "alt" | "leftalt" => 0xA4,
        "rightalt" => 0xA5,
        "shift" | "leftshift" => 0xA0,
        "rightshift" => 0xA1,
        "super" | "leftsuper" => 0x5B,
        "rightsuper" => 0x5C,
        "space" => 0x20,
        "enter" => 0x0D,
        "tab" => 0x09,
        "esc" => 0x1B,
        "backspace" => 0x08,
        "delete" => 0x2E,
        "insert" => 0x2D,
        "home" => 0x24,
        "end" => 0x23,
        "pageup" => 0x21,
        "pagedown" => 0x22,
        "left" => 0x25,
        "up" => 0x26,
        "right" => 0x27,
        "down" => 0x28,
        "capslock" => 0x14,
        "menu" => 0x5D,
        "print" => 0x2C,
        "pause" => 0x13,
        "minus" => 0xBD,
        "equal" => 0xBB,
        "comma" => 0xBC,
        "period" => 0xBE,
        "slash" => 0xBF,
        "backslash" => 0xDC,
        "semicolon" => 0xBA,
        "apostrophe" => 0xDE,
        "grave" => 0xC0,
        "bracketleft" => 0xDB,
        "bracketright" => 0xDD,
        // Maustasten (für `GetAsyncKeyState` und die Prüfung beim Binden)
        "mouse3" => 0x04,
        "mouse4" => 0x05,
        "mouse5" => 0x06,
        _ => 0,
    };
    if fixed != 0 {
        return Some(fixed);
    }
    let b = name.as_bytes();
    if b.len() == 1 && b[0].is_ascii_lowercase() {
        return Some(b[0].to_ascii_uppercase() as u16);
    }
    if b.len() == 1 && b[0].is_ascii_digit() {
        return Some(b[0] as u16);
    }
    if let Some(n) = name.strip_prefix('f').and_then(|n| n.parse::<u16>().ok()) {
        if (1..=24).contains(&n) {
            return Some(0x6F + n);
        }
    }
    None
}

/// Umkehrung für die Hook-Ereignisse: VK → Normalname (nur Tasten, die Kombinationen brauchen)
pub fn name_for_vk(vk: u32) -> Option<String> {
    for name in [
        "leftctrl", "rightctrl", "leftalt", "rightalt", "leftshift", "rightshift", "leftsuper", "rightsuper", "space", "enter", "tab", "esc",
        "backspace", "delete", "insert", "home", "end", "pageup", "pagedown", "left", "up", "right", "down", "capslock", "menu", "print",
        "pause", "minus", "equal", "comma", "period", "slash", "backslash", "semicolon", "apostrophe", "grave", "bracketleft", "bracketright",
    ] {
        if vk_for(name) == Some(vk as u16) {
            return Some(name.to_string());
        }
    }
    match vk {
        0x41..=0x5A => Some(((vk as u8) as char).to_ascii_lowercase().to_string()),
        0x30..=0x39 => Some(((vk as u8) as char).to_string()),
        0x70..=0x87 => Some(format!("f{}", vk - 0x6F)),
        // generische Modifier-VKs (nicht seitenspezifisch)
        0x11 => Some("ctrl".into()),
        0x12 => Some("alt".into()),
        0x10 => Some("shift".into()),
        _ => None,
    }
}

/// Alle Tasten einer Kombination als VK (Kontrolle vor dem Binden)
pub fn chord_vks(chord: &Chord) -> Option<Vec<u16>> {
    chord.tokens().iter().map(|t| vk_for(t)).collect()
}

const WM_MBUTTONDOWN: u32 = 0x0207;
const WM_MBUTTONUP: u32 = 0x0208;
const WM_XBUTTONDOWN: u32 = 0x020B;
const WM_XBUTTONUP: u32 = 0x020C;

/// Ereignis des Maus-Hooks → (Maustaste, gedrückt). `mouse_data` ist `MSLLHOOKSTRUCT.mouseData`: im oberen Wort steht
/// bei XBUTTON-Nachrichten, welche Daumentaste es war (1 = XBUTTON1 = Zurück, 2 = XBUTTON2 = Vor).
pub fn mouse_event(message: u32, mouse_data: u32) -> Option<(&'static str, bool)> {
    let x = || match mouse_data >> 16 {
        1 => Some("mouse4"),
        2 => Some("mouse5"),
        _ => None,
    };
    match message {
        WM_MBUTTONDOWN => Some(("mouse3", true)),
        WM_MBUTTONUP => Some(("mouse3", false)),
        WM_XBUTTONDOWN => x().map(|n| (n, true)),
        WM_XBUTTONUP => x().map(|n| (n, false)),
        _ => None,
    }
}

/// Platz einer Maustaste in den Zustandsfeldern des Hooks
pub fn mouse_index(name: &str) -> Option<usize> {
    super::chord::MOUSE_BUTTONS.iter().position(|m| *m == name)
}

/// Merkt sich je Maustaste, ob der Hook ihr Drücken geschluckt hat: dann wird auch das Loslassen geschluckt, sonst
/// springt der Browser beim Loslassen von XBUTTON1 doch noch zurück. Löste das Drücken kein Diktat aus (z. B. `ctrl+mouse4`
/// ohne Strg), bleibt die Taste für Browser und Explorer unangetastet.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct MouseSwallow {
    swallowed: [bool; 3],
    held: [bool; 3],
}

impl MouseSwallow {
    /// `pressed_dictation`: dieses Drücken hat ein Diktat ausgelöst. Rückgabe: Ereignis schlucken?
    pub fn on_event(&mut self, name: &str, down: bool, pressed_dictation: bool) -> bool {
        let Some(i) = mouse_index(name) else { return false };
        self.held[i] = down;
        if down {
            self.swallowed[i] = pressed_dictation;
            pressed_dictation
        } else {
            std::mem::take(&mut self.swallowed[i])
        }
    }

    /// Hält der Nutzer die Maustaste laut Hook noch? (`GetAsyncKeyState` sieht geschluckte Tasten nicht.)
    pub fn held(&self, name: &str) -> bool {
        mouse_index(name).is_some_and(|i| self.held[i])
    }
}

/// AltGr schickt auf deutschen Layouts vor „Alt rechts“ ein künstliches „Strg links“ (Scancode 0x21D). Für Kombinationen
/// zählt es nicht als gehaltene Taste, sonst würde `rightalt` dort nie exakt passen.
pub fn is_altgr_shadow_ctrl(vk: u32, scan: u32) -> bool {
    vk == 0xA2 && scan == 0x21D
}

/// Eine allein gehaltene Alt- oder Windows-Taste öffnet beim Loslassen Menüleiste bzw. Startmenü. Liegt die Diktat-Taste
/// nur auf solchen Tasten, schickt der Hook direkt vor dem Loslassen eine wirkungslose Maskentaste. Beim Drücken reicht nicht:
/// auf Layouts ohne AltGr (US) öffnete die Menüleiste trotzdem und schluckte den ersten Buchstaben des Diktats.
pub fn needs_menu_mask(chord: &Chord) -> bool {
    chord.is_modifier_only() && chord.tokens().iter().any(|t| t.ends_with("alt") || t.ends_with("super"))
}

/// Tastencode ohne Belegung, der nur den „allein gedrückt“-Zustand von Alt/Windows aufhebt
pub const MENU_MASK_VK: u16 = 0xE8;

/// Drückt jemand in dieser Zeit nach dem Auslösen eine weitere Taste, war die Diktat-Taste Teil einer Tastenkombination
/// (AltGr+Q für „@“) und kein Diktat.
pub const CANCEL_WINDOW_MS: u32 = 2000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TalkEvent {
    Pressed,
    Released,
    /// Die Taste gehörte zu einer Tastenkombination: Aufnahme verwerfen, nichts zustellen
    Cancelled,
}

/// Diktat-Taste über dem `ChordMatcher`. Für Kombinationen mit Haupttaste (`ctrl+alt+space`) reicht der Matcher. Liegt die
/// Diktat-Taste nur auf Modifiern (`rightalt`), tippt der Nutzer mit derselben Taste auch Zeichen: eine fremde Taste kurz
/// nach dem Auslösen bricht darum ab, und bis die Diktat-Taste losgelassen ist, löst nichts mehr aus. Später gedrückte
/// fremde Tasten beenden ein laufendes Diktat nicht.
pub struct TalkKey {
    chord: Chord,
    matcher: ChordMatcher,
    engaged: bool,
    locked: bool,
    since_ms: u32,
    unmasked: bool,
}

impl TalkKey {
    pub fn new(chord: Chord) -> Self {
        Self { matcher: ChordMatcher::new(chord.clone()), chord, engaged: false, locked: false, since_ms: 0, unmasked: false }
    }

    pub fn chord(&self) -> &Chord {
        &self.chord
    }

    fn owns(&self, key: &str) -> bool {
        self.chord.tokens().iter().any(|t| t == key || (is_modifier(t) && (key == format!("left{t}") || key == format!("right{t}"))))
    }

    /// Gehört vor dieses Ereignis die Maskentaste? Nur beim Loslassen der eigenen Alt-/Windows-Taste und nur, wenn sie seit dem
    /// letzten Mal ein Diktat ausgelöst hat: ein bloßes Alt öffnet die Menüleiste weiterhin.
    pub fn mask_before(&mut self, ev: &KeyEvent) -> bool {
        let opens_menu = ev.key.ends_with("alt") || ev.key.ends_with("super");
        !ev.down && opens_menu && self.owns(&ev.key) && std::mem::take(&mut self.unmasked)
    }

    /// `now_ms` ist die Zeit des Ereignisses (Millisekunden, darf überlaufen).
    pub fn feed(&mut self, ev: &KeyEvent, now_ms: u32) -> Option<TalkEvent> {
        let change = self.matcher.feed(ev);
        if !self.chord.is_modifier_only() {
            return change.map(|pressed| if pressed { TalkEvent::Pressed } else { TalkEvent::Released });
        }
        let own = self.owns(&ev.key);
        if self.locked {
            if own && !ev.down && !self.matcher.is_active() {
                self.locked = false;
            }
            return None;
        }
        if !self.engaged {
            if change == Some(true) {
                self.engaged = true;
                self.unmasked = needs_menu_mask(&self.chord);
                self.since_ms = now_ms;
                return Some(TalkEvent::Pressed);
            }
            return None;
        }
        if own && !ev.down {
            self.engaged = false;
            return Some(TalkEvent::Released);
        }
        if !own && ev.down && now_ms.wrapping_sub(self.since_ms) <= CANCEL_WINDOW_MS {
            self.engaged = false;
            self.locked = true;
            return Some(TalkEvent::Cancelled);
        }
        None
    }
}

/// So viele Leerzeichen ersetzen einen Tabulator im Diktat
const TAB_SPACES: usize = 4;

/// Ein Schritt beim Tippen: eine UTF-16-Einheit als Unicode-Zeichen, oder ein Zeilenumbruch als Umschalt+Enter (Unicode-`\n`
/// löst in vielen Apps keinen Zeilenumbruch aus). Umschalt+Enter bricht nur die Zeile um; ein bloßes Enter schickte in Teams,
/// Slack oder Outlook die halbe Nachricht ab. Tabulatoren werden zu Leerzeichen, denn Tab sprang ins nächste Formularfeld.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stroke {
    Unit(u16),
    ShiftEnter,
}

pub fn plan_keystrokes(text: &str) -> Vec<Stroke> {
    let mut out = Vec::new();
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\r' => {
                if chars.peek() == Some(&'\n') {
                    chars.next();
                }
                out.push(Stroke::ShiftEnter);
            }
            '\n' => out.push(Stroke::ShiftEnter),
            '\t' => out.extend(std::iter::repeat_n(Stroke::Unit(b' ' as u16), TAB_SPACES)),
            c => {
                let mut buf = [0u16; 2];
                out.extend(c.encode_utf16(&mut buf).iter().map(|u| Stroke::Unit(*u)));
            }
        }
    }
    out
}

/// Wandelt ein `TalkEvent` in ein `HotkeyEvent`, das den Abbruch selbst in der Warteschlange mitträgt.
pub fn to_hotkey_event(trigger: TriggerId, event: TalkEvent) -> crate::platform::hotkey::HotkeyEvent {
    crate::platform::hotkey::HotkeyEvent {
        trigger,
        pressed: event == TalkEvent::Pressed,
        cancelled: event == TalkEvent::Cancelled,
    }
}

/// Angereichertes Windows-Tastenereignis: jedes Drücken bekommt im Hook eine monoton steigende `recording_id`, und
/// Loslassen/Abbruch tragen genau die Kennung ihres Drucks. Vordergrundfenster und Hook-Zeitstempel werden direkt beim
/// Auslösen erfasst, nicht erst verspätet beim Abholen im Hotkey-Thread.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WindowsHotkeyEvent {
    pub trigger: TriggerId,
    pub recording_id: u64,
    pub pressed: bool,
    pub cancelled: bool,
    /// HWND (als Zahl) im Vordergrund beim Drücken
    pub foreground: Option<isize>,
    /// Zeitstempel aus KBDLLHOOKSTRUCT/MSLLHOOKSTRUCT (`time`, Millisekunden seit Systemstart, darf überlaufen)
    pub time_ms: u32,
}

impl WindowsHotkeyEvent {
    /// Kombination `(trigger_id, recording_id)`, an die Start, Release und Cancel gebunden werden
    pub fn binding(&self) -> (TriggerId, u64) {
        (self.trigger, self.recording_id)
    }
}

/// Ein registrierter Windows-Auslöser: `TalkKey` plus Bindung an die monotone Aufnahme-Kennung. Ein verspätetes
/// Loslassen/Abbruch eines älteren Drucks trägt dessen alte Kennung und kann so nie die nächste Aufnahme treffen.
pub struct TriggerKey {
    trigger: TriggerId,
    key: TalkKey,
    recording_id: Option<u64>,
}

impl TriggerKey {
    pub fn new(trigger: TriggerId, chord: Chord) -> Self {
        Self { trigger, key: TalkKey::new(chord), recording_id: None }
    }

    pub fn trigger(&self) -> TriggerId {
        self.trigger
    }

    pub fn chord(&self) -> &Chord {
        self.key.chord()
    }

    pub fn mask_before(&mut self, ev: &KeyEvent) -> bool {
        self.key.mask_before(ev)
    }

    /// `next_id` ist der globale, monotone Zähler (0 = noch keine Aufnahme). `foreground` wird beim Drücken übernommen.
    pub fn feed(&mut self, ev: &KeyEvent, now_ms: u32, next_id: &mut u64, foreground: Option<isize>) -> Option<WindowsHotkeyEvent> {
        let talk = self.key.feed(ev, now_ms)?;
        let recording_id = match talk {
            TalkEvent::Pressed => {
                *next_id = next_id.wrapping_add(1);
                if *next_id == 0 {
                    *next_id = 1; // 0 bleibt für „keine Kennung“
                }
                self.recording_id = Some(*next_id);
                *next_id
            }
            TalkEvent::Released | TalkEvent::Cancelled => self.recording_id.take().unwrap_or(0),
        };
        Some(WindowsHotkeyEvent {
            trigger: self.trigger,
            recording_id,
            pressed: talk == TalkEvent::Pressed,
            cancelled: talk == TalkEvent::Cancelled,
            foreground: if talk == TalkEvent::Pressed { foreground } else { None },
            time_ms: now_ms,
        })
    }
}

#[cfg(windows)]
mod win {
    use super::*;
    use crate::platform::chord::KeyEvent;
    use crate::platform::hotkey::{GlobalHotkey, HotkeyBackend, HotkeyError, HotkeyEvent, TriggerId};
    use crate::platform::injector::{InjectError, TextInjector};
    use std::sync::mpsc::{channel, Receiver, Sender};
    use std::sync::{Mutex, OnceLock};
    use windows_sys::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::System::Threading::{GetCurrentThread, GetCurrentThreadId, SetThreadPriority, THREAD_PRIORITY_TIME_CRITICAL};
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE, VK_RETURN, VK_SHIFT,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        CallNextHookEx, GetForegroundWindow, GetMessageW, PeekMessageW, PostThreadMessageW, SetWindowsHookExW, UnhookWindowsHookEx, HHOOK, KBDLLHOOKSTRUCT,
        LLKHF_INJECTED, LLMHF_INJECTED, MSG, MSLLHOOKSTRUCT, PM_NOREMOVE, WH_KEYBOARD_LL, WH_MOUSE_LL, WM_APP, WM_KEYDOWN, WM_KEYUP, WM_QUIT, WM_SYSKEYDOWN,
        WM_SYSKEYUP,
    };

    /// Thread-Nachrichten an den Hook-Thread: Maus-Hook an/aus (nur solange ein Auslöser eine Maustaste nutzt)
    const WM_MOUSE_HOOK_ON: u32 = WM_APP + 0x51;
    const WM_MOUSE_HOOK_OFF: u32 = WM_APP + 0x52;

    // MARK: SendInput

    pub struct WindowsInjector;

    fn key_input(vk: u16, scan: u16, flags: u32) -> INPUT {
        INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: vk, wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: 0 } } }
    }

    fn inputs_for(strokes: &[Stroke]) -> Vec<INPUT> {
        let mut v = Vec::with_capacity(strokes.len() * 2);
        for s in strokes {
            match *s {
                Stroke::Unit(u) => {
                    v.push(key_input(0, u, KEYEVENTF_UNICODE));
                    v.push(key_input(0, u, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP));
                }
                Stroke::ShiftEnter => {
                    v.push(key_input(VK_SHIFT, 0, 0));
                    v.push(key_input(VK_RETURN, 0, 0));
                    v.push(key_input(VK_RETURN, 0, KEYEVENTF_KEYUP));
                    v.push(key_input(VK_SHIFT, 0, KEYEVENTF_KEYUP));
                }
            }
        }
        v
    }

    impl TextInjector for WindowsInjector {
        fn name(&self) -> &'static str {
            "SendInput (KEYEVENTF_UNICODE)"
        }

        fn insert(&self, text: &str) -> Result<(), InjectError> {
            let strokes = plan_keystrokes(text);
            for chunk in strokes.chunks(100) {
                let inputs = inputs_for(chunk);
                // SAFETY: `inputs` ist ein gültiger Puffer aus `inputs.len()` INPUT-Strukturen der angegebenen Größe.
                let sent = unsafe { SendInput(inputs.len() as u32, inputs.as_ptr(), std::mem::size_of::<INPUT>() as i32) };
                if sent as usize != inputs.len() {
                    return Err(InjectError::Command {
                        program: "SendInput".into(),
                        status: sent as i32,
                        stderr: "Eingabe blockiert (Ziel-App läuft mit höheren Rechten, UIPI?)".into(),
                    });
                }
            }
            Ok(())
        }
    }

    // MARK: Tastatur-Hook

    fn foreground_window() -> Option<isize> {
        // SAFETY: reine Abfrage des Vordergrundfensters; 0 bedeutet kein Fenster (z. B. Sperrbildschirm).
        let hwnd = unsafe { GetForegroundWindow() } as isize;
        (hwnd != 0).then_some(hwnd)
    }

    struct HookState {
        keys: Vec<TriggerKey>,
        /// Nur im vollständigen Modus offen; der Tray-Modus nutzt ausschließlich `win_tx` (kein zweiter, ungenutzter Kanal).
        tx: Option<Sender<HotkeyEvent>>,
        win_tx: Sender<WindowsHotkeyEvent>,
        next_recording_id: u64,
        mouse: MouseSwallow,
    }

    fn state() -> &'static Mutex<Option<HookState>> {
        static S: OnceLock<Mutex<Option<HookState>>> = OnceLock::new();
        S.get_or_init(|| Mutex::new(None))
    }

    unsafe extern "system" fn hook_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
        if code >= 0 && lparam != 0 {
            // SAFETY: bei WH_KEYBOARD_LL zeigt `lparam` auf eine gültige KBDLLHOOKSTRUCT für die Dauer des Aufrufs.
            let info = &*(lparam as *const KBDLLHOOKSTRUCT);
            let injected = info.flags & LLKHF_INJECTED != 0; // eigenes SendInput (Text einfügen) löst nichts aus
            let down = matches!(wparam as u32, WM_KEYDOWN | WM_SYSKEYDOWN);
            let up = matches!(wparam as u32, WM_KEYUP | WM_SYSKEYUP);
            if !injected && (down || up) && !is_altgr_shadow_ctrl(info.vkCode, info.scanCode) {
                // Auch Tasten ohne Namen (z. B. „<“ auf deutschen Tastaturen) zählen als fremde Taste.
                let name = name_for_vk(info.vkCode).unwrap_or_else(|| format!("vk{:02x}", info.vkCode));
                let mut mask = false;
                if let Ok(mut guard) = state().lock() {
                    if let Some(st) = guard.as_mut() {
                        let ev = KeyEvent { key: name, down };
                        let mut next = st.next_recording_id;
                        for key in st.keys.iter_mut() {
                            mask |= key.mask_before(&ev);
                            // Vordergrundfenster genau im Hook-Auslöser erfassen, nicht erst beim späteren Abholen.
                            let Some(mut event) = key.feed(&ev, info.time, &mut next, None) else { continue };
                            if event.pressed {
                                event.foreground = foreground_window();
                            }
                            if let Some(tx) = &st.tx {
                                let _ = tx.send(HotkeyEvent { trigger: event.trigger, pressed: event.pressed, cancelled: event.cancelled });
                            }
                            let _ = st.win_tx.send(event);
                        }
                        st.next_recording_id = next;
                    }
                }
                if mask {
                    let inputs = [key_input(MENU_MASK_VK, 0, 0), key_input(MENU_MASK_VK, 0, KEYEVENTF_KEYUP)];
                    // SAFETY: gültiger Puffer aus zwei INPUT-Strukturen; die Ereignisse tragen LLKHF_INJECTED und
                    // werden oben übersprungen.
                    SendInput(inputs.len() as u32, inputs.as_ptr(), std::mem::size_of::<INPUT>() as i32);
                }
            }
        }
        CallNextHookEx(std::ptr::null_mut(), code, wparam, lparam)
    }

    unsafe extern "system" fn mouse_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
        if code >= 0 && lparam != 0 {
            // SAFETY: bei WH_MOUSE_LL zeigt `lparam` auf eine gültige MSLLHOOKSTRUCT für die Dauer des Aufrufs.
            let info = &*(lparam as *const MSLLHOOKSTRUCT);
            if info.flags & LLMHF_INJECTED == 0 {
                if let Some((name, down)) = mouse_event(wparam as u32, info.mouseData) {
                    let mut swallow = false;
                    if let Ok(mut guard) = state().lock() {
                        if let Some(st) = guard.as_mut() {
                            let ev = KeyEvent { key: name.to_string(), down };
                            let mut pressed = false;
                            let mut next = st.next_recording_id;
                            // Nur Auslöser mit Maustaste hören Mausereignisse: ein Klick bricht kein AltGr-Diktat ab.
                            for key in st.keys.iter_mut().filter(|k| k.chord().uses_mouse()) {
                                let Some(mut event) = key.feed(&ev, info.time, &mut next, None) else { continue };
                                if event.pressed {
                                    event.foreground = foreground_window();
                                }
                                pressed |= event.pressed;
                                if let Some(tx) = &st.tx {
                                    let _ = tx.send(HotkeyEvent { trigger: event.trigger, pressed: event.pressed, cancelled: event.cancelled });
                                }
                                let _ = st.win_tx.send(event);
                            }
                            st.next_recording_id = next;
                            swallow = st.mouse.on_event(name, down, pressed);
                        }
                    }
                    if swallow {
                        // Browser und Explorer sehen weder Drücken noch Loslassen: kein Zurück/Vor während des Diktats
                        return 1;
                    }
                }
            }
        }
        CallNextHookEx(std::ptr::null_mut(), code, wparam, lparam)
    }

    /// Hält der Nutzer die Maustaste (`mouse3`/`mouse4`/`mouse5`) laut Hook noch? Für die Erholung nach verpasstem
    /// Loslassen: `GetAsyncKeyState` meldet geschluckte Maustasten nie als gedrückt.
    pub fn mouse_button_held(name: &str) -> bool {
        state().lock().ok().and_then(|g| g.as_ref().map(|st| st.mouse.held(name))).unwrap_or(false)
    }

    pub struct WindowsHotkey {
        rx: Option<Receiver<HotkeyEvent>>,
        win_rx: Option<Receiver<WindowsHotkeyEvent>>,
        thread_id: Option<u32>,
        join: Option<std::thread::JoinHandle<()>>,
        legacy_events: bool,
    }

    impl WindowsHotkey {
        pub fn new() -> Self {
            Self { rx: None, win_rx: None, thread_id: None, join: None, legacy_events: true }
        }

        /// Tray-Modus: nur der reichhaltige Ereigniskanal mit Bindung/Vordergrund/Zeitstempel wird angelegt; der
        /// ungenutzte zweite Kanal bleibt geschlossen.
        pub fn tray() -> Self {
            Self { rx: None, win_rx: None, thread_id: None, join: None, legacy_events: false }
        }

        /// Angereicherte Ereignisse mit `(trigger_id, recording_id)`, Vordergrundfenster und Hook-Zeitstempel. Nur einmal abholbar.
        pub fn trigger_events(&mut self) -> Option<Receiver<WindowsHotkeyEvent>> {
            self.win_rx.take()
        }

        fn ensure_hook(&mut self) -> Result<(), HotkeyError> {
            if self.thread_id.is_some() {
                return Ok(());
            }
            let (tx, rx) = if self.legacy_events { let (tx, rx) = channel(); (Some(tx), Some(rx)) } else { (None, None) };
            let (win_tx, win_rx) = channel();
            *state().lock().unwrap() = Some(HookState { keys: vec![], tx, win_tx, next_recording_id: 0, mouse: MouseSwallow::default() });
            self.rx = rx;
            self.win_rx = Some(win_rx);
            let (ready_tx, ready_rx) = channel::<Result<u32, String>>();
            let join = std::thread::spawn(move || {
                // SAFETY: Hook und Nachrichtenschleife leben in diesem Thread; `hook_proc` ist eine gültige HOOKPROC.
                unsafe {
                    // Der Low-Level-Hook muss in unter einer Sekunde antworten (LowLevelHooksTimeout), sonst wirft Windows ihn bei
                    // Last still weg, und die Taste reagiert nie wieder. Dieser Thread tut nichts anderes: höchste Priorität.
                    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
                    let hmod = GetModuleHandleW(std::ptr::null());
                    let hook = SetWindowsHookExW(WH_KEYBOARD_LL, Some(hook_proc), hmod, 0);
                    if hook.is_null() {
                        let _ = ready_tx.send(Err("SetWindowsHookExW lieferte kein Handle".into()));
                        return;
                    }
                    let mut msg: MSG = std::mem::zeroed();
                    // Nachrichtenschlange anlegen, bevor andere Threads Nachrichten hierher schicken
                    PeekMessageW(&mut msg, std::ptr::null_mut(), WM_APP, WM_APP, PM_NOREMOVE);
                    let _ = ready_tx.send(Ok(GetCurrentThreadId()));
                    let mut mouse: HHOOK = std::ptr::null_mut();
                    while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
                        match msg.message {
                            WM_MOUSE_HOOK_ON if mouse.is_null() => mouse = SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_proc), hmod, 0),
                            WM_MOUSE_HOOK_OFF if !mouse.is_null() => {
                                UnhookWindowsHookEx(mouse);
                                mouse = std::ptr::null_mut();
                            }
                            _ => {}
                        }
                    }
                    if !mouse.is_null() {
                        UnhookWindowsHookEx(mouse);
                    }
                    UnhookWindowsHookEx(hook);
                }
            });
            match ready_rx.recv() {
                Ok(Ok(id)) => {
                    self.thread_id = Some(id);
                    self.join = Some(join);
                    Ok(())
                }
                Ok(Err(e)) => Err(HotkeyError::Command { program: "SetWindowsHookExW".into(), detail: e }),
                Err(e) => Err(HotkeyError::Command { program: "SetWindowsHookExW".into(), detail: e.to_string() }),
            }
        }

        /// Maus-Hook nur, solange ein Auslöser eine Maustaste nutzt (jeder Mausklick läuft sonst unnötig durch Tell)
        fn sync_mouse_hook(&self) {
            let Some(id) = self.thread_id else { return };
            let wanted = state().lock().unwrap().as_ref().is_some_and(|st| st.keys.iter().any(|k| k.chord().uses_mouse()));
            // SAFETY: Thread-Nachricht an den eigenen Hook-Thread; scheitert sie, bleibt der Zustand unverändert.
            unsafe {
                PostThreadMessageW(id, if wanted { WM_MOUSE_HOOK_ON } else { WM_MOUSE_HOOK_OFF }, 0, 0);
            }
        }
    }

    impl Default for WindowsHotkey {
        fn default() -> Self {
            Self::new()
        }
    }

    impl GlobalHotkey for WindowsHotkey {
        fn backend(&self) -> HotkeyBackend {
            HotkeyBackend::Windows
        }

        fn register(&mut self, trigger: TriggerId, chord: &Chord) -> Result<(), HotkeyError> {
            if chord_vks(chord).is_none() {
                return Err(HotkeyError::Command { program: "tell".into(), detail: format!("Taste in „{chord}“ hat keinen Windows-Tastencode") });
            }
            self.ensure_hook()?;
            let mut guard = state().lock().unwrap();
            let st = guard.as_mut().expect("Hook-Zustand");
            st.keys.retain(|k| k.trigger() != trigger);
            st.keys.push(TriggerKey::new(trigger, chord.clone()));
            drop(guard);
            self.sync_mouse_hook();
            Ok(())
        }

        fn unregister(&mut self, trigger: TriggerId, _chord: &Chord) -> Result<(), HotkeyError> {
            if let Some(st) = state().lock().unwrap().as_mut() {
                st.keys.retain(|k| k.trigger() != trigger);
            }
            self.sync_mouse_hook();
            Ok(())
        }

        fn events(&mut self) -> Option<Receiver<HotkeyEvent>> {
            self.rx.take()
        }
    }

    impl Drop for WindowsHotkey {
        fn drop(&mut self) {
            if let Some(id) = self.thread_id.take() {
                // SAFETY: beendet die Nachrichtenschleife des eigenen Hook-Threads.
                unsafe {
                    PostThreadMessageW(id, WM_QUIT, 0, 0);
                }
                if let Some(j) = self.join.take() {
                    let _ = j.join();
                }
            }
            *state().lock().unwrap() = None;
        }
    }
}

#[cfg(windows)]
pub use win::{mouse_button_held, WindowsHotkey, WindowsInjector};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn key_names_map_to_vk_and_back() {
        assert_eq!(vk_for("a"), Some(0x41));
        assert_eq!(vk_for("5"), Some(0x35));
        assert_eq!(vk_for("f1"), Some(0x70));
        assert_eq!(vk_for("f24"), Some(0x87));
        assert_eq!(vk_for("rightalt"), Some(0xA5));
        assert_eq!(vk_for("nope"), None);
        for n in ["a", "z", "7", "f9", "rightalt", "leftctrl", "space", "grave"] {
            assert_eq!(name_for_vk(vk_for(n).unwrap() as u32).as_deref(), Some(n), "{n}");
        }
        assert!(chord_vks(&Chord::parse("ctrl+alt+space").unwrap()).is_some());
    }

    #[test]
    fn mouse_buttons_map_to_vks_and_hook_messages() {
        assert_eq!(vk_for("mouse3"), Some(0x04));
        assert_eq!(vk_for("mouse4"), Some(0x05));
        assert_eq!(vk_for("mouse5"), Some(0x06));
        assert!(chord_vks(&Chord::parse("ctrl+mouse4").unwrap()).is_some());
        assert_eq!(mouse_event(0x020B, 1 << 16), Some(("mouse4", true)));
        assert_eq!(mouse_event(0x020C, 2 << 16), Some(("mouse5", false)));
        assert_eq!(mouse_event(0x0207, 0), Some(("mouse3", true)));
        assert_eq!(mouse_event(0x020B, 3 << 16), None);
        assert_eq!(mouse_event(0x0201, 0), None, "linke Taste nie");
        assert!(!needs_menu_mask(&Chord::parse("mouse4").unwrap()));
    }

    #[test]
    fn bound_thumb_button_is_swallowed_down_and_up_only_when_it_dictates() {
        let mut key = talk("mouse4");
        let mut sw = MouseSwallow::default();
        let pressed = key.feed(&KeyEvent::down("mouse4"), 0) == Some(TalkEvent::Pressed);
        assert!(pressed && sw.on_event("mouse4", true, pressed), "Drücken geschluckt: Browser springt nicht zurück");
        assert!(sw.held("mouse4"));
        assert_eq!(key.feed(&KeyEvent::up("mouse4"), 900), Some(TalkEvent::Released));
        assert!(sw.on_event("mouse4", false, false), "Loslassen ebenso");
        assert!(!sw.held("mouse4"));

        // ctrl+mouse4 ohne Strg: kein Diktat, Zurück im Browser bleibt erhalten
        let mut ctrl = talk("ctrl+mouse4");
        let pressed = ctrl.feed(&KeyEvent::down("mouse4"), 0) == Some(TalkEvent::Pressed);
        assert!(!pressed && !sw.on_event("mouse4", true, pressed));
        assert_eq!(ctrl.feed(&KeyEvent::up("mouse4"), 5), None);
        assert!(!sw.on_event("mouse4", false, false));
        // mit Strg schon
        ctrl.feed(&KeyEvent::down("leftctrl"), 10);
        assert_eq!(ctrl.feed(&KeyEvent::down("mouse4"), 20), Some(TalkEvent::Pressed));
        assert!(sw.on_event("mouse4", true, true));
        assert!(!sw.held("mouse5") && !sw.on_event("mouse1", true, true));
    }

    #[test]
    fn altgr_shadow_ctrl_and_menu_mask() {
        assert!(is_altgr_shadow_ctrl(0xA2, 0x21D));
        assert!(!is_altgr_shadow_ctrl(0xA2, 0x1D), "echtes Strg links zählt");
        assert!(!is_altgr_shadow_ctrl(0xA5, 0x21D));
        for (chord, mask) in [("rightalt", true), ("alt", true), ("ctrl+super", true), ("rightctrl", false), ("ctrl+shift", false), ("alt+space", false), ("f9", false)] {
            assert_eq!(needs_menu_mask(&Chord::parse(chord).unwrap()), mask, "{chord}");
        }
        assert_eq!(vk_for("nope"), None);
        assert_eq!(name_for_vk(MENU_MASK_VK as u32), None, "die Maskentaste ist keine Kombinationstaste");
    }

    fn talk(chord: &str) -> TalkKey {
        TalkKey::new(Chord::parse(chord).unwrap())
    }

    #[test]
    fn menu_mask_comes_right_before_the_dictation_key_goes_up() {
        let mut key = talk("rightalt");
        let mut feed = |ev: KeyEvent, t| (key.mask_before(&ev), key.feed(&ev, t));
        assert_eq!(feed(KeyEvent::down("rightalt"), 0), (false, Some(TalkEvent::Pressed)));
        assert_eq!(feed(KeyEvent::down("rightalt"), 500), (false, None), "Tastenwiederholung");
        assert_eq!(feed(KeyEvent::up("rightalt"), 900), (true, Some(TalkEvent::Released)));
        assert_eq!(feed(KeyEvent::down("leftalt"), 1000), (false, None));
        assert_eq!(feed(KeyEvent::up("leftalt"), 1100), (false, None), "das andere Alt öffnet Menüs wie immer");

        // Strg zuerst losgelassen: die Maske gehört trotzdem vor das Alt; ein Alt ohne Diktat bleibt unberührt
        let mut key = talk("ctrl+alt");
        for ev in [KeyEvent::down("leftctrl"), KeyEvent::down("leftalt"), KeyEvent::up("leftctrl")] {
            assert!(!key.mask_before(&ev));
            key.feed(&ev, 0);
        }
        for expected in [true, false] {
            assert_eq!(key.mask_before(&KeyEvent::up("leftalt")), expected);
            key.feed(&KeyEvent::up("leftalt"), 10);
            key.feed(&KeyEvent::down("leftalt"), 20);
        }
    }

    #[test]
    fn altgr_plus_character_held_half_a_second_never_becomes_a_dictation() {
        let mut key = talk("rightalt");
        assert_eq!(key.feed(&KeyEvent::down("rightalt"), 1000), Some(TalkEvent::Pressed));
        assert_eq!(key.feed(&KeyEvent::down("q"), 1080), Some(TalkEvent::Cancelled));
        // Q bleibt 500 ms gehalten (Tastenwiederholung), dann lässt der Nutzer beide los.
        let mut later = Vec::new();
        for t in (1110..1580).step_by(30) {
            later.push(key.feed(&KeyEvent::down("q"), t));
            later.push(key.feed(&KeyEvent::down("rightalt"), t));
        }
        later.push(key.feed(&KeyEvent::up("q"), 1580));
        later.push(key.feed(&KeyEvent::down("e"), 1600));
        later.push(key.feed(&KeyEvent::up("e"), 1650));
        later.push(key.feed(&KeyEvent::up("rightalt"), 1700));
        assert!(later.iter().all(Option::is_none), "nach dem Abbruch löst nichts mehr aus, auch kein „losgelassen“: {later:?}");
        // Danach diktiert dieselbe Taste wieder normal.
        assert_eq!(key.feed(&KeyEvent::down("rightalt"), 3000), Some(TalkEvent::Pressed));
        assert_eq!(key.feed(&KeyEvent::down("rightalt"), 3500), None, "Tastenwiederholung der Diktat-Taste selbst");
        assert_eq!(key.feed(&KeyEvent::up("rightalt"), 9000), Some(TalkEvent::Released));
    }

    #[test]
    fn keys_without_a_name_and_extra_modifiers_cancel_too() {
        let mut key = talk("rightalt");
        key.feed(&KeyEvent::down("rightalt"), 0);
        assert_eq!(key.feed(&KeyEvent::down("vke2"), 50), Some(TalkEvent::Cancelled), "AltGr+< für „|“");
        key.feed(&KeyEvent::up("vke2"), 90);
        key.feed(&KeyEvent::up("rightalt"), 100);

        assert_eq!(key.feed(&KeyEvent::down("rightalt"), 200), Some(TalkEvent::Pressed));
        assert_eq!(key.feed(&KeyEvent::down("leftshift"), 300), Some(TalkEvent::Cancelled));
        assert_eq!(key.feed(&KeyEvent::up("leftshift"), 400), None, "Umschalt loslassen startet kein neues Diktat");
        assert_eq!(key.feed(&KeyEvent::up("rightalt"), 500), None);
    }

    #[test]
    fn a_key_bumped_late_in_a_dictation_does_not_end_it() {
        let mut key = talk("rightalt");
        assert_eq!(key.feed(&KeyEvent::down("rightalt"), u32::MAX - 500), Some(TalkEvent::Pressed));
        // Die Zeit des Hooks läuft über; der Abstand zählt trotzdem.
        let late = CANCEL_WINDOW_MS;
        assert_eq!(key.feed(&KeyEvent::down("a"), late), None);
        assert_eq!(key.feed(&KeyEvent::up("a"), late + 40), None);
        assert_eq!(key.feed(&KeyEvent::down("leftshift"), late + 100), None);
        assert_eq!(key.feed(&KeyEvent::up("leftshift"), late + 200), None);
        assert_eq!(key.feed(&KeyEvent::up("rightalt"), late + 60_000), Some(TalkEvent::Released));
    }

    #[test]
    fn chords_with_a_main_key_behave_like_the_matcher() {
        let mut key = talk("ctrl+alt+space");
        assert_eq!(key.feed(&KeyEvent::down("leftctrl"), 0), None);
        assert_eq!(key.feed(&KeyEvent::down("leftalt"), 10), None);
        assert_eq!(key.feed(&KeyEvent::down("space"), 20), Some(TalkEvent::Pressed));
        assert_eq!(key.feed(&KeyEvent::down("x"), 30), None);
        assert_eq!(key.feed(&KeyEvent::up("space"), 900), Some(TalkEvent::Released));

        let mut both = talk("ctrl+super");
        assert_eq!(both.feed(&KeyEvent::down("rightctrl"), 0), None);
        assert_eq!(both.feed(&KeyEvent::down("leftsuper"), 10), Some(TalkEvent::Pressed));
        assert_eq!(both.feed(&KeyEvent::up("rightctrl"), 5000), Some(TalkEvent::Released), "generische Modifier gehören zur Kombination");
    }

    #[test]
    fn newlines_never_send_a_plain_enter_and_tabs_never_jump_fields() {
        for text in ["a\nb", "a\r\nb", "a\rb"] {
            assert_eq!(plan_keystrokes(text), vec![Stroke::Unit('a' as u16), Stroke::ShiftEnter, Stroke::Unit('b' as u16)], "{text:?}");
        }
        assert_eq!(plan_keystrokes("\n\n").len(), 2, "jeder Umbruch einzeln");
        assert!(plan_keystrokes("x\ty").iter().all(|s| matches!(s, Stroke::Unit(_))), "kein Tab-Tastendruck");
        assert_eq!(plan_keystrokes("\t"), vec![Stroke::Unit(0x20); 4]);
    }

    #[test]
    fn keystroke_plan_handles_unicode_newlines_and_surrogates() {
        let p = plan_keystrokes("aä\r\nb\tc😀");
        assert_eq!(
            p,
            vec![
                Stroke::Unit('a' as u16),
                Stroke::Unit('ä' as u16),
                Stroke::ShiftEnter,
                Stroke::Unit('b' as u16),
                Stroke::Unit(' ' as u16),
                Stroke::Unit(' ' as u16),
                Stroke::Unit(' ' as u16),
                Stroke::Unit(' ' as u16),
                Stroke::Unit('c' as u16),
                Stroke::Unit(0xD83D),
                Stroke::Unit(0xDE00),
            ]
        );
    }

    #[test]
    fn trigger_keys_bind_each_press_to_a_monotonic_recording_id_and_capture_the_target_at_press_time() {
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("rightalt").unwrap());
        let mut next = 0u64;
        let press = key.feed(&KeyEvent::down("rightalt"), 1000, &mut next, Some(0x1234)).unwrap();
        assert_eq!(press.binding(), (TriggerId::Primary, 1));
        assert!(press.pressed && !press.cancelled);
        assert_eq!((press.foreground, press.time_ms), (Some(0x1234), 1000), "Ziel und Zeit direkt am Trigger");
        let cancel = key.feed(&KeyEvent::down("q"), 1050, &mut next, Some(0x9999)).unwrap();
        assert_eq!(cancel.binding(), (TriggerId::Primary, 1), "Abbruch trägt dieselbe Kennung");
        assert!(cancel.cancelled && cancel.foreground.is_none());
        assert_eq!(cancel.time_ms, 1050);
        // Nächster Druck (nach dem gesperrten AltGr+Q) bekommt eine höhere Kennung.
        assert!(key.feed(&KeyEvent::up("q"), 1100, &mut next, None).is_none());
        assert!(key.feed(&KeyEvent::up("rightalt"), 1150, &mut next, None).is_none());
        let second = key.feed(&KeyEvent::down("rightalt"), 3000, &mut next, Some(0x5678)).unwrap();
        assert_eq!(second.binding(), (TriggerId::Primary, 2));
        assert_eq!((second.foreground, second.time_ms), (Some(0x5678), 3000));
        let release = key.feed(&KeyEvent::up("rightalt"), 4000, &mut next, Some(0xffff)).unwrap();
        assert_eq!(release.binding(), (TriggerId::Primary, 2));
        assert!(!release.pressed && !release.cancelled && release.foreground.is_none());
    }

    #[test]
    fn trigger_keys_with_a_main_key_only_emit_ids_for_pressed_released_pairs() {
        let mut key = TriggerKey::new(TriggerId::Secondary, Chord::parse("ctrl+alt+space").unwrap());
        let mut next = 0u64;
        assert!(key.feed(&KeyEvent::down("leftctrl"), 0, &mut next, None).is_none());
        assert!(key.feed(&KeyEvent::down("leftalt"), 10, &mut next, None).is_none());
        let press = key.feed(&KeyEvent::down("space"), 20, &mut next, Some(42)).unwrap();
        assert_eq!(press.binding(), (TriggerId::Secondary, 1));
        assert!(key.feed(&KeyEvent::down("x"), 30, &mut next, None).is_none(), "fremde Taste beendet laufendes Diktat nicht");
        let release = key.feed(&KeyEvent::up("space"), 500, &mut next, None).unwrap();
        assert_eq!(release.binding(), (TriggerId::Secondary, 1));
        assert!(!release.pressed && !release.cancelled);
    }

    #[test]
    fn queued_cancellation_survives_a_subsequent_press_before_consumption() {
        use crate::platform::hotkey::{HotkeyEvent, TriggerId};
        let mut key = talk("rightalt");
        let (tx, rx) = std::sync::mpsc::channel();
        let feed = |key: &mut TalkKey, ev: KeyEvent, t: u32| {
            if let Some(te) = key.feed(&ev, t) {
                tx.send(to_hotkey_event(TriggerId::Primary, te)).unwrap();
            }
        };
        // AltGr+Q (Abbruch) und direkt darauf ein neuer Diktat-Druck, bevor der Consumer liest
        feed(&mut key, KeyEvent::down("rightalt"), 0);
        feed(&mut key, KeyEvent::down("q"), 100);
        feed(&mut key, KeyEvent::up("q"), 140);
        feed(&mut key, KeyEvent::up("rightalt"), 180);
        feed(&mut key, KeyEvent::down("rightalt"), 300);
        feed(&mut key, KeyEvent::up("rightalt"), 1000);

        let events: Vec<HotkeyEvent> = rx.try_iter().collect();
        assert_eq!(
            events,
            vec![
                HotkeyEvent { trigger: TriggerId::Primary, pressed: true, cancelled: false },
                HotkeyEvent { trigger: TriggerId::Primary, pressed: false, cancelled: true },
                HotkeyEvent { trigger: TriggerId::Primary, pressed: true, cancelled: false },
                HotkeyEvent { trigger: TriggerId::Primary, pressed: false, cancelled: false },
            ]
        );
    }
}
