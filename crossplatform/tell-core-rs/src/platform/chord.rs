//! Tastenkombinationen: Schreibweise (`ctrl+alt+space`, `rightalt`, `super+shift+d`), Normalform, Übersetzung für Hyprland und
//! eine plattformneutrale Zustandsmaschine (`ChordMatcher`), die aus Tastenereignissen Drücken/Loslassen der Kombination macht
//! (Windows-Hook und Tests nutzen sie).

use std::collections::BTreeSet;

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ChordError {
    #[error("leere Tastenkombination")]
    Empty,
    #[error("unbekannte Taste „{0}“")]
    UnknownKey(String),
    #[error("mehr als eine Haupttaste: „{0}“ und „{1}“")]
    TwoKeys(String, String),
}

const GENERIC_MODS: [&str; 4] = ["ctrl", "alt", "shift", "super"];
const SIDE_MODS: [&str; 8] = ["leftctrl", "rightctrl", "leftalt", "rightalt", "leftshift", "rightshift", "leftsuper", "rightsuper"];
const NAMED_KEYS: [&str; 30] = [
    "space", "enter", "tab", "esc", "backspace", "delete", "insert", "home", "end", "pageup", "pagedown", "up", "down", "left", "right",
    "minus", "equal", "comma", "period", "slash", "backslash", "semicolon", "apostrophe", "grave", "bracketleft", "bracketright", "capslock",
    "menu", "print", "pause",
];

/// Maustasten als Auslöser: mittlere Taste und die beiden Daumentasten (XBUTTON1 = Zurück, XBUTTON2 = Vor)
pub const MOUSE_BUTTONS: [&str; 3] = ["mouse3", "mouse4", "mouse5"];

pub fn is_modifier(name: &str) -> bool {
    GENERIC_MODS.contains(&name) || SIDE_MODS.contains(&name)
}

pub fn is_mouse_button(name: &str) -> bool {
    MOUSE_BUTTONS.contains(&name)
}

fn canonical_name(raw: &str) -> Result<String, ChordError> {
    let t = raw.trim().to_lowercase().replace([' ', '_'], "");
    let mapped = match t.as_str() {
        "control" | "strg" => "ctrl",
        "option" | "opt" | "meta" => "alt",
        "win" | "windows" | "cmd" | "command" | "mod" | "mod4" => "super",
        "altgr" | "ralt" | "rightoption" | "rightopt" => "rightalt",
        "lalt" | "leftoption" | "leftopt" => "leftalt",
        "rctrl" | "rightcontrol" => "rightctrl",
        "lctrl" | "leftcontrol" => "leftctrl",
        "rshift" => "rightshift",
        "lshift" => "leftshift",
        "rsuper" | "rightwin" | "rightcmd" | "rightcommand" => "rightsuper",
        "lsuper" | "leftwin" | "leftcmd" | "leftcommand" => "leftsuper",
        "return" => "enter",
        "escape" => "esc",
        "del" => "delete",
        "ins" => "insert",
        "pgup" => "pageup",
        "pgdn" | "pagedn" => "pagedown",
        "-" => "minus",
        "=" => "equal",
        "," => "comma",
        "." => "period",
        "/" => "slash",
        "\\" => "backslash",
        ";" => "semicolon",
        "'" => "apostrophe",
        "`" => "grave",
        "[" => "bracketleft",
        "]" => "bracketright",
        "middlemouse" | "mousemiddle" | "mmb" | "mbutton" | "button3" => "mouse3",
        "xbutton1" | "mouseback" | "backmouse" | "thumb1" | "button4" => "mouse4",
        "xbutton2" | "mouseforward" | "forwardmouse" | "thumb2" | "button5" => "mouse5",
        other => other,
    };
    let is_fkey = mapped.strip_prefix('f').and_then(|n| n.parse::<u8>().ok()).map(|n| (1..=24).contains(&n)).unwrap_or(false);
    let single = mapped.chars().count() == 1 && mapped.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit());
    if is_modifier(mapped) || is_fkey || single || NAMED_KEYS.contains(&mapped) || is_mouse_button(mapped) {
        Ok(mapped.to_string())
    } else {
        Err(ChordError::UnknownKey(raw.trim().to_string()))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Chord {
    /// Normalform: Modifier in fester Reihenfolge, danach höchstens eine Haupttaste
    tokens: Vec<String>,
}

impl Chord {
    pub fn parse(s: &str) -> Result<Chord, ChordError> {
        let raw: Vec<&str> = s.split('+').map(str::trim).filter(|p| !p.is_empty()).collect();
        if raw.is_empty() {
            return Err(ChordError::Empty);
        }
        let mut mods: BTreeSet<(usize, String)> = BTreeSet::new();
        let mut key: Option<String> = None;
        for part in raw {
            let name = canonical_name(part)?;
            if is_modifier(&name) {
                let order = GENERIC_MODS.iter().chain(SIDE_MODS.iter()).position(|m| *m == name).unwrap_or(99);
                mods.insert((order, name));
            } else if let Some(prev) = key.replace(name.clone()) {
                return Err(ChordError::TwoKeys(prev, name));
            }
        }
        let mut tokens: Vec<String> = mods.into_iter().map(|(_, n)| n).collect();
        tokens.extend(key);
        Ok(Chord { tokens })
    }

    /// Normalform, z. B. `ctrl+alt+space`; umkehrbar mit `parse`
    pub fn canonical(&self) -> String {
        self.tokens.join("+")
    }

    pub fn modifiers(&self) -> Vec<&str> {
        self.tokens.iter().map(String::as_str).filter(|t| is_modifier(t)).collect()
    }

    pub fn key(&self) -> Option<&str> {
        self.tokens.last().map(String::as_str).filter(|t| !is_modifier(t))
    }

    /// Nur Modifier (z. B. `rightalt`): wird ausgelöst, sobald genau diese Modifier gehalten werden
    pub fn is_modifier_only(&self) -> bool {
        self.key().is_none()
    }

    pub fn tokens(&self) -> &[String] {
        &self.tokens
    }

    /// Haupttaste ist eine Maustaste (`mouse4`, `ctrl+mouse5` …)
    pub fn uses_mouse(&self) -> bool {
        self.key().is_some_and(is_mouse_button)
    }

    /// Hyprland-Schreibweise `(MODS, KEY)` für `bind = MODS, KEY, exec, …`. Reine Modifier-Kombinationen werden zu einer
    /// Taste ohne Modifier (`Alt_R`), mehrere Modifier ohne Haupttaste gehen nicht.
    pub fn to_hyprland(&self) -> Result<(String, String), ChordError> {
        let keysym = |n: &str| -> String {
            match n {
                "leftctrl" => "Control_L".into(),
                "rightctrl" => "Control_R".into(),
                "leftalt" => "Alt_L".into(),
                "rightalt" => "Alt_R".into(),
                "leftshift" => "Shift_L".into(),
                "rightshift" => "Shift_R".into(),
                "leftsuper" | "super" => "Super_L".into(),
                "rightsuper" => "Super_R".into(),
                "ctrl" => "Control_L".into(),
                "alt" => "Alt_L".into(),
                "shift" => "Shift_L".into(),
                "space" => "space".into(),
                "enter" => "Return".into(),
                "esc" => "Escape".into(),
                "pageup" => "Prior".into(),
                "pagedown" => "Next".into(),
                "backspace" => "BackSpace".into(),
                "capslock" => "Caps_Lock".into(),
                "tab" => "Tab".into(),
                "delete" => "Delete".into(),
                "insert" => "Insert".into(),
                "home" => "Home".into(),
                "end" => "End".into(),
                "up" => "Up".into(),
                "down" => "Down".into(),
                "left" => "Left".into(),
                "right" => "Right".into(),
                // Hyprland: mouse:274 Mitte, 275 Seite (Zurück), 276 Extra (Vor)
                "mouse3" => "mouse:274".into(),
                "mouse4" => "mouse:275".into(),
                "mouse5" => "mouse:276".into(),
                other if other.starts_with('f') && other.len() > 1 => other.to_uppercase(),
                other => other.to_string(),
            }
        };
        match self.key() {
            Some(k) => {
                let mods: Vec<&str> = self
                    .modifiers()
                    .into_iter()
                    .map(|m| match m {
                        "ctrl" | "leftctrl" | "rightctrl" => "CTRL",
                        "alt" | "leftalt" | "rightalt" => "ALT",
                        "shift" | "leftshift" | "rightshift" => "SHIFT",
                        _ => "SUPER",
                    })
                    .collect();
                Ok((mods.join("_"), keysym(k)))
            }
            None if self.tokens.len() == 1 => Ok((String::new(), keysym(&self.tokens[0]))),
            None => Err(ChordError::UnknownKey(format!("{} (mehrere Modifier ohne Haupttaste lassen sich im Compositor nicht binden)", self.canonical()))),
        }
    }
}

impl std::fmt::Display for Chord {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.canonical())
    }
}

/// Ein Tastenereignis: physische Taste (Normalname, z. B. `leftctrl`, `d`) gedrückt oder losgelassen
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyEvent {
    pub key: String,
    pub down: bool,
}

impl KeyEvent {
    pub fn down(key: &str) -> Self {
        Self { key: key.into(), down: true }
    }
    pub fn up(key: &str) -> Self {
        Self { key: key.into(), down: false }
    }
}

/// Macht aus rohen Tastenereignissen „Kombination gedrückt“/„Kombination losgelassen“ (exakter Abgleich der Modifier)
pub struct ChordMatcher {
    chord: Chord,
    held: BTreeSet<String>,
    active: bool,
}

impl ChordMatcher {
    pub fn new(chord: Chord) -> Self {
        Self { chord, held: BTreeSet::new(), active: false }
    }

    pub fn is_active(&self) -> bool {
        self.active
    }

    fn held_mods(&self) -> Vec<&String> {
        self.held.iter().filter(|k| is_modifier(k)).collect()
    }

    fn satisfied(&self) -> bool {
        let side_pair = |generic: &str, h: &BTreeSet<String>| h.contains(&format!("left{generic}")) || h.contains(&format!("right{generic}")) || h.contains(generic);
        for t in self.chord.tokens() {
            let ok = if GENERIC_MODS.contains(&t.as_str()) { side_pair(t, &self.held) } else { self.held.contains(t) };
            if !ok {
                return false;
            }
        }
        // exakt: keine weiteren Modifier gehalten
        self.held_mods().into_iter().all(|h| {
            self.chord.tokens().iter().any(|t| {
                t == h || (GENERIC_MODS.contains(&t.as_str()) && (h == &format!("left{t}") || h == &format!("right{t}")))
            })
        })
    }

    /// Ereignis verarbeiten. `Some(true)` = Kombination wurde gedrückt, `Some(false)` = losgelassen, `None` = nichts Neues.
    pub fn feed(&mut self, ev: &KeyEvent) -> Option<bool> {
        if ev.down {
            self.held.insert(ev.key.clone());
        } else {
            self.held.remove(&ev.key);
        }
        let now = self.satisfied();
        if now != self.active {
            self.active = now;
            return Some(now);
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_and_normalizes() {
        assert_eq!(Chord::parse("Ctrl + Alt+SPACE").unwrap().canonical(), "ctrl+alt+space");
        assert_eq!(Chord::parse("space+alt+control").unwrap().canonical(), "ctrl+alt+space");
        assert_eq!(Chord::parse("AltGr").unwrap().canonical(), "rightalt");
        assert_eq!(Chord::parse("Win+Shift+D").unwrap().canonical(), "shift+super+d");
        assert_eq!(Chord::parse("F13").unwrap().key(), Some("f13"));
        assert!(Chord::parse("rightalt").unwrap().is_modifier_only());
        assert_eq!(Chord::parse(""), Err(ChordError::Empty));
        assert!(matches!(Chord::parse("ctrl+blub"), Err(ChordError::UnknownKey(_))));
        assert!(matches!(Chord::parse("a+b"), Err(ChordError::TwoKeys(..))));
        let c = Chord::parse("shift+ctrl+d").unwrap();
        assert_eq!(Chord::parse(&c.canonical()).unwrap(), c);
    }

    #[test]
    fn hyprland_notation() {
        assert_eq!(Chord::parse("super+shift+d").unwrap().to_hyprland().unwrap(), ("SHIFT_SUPER".into(), "d".into()));
        assert_eq!(Chord::parse("rightalt").unwrap().to_hyprland().unwrap(), ("".into(), "Alt_R".into()));
        assert_eq!(Chord::parse("ctrl+alt+space").unwrap().to_hyprland().unwrap(), ("CTRL_ALT".into(), "space".into()));
        assert!(Chord::parse("ctrl+alt").unwrap().to_hyprland().is_err());
    }

    #[test]
    fn matcher_press_release_exact() {
        let mut m = ChordMatcher::new(Chord::parse("ctrl+alt+space").unwrap());
        assert_eq!(m.feed(&KeyEvent::down("leftctrl")), None);
        assert_eq!(m.feed(&KeyEvent::down("rightalt")), None);
        assert_eq!(m.feed(&KeyEvent::down("space")), Some(true));
        assert_eq!(m.feed(&KeyEvent::up("space")), Some(false));
        // zusätzlicher Modifier: kein Treffer
        assert_eq!(m.feed(&KeyEvent::down("leftshift")), None);
        assert_eq!(m.feed(&KeyEvent::down("space")), None);
        assert!(!m.is_active());
    }

    #[test]
    fn mouse_buttons_parse_alone_and_with_modifiers() {
        assert_eq!(Chord::parse("mouse4").unwrap().canonical(), "mouse4");
        assert_eq!(Chord::parse("XButton2").unwrap().canonical(), "mouse5");
        assert_eq!(Chord::parse("Middle Mouse").unwrap().canonical(), "mouse3");
        let c = Chord::parse("mouse4+Ctrl").unwrap();
        assert_eq!(c.canonical(), "ctrl+mouse4");
        assert!(c.uses_mouse() && !c.is_modifier_only());
        assert!(!Chord::parse("ctrl+space").unwrap().uses_mouse());
        assert!(matches!(Chord::parse("mouse4+mouse5"), Err(ChordError::TwoKeys(..))));
        assert!(matches!(Chord::parse("mouse9"), Err(ChordError::UnknownKey(_))));
        assert_eq!(Chord::parse("ctrl+mouse5").unwrap().to_hyprland().unwrap(), ("CTRL".into(), "mouse:276".into()));
    }

    #[test]
    fn matcher_handles_mouse_buttons_like_keys() {
        let mut m = ChordMatcher::new(Chord::parse("mouse4").unwrap());
        assert_eq!(m.feed(&KeyEvent::down("mouse4")), Some(true));
        assert_eq!(m.feed(&KeyEvent::up("mouse4")), Some(false));
        let mut m = ChordMatcher::new(Chord::parse("ctrl+mouse4").unwrap());
        assert_eq!(m.feed(&KeyEvent::down("mouse4")), None, "ohne Strg kein Diktat");
        assert_eq!(m.feed(&KeyEvent::up("mouse4")), None);
        assert_eq!(m.feed(&KeyEvent::down("leftctrl")), None);
        assert_eq!(m.feed(&KeyEvent::down("mouse4")), Some(true));
        assert_eq!(m.feed(&KeyEvent::up("mouse4")), Some(false));
        let mut m = ChordMatcher::new(Chord::parse("mouse5").unwrap());
        assert_eq!(m.feed(&KeyEvent::down("mouse4")), None, "die andere Daumentaste löst nicht aus");
    }

    #[test]
    fn matcher_modifier_only_push_to_talk() {
        let mut m = ChordMatcher::new(Chord::parse("rightalt").unwrap());
        assert_eq!(m.feed(&KeyEvent::down("leftalt")), None);
        assert_eq!(m.feed(&KeyEvent::up("leftalt")), None);
        assert_eq!(m.feed(&KeyEvent::down("rightalt")), Some(true));
        assert_eq!(m.feed(&KeyEvent::up("rightalt")), Some(false));
    }
}
