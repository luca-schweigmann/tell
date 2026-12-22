//! Modellprüfung: Text kommt an, während die Diktat-Taste noch unten ist.
//!
//! Auf echtem Windows 11 öffnete ein Diktat das Systemmenü des Editors (US-Layout) oder verlor vier Zeichen (deutsches
//! Layout: AltGr lässt zuerst das künstliche Strg los, dann Alt). Das Modell spielt Tastatur, Tells Hook (echter `TalkKey`)
//! und Ziel-App in 1-ms-Schritten durch; Tastenereignisse des Nutzers landen auch zwischen zwei getippten Zeichen.
//!
//! - I1: Kein Zeichen und kein Strg+V erreicht die App, solange Alt, Strg, Umschalt oder Windows gedrückt ist.
//! - I2: Kein Loslassen von Alt oder Windows öffnet ein Menü.
//! - I3: Der Text steht vollständig und genau einmal im Fenster oder in der Zwischenablage.

use std::collections::BTreeSet;
use std::sync::Mutex;
use std::time::Duration;
use tell_core::platform::chord::{Chord, KeyEvent};
use tell_core::platform::windows::{name_for_vk, KeyStep, TalkKey, MENU_MASK_STEPS, MODIFIER_VKS, PASTE_STEPS};
use tell_core::platform::TextInjector;
use tell_win::insert::{fake::FakeOs, Blocked, ClipboardContent, ClipboardToken, InsertOs, Outcome, SafeInjector, Target};

const LCTRL: u16 = 0xA2;
const RCTRL: u16 = 0xA3;
const LALT: u16 = 0xA4;
const RALT: u16 = 0xA5;
const LWIN: u16 = 0x5B;
const V: u16 = 0x56;
const EDITOR: isize = 7;

fn opens_menu(vk: u16) -> bool {
    matches!(vk, LALT | RALT | LWIN)
}

/// Diktat-Taste und was die Tastatur dafür der Reihe nach meldet (`true` = künstliches Strg, das der Hook überspringt)
struct Layout {
    name: &'static str,
    chord: &'static str,
    keys: &'static [(u16, bool)],
}

const LAYOUTS: [Layout; 6] = [
    Layout { name: "US rechtes Alt", chord: "rightalt", keys: &[(RALT, false)] },
    Layout { name: "DE AltGr", chord: "rightalt", keys: &[(LCTRL, true), (RALT, false)] },
    Layout { name: "linkes Alt", chord: "leftalt", keys: &[(LALT, false)] },
    Layout { name: "Windows", chord: "leftsuper", keys: &[(LWIN, false)] },
    Layout { name: "Strg+Alt", chord: "ctrl+alt", keys: &[(LCTRL, false), (LALT, false)] },
    Layout { name: "rechtes Strg", chord: "rightctrl", keys: &[(RCTRL, false)] },
];

#[derive(Clone, Copy, Debug, PartialEq)]
enum Finger {
    /// Loslassen nach so vielen Millisekunden; die Tasten einer Kombination kommen im Abstand `gap` hoch
    ReleasesAfter { ms: u64, gap: u64 },
    /// Hält durch, die Tastatur wiederholt die Taste im Abstand `repeat`
    HoldsForever { repeat: u64 },
    /// Windows hält die Taste für gedrückt, der Finger ist längst weg (Loslassen über einem Admin-Fenster verpasst)
    Stuck,
}

struct World {
    now: u64,
    hook: TalkKey,
    layout: &'static Layout,
    finger: Finger,
    /// Vom Finger noch gehaltene Tasten der Kombination
    fingers_on: usize,
    down: BTreeSet<u16>,
    /// Alt oder Windows ging herunter, seither kam keine andere Taste
    alone: Option<u16>,
    editor: String,
    lost: String,
    under_modifier: usize,
    menus: usize,
    synthetic_releases: usize,
}

impl World {
    fn new(layout: &'static Layout, finger: Finger) -> Self {
        let mut w = World {
            now: 0,
            hook: TalkKey::new(Chord::parse(layout.chord).unwrap()),
            layout,
            finger,
            fingers_on: layout.keys.len(),
            down: BTreeSet::new(),
            alone: None,
            editor: String::new(),
            lost: String::new(),
            under_modifier: 0,
            menus: 0,
            synthetic_releases: 0,
        };
        for &(vk, shadow) in layout.keys {
            w.physical(vk, shadow, true);
        }
        w
    }

    /// Echte Taste: erst der Hook (samt Maskentaste), dann die App
    fn physical(&mut self, vk: u16, shadow: bool, down: bool) {
        if !shadow {
            let ev = KeyEvent { key: name_for_vk(vk as u32).unwrap(), down };
            let mask = self.hook.mask_before(&ev);
            self.hook.feed(&ev, self.now as u32);
            if mask {
                for step in MENU_MASK_STEPS {
                    self.app(step);
                }
            }
        }
        self.app(KeyStep { vk, down });
    }

    fn app(&mut self, KeyStep { vk, down }: KeyStep) {
        if down {
            let repeat = !self.down.insert(vk);
            if !repeat {
                self.alone = opens_menu(vk).then_some(vk);
            }
        } else if self.down.remove(&vk) && opens_menu(vk) && self.alone.take() == Some(vk) {
            self.menus += 1;
        }
    }

    fn modifiers(&self) -> Vec<u16> {
        MODIFIER_VKS.into_iter().filter(|vk| self.down.contains(vk)).collect()
    }

    fn tick(&mut self) {
        self.now += 1;
        let keys = self.layout.keys;
        match self.finger {
            Finger::ReleasesAfter { ms, gap } => {
                while self.fingers_on > 0 && self.now >= ms + gap * (keys.len() - self.fingers_on) as u64 {
                    let (vk, shadow) = keys[keys.len() - self.fingers_on];
                    self.fingers_on -= 1;
                    self.physical(vk, shadow, false);
                }
            }
            // Die Tastatur wiederholt nur die zuletzt gedrückte Taste; bei AltGr gehört das künstliche Strg dazu
            Finger::HoldsForever { repeat } if self.now % repeat == 0 => {
                let from = keys.iter().rposition(|k| !k.1).unwrap();
                for &(vk, shadow) in &keys[from.saturating_sub(keys[0].1 as usize)..] {
                    self.physical(vk, shadow, true);
                }
            }
            _ => {}
        }
    }

    fn character(&mut self, c: char) {
        self.tick();
        let held = self.modifiers();
        self.under_modifier += !held.is_empty() as usize;
        let altgr = held.contains(&LCTRL) && held.contains(&RALT);
        if self.menus > 0 || !(held.is_empty() || altgr) {
            self.lost.push(c);
            // Alt+Leertaste öffnet das Systemmenü, der Rest des Textes bedient es
            self.menus += (c == ' ' && held.iter().any(|&vk| matches!(vk, LALT | RALT))) as usize;
        } else {
            self.editor.push(c);
        }
        self.alone = None;
    }
}

struct Os {
    world: Mutex<World>,
    clipboard: FakeOs,
    /// Verhalten vor der Korrektur: niemand fragt nach gehaltenen Tasten
    blind: bool,
}

impl InsertOs for Os {
    fn foreground(&self) -> Option<isize> { self.clipboard.foreground() }
    fn is_elevated(&self, w: isize) -> bool { self.clipboard.is_elevated(w) }
    fn read_clipboard(&self) -> (ClipboardContent, u32) { self.clipboard.read_clipboard() }
    fn write_clipboard(&self, text: &str, transient: bool, seen: Option<u32>) -> Result<Option<ClipboardToken>, String> {
        self.clipboard.write_clipboard(text, transient, seen)
    }
    fn promote_clipboard(&self, text: &str, ours: ClipboardToken) -> Result<Option<ClipboardToken>, String> {
        self.clipboard.promote_clipboard(text, ours)
    }
    fn restore_clipboard(&self, backup: &ClipboardContent, ours: ClipboardToken) -> Result<bool, String> {
        self.clipboard.restore_clipboard(backup, ours)
    }
    fn type_text(&self, text: &str) -> Result<(), String> {
        let mut w = self.world.lock().unwrap();
        text.chars().for_each(|c| w.character(c));
        Ok(())
    }
    fn send_paste(&self) -> Result<(), String> { self.send_keys(&PASTE_STEPS) }
    fn held_modifiers(&self) -> Vec<u16> {
        if self.blind { vec![] } else { self.world.lock().unwrap().modifiers() }
    }
    fn send_keys(&self, steps: &[KeyStep]) -> Result<(), String> {
        let mut w = self.world.lock().unwrap();
        for &step in steps {
            w.tick();
            if step == (KeyStep { vk: V, down: true }) {
                let clean = w.modifiers() == [LCTRL];
                w.under_modifier += !clean as usize;
                if let (true, ClipboardContent::Text(t)) = (clean, self.clipboard.clipboard()) {
                    w.editor.push_str(&t);
                }
            }
            w.synthetic_releases += (steps != PASTE_STEPS && !step.down && MODIFIER_VKS.contains(&step.vk)) as usize;
            w.app(step);
        }
        Ok(())
    }
    fn sleep(&self, d: Duration) {
        let mut w = self.world.lock().unwrap();
        (0..d.as_millis()).for_each(|_| w.tick());
    }
}

const SHORT: &str = "Wurst und Käse, nur dieser Satz hat Leerzeichen und mehr als fünfzig Zeichen.";

fn deliver(layout: &'static Layout, finger: Finger, text: &str, blind: bool) -> (World, Outcome, ClipboardContent) {
    let clipboard = FakeOs::with(|s| s.foreground = Some(EDITOR));
    let injector = SafeInjector::new(Os { world: Mutex::new(World::new(layout, finger)), clipboard, blind }, true);
    injector.arm(Target::Window(EDITOR));
    injector.insert(text).unwrap();
    let outcome = injector.take_outcome().unwrap();
    let clipboard = injector.os().clipboard.clipboard();
    // Der Finger geht erst nach der Zustellung hoch: auch dann darf kein Menü aufgehen
    let mut w = std::mem::replace(&mut *injector.os().world.lock().unwrap(), World::new(layout, Finger::Stuck));
    if let Finger::HoldsForever { .. } = finger {
        w.finger = Finger::ReleasesAfter { ms: w.now, gap: 1 };
        w.tick();
        (0..5).for_each(|_| w.tick());
    }
    (w, outcome, clipboard)
}

fn fingers() -> Vec<Finger> {
    let mut all: Vec<Finger> = (0..=150).flat_map(|ms| [0, 1, 4].map(|gap| Finger::ReleasesAfter { ms, gap })).collect();
    // Das nächste Diktat läuft schon: rund um das künstliche Loslassen bei 3 s und lange danach
    all.extend((2_950..=3_700).step_by(7).chain([10_000, 50_000]).map(|ms| Finger::ReleasesAfter { ms, gap: 1 }));
    all.extend([33, 500].map(|repeat| Finger::HoldsForever { repeat }));
    all.push(Finger::Stuck);
    all
}

#[test]
fn text_never_meets_a_held_modifier_and_never_opens_a_menu() {
    let long = format!("{SHORT} ").repeat(6);
    let mut runs = 0;
    for layout in &LAYOUTS {
        for finger in fingers() {
            for text in [SHORT, &long] {
                let (w, outcome, clipboard) = deliver(layout, finger, text, false);
                let case = format!("{}, {finger:?}, {} Zeichen: {outcome:?}", layout.name, text.chars().count());
                assert_eq!(w.under_modifier, 0, "I1 {case}");
                assert_eq!(w.menus, 0, "I2 {case}");
                if let Finger::HoldsForever { .. } = finger {
                    assert_eq!(outcome, Outcome::Clipboard(Blocked::InputRejected), "I3 {case}");
                    assert_eq!((w.editor.as_str(), clipboard), ("", ClipboardContent::Text(text.into())), "I3 {case}");
                } else {
                    let expected = if text == SHORT { Outcome::Typed } else { Outcome::Pasted };
                    assert_eq!((outcome, w.editor.as_str()), (expected, text), "I3 {case}");
                }
                if let Finger::ReleasesAfter { ms: 0..=2_990, .. } = finger {
                    assert_eq!(w.synthetic_releases, 0, "wer rechtzeitig loslässt, dem nimmt Tell keine Taste weg: {case}");
                }
                runs += 1;
            }
        }
    }
    assert!(runs > 6_000, "{runs} Abläufe");
}

/// Gegenprobe: ohne das Warten zeigt das Modell genau die beiden Fehler vom echten Windows.
#[test]
fn without_the_wait_the_model_reproduces_both_windows_failures() {
    let release = |ms, gap| Finger::ReleasesAfter { ms, gap };
    let (us, ..) = deliver(&LAYOUTS[0], release(40, 0), SHORT, true);
    assert!(us.menus > 0 && !us.lost.is_empty(), "US: Alt+Leertaste öffnet das Systemmenü");

    let (de, outcome, _) = deliver(&LAYOUTS[1], release(1, 4), SHORT, true);
    assert_eq!((outcome, de.menus), (Outcome::Typed, 0));
    assert_eq!((de.lost.as_str(), de.editor.as_str()), ("Wurs", &SHORT[4..]), "DE: zwischen Strg-hoch und Alt-hoch fehlen vier Zeichen");

    let long = format!("{SHORT} ").repeat(6);
    let (paste, outcome, _) = deliver(&LAYOUTS[1], release(40, 1), &long, true);
    assert_eq!((outcome, paste.editor.as_str()), (Outcome::Pasted, ""), "aus Strg+V wird Strg+Alt+V, gemeldet als eingefügt");
}
