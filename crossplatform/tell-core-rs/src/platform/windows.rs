//! Windows 11: globale Tasten per Low-Level-Hook (`SetWindowsHookExW(WH_KEYBOARD_LL)`, für Maustasten-Auslöser zusätzlich
//! `WH_MOUSE_LL`) und Text-Einfügen per
//! `SendInput` mit `KEYEVENTF_UNICODE`. Die reinen Teile (Tastennamen, Tipp-Plan) sind plattformneutral und werden überall
//! getestet; die Win32-Aufrufe stehen unter `cfg(windows)` und werden per `cargo check --target x86_64-pc-windows-gnu` geprüft.

use super::chord::{is_modifier, is_mouse_button, Chord, ChordMatcher, KeyEvent};
use super::hotkey::{CancelReason, TriggerId};
use std::collections::BTreeSet;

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

/// Tastencode für einen Namen aus dem Hook (`name_for_vk`, auch generische Modifier und unbenannte `vkXX`), für den Abgleich
/// mit `GetAsyncKeyState`. Maustasten: `None`, der Hook schluckt sie und kennt ihren Zustand selbst.
pub fn vk_for_hook_name(name: &str) -> Option<u16> {
    if is_mouse_button(name) {
        return None;
    }
    match name {
        "ctrl" => Some(0x11),
        "alt" => Some(0x12),
        "shift" => Some(0x10),
        _ => name.strip_prefix("vk").and_then(|h| u16::from_str_radix(h, 16).ok()).or_else(|| vk_for(name)),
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

    /// Fremder Eingabe-Desktop (UAC, Sperrbildschirm): dort losgelassene Tasten sieht der Hook nie. Alles gilt als oben,
    /// und das nächste Loslassen auf dem eigenen Desktop wird nicht mehr geschluckt.
    pub fn forget(&mut self) {
        *self = Self::default();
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

/// Umschalt, Strg, Alt und Windows, links und rechts. Hält der Nutzer eine davon, werden aus getippten Zeichen
/// Menübefehle und aus Strg+V ein Strg+Alt+V.
pub const MODIFIER_VKS: [u16; 8] = [0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0x5B, 0x5C];

/// Ein Tastendruck oder ein Loslassen für `send_keys`
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KeyStep {
    pub vk: u16,
    pub down: bool,
}

/// Maskentaste drücken und loslassen
pub const MENU_MASK_STEPS: [KeyStep; 2] = [KeyStep { vk: MENU_MASK_VK, down: true }, KeyStep { vk: MENU_MASK_VK, down: false }];

/// Strg+V
pub const PASTE_STEPS: [KeyStep; 4] =
    [KeyStep { vk: 0xA2, down: true }, KeyStep { vk: 0x56, down: true }, KeyStep { vk: 0x56, down: false }, KeyStep { vk: 0xA2, down: false }];

/// Hängen gebliebene Umschalttasten loslassen. Zuerst die Maskentaste, sonst öffnet das Loslassen von Alt die Menüleiste.
pub fn release_steps(held: &[u16]) -> Vec<KeyStep> {
    MENU_MASK_STEPS.into_iter().chain(held.iter().map(|&vk| KeyStep { vk, down: false })).collect()
}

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
    /// Tasten, die laut Hook gerade unten sind. Grundlage für `reconcile`, wenn ein Loslassen nie ankam.
    held: BTreeSet<String>,
    /// Die Kombination passt wieder, weil eine fremde Taste losgelassen wurde (F9 gehalten, AltGr getippt): das ist kein
    /// neues Drücken, und ihr späteres „losgelassen“ auch kein Ereignis.
    ghost: bool,
}

impl TalkKey {
    pub fn new(chord: Chord) -> Self {
        Self { matcher: ChordMatcher::new(chord.clone()), chord, engaged: false, locked: false, since_ms: 0, unmasked: false, held: BTreeSet::new(), ghost: false }
    }

    /// Verpasstes Loslassen nachholen. Ein Low-Level-Hook bekommt kein `WM_KEYUP`, wenn die Taste über einem Fenster mit
    /// höheren Rechten (UAC, Admin-App) oder auf dem sicheren Desktop losgelassen wird. Ohne Abgleich gälte die Taste ewig
    /// als gehalten: die Aufnahme liefe weiter und der nächste echte Druck sähe aus wie Tastenwiederholung. Jede laut Hook
    /// gehaltene, physisch aber freie Taste bekommt ein nachgereichtes Loslassen über denselben Weg wie ein echtes.
    pub fn reconcile(&mut self, is_down: &dyn Fn(&str) -> bool, now_ms: u32) -> Vec<TalkEvent> {
        let stale: Vec<String> = self.held.iter().filter(|k| !is_down(k)).cloned().collect();
        stale.iter().filter_map(|k| self.feed(&KeyEvent::up(k), now_ms)).collect()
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
        if ev.down {
            self.held.insert(ev.key.clone());
        } else {
            self.held.remove(&ev.key);
        }
        let change = self.matcher.feed(ev);
        // Ein Drücken entsteht nur aus einem echten Tastendruck, nie aus dem Loslassen einer anderen Taste.
        if !self.chord.is_modifier_only() {
            return match change {
                Some(true) if !ev.down => {
                    self.ghost = true;
                    None
                }
                Some(false) if std::mem::take(&mut self.ghost) => None,
                Some(true) => Some(TalkEvent::Pressed),
                Some(false) => Some(TalkEvent::Released),
                None => None,
            };
        }
        let own = self.owns(&ev.key);
        if self.locked {
            if own && !ev.down && !self.matcher.is_active() {
                self.locked = false;
            }
            return None;
        }
        if !self.engaged {
            if change == Some(true) && ev.down {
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
    pub cancel: Option<CancelReason>,
    pub arm_cancel: bool,
    /// HWND (als Zahl) im Vordergrund beim Drücken
    pub foreground: Option<isize>,
    /// Zeitstempel aus KBDLLHOOKSTRUCT/MSLLHOOKSTRUCT (`time`, Millisekunden seit Systemstart, darf überlaufen)
    pub time_ms: u32,
}

impl WindowsHotkeyEvent {
    /// Tick-Überlauf zulassen, leicht voreilende Hook-Zeitstempel als gerade eingetroffen behandeln.
    pub fn age_at(&self, now: u32) -> std::time::Duration {
        std::time::Duration::from_millis((now.wrapping_sub(self.time_ms) as i32).max(0) as u64)
    }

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
    pressed_ms: u32,
}

/// So lange nach dem Drücken wartet der Abgleich: ein echtes Loslassen kann noch unterwegs sein (gleiche Schwelle wie
/// `activation::RECONCILE_GRACE_MS`).
pub const RECONCILE_GRACE_MS: u32 = crate::activation::RECONCILE_GRACE_MS as u32;

impl TriggerKey {
    pub fn new(trigger: TriggerId, chord: Chord) -> Self {
        Self { trigger, key: TalkKey::new(chord), recording_id: None, pressed_ms: 0 }
    }

    /// `TalkKey::reconcile` mit derselben Kennungs-Bindung wie echte Ereignisse. Ein frischer Druck (jünger als
    /// `RECONCILE_GRACE_MS`) bleibt unberührt. Aus dem Abgleich entsteht nie ein Drücken.
    pub fn reconcile(&mut self, is_down: &dyn Fn(&str) -> bool, now_ms: u32) -> Vec<WindowsHotkeyEvent> {
        // Signiert wie `WindowsHotkeyEvent::age_at`: ein 1 ms voreilender Druck gilt als frisch, nicht als 49 Tage alt.
        if self.recording_id.is_some() && (now_ms.wrapping_sub(self.pressed_ms) as i32) < RECONCILE_GRACE_MS as i32 {
            return vec![];
        }
        let talk = self.key.reconcile(is_down, now_ms);
        talk.into_iter().filter(|t| *t != TalkEvent::Pressed).map(|t| self.event(t, now_ms, None)).collect()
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
        if talk == TalkEvent::Pressed {
            *next_id = next_id.wrapping_add(1);
            if *next_id == 0 {
                *next_id = 1; // 0 bleibt für „keine Kennung“
            }
            self.recording_id = Some(*next_id);
            self.pressed_ms = now_ms;
        }
        Some(self.event(talk, now_ms, foreground))
    }

    fn event(&mut self, talk: TalkEvent, now_ms: u32, foreground: Option<isize>) -> WindowsHotkeyEvent {
        let recording_id = match talk {
            TalkEvent::Pressed => self.recording_id.unwrap_or(0),
            TalkEvent::Released | TalkEvent::Cancelled => self.recording_id.take().unwrap_or(0),
        };
        WindowsHotkeyEvent {
            trigger: self.trigger,
            recording_id,
            pressed: talk == TalkEvent::Pressed,
            cancel: (talk == TalkEvent::Cancelled).then_some(CancelReason::Chord),
            arm_cancel: false,
            foreground: if talk == TalkEvent::Pressed { foreground } else { None },
            time_ms: now_ms,
        }
    }
}

/// Hook-Ereignis als Eingabe der `ActivationEngine` (`at_ms` aus `activation::TickClock`). App-Shot und der Esc-Hinweis
/// (`arm_cancel`) gehören nicht dazu.
pub fn activation_input(ev: &WindowsHotkeyEvent, at_ms: u64) -> Option<crate::activation::Input> {
    use crate::activation::{CancelKind, Input};
    if ev.trigger == TriggerId::Appshot || ev.arm_cancel {
        return None;
    }
    let (trigger, id) = (ev.trigger, ev.recording_id);
    Some(match ev.cancel {
        _ if ev.pressed => Input::Press { trigger, id, at_ms },
        Some(CancelReason::Escape) => Input::Cancel { trigger, id, kind: CancelKind::Escape },
        Some(CancelReason::Chord) => Input::Cancel { trigger, id, kind: CancelKind::Chord },
        None => Input::Release { trigger, id, at_ms },
    })
}

#[derive(Debug, Default, PartialEq)]
enum EscapeOwner {
    #[default]
    Up,
    Target,
    Tell,
}

/// Der Hook entscheidet synchron über das Verschlucken, noch bevor der Aufnahme-Thread reagiert.
#[derive(Default)]
pub struct EscapeHook {
    active: Option<(WindowsHotkeyEvent, crate::escape::EscapeGuard)>,
    // Auch nach Abbruch gehören Wiederholungen und das Loslassen noch zu Tell.
    owner: EscapeOwner,
}

impl EscapeHook {
    /// Nur Drücken bindet Esc an eine Aufnahme. Ob Loslassen sie beendet, hängt vom Modus ab (eingerastet läuft sie
    /// weiter): das Ende meldet der Aufnahme-Thread über `end` (`WindowsHotkey::end_recording`), für jeden Druck, der keine
    /// Aufnahme (mehr) ist. Ein Abbruch (AltGr+Q) beendet seine Aufnahme schon hier, damit ein sofort folgender Druck Esc
    /// bindet, bevor der Aufnahme-Thread den Abbruch abgeholt hat.
    pub fn trigger(&mut self, ev: &WindowsHotkeyEvent) {
        if ev.cancel.is_some() {
            self.end(ev.recording_id);
        } else if ev.pressed && ev.trigger != TriggerId::Appshot && self.active.is_none() {
            self.active = Some((ev.clone(), Default::default()));
        }
    }

    /// Der Aufnahme-Thread hat zu `ev` wirklich eine Aufnahme gestartet: Esc gehört jetzt ihr. Nötig, weil der Hook dem
    /// Thread vorauseilt: beim schnellen Stopp→Start war Esc noch an die alte Aufnahme gebunden, als der Startdruck kam.
    /// Eine schon bestehende Bindung an genau diesen Druck bleibt samt Bestätigungszustand erhalten.
    pub fn bind(&mut self, ev: &WindowsHotkeyEvent) {
        if self.bound() != Some(ev.binding()) {
            self.active = Some((ev.clone(), Default::default()));
        }
    }

    /// Nur eine Bindung mit genau dieser Kennung endet: ein verspätetes `end(1)` löscht nie die Bindung von Aufnahme 2.
    pub fn end(&mut self, id: u64) {
        self.active.take_if(|(ev, _)| ev.recording_id == id);
    }

    /// Aufnahme, an die Esc gerade gebunden ist
    pub fn bound(&self) -> Option<(TriggerId, u64)> {
        self.active.as_ref().map(|(ev, _)| ev.binding())
    }

    /// Esc gedrückt (`down`) oder losgelassen. Rückgabe: schlucken? und gegebenenfalls Hinweis/Abbruch für die Aufnahme.
    pub fn key(&mut self, down: bool, time_ms: u32) -> (bool, Option<WindowsHotkeyEvent>) {
        use crate::escape::{Action, Escape};
        let repeat = self.owner != EscapeOwner::Up;
        let swallow = self.owner == EscapeOwner::Tell || (!repeat && self.active.is_some());
        self.owner = match (down, swallow) {
            (false, _) => EscapeOwner::Up,
            (true, false) => EscapeOwner::Target,
            (true, true) => EscapeOwner::Tell,
        };
        if !swallow {
            return (false, None);
        }
        let Some((start, guard)) = &mut self.active else { return (true, None) };
        let edge = if !down { Escape::Up } else if repeat { Escape::Repeat } else { Escape::Down };
        let elapsed = start.age_at(time_ms);
        let action = guard.feed(edge, elapsed);
        if action == Action::Swallow {
            return (true, None);
        }
        let event = WindowsHotkeyEvent {
            trigger: start.trigger,
            recording_id: start.recording_id,
            pressed: false,
            cancel: (action == Action::Cancel).then_some(CancelReason::Escape),
            arm_cancel: action == Action::Arm,
            foreground: None,
            time_ms,
        };
        if event.cancel.is_some() {
            self.active = None;
        }
        (true, Some(event))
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
        GetAsyncKeyState, SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_EXTENDEDKEY, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE,
        VK_RETURN, VK_SHIFT,
    };
    use windows_sys::Win32::System::SystemInformation::GetTickCount;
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

    /// Tasten in einem einzigen `SendInput`-Aufruf senden
    pub fn send_keys(steps: &[KeyStep]) -> Result<(), String> {
        let inputs: Vec<INPUT> = steps
            .iter()
            .map(|s| {
                // Rechtes Strg, rechtes Alt und die Windows-Tasten sind erweiterte Tasten
                let extended = if matches!(s.vk, 0xA3 | 0xA5 | 0x5B | 0x5C) { KEYEVENTF_EXTENDEDKEY } else { 0 };
                key_input(s.vk, 0, extended | if s.down { 0 } else { KEYEVENTF_KEYUP })
            })
            .collect();
        // SAFETY: `inputs` ist ein gültiger Puffer aus `inputs.len()` INPUT-Strukturen der angegebenen Größe.
        let sent = unsafe { SendInput(inputs.len() as u32, inputs.as_ptr(), std::mem::size_of::<INPUT>() as i32) };
        (sent as usize == inputs.len()).then_some(()).ok_or_else(|| format!("SendInput nahm {sent} von {} Tasten an.", inputs.len()))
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
        escape: EscapeHook,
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
                        if name == "esc" && st.tx.is_none() {
                            let (swallow, event) = st.escape.key(down, info.time);
                            if let Some(event) = event {
                                let _ = st.win_tx.send(event);
                            }
                            if swallow {
                                return 1;
                            }
                        }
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
                                let _ = tx.send(HotkeyEvent { trigger: event.trigger, pressed: event.pressed, cancelled: event.cancel.is_some() });
                            }
                            st.escape.trigger(&event);
                            let _ = st.win_tx.send(event);
                        }
                        st.next_recording_id = next;
                    }
                }
                if mask {
                    // Die Ereignisse tragen LLKHF_INJECTED und werden oben übersprungen.
                    let _ = send_keys(&MENU_MASK_STEPS);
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
                                    let _ = tx.send(HotkeyEvent { trigger: event.trigger, pressed: event.pressed, cancelled: event.cancel.is_some() });
                                }
                                st.escape.trigger(&event);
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

        pub fn end_recording(recording_id: u64) {
            if let Some(st) = state().lock().unwrap().as_mut() {
                st.escape.end(recording_id);
            }
        }

        /// Zu `ev` läuft jetzt wirklich eine Aufnahme: Esc an sie binden (`EscapeHook::bind`).
        pub fn bind_escape(ev: &WindowsHotkeyEvent) {
            if let Some(st) = state().lock().unwrap().as_mut() {
                st.escape.bind(ev);
            }
        }

        /// Verpasste Loslassen (UAC, Admin-Fenster, Sperrbildschirm) aus dem physischen Zustand nachholen: Tasten über
        /// `GetAsyncKeyState`, Maustasten über den Hook-Zustand, auf fremdem Eingabe-Desktop (`desktop_ours = false`)
        /// gelten Maustasten als losgelassen. Die nachgereichten Ereignisse laufen über denselben Kanal wie echte.
        pub fn reconcile(desktop_ours: bool) {
            let Ok(mut guard) = state().lock() else { return };
            let Some(st) = guard.as_mut() else { return };
            // SAFETY: reine Abfragen von Tick und Tastenzustand.
            let now = unsafe { GetTickCount() };
            if !desktop_ours {
                st.mouse.forget();
            }
            let mouse = &st.mouse;
            let is_down = |name: &str| match vk_for_hook_name(name) {
                Some(vk) => (unsafe { GetAsyncKeyState(vk as i32) }) < 0,
                None if is_mouse_button(name) => mouse.held(name),
                None => true, // unbekannt: nichts erfinden
            };
            for key in st.keys.iter_mut() {
                for event in key.reconcile(&is_down, now) {
                    if let Some(tx) = &st.tx {
                        let _ = tx.send(HotkeyEvent { trigger: event.trigger, pressed: false, cancelled: event.cancel.is_some() });
                    }
                    let _ = st.win_tx.send(event);
                }
            }
        }

        fn ensure_hook(&mut self) -> Result<(), HotkeyError> {
            if self.thread_id.is_some() {
                return Ok(());
            }
            let (tx, rx) = if self.legacy_events { let (tx, rx) = channel(); (Some(tx), Some(rx)) } else { (None, None) };
            let (win_tx, win_rx) = channel();
            *state().lock().unwrap() = Some(HookState { keys: vec![], tx, win_tx, next_recording_id: 0, mouse: MouseSwallow::default(), escape: EscapeHook::default() });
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
pub use win::{mouse_button_held, send_keys, WindowsHotkey, WindowsInjector};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escape_one_tick_before_start_is_a_short_cancel() {
        let mut hook = EscapeHook::default();
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("rightalt").unwrap());
        let press = key.feed(&KeyEvent::down("rightalt"), 1000, &mut 0, None).unwrap();
        hook.trigger(&press);
        let (swallow, event) = hook.key(true, 999);
        assert!(swallow);
        assert_eq!(event.unwrap().cancel, Some(CancelReason::Escape));
    }

    #[test]
    fn escape_hint_tolerates_one_tick_of_clock_jitter() {
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("rightalt").unwrap());
        let press = key.feed(&KeyEvent::down("rightalt"), 1000, &mut 0, None).unwrap();
        assert_eq!(press.age_at(999), std::time::Duration::ZERO);
    }

    #[test]
    fn escape_is_swallowed_through_key_up_and_bound_to_the_press_even_across_tick_wrap() {
        let mut hook = EscapeHook::default();
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("rightalt").unwrap());
        let mut next = 0;
        let start = u32::MAX - 9999;
        let press = key.feed(&KeyEvent::down("rightalt"), start, &mut next, None).unwrap();
        assert_eq!(hook.key(true, start), (false, None));
        hook.trigger(&press);
        assert_eq!(hook.key(true, 10), (false, None));
        assert_eq!(hook.key(false, 20), (false, None));
        let (swallow, event) = hook.key(true, 20_000);
        let arm = event.unwrap();
        assert!(swallow && arm.arm_cancel && arm.cancel.is_none());
        assert_eq!(arm.binding(), press.binding());
        assert_eq!(hook.key(true, 20_500), (true, None));
        assert_eq!(hook.key(false, 21_000), (true, None));
        let (swallow, event) = hook.key(true, 22_500);
        let cancel = event.unwrap();
        assert!(swallow && cancel.cancel == Some(CancelReason::Escape));
        assert_eq!(cancel.binding(), press.binding());
        assert_eq!(hook.key(true, 23_000), (true, None));
        assert_eq!(hook.key(false, 23_001), (true, None));
        assert_eq!(hook.key(true, 23_002), (false, None));
    }

    #[test]
    fn end_drops_confirmation_even_when_escape_is_still_held() {
        let mut hook = EscapeHook::default();
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("f9").unwrap());
        let mut next = 0;
        let press = key.feed(&KeyEvent::down("f9"), 0, &mut next, None).unwrap();
        hook.trigger(&press);
        assert!(hook.key(true, 30_000).1.unwrap().arm_cancel);
        // Aufnahme-Thread beendet die Aufnahme (Loslassen im Halten-Modus, Fehler, ×)
        hook.end(press.recording_id);
        let second = key.feed(&KeyEvent::up("f9"), 30_001, &mut next, None).unwrap();
        assert!(!second.pressed);
        let second = key.feed(&KeyEvent::down("f9"), 30_002, &mut next, None).unwrap();
        hook.trigger(&second);
        hook.end(press.recording_id);
        assert_eq!(hook.key(true, 30_003), (true, None));
        assert_eq!(hook.key(false, 30_004), (true, None));
        let cancel = hook.key(true, 30_005).1.unwrap();
        assert!(cancel.cancel == Some(CancelReason::Escape));
        assert_eq!(cancel.binding(), second.binding());
    }

    #[test]
    fn escape_stays_bound_through_a_latching_release_and_a_stop_press_never_rebinds_it() {
        let mut hook = EscapeHook::default();
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("rightalt").unwrap());
        let mut next = 0;
        let tap = key.feed(&KeyEvent::down("rightalt"), 0, &mut next, None).unwrap();
        hook.trigger(&tap);
        hook.trigger(&key.feed(&KeyEvent::up("rightalt"), 120, &mut next, None).unwrap());
        // Eingerastet (auto/toggle): Esc bricht weiterhin genau diese Aufnahme ab
        let (swallow, event) = hook.key(true, 5_000);
        assert!(swallow);
        assert_eq!(event.unwrap().binding(), tap.binding());
        hook.key(false, 5_050);
        assert_eq!(hook.key(true, 6_000), (false, None), "nach dem Abbruch gehört Esc wieder der App");
        hook.key(false, 6_050);

        let mut hook = EscapeHook::default();
        let first = key.feed(&KeyEvent::down("rightalt"), 10_000, &mut next, None).unwrap();
        hook.trigger(&first);
        key.feed(&KeyEvent::up("rightalt"), 10_100, &mut next, None);
        let stop = key.feed(&KeyEvent::down("rightalt"), 12_000, &mut next, None).unwrap();
        hook.trigger(&stop);
        hook.end(stop.recording_id);
        assert_eq!(hook.key(true, 12_500).1.unwrap().binding(), first.binding(), "Stopp-Druck ersetzt die Bindung nicht");
    }

    #[test]
    fn altgr_q_frees_escape_in_the_hook_so_the_very_next_press_binds_it() {
        let mut hook = EscapeHook::default();
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("rightalt").unwrap());
        let mut next = 0;
        let first = key.feed(&KeyEvent::down("rightalt"), 0, &mut next, None).unwrap();
        hook.trigger(&first);
        let cancel = key.feed(&KeyEvent::down("q"), 50, &mut next, None).unwrap();
        assert_eq!(cancel.cancel, Some(CancelReason::Chord));
        hook.trigger(&cancel);
        key.feed(&KeyEvent::up("q"), 60, &mut next, None);
        key.feed(&KeyEvent::up("rightalt"), 70, &mut next, None);
        // Der Aufnahme-Thread hat den Abbruch noch nicht abgeholt (kein `end(1)`), der nächste Druck kommt schon
        let second = key.feed(&KeyEvent::down("rightalt"), 80, &mut next, None).unwrap();
        hook.trigger(&second);
        assert_eq!(hook.bound(), Some(second.binding()));
        hook.end(first.recording_id);
        assert_eq!(hook.bound(), Some(second.binding()), "verspätetes end(1) lässt Bindung 2 stehen");
    }

    #[test]
    fn bind_moves_escape_to_the_started_recording_and_keeps_its_confirmation() {
        let mut hook = EscapeHook::default();
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("f9").unwrap());
        let mut next = 0;
        let first = key.feed(&KeyEvent::down("f9"), 0, &mut next, None).unwrap();
        hook.trigger(&first);
        key.feed(&KeyEvent::up("f9"), 100, &mut next, None);
        let stop = key.feed(&KeyEvent::down("f9"), 5_000, &mut next, None).unwrap();
        hook.trigger(&stop);
        key.feed(&KeyEvent::up("f9"), 5_050, &mut next, None);
        let start = key.feed(&KeyEvent::down("f9"), 5_100, &mut next, None).unwrap();
        hook.trigger(&start);
        assert_eq!(hook.bound(), Some(first.binding()), "Hook weiß noch nichts vom Stopp");
        hook.end(first.recording_id);
        hook.end(stop.recording_id);
        hook.bind(&start);
        assert_eq!(hook.bound(), Some(start.binding()));
        assert!(hook.key(true, 40_000).1.unwrap().arm_cancel);
        hook.key(false, 40_050);
        hook.bind(&start);
        let cancel = hook.key(true, 40_100).1.unwrap();
        assert_eq!((cancel.cancel, cancel.binding()), (Some(CancelReason::Escape), start.binding()), "erneutes bind setzt die Bestätigung nicht zurück");
    }

    #[test]
    fn foreign_desktop_forgets_held_and_swallowed_mouse_buttons() {
        let mut mouse = MouseSwallow::default();
        assert!(mouse.on_event("mouse4", true, true));
        assert!(mouse.held("mouse4"));
        mouse.forget();
        assert!(!mouse.held("mouse4"));
        assert!(!mouse.on_event("mouse4", false, false), "Loslassen nach UAC gehört wieder dem Browser");
    }

    #[test]
    fn releasing_a_foreign_key_never_counts_as_pressing_the_dictation_key() {
        // F9 gehalten, AltGr getippt: F9 passt kurz nicht (exakter Abgleich), danach wieder. Kein neues Drücken.
        let mut f9 = talk("f9");
        assert_eq!(f9.feed(&KeyEvent::down("f9"), 0), Some(TalkEvent::Pressed));
        assert_eq!(f9.feed(&KeyEvent::down("rightalt"), 100), Some(TalkEvent::Released));
        assert_eq!(f9.feed(&KeyEvent::up("rightalt"), 200), None);
        assert_eq!(f9.feed(&KeyEvent::down("f9"), 250), None, "Tastenwiederholung");
        assert_eq!(f9.feed(&KeyEvent::up("f9"), 300), None);
        assert_eq!(f9.feed(&KeyEvent::down("f9"), 400), Some(TalkEvent::Pressed));
        // Strg+Alt gehalten, Umschalt los: auch kein Drücken
        let mut ca = talk("ctrl+alt");
        ca.feed(&KeyEvent::down("leftshift"), 0);
        ca.feed(&KeyEvent::down("leftctrl"), 10);
        assert_eq!(ca.feed(&KeyEvent::down("leftalt"), 20), None);
        assert_eq!(ca.feed(&KeyEvent::up("leftshift"), 30), None);
        assert_eq!(ca.feed(&KeyEvent::up("leftalt"), 40), None);
        assert_eq!(ca.feed(&KeyEvent::down("leftalt"), 50), Some(TalkEvent::Pressed));
    }

    #[test]
    fn hook_names_map_to_async_key_state_codes() {
        assert_eq!(vk_for_hook_name("rightalt"), Some(0xA5));
        assert_eq!(vk_for_hook_name("ctrl"), Some(0x11));
        assert_eq!(vk_for_hook_name("vke2"), Some(0xE2));
        assert_eq!(vk_for_hook_name("f9"), Some(0x78));
        assert_eq!(vk_for_hook_name("mouse4"), None);
        assert_eq!(vk_for_hook_name("vkzz"), None);
    }

    #[test]
    fn missed_key_up_over_an_elevated_window_is_reconciled_and_the_next_press_works() {
        // Halten, Fokus wechselt auf ein Admin-Fenster, WM_KEYUP kommt nie
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("rightalt").unwrap());
        let mut next = 0;
        let press = key.feed(&KeyEvent::down("rightalt"), 1_000, &mut next, None).unwrap();
        // Ohne Abgleich ist der nächste echte Druck stumm (sieht aus wie Tastenwiederholung)
        let mut stuck = TriggerKey::new(TriggerId::Primary, Chord::parse("rightalt").unwrap());
        stuck.feed(&KeyEvent::down("rightalt"), 1_000, &mut 0, None);
        assert!(stuck.feed(&KeyEvent::down("rightalt"), 9_000, &mut 0, None).is_none());

        let up = |_: &str| false;
        assert!(key.reconcile(&up, 1_100).is_empty(), "frischer Druck: Loslassen kann noch unterwegs sein");
        assert!(key.reconcile(&|_| true, 5_000).is_empty(), "physisch gehalten: nichts tun");
        let healed = key.reconcile(&up, 5_000);
        assert_eq!(healed.len(), 1);
        assert_eq!((healed[0].binding(), healed[0].pressed, healed[0].cancel), (press.binding(), false, None));
        assert!(key.reconcile(&up, 6_000).is_empty(), "nur einmal");
        let again = key.feed(&KeyEvent::down("rightalt"), 9_000, &mut next, None).unwrap();
        assert!(again.pressed && again.recording_id == press.recording_id + 1);
    }

    #[test]
    fn a_stale_foreign_modifier_no_longer_blocks_the_exact_chord() {
        // Strg+Umschalt+Esc öffnet den Task-Manager (Admin): das Loslassen von Strg sieht der Hook nie
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("rightalt").unwrap());
        let mut next = 0;
        assert!(key.feed(&KeyEvent::down("leftctrl"), 0, &mut next, None).is_none());
        assert!(key.feed(&KeyEvent::down("rightalt"), 10_000, &mut next, None).is_none(), "Strg „hängt“: exakter Abgleich scheitert");
        key.feed(&KeyEvent::up("rightalt"), 10_100, &mut next, None);
        assert!(key.reconcile(&|k| k != "leftctrl", 11_000).is_empty(), "nur Aufräumen, kein Ereignis");
        assert!(key.feed(&KeyEvent::down("rightalt"), 12_000, &mut next, None).unwrap().pressed);
    }

    #[test]
    fn reconcile_unlocks_a_chord_cancel_whose_release_was_missed() {
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("rightalt").unwrap());
        let mut next = 0;
        key.feed(&KeyEvent::down("rightalt"), 0, &mut next, None);
        assert!(key.feed(&KeyEvent::down("q"), 50, &mut next, None).unwrap().cancel.is_some());
        // Beide Loslassen verpasst: ohne Abgleich bliebe die Taste gesperrt
        assert!(key.reconcile(&|_| false, 5_000).is_empty(), "gesperrt: kein zweites Ereignis");
        assert!(key.feed(&KeyEvent::down("rightalt"), 6_000, &mut next, None).unwrap().pressed);
    }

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
        assert!(press.pressed && press.cancel.is_none());
        assert_eq!((press.foreground, press.time_ms), (Some(0x1234), 1000), "Ziel und Zeit direkt am Trigger");
        let cancel = key.feed(&KeyEvent::down("q"), 1050, &mut next, Some(0x9999)).unwrap();
        assert_eq!(cancel.binding(), (TriggerId::Primary, 1), "Abbruch trägt dieselbe Kennung");
        assert!(cancel.cancel == Some(CancelReason::Chord) && cancel.foreground.is_none());
        assert_eq!(cancel.time_ms, 1050);
        // Nächster Druck (nach dem gesperrten AltGr+Q) bekommt eine höhere Kennung.
        assert!(key.feed(&KeyEvent::up("q"), 1100, &mut next, None).is_none());
        assert!(key.feed(&KeyEvent::up("rightalt"), 1150, &mut next, None).is_none());
        let second = key.feed(&KeyEvent::down("rightalt"), 3000, &mut next, Some(0x5678)).unwrap();
        assert_eq!(second.binding(), (TriggerId::Primary, 2));
        assert_eq!((second.foreground, second.time_ms), (Some(0x5678), 3000));
        let release = key.feed(&KeyEvent::up("rightalt"), 4000, &mut next, Some(0xffff)).unwrap();
        assert_eq!(release.binding(), (TriggerId::Primary, 2));
        assert!(!release.pressed && release.cancel.is_none() && release.foreground.is_none());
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
        assert!(!release.pressed && release.cancel.is_none());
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
