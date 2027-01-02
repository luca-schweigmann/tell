//! Konfiguration als JSON-Datei (`<home>/config.json`): flaches Objekt `{"schlüssel": wert}` mit festen Schlüsseln, Typen
//! und Standardwerten. Unbekannte Schlüssel und falsche Typen werden beim Setzen abgelehnt, nicht still geschluckt.

use crate::fsutil::write_atomic;
use crate::platform::Chord;
use crate::swift_json;
use serde::Serialize;
use serde_json::{Map, Value};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum ValueType {
    Bool,
    Int { min: i64, max: i64 },
    Enum { values: Vec<&'static str> },
    /// Einer oder mehrere Werte, mit Komma getrennt gespeichert (`de,en`). `auto` steht allein; jeder frühere Einzelwert gilt weiter.
    List { values: Vec<&'static str> },
    String,
    Chord,
}

impl ValueType {
    pub fn label(&self) -> String {
        match self {
            ValueType::Bool => "bool".into(),
            ValueType::Int { min, max } => format!("int {min}..{max}"),
            ValueType::Enum { values } => format!("enum {}", values.join("|")),
            ValueType::List { values } => format!("list {}", values.join("|")),
            ValueType::String => "string".into(),
            ValueType::Chord => "chord".into(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct KeyDef {
    pub key: &'static str,
    pub ty: ValueType,
    pub default: Value,
    pub description: &'static str,
}

pub const HUD_ANCHORS: [&str; 6] = ["topLeft", "topCenter", "topRight", "bottomLeft", "bottomCenter", "bottomRight"];
pub const PILL_STYLES: [&str; 3] = ["compact", "sculpted", "ambient"];
pub const ACTIVATION_MODES: [&str; 3] = ["auto", "toggle", "hold"];

pub fn defs() -> Vec<KeyDef> {
    use serde_json::json;
    vec![
        KeyDef { key: "avoid-bluetooth-mic", ty: ValueType::Bool, default: json!(true), description: "Bluetooth-Mikrofone nie automatisch wählen" },
        KeyDef { key: "pre-roll", ty: ValueType::Int { min: 0, max: 2000 }, default: json!(300), description: "Vorpuffer vor dem Tastendruck in ms; das Mikrofon bleibt dafür nach einem Diktat offen (Linux 10 min, Windows 60 s; 0 = aus)" },
        KeyDef { key: "style", ty: ValueType::Enum { values: vec!["auto", "light", "raw"] }, default: json!("auto"), description: "Nachbearbeitung: auto (voll), light (ohne Füllwort-/Schleifen-Löschung), raw (wörtlich)" },
        KeyDef { key: "auto-learn", ty: ValueType::Bool, default: json!(true), description: "Aus Korrekturen nach dem Einfügen lernen" },
        KeyDef { key: "incognito", ty: ValueType::Bool, default: json!(false), description: "Inkognito: Diktate weder im Verlauf behalten noch daraus lernen" },
        KeyDef { key: "self-correction", ty: ValueType::Bool, default: json!(true), description: "Gesprochene Selbstkorrektur auflösen („um 14 Uhr, äh nein, um 15 Uhr“ → „um 15 Uhr“)" },
        KeyDef { key: "chameleon", ty: ValueType::Bool, default: json!(true), description: "Form je Ziel-App (Chat ohne Schlusspunkt, Mail-Anrede, Notiz-Listen)" },
        KeyDef { key: "excluded-apps", ty: ValueType::String, default: json!(""), description: "Programme ohne Diktat, Bildschirm-Kontext und Lernen (kommagetrennt, z. B. keepass.exe)" },
        KeyDef { key: "hud-anchor", ty: ValueType::Enum { values: HUD_ANCHORS.to_vec() }, default: json!("topCenter"), description: "Ecke der Aufnahme-Anzeige" },
        KeyDef { key: "pill-style", ty: ValueType::Enum { values: PILL_STYLES.to_vec() }, default: json!("compact"), description: "Form der Aufnahme-Pille (compact 32 pt, sculpted 38 pt, ambient 40 pt mit Unterlicht)" },
        KeyDef { key: "model", ty: ValueType::String, default: json!(crate::asr::PARAKEET_MODEL_NAME), description: "Spracherkennungs-Modell (Ordnername unter models/)" },
        KeyDef { key: "model-dir", ty: ValueType::String, default: json!(""), description: "Modellordner (leer = <home>/models/<model>)" },
        KeyDef { key: "asr-engine", ty: ValueType::Enum { values: vec![crate::asr::ENGINE_PARAKEET, crate::asr::ENGINE_COHERE] }, default: json!(crate::asr::ENGINE_PARAKEET), description: "Erkennung: parakeet oder cohere-nano (fehlt Cohere, übernimmt Parakeet)" },
        KeyDef { key: "cohere-mode", ty: ValueType::Enum { values: vec!["clean", "verbatim"] }, default: json!("clean"), description: "Cohere: clean (ohne Versprecher) oder verbatim (wie gesprochen)" },
        KeyDef { key: "cohere-language", ty: ValueType::List { values: crate::asr::COHERE_LANGUAGES.to_vec() }, default: json!(crate::asr::LANGUAGE_AUTO), description: "Diktiersprachen: auto, eine oder mehrere mit Komma (de,en). Text in anderer Schrift gilt als nicht verstanden; Cohere bekommt eine einzelne Sprache fest" },
        KeyDef { key: "num-threads", ty: ValueType::Int { min: 0, max: 64 }, default: json!(0), description: "CPU-Threads der Erkennung (0 = automatisch: physische Kerne, höchstens 8)" },
        KeyDef { key: "mic", ty: ValueType::String, default: json!(""), description: "Gewähltes Mikrofon (leer = automatisch)" },
        KeyDef { key: "paste-chord", ty: ValueType::Enum { values: vec!["ctrl-v", "ctrl-shift-v", "shift-insert"] }, default: json!("ctrl-v"), description: "Einfügen-Taste (Linux/Wayland)" },
        KeyDef { key: "restore-clipboard", ty: ValueType::Bool, default: json!(true), description: "Zwischenablage nach dem Einfügen wiederherstellen" },
        KeyDef { key: "paste-restore-delay", ty: ValueType::Int { min: 0, max: 5000 }, default: json!(650), description: "Wartezeit in ms nach dem Einfügen, bevor die alte Zwischenablage zurückkommt (Linux/Wayland)" },
        KeyDef { key: "trigger.primary", ty: ValueType::Chord, default: json!("rightalt"), description: "Haupt-Taste fürs Diktat" },
        KeyDef { key: "activation-mode", ty: ValueType::Enum { values: ACTIVATION_MODES.to_vec() }, default: json!("auto"), description: "Diktat-Taste: auto (antippen rastet ein, halten = Push-to-Talk), toggle (drücken an/aus), hold (halten)" },
        KeyDef { key: "trigger.secondary", ty: ValueType::Chord, default: json!(""), description: "Zweite Diktat-Taste (leer = aus)" },
        KeyDef { key: "trigger.appshot", ty: ValueType::Chord, default: json!(""), description: "App-Shot-Taste (leer = aus)" },
    ]
}

pub fn def(key: &str) -> Option<KeyDef> {
    defs().into_iter().find(|d| d.key == key)
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ConfigError {
    #[error("unbekannter Schlüssel „{key}“{}", if suggestions.is_empty() { String::new() } else { format!(" (meintest du: {})", suggestions.join(", ")) })]
    UnknownKey { key: String, suggestions: Vec<String> },
    #[error("ungültiger Wert „{got}“ für {key}: erwartet {expected}")]
    InvalidValue { key: String, expected: String, got: String },
    #[error("Konfiguration nicht gespeichert: {0}")]
    Write(String),
}

impl ConfigError {
    pub fn code(&self) -> &'static str {
        match self {
            ConfigError::UnknownKey { .. } => "unknown_key",
            ConfigError::InvalidValue { .. } => "invalid_value",
            ConfigError::Write(_) => "write_failed",
        }
    }
}

fn normalize(s: &str) -> String {
    s.to_lowercase().replace(['-', '_'], "")
}

/// Ein Wert gegen den Typ prüfen und in die gespeicherte Form bringen
pub fn parse_value(d: &KeyDef, raw: &str) -> Result<Value, ConfigError> {
    let bad = |expected: String| ConfigError::InvalidValue { key: d.key.to_string(), expected, got: raw.to_string() };
    match &d.ty {
        ValueType::Bool => match raw.trim().to_lowercase().as_str() {
            "true" | "1" | "yes" | "on" | "ja" => Ok(Value::Bool(true)),
            "false" | "0" | "no" | "off" | "nein" => Ok(Value::Bool(false)),
            _ => Err(bad("true oder false".into())),
        },
        ValueType::Int { min, max } => match raw.trim().parse::<i64>() {
            Ok(n) if (*min..=*max).contains(&n) => Ok(Value::from(n)),
            _ => Err(bad(format!("ganze Zahl von {min} bis {max}"))),
        },
        ValueType::Enum { values } => values
            .iter()
            .find(|v| normalize(v) == normalize(raw.trim()))
            .map(|v| Value::String(v.to_string()))
            .ok_or_else(|| bad(format!("eines von {}", values.join(", ")))),
        ValueType::List { values } => {
            let expected = || format!("auto oder eines oder mehrere von {}, mit Komma getrennt", values[1..].join(", "));
            let items: Vec<String> = raw.split(',').map(|s| s.trim().to_lowercase()).collect();
            let auto_mixed = items.len() > 1 && items.iter().any(|i| i == crate::asr::LANGUAGE_AUTO);
            if auto_mixed || !items.iter().all(|i| values.contains(&i.as_str())) {
                return Err(bad(expected()));
            }
            Ok(Value::String(crate::asr::LanguageSelection::new(&items).stored()))
        }
        ValueType::String => Ok(Value::String(raw.trim().to_string())),
        ValueType::Chord => {
            let t = raw.trim();
            if matches!(t.to_lowercase().as_str(), "" | "none" | "off" | "aus") {
                if d.key == "trigger.primary" {
                    return Err(bad("eine Tastenkombination (die Haupt-Taste kann nicht leer sein)".into()));
                }
                return Ok(Value::String(String::new()));
            }
            Chord::parse(t).map(|c| Value::String(c.canonical())).map_err(|e| bad(format!("Tastenkombination wie ctrl+alt+space ({e})")))
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct Entry {
    pub key: &'static str,
    pub value: Value,
    pub default: Value,
    #[serde(rename = "type")]
    pub ty: ValueType,
    pub is_default: bool,
    pub description: &'static str,
}

pub struct Config {
    path: PathBuf,
    values: Map<String, Value>,
}

impl Config {
    /// Fehlt die Datei oder ist sie kaputt, gelten die Standardwerte
    pub fn load(path: &Path) -> Config {
        let values = std::fs::read(path)
            .ok()
            .and_then(|d| serde_json::from_slice::<Value>(&d).ok())
            .and_then(|v| if let Value::Object(o) = v { Some(o) } else { None })
            .unwrap_or_default();
        Config { path: path.to_path_buf(), values }
    }

    fn lookup(key: &str) -> Result<KeyDef, ConfigError> {
        def(key).ok_or_else(|| {
            let n = normalize(key);
            let suggestions = defs().iter().filter(|d| normalize(d.key).contains(&n) || n.contains(&normalize(d.key))).map(|d| d.key.to_string()).take(3).collect();
            ConfigError::UnknownKey { key: key.to_string(), suggestions }
        })
    }

    /// Wirksamer Wert (gesetzt oder Standard). Ein gespeicherter Wert mit falschem Typ zählt als nicht gesetzt.
    pub fn get(&self, key: &str) -> Result<Entry, ConfigError> {
        let d = Self::lookup(key)?;
        let stored = self.values.get(d.key).filter(|v| type_ok(&d.ty, v)).cloned();
        let is_default = stored.is_none();
        Ok(Entry { key: d.key, value: stored.unwrap_or_else(|| d.default.clone()), default: d.default, ty: d.ty, is_default, description: d.description })
    }

    pub fn list(&self) -> Vec<Entry> {
        defs().iter().filter_map(|d| self.get(d.key).ok()).collect()
    }

    pub fn set(&mut self, key: &str, raw: &str) -> Result<Entry, ConfigError> {
        let d = Self::lookup(key)?;
        let v = parse_value(&d, raw)?;
        self.values.insert(d.key.to_string(), v);
        self.save()?;
        self.get(key)
    }

    pub fn bool(&self, key: &str) -> bool {
        self.get(key).ok().and_then(|e| e.value.as_bool()).unwrap_or(false)
    }

    pub fn int(&self, key: &str) -> i64 {
        self.get(key).ok().and_then(|e| e.value.as_i64()).unwrap_or(0)
    }

    pub fn string(&self, key: &str) -> String {
        self.get(key).ok().and_then(|e| e.value.as_str().map(str::to_string)).unwrap_or_default()
    }

    /// Wie die Diktat-Taste startet und stoppt. Fehlt der Schlüssel (alte Datei) oder ist er kaputt: `auto`.
    pub fn activation_mode(&self) -> crate::activation::ActivationMode {
        crate::activation::ActivationMode::parse(&self.string("activation-mode"))
    }

    fn save(&self) -> Result<(), ConfigError> {
        let bytes = swift_json::to_vec(&Value::Object(self.values.clone())).map_err(|e| ConfigError::Write(e.to_string()))?;
        write_atomic(&self.path, &bytes).map_err(|e| ConfigError::Write(format!("{}: {e}", self.path.display())))
    }
}

fn type_ok(ty: &ValueType, v: &Value) -> bool {
    match ty {
        ValueType::Bool => v.is_boolean(),
        ValueType::Int { min, max } => v.as_i64().map(|n| (*min..=*max).contains(&n)).unwrap_or(false),
        ValueType::Enum { values } => v.as_str().map(|s| values.contains(&s)).unwrap_or(false),
        ValueType::List { values } => v.as_str().map(|s| s.split(',').all(|i| values.contains(&i))).unwrap_or(false),
        ValueType::String | ValueType::Chord => v.is_string(),
    }
}

/// Diktierprofile (`<home>/data/profiles.json`): eigene Profile mit App-Zuordnung, Füllwörtern, Stil und Form. Ohne
/// passendes Profil gilt das Standardprofil aus `style` und `chameleon`. Dazu ausgeschlossene Apps (`excluded-apps`).
pub mod profiles {
    use super::Config;
    use crate::context::StyleProfile;
    use crate::fsutil::{short_id, write_atomic};
    use crate::pipeline::{FinishOptions, PostprocessStyle};
    use serde::{Deserialize, Serialize};
    use std::path::{Path, PathBuf};

    pub const MAX_PROFILES: usize = 50;
    pub const MAX_NAME: usize = 60;

    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
    pub struct DictationProfile {
        #[serde(default)]
        pub id: String,
        pub name: String,
        /// Programmnamen klein ohne Pfad (`slack.exe`)
        #[serde(default)]
        pub apps: Vec<String>,
        /// zusätzliche Füllwörter, die in diesem Profil entfallen
        #[serde(default)]
        pub fillers: Vec<String>,
        /// `auto`, `light` oder `raw`
        #[serde(default = "auto")]
        pub style: String,
        /// `auto` (Form nach App), `standard`, `chat`, `mail`, `code`, `terminal`, `notes`
        #[serde(default = "auto")]
        pub form: String,
    }

    fn auto() -> String {
        "auto".into()
    }

    /// Programmname vergleichbar machen: ohne Pfad, klein, mit `.exe`
    pub fn app_key(exe: &str) -> String {
        let e = exe.trim().to_lowercase();
        let base = e.rsplit(['\\', '/']).next().unwrap_or(&e).trim().to_string();
        if base.is_empty() || base.ends_with(".exe") {
            base
        } else {
            format!("{base}.exe")
        }
    }

    fn clean_list(items: &[String], map: impl Fn(&str) -> String) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        for s in items {
            let v = map(s.trim());
            if !v.is_empty() && v.chars().count() <= 80 && !out.contains(&v) {
                out.push(v);
            }
        }
        out.truncate(40);
        out
    }

    impl DictationProfile {
        /// Eingaben aus Oberfläche/API prüfen und in die gespeicherte Form bringen
        pub fn normalized(mut self) -> Result<Self, String> {
            self.name = self.name.trim().to_string();
            if self.name.is_empty() || self.name.chars().count() > MAX_NAME {
                return Err(format!("Name fehlt oder ist länger als {MAX_NAME} Zeichen"));
            }
            if !matches!(self.style.as_str(), "auto" | "light" | "raw") {
                return Err("Stil: auto, light oder raw".into());
            }
            if self.form != "auto" && StyleProfile::parse(&self.form).is_none() {
                return Err("Form: auto, standard, chat, mail, code, terminal oder notes".into());
            }
            self.apps = clean_list(&self.apps, app_key);
            self.fillers = clean_list(&self.fillers, |s| s.to_string());
            Ok(self)
        }

        fn matches(&self, exe: &str) -> bool {
            let k = app_key(exe);
            !k.is_empty() && self.apps.contains(&k)
        }
    }

    #[derive(Debug, Default, Serialize, Deserialize)]
    struct File {
        #[serde(default)]
        profiles: Vec<DictationProfile>,
    }

    pub struct ProfileStore {
        path: PathBuf,
    }

    impl ProfileStore {
        pub fn new(home: &Path) -> Self {
            Self { path: home.join("data").join("profiles.json") }
        }

        pub fn list(&self) -> Vec<DictationProfile> {
            std::fs::read(&self.path).ok().and_then(|d| serde_json::from_slice::<File>(&d).ok()).map(|f| f.profiles).unwrap_or_default()
        }

        fn save(&self, profiles: Vec<DictationProfile>) -> Result<(), String> {
            let bytes = serde_json::to_vec_pretty(&File { profiles }).map_err(|e| e.to_string())?;
            write_atomic(&self.path, &bytes).map_err(|e| format!("Profile nicht gespeichert: {e}"))
        }

        /// Anlegen (ohne oder mit unbekannter ID) oder ändern. Eine App gehört immer nur einem Profil: das zuletzt
        /// gespeicherte gewinnt, ältere verlieren die Zuordnung.
        pub fn upsert(&self, p: DictationProfile) -> Result<DictationProfile, String> {
            let mut p = p.normalized()?;
            let mut all = self.list();
            if p.id.trim().is_empty() || !all.iter().any(|q| q.id == p.id) {
                if all.len() >= MAX_PROFILES {
                    return Err(format!("Höchstens {MAX_PROFILES} Profile"));
                }
                if p.id.trim().is_empty() {
                    p.id = format!("p-{}", short_id());
                }
                all.push(p.clone());
            } else if let Some(q) = all.iter_mut().find(|q| q.id == p.id) {
                *q = p.clone();
            }
            for q in all.iter_mut().filter(|q| q.id != p.id) {
                q.apps.retain(|a| !p.apps.contains(a));
            }
            self.save(all)?;
            Ok(p)
        }

        pub fn remove(&self, id: &str) -> Result<bool, String> {
            let mut all = self.list();
            let before = all.len();
            all.retain(|p| p.id != id);
            if all.len() == before {
                return Ok(false);
            }
            self.save(all).map(|_| true)
        }

        pub fn for_app(&self, exe: &str) -> Option<DictationProfile> {
            self.list().into_iter().find(|p| p.matches(exe))
        }
    }

    /// Ausgeschlossene Apps aus `excluded-apps` (Komma, Semikolon oder Zeilen getrennt)
    pub fn excluded_apps(cfg: &Config) -> Vec<String> {
        let raw = cfg.string("excluded-apps");
        let items: Vec<String> = raw.split([',', ';', '\n']).map(str::to_string).collect();
        clean_list(&items, app_key)
    }

    pub fn is_excluded(cfg: &Config, exe: &str) -> bool {
        let k = app_key(exe);
        !k.is_empty() && excluded_apps(cfg).contains(&k)
    }

    /// Ausschluss für ein Zielfenster, dessen Programm nicht feststellbar sein kann: Stehen Apps auf der Ausschlussliste und
    /// lässt sich das Programm des Fensters nicht lesen, gilt es als ausgeschlossen (fail-closed). Ohne Liste sperrt nichts.
    pub fn is_excluded_window(cfg: &Config, exe: Option<&str>) -> bool {
        match exe {
            Some(exe) => is_excluded(cfg, exe),
            None => !excluded_apps(cfg).is_empty(),
        }
    }

    /// Wirksame Diktat-Einstellungen für die Ziel-App: passendes Profil oder Standardprofil
    #[derive(Debug, Clone, PartialEq)]
    pub struct Resolved {
        /// Name des Profils, `None` = Standardprofil
        pub profile: Option<String>,
        pub options: FinishOptions,
    }

    pub fn resolve(home: &Path, cfg: &Config, exe: Option<&str>) -> Resolved {
        let exe = exe.unwrap_or("");
        let by_app = || if cfg.bool("chameleon") { StyleProfile::for_app(exe) } else { StyleProfile::Standard };
        let self_correction = cfg.bool("self-correction");
        match ProfileStore::new(home).for_app(exe) {
            Some(p) => {
                let form = if p.form == "auto" { by_app() } else { StyleProfile::parse(&p.form).unwrap_or_default() };
                Resolved {
                    profile: Some(p.name),
                    options: FinishOptions { style: PostprocessStyle::parse(&p.style), self_correction, form, fillers: p.fillers },
                }
            }
            None => Resolved {
                profile: None,
                options: FinishOptions { style: PostprocessStyle::parse(&cfg.string("style")), self_correction, form: by_app(), fillers: Vec::new() },
            },
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        fn home() -> PathBuf {
            let d = std::env::temp_dir().join(format!("tell-profiles-{}", short_id()));
            std::fs::create_dir_all(d.join("data")).unwrap();
            d
        }

        #[test]
        fn profiles_crud_and_app_assignment_is_exclusive() {
            let h = home();
            let s = ProfileStore::new(&h);
            let p = s
                .upsert(DictationProfile { id: String::new(), name: " Chat ".into(), apps: vec![r"C:\x\Slack.exe".into(), "teams".into()], fillers: vec!["halt".into()], style: "auto".into(), form: "auto".into() })
                .unwrap();
            assert_eq!(p.name, "Chat");
            assert_eq!(p.apps, vec!["slack.exe", "teams.exe"]);
            let q = s.upsert(DictationProfile { id: String::new(), name: "Team".into(), apps: vec!["teams.exe".into()], fillers: vec![], style: "raw".into(), form: "standard".into() }).unwrap();
            assert_eq!(s.for_app("SLACK.EXE").unwrap().id, p.id);
            assert_eq!(s.for_app("teams.exe").unwrap().id, q.id, "jüngste Zuordnung gewinnt");
            assert!(s.upsert(DictationProfile { name: "".into(), ..q.clone() }).is_err());
            assert!(s.upsert(DictationProfile { style: "laut".into(), ..q.clone() }).is_err());
            assert!(s.remove(&q.id).unwrap());
            assert!(!s.remove(&q.id).unwrap());
            assert_eq!(s.list().len(), 1);
            let _ = std::fs::remove_dir_all(h);
        }

        #[test]
        fn resolve_uses_profile_then_default_and_exclusions() {
            let h = home();
            let mut cfg = Config::load(&h.join("config.json"));
            ProfileStore::new(&h)
                .upsert(DictationProfile { id: String::new(), name: "Wörtlich".into(), apps: vec!["notepad.exe".into()], fillers: vec![], style: "raw".into(), form: "auto".into() })
                .unwrap();
            let r = resolve(&h, &cfg, Some("notepad.exe"));
            assert_eq!(r.profile.as_deref(), Some("Wörtlich"));
            assert_eq!(r.options.style, PostprocessStyle::Raw);
            let d = resolve(&h, &cfg, Some("slack.exe"));
            assert_eq!(d.profile, None);
            assert_eq!(d.options.form, StyleProfile::Chat);
            assert!(d.options.self_correction);
            cfg.set("chameleon", "false").unwrap();
            assert_eq!(resolve(&h, &cfg, Some("slack.exe")).options.form, StyleProfile::Standard);
            cfg.set("excluded-apps", "KeePass.exe; 1password").unwrap();
            assert!(is_excluded(&cfg, r"C:\Apps\keepass.exe") && is_excluded(&cfg, "1Password.exe"));
            assert!(!is_excluded(&cfg, "slack.exe") && !is_excluded(&cfg, ""));
            // Unbekanntes Programm bei aktiver Liste: gesperrt; ohne Liste frei
            assert!(is_excluded_window(&cfg, None) && is_excluded_window(&cfg, Some("keepass.exe")));
            assert!(!is_excluded_window(&cfg, Some("slack.exe")));
            cfg.set("excluded-apps", "").unwrap();
            assert!(!is_excluded_window(&cfg, None));
            let _ = std::fs::remove_dir_all(h);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_and_roundtrip() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("config.json");
        let mut c = Config::load(&p);
        assert!(c.bool("avoid-bluetooth-mic"));
        assert_eq!(c.int("num-threads"), 0, "0 = automatisch");
        assert_eq!(c.int("pre-roll"), 300);
        assert_eq!(c.int("paste-restore-delay"), 650);
        assert_eq!(c.string("hud-anchor"), "topCenter");
        c.set("num-threads", "4").unwrap();
        c.set("hud-anchor", "bottom-right").unwrap();
        c.set("avoid-bluetooth-mic", "no").unwrap();
        c.set("trigger.secondary", "Ctrl+Alt+Space").unwrap();
        let again = Config::load(&p);
        assert_eq!(again.int("num-threads"), 4);
        assert_eq!(again.string("hud-anchor"), "bottomRight");
        assert!(!again.bool("avoid-bluetooth-mic"));
        assert_eq!(again.string("trigger.secondary"), "ctrl+alt+space");
        assert!(!again.get("num-threads").unwrap().is_default);
    }

    #[test]
    fn asr_engine_keys_are_optional_in_old_files() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("config.json");
        std::fs::write(&p, r#"{"num-threads": 4}"#).unwrap();
        let mut c = Config::load(&p);
        assert_eq!((c.string("asr-engine").as_str(), c.string("cohere-mode").as_str(), c.string("cohere-language").as_str()), ("parakeet", "clean", "auto"));
        c.set("asr-engine", "cohere-nano").unwrap();
        c.set("cohere-mode", "verbatim").unwrap();
        c.set("cohere-language", "de").unwrap();
        assert!(c.set("cohere-language", "xx").is_err());
        assert!(c.set("asr-engine", "whisper").is_err());
        let again = Config::load(&p);
        assert_eq!((again.string("asr-engine").as_str(), again.int("num-threads")), ("cohere-nano", 4));
    }

    #[test]
    fn dictation_languages_take_the_old_single_value_and_a_list() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("config.json");
        // Datei einer älteren Version: jeder frühere Wert gilt unverändert weiter
        for old in crate::asr::COHERE_LANGUAGES {
            std::fs::write(&p, serde_json::json!({"cohere-language": old}).to_string()).unwrap();
            let c = Config::load(&p);
            assert_eq!(c.string("cohere-language"), old);
            assert_eq!(crate::asr::LanguageSelection::parse(&c.string("cohere-language")).engine_language(), old);
        }
        let mut c = Config::load(&p);
        for (raw, stored) in [("de,en", "de,en"), (" EN , de, en", "en,de"), ("de", "de"), ("auto", "auto"), (&crate::asr::COHERE_LANGUAGES[1..].join(","), "auto")] {
            assert_eq!(c.set("cohere-language", raw).unwrap().value, stored, "{raw}");
            assert_eq!(Config::load(&p).string("cohere-language"), stored, "{raw}");
        }
        for bad in ["", "xx", "de,xx", "de,,en", "auto,de"] {
            assert!(c.set("cohere-language", bad).is_err(), "{bad}");
        }
        std::fs::write(&p, r#"{"cohere-language": "de,klingonisch"}"#).unwrap();
        assert_eq!(Config::load(&p).string("cohere-language"), "auto", "kaputter Wert zählt als nicht gesetzt");
    }

    #[test]
    fn rejects_bad_keys_and_values() {
        let dir = tempfile::tempdir().unwrap();
        let mut c = Config::load(&dir.path().join("config.json"));
        assert!(matches!(c.set("nope", "1"), Err(ConfigError::UnknownKey { .. })));
        assert!(matches!(c.set("num-threads", "-1"), Err(ConfigError::InvalidValue { .. })));
        assert!(matches!(c.set("paste-restore-delay", "9000"), Err(ConfigError::InvalidValue { .. })));
        assert!(matches!(c.set("num-threads", "viele"), Err(ConfigError::InvalidValue { .. })));
        assert!(matches!(c.set("auto-learn", "vielleicht"), Err(ConfigError::InvalidValue { .. })));
        assert!(matches!(c.set("hud-anchor", "mitte"), Err(ConfigError::InvalidValue { .. })));
        assert!(matches!(c.set("trigger.primary", ""), Err(ConfigError::InvalidValue { .. })));
        assert!(matches!(c.set("trigger.primary", "ctrl+blub"), Err(ConfigError::InvalidValue { .. })));
        let e = c.set("avoid-bluetooth", "true").unwrap_err();
        assert!(e.to_string().contains("avoid-bluetooth-mic"), "{e}");
        assert!(!dir.path().join("config.json").exists(), "Fehler schreiben nichts");
    }

    #[test]
    fn activation_mode_defaults_to_auto_and_validates() {
        use crate::activation::ActivationMode;
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("config.json");
        std::fs::write(&p, r#"{"trigger.primary": "f9"}"#).unwrap();
        let mut c = Config::load(&p);
        assert_eq!(c.activation_mode(), ActivationMode::Auto, "alte Datei ohne Schlüssel");
        assert!(c.get("activation-mode").unwrap().is_default);
        for (raw, want) in [("Toggle", ActivationMode::Toggle), ("hold", ActivationMode::Hold), ("auto", ActivationMode::Auto)] {
            c.set("activation-mode", raw).unwrap();
            assert_eq!(Config::load(&p).activation_mode(), want, "{raw}");
        }
        assert!(matches!(c.set("activation-mode", "push"), Err(ConfigError::InvalidValue { .. })));
        assert_eq!(Config::load(&p).activation_mode(), ActivationMode::Auto, "Fehler schreibt nichts");
        std::fs::write(&p, r#"{"activation-mode": "kaputt"}"#).unwrap();
        assert_eq!(Config::load(&p).activation_mode(), ActivationMode::Auto, "falscher Wert auf Platte");
        std::fs::write(&p, r#"{"activation-mode": 3}"#).unwrap();
        assert_eq!(Config::load(&p).activation_mode(), ActivationMode::Auto, "falscher Typ auf Platte");
    }

    #[test]
    fn wrong_type_on_disk_falls_back_to_default() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("config.json");
        std::fs::write(&p, r#"{"num-threads": "viele", "auto-learn": false}"#).unwrap();
        let c = Config::load(&p);
        assert_eq!(c.int("num-threads"), 0);
        assert!(!c.bool("auto-learn"));
    }
}
