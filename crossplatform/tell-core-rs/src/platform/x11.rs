//! X11: Halten zum Sprechen über `XGrabKey` (x11rb, reines Rust, ohne libX11).
//!
//! - Kombination mit Haupttaste (`ctrl+alt+space`, `f9`): die Taste gehört Tell, solange sie gehalten wird.
//! - Nur ein Modifier (Standard `rightalt` = AltGr): Tell hört mit, gibt den Tastendruck aber sofort an die App weiter
//!   (`ReplayKeyboard`). Kommt in den ersten zwei Sekunden eine weitere Taste dazu (AltGr+Q für „@“), wird das Diktat
//!   verworfen, wie unter Windows.
//!
//! Das Loslassen erkennt Tell am echten Tastenzustand (`QueryKeymap` alle 15 ms), deshalb stört die automatische
//! Tastenwiederholung von X11 nicht.

use super::chord::Chord;
use super::hotkey::{HotkeyEvent, TriggerId};
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant};
use x11rb::connection::Connection;
use x11rb::protocol::xproto::{Allow, AtomEnum, ConnectionExt, GrabMode, ModMask, Window};
use x11rb::protocol::Event;
use x11rb::rust_connection::RustConnection;

/// Bis dahin bricht eine weitere Taste das Diktat ab (wie Windows)
const CANCEL_WINDOW: Duration = Duration::from_secs(2);
const POLL: Duration = Duration::from_millis(15);
const LOCK: u16 = 1 << 1;
/// NumLock liegt praktisch immer auf Mod2
const NUM_LOCK: u16 = 1 << 4;

/// Keysyms einer Taste (X11 `keysymdef.h`); mehrere, wo Layouts sie verschieden belegen (AltGr = `Alt_R` oder `ISO_Level3_Shift`)
pub fn keysyms_for(token: &str) -> Vec<u32> {
    let one = |k: u32| vec![k];
    match token {
        "ctrl" => vec![0xffe3, 0xffe4],
        "leftctrl" => one(0xffe3),
        "rightctrl" => one(0xffe4),
        "shift" => vec![0xffe1, 0xffe2],
        "leftshift" => one(0xffe1),
        "rightshift" => one(0xffe2),
        "alt" => vec![0xffe9, 0xffea],
        "leftalt" => one(0xffe9),
        "rightalt" => vec![0xffea, 0xfe03],
        "super" => vec![0xffeb, 0xffec],
        "leftsuper" => one(0xffeb),
        "rightsuper" => one(0xffec),
        "space" => one(0x20),
        "enter" => one(0xff0d),
        "tab" => one(0xff09),
        "esc" => one(0xff1b),
        "backspace" => one(0xff08),
        "delete" => one(0xffff),
        "insert" => one(0xff63),
        "home" => one(0xff50),
        "end" => one(0xff57),
        "pageup" => one(0xff55),
        "pagedown" => one(0xff56),
        "up" => one(0xff52),
        "down" => one(0xff54),
        "left" => one(0xff51),
        "right" => one(0xff53),
        "minus" => one(0x2d),
        "equal" => one(0x3d),
        "comma" => one(0x2c),
        "period" => one(0x2e),
        "slash" => one(0x2f),
        "backslash" => one(0x5c),
        "semicolon" => one(0x3b),
        "apostrophe" => one(0x27),
        "grave" => one(0x60),
        "bracketleft" => one(0x5b),
        "bracketright" => one(0x5d),
        "capslock" => one(0xffe5),
        "menu" => one(0xff67),
        "print" => one(0xff61),
        "pause" => one(0xff13),
        t if t.len() > 1 && t.starts_with('f') => t[1..].parse::<u32>().ok().filter(|n| (1..=24).contains(n)).map(|n| vec![0xffbe + n - 1]).unwrap_or_default(),
        t if t.len() == 1 => t.chars().next().map(|c| vec![c as u32]).unwrap_or_default(),
        _ => vec![],
    }
}

/// Was gegriffen wird: die Tasten (Keysyms) und die Modifier-Maske
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GrabPlan {
    pub keysyms: Vec<u32>,
    pub mods: u16,
    /// nur ein Modifier (z. B. AltGr): mithören und weitergeben statt die Taste zu schlucken
    pub modifier_only: bool,
}

pub fn grab_plan(chord: &Chord) -> Result<GrabPlan, String> {
    if let Some(key) = chord.key() {
        let mut mods = 0u16;
        for m in chord.modifiers() {
            mods |= match m {
                "ctrl" | "leftctrl" | "rightctrl" => 1 << 2,
                "shift" | "leftshift" | "rightshift" => 1,
                "alt" | "leftalt" | "rightalt" => 1 << 3,
                _ => 1 << 6, // super = Mod4
            };
        }
        let keysyms = keysyms_for(key);
        if keysyms.is_empty() {
            return Err(format!("Taste „{key}“ ist unter X11 nicht bekannt"));
        }
        return Ok(GrabPlan { keysyms, mods, modifier_only: false });
    }
    match chord.modifiers().as_slice() {
        [single] => Ok(GrabPlan { keysyms: keysyms_for(single), mods: 0, modifier_only: true }),
        _ => Err("mehrere Modifier ohne Haupttaste kann X11 nicht greifen; nimm z. B. ctrl+alt+space oder rightalt".into()),
    }
}

/// Keycodes, auf denen eines der Keysyms liegt (`mapping` aus `GetKeyboardMapping` ab `min_keycode`, `per` Spalten je Taste)
pub fn keycodes_for(keysyms: &[u32], mapping: &[u32], per: usize, min_keycode: u8) -> Vec<u8> {
    let per = per.max(1);
    mapping
        .chunks(per)
        .enumerate()
        .filter(|(_, syms)| syms.iter().any(|s| keysyms.contains(s)))
        .filter_map(|(i, _)| u8::try_from(min_keycode as usize + i).ok())
        .collect()
}

/// Dieselbe Kombination auch bei eingeschaltetem CapsLock/NumLock
pub fn mod_variants(mods: u16) -> [u16; 4] {
    [mods, mods | LOCK, mods | NUM_LOCK, mods | LOCK | NUM_LOCK]
}

pub fn is_down(keymap: &[u8; 32], keycode: u8) -> bool {
    keymap[keycode as usize / 8] & (1 << (keycode % 8)) != 0
}

/// Gedrückt, aber weder beim Tastendruck schon unten noch Teil der Kombination
fn new_key_down(now: &[u8; 32], at_press: &[u8; 32], own: &[u8]) -> bool {
    (8..=255u8).any(|k| is_down(now, k) && !is_down(at_press, k) && !own.contains(&k))
}

/// Wie das Halten einer Taste endete
#[derive(Debug, PartialEq, Eq)]
enum Hold {
    /// losgelassen (oder als Teil einer Kombination abgebrochen): die Ereignisse sind gesendet
    Released,
    /// niemand hört mehr zu
    ReceiverGone,
    /// `QueryKeymap` scheiterte; `X11Hotkey::run` beendet danach die Verbindung, und `Daemon::follow` schließt eine laufende Aufnahme
    Failed(String),
}

/// Verfolgt eine gedrückte Taste bis zum Loslassen. Scheitert die Abfrage der Tastatur mitten im Halten (X-Server weg, Verbindung
/// abgerissen), sendet sie kein normales Loslassen: sonst rastete `auto` innerhalb von 300 ms ein. Stattdessen bricht `run`
/// die Verbindung ab, und `Daemon::follow` beendet die Aufnahme sauber.
fn track_hold(
    keycodes: &[u8],
    modifier_only: bool,
    query: &mut dyn FnMut() -> Result<[u8; 32], String>,
    send: &dyn Fn(bool, bool) -> bool,
    poll: Duration,
    cancel_window: Duration,
) -> Hold {
    let mut cancelled = false;
    let at_press = match query() {
        Ok(k) => k,
        Err(e) => return Hold::Failed(e),
    };
    let since = Instant::now();
    loop {
        std::thread::sleep(poll);
        let now = match query() {
            Ok(k) => k,
            Err(e) => return Hold::Failed(e),
        };
        if !keycodes.iter().any(|k| is_down(&now, *k)) {
            break;
        }
        if modifier_only && !cancelled && since.elapsed() < cancel_window && new_key_down(&now, &at_press, keycodes) {
            cancelled = true;
            if !send(false, true) {
                return Hold::ReceiverGone;
            }
        }
    }
    if !cancelled && !send(false, false) {
        return Hold::ReceiverGone;
    }
    Hold::Released
}

/// Ein eigener passiver Griff für die Lebensdauer der Aufnahme. Bei einem bereits aktiven
/// Tastaturgriff (z. B. F9) erhält dessen Verbindung die Ereignisse. QueryKeymap sieht beide Fälle
/// und meldet auch bei synthetischen X11-Repeat-Releases nur physische Zustandswechsel.
pub(crate) struct EscapeGrab {
    stop: std::sync::mpsc::Sender<()>,
    conn: std::sync::Arc<RustConnection>,
    root: Window,
}

impl EscapeGrab {
    pub fn bind(on_edge: impl Fn(crate::escape::Escape) + Send + 'static) -> Result<Self, String> {
        use crate::escape::Escape;
        use std::sync::mpsc::{channel, RecvTimeoutError};
        let X11Hotkey { conn, root, .. } = X11Hotkey::connect()?;
        let (min, max) = (conn.setup().min_keycode, conn.setup().max_keycode);
        let x = |e: &dyn std::fmt::Display| format!("X11: {e}");
        let map = conn.get_keyboard_mapping(min, max - min + 1).map_err(|e| x(&e))?.reply().map_err(|e| x(&e))?;
        let codes = keycodes_for(&keysyms_for("esc"), &map.keysyms, map.keysyms_per_keycode as usize, min);
        if codes.is_empty() {
            return Err("Keine Esc-Taste".into());
        }
        for &code in &codes {
            conn.grab_key(false, root, ModMask::ANY, code, GrabMode::ASYNC, GrabMode::ASYNC)
                .map_err(|e| x(&e))?.check().map_err(|e| x(&e))?;
        }
        let connection = std::sync::Arc::new(conn);
        let conn = connection.clone();
        let query = move || -> Result<bool, String> {
            let keys = conn.query_keymap().map_err(|e| x(&e))?.reply().map_err(|e| x(&e))?.keys;
            // Auch ein kompletter Tipp zwischen zwei Abfragen zählt. Ein Repeat kann nur
            // das Loslassen um eine Abfrage verzögern, nie selbst ein Up erzeugen.
            let mut down = codes.iter().any(|k| is_down(&keys, *k));
            while let Some(event) = conn.poll_for_event().map_err(|e| x(&e))? {
                down |= matches!(event, Event::KeyPress(p) if codes.contains(&p.detail));
            }
            Ok(down)
        };
        let mut held = query()?;
        let (stop, rx) = channel();
        std::thread::spawn(move || {
            while let Err(RecvTimeoutError::Timeout) = rx.recv_timeout(Duration::from_millis(8)) {
                let Ok(down) = query() else { break };
                if down != held {
                    held = down;
                    on_edge(if down { Escape::Down } else { Escape::Up });
                }
            }
        });
        Ok(Self { stop, conn: connection, root })
    }

    pub fn stop(&self) {
        let _ = self.stop.send(());
        // Der nächste Start darf nicht auf den Ausstieg des Poll-Threads angewiesen sein.
        // Auf dieser eigenen Verbindung wurde ausschließlich Esc gegriffen.
        if let Ok(cookie) = self.conn.ungrab_key(0u8, self.root, ModMask::ANY) {
            let _ = cookie.check();
        }
    }
}

struct Grab {
    trigger: TriggerId,
    keycodes: Vec<u8>,
    modifier_only: bool,
}

/// Nur Wiederholungen einer wirklich gegriffenen Haupttaste werden verworfen; wartende Fremdtasten und der
/// Modifier-Durchgriff (AltGr) müssen an die App zurück, sonst fehlen eingegebene Zeichen wie „@“.
fn replay_pending_press(grabs: &[Grab], detail: u8) -> bool {
    !grabs.iter().any(|g| !g.modifier_only && g.keycodes.contains(&detail))
}

/// Klasse aus `WM_CLASS` (`Instanz\0Klasse\0`), sonst die Instanz
fn class_of(wm_class: &[u8]) -> Option<String> {
    let mut parts = wm_class.split(|b| *b == 0).map(|p| String::from_utf8_lossy(p).trim().to_string());
    let instance = parts.next().unwrap_or_default();
    parts.next().filter(|c| !c.is_empty()).or(Some(instance)).filter(|c| !c.is_empty())
}

/// Programm des aktiven Fensters (`_NET_ACTIVE_WINDOW`, `WM_CLASS`). `None`, wenn der Fenstermanager keins meldet.
pub fn active_app() -> Option<String> {
    active_app_on(None)
}

fn active_app_on(display: Option<&str>) -> Option<String> {
    let X11Hotkey { conn, root, .. } = X11Hotkey::connect_to(display).ok()?;
    let active = conn.intern_atom(true, b"_NET_ACTIVE_WINDOW").ok()?.reply().ok()?.atom;
    let window = conn.get_property(false, root, active, AtomEnum::WINDOW, 0, 1).ok()?.reply().ok()?.value32()?.next().filter(|w| *w != 0)?;
    class_on(&conn, window)
}

/// Programm eines bestimmten Fensters
pub fn window_class(window: Window) -> Option<String> {
    class_on(&X11Hotkey::connect().ok()?.conn, window)
}

fn class_on(conn: &RustConnection, window: Window) -> Option<String> {
    class_of(&conn.get_property(false, window, AtomEnum::WM_CLASS, AtomEnum::STRING, 0, 256).ok()?.reply().ok()?.value)
}

pub struct X11Hotkey {
    conn: RustConnection,
    root: Window,
    grabs: Vec<Grab>,
}

impl X11Hotkey {
    /// Verbindung zum X-Server aus `DISPLAY`
    pub fn connect() -> Result<Self, String> {
        Self::connect_to(None)
    }

    fn connect_to(display: Option<&str>) -> Result<Self, String> {
        let (conn, screen) = x11rb::connect(display).map_err(|e| format!("X-Server nicht erreichbar: {e}"))?;
        let root = conn.setup().roots.get(screen).ok_or("kein Bildschirm")?.root;
        Ok(Self { conn, root, grabs: Vec::new() })
    }

    pub fn register(&mut self, trigger: TriggerId, chord: &Chord) -> Result<(), String> {
        let plan = grab_plan(chord)?;
        let (min, max) = (self.conn.setup().min_keycode, self.conn.setup().max_keycode);
        let x = |e: &dyn std::fmt::Display| format!("X11: {e}");
        let map = self.conn.get_keyboard_mapping(min, max - min + 1).map_err(|e| x(&e))?.reply().map_err(|e| x(&e))?;
        let keycodes = keycodes_for(&plan.keysyms, &map.keysyms, map.keysyms_per_keycode as usize, min);
        if keycodes.is_empty() {
            return Err(format!("„{}“ liegt auf keiner Taste dieser Tastaturbelegung", chord.canonical()));
        }
        // Modifier allein: Tastatur kurz anhalten, damit der Druck an die App weitergereicht werden kann
        let keyboard = if plan.modifier_only { GrabMode::SYNC } else { GrabMode::ASYNC };
        let variants: Vec<u16> = if plan.modifier_only { vec![ModMask::ANY.into()] } else { mod_variants(plan.mods).to_vec() };
        for code in &keycodes {
            for mods in &variants {
                self.conn
                    .grab_key(false, self.root, ModMask::from(*mods), *code, GrabMode::ASYNC, keyboard)
                    .map_err(|e| x(&e))?
                    .check()
                    .map_err(|_| format!("„{}“ ist schon von einem anderen Programm belegt", chord.canonical()))?;
            }
        }
        self.grabs.push(Grab { trigger, keycodes, modifier_only: plan.modifier_only });
        Ok(())
    }

    /// Läuft, bis die Verbindung endet; Ereignisse gehen an `events`
    pub fn run(self, events: Sender<HotkeyEvent>) -> Result<(), String> {
        let x = |e: &dyn std::fmt::Display| format!("X11: {e}");
        loop {
            let Event::KeyPress(press) = self.conn.wait_for_event().map_err(|e| x(&e))? else { continue };
            let Some(grab) = self.grabs.iter().find(|g| g.keycodes.contains(&press.detail)) else { continue };
            if grab.modifier_only {
                self.conn.allow_events(Allow::REPLAY_KEYBOARD, press.time).map_err(|e| x(&e))?;
                self.conn.flush().map_err(|e| x(&e))?;
            }
            let send = |pressed, cancelled| events.send(HotkeyEvent { trigger: grab.trigger, pressed, cancelled }).is_ok();
            if !send(true, false) {
                return Ok(());
            }
            let mut query = || -> Result<[u8; 32], String> { Ok(self.conn.query_keymap().map_err(|e| x(&e))?.reply().map_err(|e| x(&e))?.keys) };
            match track_hold(&grab.keycodes, grab.modifier_only, &mut query, &send, POLL, CANCEL_WINDOW) {
                Hold::Released => {}
                Hold::ReceiverGone => return Ok(()),
                Hold::Failed(e) => return Err(e),
            }
            // Während des Haltens wartende Tastendrücke unterscheiden: Auto-Wiederholungen der gegriffenen Hotkey-Taste
            // bleiben geschluckt, alle anderen (auch das Q in AltGr+Q) werden an die App zurückgespielt.
            while let Some(ev) = self.conn.poll_for_event().map_err(|e| x(&e))? {
                if let Event::KeyPress(p) = ev {
                    if replay_pending_press(&self.grabs, p.detail) {
                        self.conn.allow_events(Allow::REPLAY_KEYBOARD, p.time).map_err(|e| x(&e))?;
                    }
                }
            }
            self.conn.flush().map_err(|e| x(&e))?;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "nur unter isoliertem Xvfb ohne Anwendungsfenster"]
    fn escape_grab_reports_one_down_per_physical_press() {
        use crate::escape::Escape;
        use std::process::Command;
        // Xvfb setzt die Sitzung zurück, sobald der letzte Client die Verbindung trennt.
        let _desktop = X11Hotkey::connect().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        let grab = EscapeGrab::bind(move |edge| tx.send(edge).unwrap()).unwrap();
        let key = |action| assert!(Command::new("xdotool").args([action, "Escape"]).status().unwrap().success());
        let next = || rx.recv_timeout(Duration::from_secs(2)).unwrap();
        key("keydown");
        assert_eq!(next(), Escape::Down);
        std::thread::sleep(Duration::from_millis(900));
        key("keyup");
        assert_eq!(next(), Escape::Up);
        key("key");
        assert_eq!(next(), Escape::Down);
        assert_eq!(next(), Escape::Up);
        grab.stop();
        EscapeGrab::bind(|_| {}).unwrap().stop();
    }

    #[test]
    fn window_class_wins_over_the_instance() {
        assert_eq!(class_of(b"Navigator\0firefox\0").as_deref(), Some("firefox"));
        assert_eq!(class_of(b"xterm\0\0").as_deref(), Some("xterm"));
        assert_eq!(class_of(b"xterm").as_deref(), Some("xterm"));
        assert_eq!((class_of(b""), class_of(b"\0\0")), (None, None));
    }

    #[test]
    fn active_app_reads_the_focused_window_from_the_server() {
        use std::io::{BufRead, BufReader};
        use std::process::{Child, Command, Stdio};
        use x11rb::protocol::xproto::{CreateWindowAux, PropMode, WindowClass};
        use x11rb::wrapper::ConnectionExt as _;

        struct Server(Child);
        impl Drop for Server {
            fn drop(&mut self) {
                let _ = self.0.kill();
                let _ = self.0.wait();
            }
        }

        let mut child = match Command::new("Xvfb")
            .args(["-displayfd", "1", "-nolisten", "tcp", "-screen", "0", "64x64x24"])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
        {
            Ok(c) => c,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return,
            Err(e) => panic!("Xvfb startet nicht: {e}"),
        };
        let mut num = String::new();
        BufReader::new(child.stdout.take().unwrap()).read_line(&mut num).unwrap();
        let _server = Server(child);
        let display = format!(":{}", num.trim());

        let X11Hotkey { conn, root, .. } = X11Hotkey::connect_to(Some(&display)).unwrap();
        let active = conn.intern_atom(false, b"_NET_ACTIVE_WINDOW").unwrap().reply().unwrap().atom;
        assert_eq!(active_app_on(Some(&display)), None, "kein aktives Fenster gemeldet");
        let window = conn.generate_id().unwrap();
        conn.create_window(0, window, root, 0, 0, 10, 10, 0, WindowClass::INPUT_ONLY, 0, &CreateWindowAux::new()).unwrap().check().unwrap();
        conn.change_property32(PropMode::REPLACE, root, active, AtomEnum::WINDOW, &[window]).unwrap().check().unwrap();
        assert_eq!(active_app_on(Some(&display)), None, "Fenster ohne Klasse");
        conn.change_property8(PropMode::REPLACE, window, AtomEnum::WM_CLASS, AtomEnum::STRING, b"keepassxc\0KeePassXC\0").unwrap().check().unwrap();
        assert_eq!(active_app_on(Some(&display)).as_deref(), Some("KeePassXC"));
        conn.change_property32(PropMode::REPLACE, root, active, AtomEnum::WINDOW, &[0]).unwrap().check().unwrap();
        assert_eq!(active_app_on(Some(&display)), None);
    }

    #[test]
    fn plans_for_keys_and_lone_modifiers() {
        let p = grab_plan(&Chord::parse("ctrl+alt+space").unwrap()).unwrap();
        assert_eq!(p, GrabPlan { keysyms: vec![0x20], mods: (1 << 2) | (1 << 3), modifier_only: false });
        assert_eq!(grab_plan(&Chord::parse("super+shift+d").unwrap()).unwrap().mods, 1 | (1 << 6));
        assert_eq!(grab_plan(&Chord::parse("f9").unwrap()).unwrap().keysyms, vec![0xffc6]);
        let altgr = grab_plan(&Chord::parse("rightalt").unwrap()).unwrap();
        assert!(altgr.modifier_only && altgr.keysyms.contains(&0xfe03), "AltGr auf deutschen Layouts = ISO_Level3_Shift");
        assert!(grab_plan(&Chord::parse("ctrl+alt").unwrap()).is_err());
        assert_eq!(mod_variants(4), [4, 6, 20, 22]);
    }

    #[test]
    fn keycodes_from_a_keyboard_mapping() {
        // min_keycode 8, zwei Spalten: 8 = a/A, 9 = Alt_R, 10 = ISO_Level3_Shift, 11 = F9
        let mapping = [0x61, 0x41, 0xffea, 0, 0xfe03, 0, 0xffc6, 0];
        assert_eq!(keycodes_for(&keysyms_for("rightalt"), &mapping, 2, 8), vec![9, 10]);
        assert_eq!(keycodes_for(&keysyms_for("a"), &mapping, 2, 8), vec![8]);
        assert_eq!(keycodes_for(&keysyms_for("f9"), &mapping, 2, 8), vec![11]);
        assert!(keycodes_for(&keysyms_for("f1"), &mapping, 2, 8).is_empty());
    }

    #[test]
    fn only_new_foreign_keys_cancel() {
        let mut at_press = [0u8; 32];
        let mut now = [0u8; 32];
        let set = |m: &mut [u8; 32], k: u8| m[k as usize / 8] |= 1 << (k % 8);
        set(&mut at_press, 50); // war schon unten
        set(&mut now, 50);
        set(&mut now, 108); // AltGr selbst
        assert!(!new_key_down(&now, &at_press, &[108]));
        set(&mut now, 24); // Q
        assert!(new_key_down(&now, &at_press, &[108]));
        assert!(is_down(&now, 24) && !is_down(&now, 25));
    }

    #[test]
    fn pending_keypresses_distinguish_hotkey_repeats_from_foreign_and_modifier_keys() {
        let grabs = vec![
            Grab { trigger: TriggerId::Primary, keycodes: vec![108], modifier_only: true },
            Grab { trigger: TriggerId::Secondary, keycodes: vec![65], modifier_only: false },
        ];
        assert!(replay_pending_press(&grabs, 108), "AltGr selbst geht durch");
        assert!(replay_pending_press(&grabs, 24), "Q aus AltGr+Q wird zurückgespielt");
        assert!(!replay_pending_press(&grabs, 65), "Wiederholung der gegriffenen Haupttaste bleibt geschluckt");
    }

    #[test]
    fn a_failing_keymap_query_while_held_still_reports_the_release() {
        use std::cell::RefCell;
        let events = RefCell::new(Vec::new());
        let send = |pressed: bool, cancelled: bool| {
            events.borrow_mut().push((pressed, cancelled));
            true
        };
        let mut down = [0u8; 32];
        down[108 / 8] |= 1 << (108 % 8);
        let mut calls = 0;
        let mut query = || {
            calls += 1;
            if calls <= 3 { Ok(down) } else { Err("X11: Verbindung abgerissen".to_string()) }
        };
        let end = track_hold(&[108], true, &mut query, &send, Duration::from_millis(1), Duration::from_millis(500));
        assert_eq!(end, Hold::Failed("X11: Verbindung abgerissen".into()));
        assert!(events.borrow().is_empty(), "kein falsches Antippen senden; der Kanalabbruch beendet die Aufnahme");
        // schon vor der ersten Abfrage kaputt
        events.borrow_mut().clear();
        let mut broken = || Err::<[u8; 32], _>("weg".to_string());
        assert_eq!(track_hold(&[108], false, &mut broken, &send, Duration::from_millis(1), Duration::ZERO), Hold::Failed("weg".into()));
        assert!(events.borrow().is_empty());
        // normales Loslassen
        events.borrow_mut().clear();
        let mut n = 0;
        let mut normal = || {
            n += 1;
            Ok(if n < 3 { down } else { [0u8; 32] })
        };
        assert_eq!(track_hold(&[108], false, &mut normal, &send, Duration::from_millis(1), Duration::ZERO), Hold::Released);
        assert_eq!(*events.borrow(), [(false, false)]);
    }
}
