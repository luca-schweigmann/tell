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
    String,
    Chord,
}

impl ValueType {
    pub fn label(&self) -> String {
        match self {
            ValueType::Bool => "bool".into(),
            ValueType::Int { min, max } => format!("int {min}..{max}"),
            ValueType::Enum { values } => format!("enum {}", values.join("|")),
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

pub fn defs() -> Vec<KeyDef> {
    use serde_json::json;
    vec![
        KeyDef { key: "avoid-bluetooth-mic", ty: ValueType::Bool, default: json!(true), description: "Bluetooth-Mikrofone nie automatisch wählen" },
        KeyDef { key: "pre-roll", ty: ValueType::Int { min: 0, max: 2000 }, default: json!(300), description: "Vorpuffer vor dem Tastendruck in ms; das Mikrofon bleibt dafür nach einem Diktat offen (Linux 10 min, Windows 60 s; 0 = aus)" },
        KeyDef { key: "style", ty: ValueType::Enum { values: vec!["auto", "light", "raw"] }, default: json!("auto"), description: "Nachbearbeitung: auto (voll), light (ohne Füllwort-/Schleifen-Löschung), raw (wörtlich)" },
        KeyDef { key: "auto-learn", ty: ValueType::Bool, default: json!(true), description: "Aus Korrekturen nach dem Einfügen lernen" },
        KeyDef { key: "hud-anchor", ty: ValueType::Enum { values: HUD_ANCHORS.to_vec() }, default: json!("topCenter"), description: "Ecke der Aufnahme-Anzeige" },
        KeyDef { key: "pill-style", ty: ValueType::Enum { values: PILL_STYLES.to_vec() }, default: json!("compact"), description: "Form der Aufnahme-Pille (compact 32 pt, sculpted 38 pt, ambient 40 pt mit Unterlicht)" },
        KeyDef { key: "model", ty: ValueType::String, default: json!(crate::asr::PARAKEET_MODEL_NAME), description: "Spracherkennungs-Modell (Ordnername unter models/)" },
        KeyDef { key: "model-dir", ty: ValueType::String, default: json!(""), description: "Modellordner (leer = <home>/models/<model>)" },
        KeyDef { key: "asr-engine", ty: ValueType::Enum { values: vec![crate::asr::ENGINE_PARAKEET, crate::asr::ENGINE_COHERE] }, default: json!(crate::asr::ENGINE_PARAKEET), description: "Erkennung: parakeet oder cohere-nano (fehlt Cohere, übernimmt Parakeet)" },
        KeyDef { key: "cohere-mode", ty: ValueType::Enum { values: vec!["clean", "verbatim"] }, default: json!("clean"), description: "Cohere: clean (ohne Versprecher) oder verbatim (wie gesprochen)" },
        KeyDef { key: "cohere-language", ty: ValueType::Enum { values: crate::asr::COHERE_LANGUAGES.to_vec() }, default: json!("auto"), description: "Cohere: Sprache (auto oder ISO-Code)" },
        KeyDef { key: "num-threads", ty: ValueType::Int { min: 0, max: 64 }, default: json!(0), description: "CPU-Threads der Erkennung (0 = automatisch: physische Kerne, höchstens 8)" },
        KeyDef { key: "mic", ty: ValueType::String, default: json!(""), description: "Gewähltes Mikrofon (leer = automatisch)" },
        KeyDef { key: "paste-chord", ty: ValueType::Enum { values: vec!["ctrl-v", "ctrl-shift-v", "shift-insert"] }, default: json!("ctrl-v"), description: "Einfügen-Taste (Linux/Wayland)" },
        KeyDef { key: "restore-clipboard", ty: ValueType::Bool, default: json!(true), description: "Zwischenablage nach dem Einfügen wiederherstellen" },
        KeyDef { key: "paste-restore-delay", ty: ValueType::Int { min: 0, max: 5000 }, default: json!(650), description: "Wartezeit in ms nach dem Einfügen, bevor die alte Zwischenablage zurückkommt (Linux/Wayland)" },
        KeyDef { key: "trigger.primary", ty: ValueType::Chord, default: json!("rightalt"), description: "Haupt-Taste fürs Diktat (halten)" },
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
        ValueType::String | ValueType::Chord => v.is_string(),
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
    fn wrong_type_on_disk_falls_back_to_default() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("config.json");
        std::fs::write(&p, r#"{"num-threads": "viele", "auto-learn": false}"#).unwrap();
        let c = Config::load(&p);
        assert_eq!(c.int("num-threads"), 0);
        assert!(!c.bool("auto-learn"));
    }
}
