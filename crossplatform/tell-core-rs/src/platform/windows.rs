//! Windows 11: globale Tasten per Low-Level-Hook (`SetWindowsHookExW(WH_KEYBOARD_LL)`) und Text-Einfügen per
//! `SendInput` mit `KEYEVENTF_UNICODE`. Die reinen Teile (Tastennamen, Tipp-Plan) sind plattformneutral und werden überall
//! getestet; die Win32-Aufrufe stehen unter `cfg(windows)` und werden per `cargo check --target x86_64-pc-windows-gnu` geprüft.

use super::chord::{is_modifier, Chord, ChordMatcher, KeyEvent};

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

/// AltGr schickt auf deutschen Layouts vor „Alt rechts“ ein künstliches „Strg links“ (Scancode 0x21D). Für Kombinationen
/// zählt es nicht als gehaltene Taste, sonst würde `rightalt` dort nie exakt passen.
pub fn is_altgr_shadow_ctrl(vk: u32, scan: u32) -> bool {
    vk == 0xA2 && scan == 0x21D
}

/// Eine allein gehaltene Alt- oder Windows-Taste öffnet beim Loslassen Menüleiste bzw. Startmenü. Liegt die Diktat-Taste
/// nur auf solchen Tasten, schickt der Hook beim Drücken eine wirkungslose Maskentaste hinterher.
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
}

impl TalkKey {
    pub fn new(chord: Chord) -> Self {
        Self { matcher: ChordMatcher::new(chord.clone()), chord, engaged: false, locked: false, since_ms: 0 }
    }

    pub fn chord(&self) -> &Chord {
        &self.chord
    }

    fn owns(&self, key: &str) -> bool {
        self.chord.tokens().iter().any(|t| t == key || (is_modifier(t) && (key == format!("left{t}") || key == format!("right{t}"))))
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
pub fn to_hotkey_event(trigger: crate::platform::hotkey::TriggerId, event: TalkEvent) -> crate::platform::hotkey::HotkeyEvent {
    crate::platform::hotkey::HotkeyEvent {
        trigger,
        pressed: event == TalkEvent::Pressed,
        cancelled: event == TalkEvent::Cancelled,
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
        CallNextHookEx, GetMessageW, PostThreadMessageW, SetWindowsHookExW, UnhookWindowsHookEx, KBDLLHOOKSTRUCT, LLKHF_INJECTED, MSG,
        WH_KEYBOARD_LL, WM_KEYDOWN, WM_KEYUP, WM_QUIT, WM_SYSKEYDOWN, WM_SYSKEYUP,
    };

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

    struct HookState {
        keys: Vec<(TriggerId, TalkKey)>,
        tx: Sender<HotkeyEvent>,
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
                        for (id, key) in st.keys.iter_mut() {
                            let Some(event) = key.feed(&ev, info.time) else { continue };
                            let he = to_hotkey_event(*id, event);
                            mask |= he.pressed && needs_menu_mask(key.chord());
                            let _ = st.tx.send(he);
                        }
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

    pub struct WindowsHotkey {
        rx: Option<Receiver<HotkeyEvent>>,
        thread_id: Option<u32>,
        join: Option<std::thread::JoinHandle<()>>,
    }

    impl WindowsHotkey {
        pub fn new() -> Self {
            Self { rx: None, thread_id: None, join: None }
        }

        fn ensure_hook(&mut self) -> Result<(), HotkeyError> {
            if self.thread_id.is_some() {
                return Ok(());
            }
            let (tx, rx) = channel();
            *state().lock().unwrap() = Some(HookState { keys: vec![], tx });
            self.rx = Some(rx);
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
                    let _ = ready_tx.send(Ok(GetCurrentThreadId()));
                    let mut msg: MSG = std::mem::zeroed();
                    while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {}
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
            st.keys.retain(|(id, _)| *id != trigger);
            st.keys.push((trigger, TalkKey::new(chord.clone())));
            Ok(())
        }

        fn unregister(&mut self, trigger: TriggerId, _chord: &Chord) -> Result<(), HotkeyError> {
            if let Some(st) = state().lock().unwrap().as_mut() {
                st.keys.retain(|(id, _)| *id != trigger);
            }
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
pub use win::{WindowsHotkey, WindowsInjector};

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
