//! Lokales Glossar: `<home>/data/glossary.json`, 0600, atomar geschrieben, im selben JSON-Format wie Tell auf macOS
//! (`LocalGlossaryStore.swift`): `{"terms": [...], "aliases": {"gehört klein": "Schreibweise"}, "pending": {"gehört\tSchreibweise": n}}`.
//! Unbekannte Schlüssel bleiben beim Schreiben erhalten. Fehlt die Datei oder ist sie kaputt, ist das Glossar leer
//! (ein kaputtes Glossar darf nie ein Diktat kosten).

use crate::fsutil::write_atomic;
use crate::learning::{self, Mapping};
use crate::swift_json;
use crate::text_kit::{is_newline, trim_horizontal};
use serde_json::{Map, Value};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// wie `glossary_learn.MAX_TERM_LEN` / `MAX_TERMS`
pub const MAX_TERM_LENGTH: usize = 64;
pub const MAX_TERMS: usize = 500;

static LOCK: Mutex<()> = Mutex::new(());

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GlossaryData {
    pub terms: Vec<String>,
    pub aliases: BTreeMap<String, String>,
}

impl GlossaryData {
    pub fn is_empty(&self) -> bool {
        self.terms.is_empty() && self.aliases.is_empty()
    }
}

/// Ein gelerntes Paar (für „Rückgängig“)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Learned {
    pub heard: String,
    pub canonical: String,
    /// Alias sofort gesetzt (markenartige Schreibweise oder zweites Mal gleich korrigiert)
    pub alias_set: bool,
    /// Begriff kam durch dieses Lernen neu dazu
    pub added_term: bool,
}

/// `glossary_learn.valid_term`
pub fn valid_term(t: &str) -> bool {
    !t.is_empty() && t.chars().count() <= MAX_TERM_LENGTH && t == trim_horizontal(t) && !t.chars().any(is_newline)
}

/// Schlüssel eines Alias: klein, einfache Leerzeichen (Python: `heard.casefold()`)
pub fn heard_key(s: &str) -> String {
    s.to_lowercase().split(char::is_whitespace).filter(|p| !p.is_empty()).collect::<Vec<_>>().join(" ")
}

fn terms_of(o: &Map<String, Value>) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    o.get("terms")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(Value::as_str)
                .filter(|t| valid_term(t) && seen.insert(t.to_string()))
                .take(MAX_TERMS)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

fn aliases_of(o: &Map<String, Value>) -> BTreeMap<String, String> {
    o.get("aliases")
        .and_then(Value::as_object)
        .map(|a| {
            a.iter()
                .filter_map(|(k, v)| v.as_str().map(|v| (k.clone(), v.to_string())))
                .filter(|(k, v)| valid_term(k) && valid_term(v))
                .collect()
        })
        .unwrap_or_default()
}

fn pending_of(o: &Map<String, Value>) -> BTreeMap<String, i64> {
    o.get("pending")
        .and_then(Value::as_object)
        .map(|p| p.iter().filter_map(|(k, v)| v.as_i64().map(|n| (k.clone(), n))).collect())
        .unwrap_or_default()
}

fn set_terms(o: &mut Map<String, Value>, terms: Vec<String>) {
    o.insert("terms".into(), Value::Array(terms.into_iter().map(Value::String).collect()));
}

fn set_aliases(o: &mut Map<String, Value>, aliases: BTreeMap<String, String>) {
    o.insert("aliases".into(), Value::Object(aliases.into_iter().map(|(k, v)| (k, Value::String(v))).collect()));
}

fn set_pending(o: &mut Map<String, Value>, pending: BTreeMap<String, i64>) {
    o.insert("pending".into(), Value::Object(pending.into_iter().map(|(k, v)| (k, Value::from(v))).collect()));
}

fn data_of(o: &Map<String, Value>) -> GlossaryData {
    GlossaryData { terms: terms_of(o), aliases: aliases_of(o) }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MergeResult {
    pub terms: usize,
    pub aliases: usize,
}

pub struct GlossaryStore {
    path: PathBuf,
}

impl GlossaryStore {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self { path: path.into() }
    }

    pub fn at_home(home: &Path) -> Self {
        Self::new(home.join("data").join("glossary.json"))
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn corrections_path(&self) -> PathBuf {
        self.path.parent().unwrap_or_else(|| Path::new(".")).join("corrections.jsonl")
    }

    fn read_object(&self) -> Map<String, Value> {
        std::fs::read(&self.path)
            .ok()
            .and_then(|d| serde_json::from_slice::<Value>(&d).ok())
            .and_then(|v| if let Value::Object(o) = v { Some(o) } else { None })
            .unwrap_or_default()
    }

    pub fn load(&self) -> GlossaryData {
        let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
        data_of(&self.read_object())
    }

    /// Lesen, ändern, atomar schreiben – alles unter einem Lock. `change` gibt false zurück = nichts schreiben.
    fn mutate(&self, change: impl FnOnce(&mut Map<String, Value>) -> bool) -> bool {
        let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let mut o = self.read_object();
        if !change(&mut o) {
            return false;
        }
        match swift_json::to_vec(&Value::Object(o)) {
            Ok(bytes) => write_atomic(&self.path, &bytes).is_ok(),
            Err(_) => false,
        }
    }

    /// Begriff in exakter Schreibweise. false = ungültig, schon da oder Grenze (500) erreicht.
    pub fn add_term(&self, term: &str) -> bool {
        let t = crate::text_kit::trim_whitespace_newlines(term).to_string();
        if !valid_term(&t) {
            return false;
        }
        self.mutate(|o| {
            let mut terms = terms_of(o);
            if terms.contains(&t) || terms.len() >= MAX_TERMS {
                return false;
            }
            terms.push(t);
            set_terms(o, terms);
            true
        })
    }

    /// Begriff weg, dazu alle Aliase, die auf ihn zeigen
    pub fn remove_term(&self, term: &str) -> bool {
        self.mutate(|o| {
            let mut terms = terms_of(o);
            let Some(i) = terms.iter().position(|t| t == term) else { return false };
            terms.remove(i);
            set_terms(o, terms);
            let aliases = aliases_of(o).into_iter().filter(|(_, v)| v != term).collect();
            set_aliases(o, aliases);
            true
        })
    }

    /// „gehört“ → Schreibweise. „gehört“ wird klein und mit einfachen Leerzeichen gespeichert; `fixed` kommt auch in die
    /// Begriffe (sonst würde das Boosting die Schreibweise nicht kennen).
    pub fn set_alias(&self, heard: &str, fixed: &str) -> bool {
        let h = heard_key(heard);
        let f = crate::text_kit::trim_whitespace_newlines(fixed).to_string();
        if !valid_term(&h) || !valid_term(&f) || h == f {
            return false;
        }
        self.mutate(|o| {
            let mut aliases = aliases_of(o);
            aliases.insert(h, f.clone());
            set_aliases(o, aliases);
            let mut terms = terms_of(o);
            if !terms.contains(&f) && terms.len() < MAX_TERMS {
                terms.push(f);
                set_terms(o, terms);
            }
            true
        })
    }

    pub fn remove_alias(&self, heard: &str) -> bool {
        let h = heard_key(heard);
        self.mutate(|o| {
            let mut aliases = aliases_of(o);
            if aliases.remove(&h).is_none() && aliases.remove(heard).is_none() {
                return false;
            }
            set_aliases(o, aliases);
            true
        })
    }

    /// Gelernte Paare eintragen: Begriff sofort, Alias sofort (stark) oder beim zweiten gleichen Paar (`pending`)
    pub fn apply(&self, mappings: &[Mapping]) -> Vec<Learned> {
        let candidates: Vec<(String, String, bool)> = mappings
            .iter()
            .filter_map(|m| {
                let h = heard_key(&m.heard);
                let f = crate::text_kit::trim_whitespace_newlines(&m.canonical).to_string();
                (valid_term(&h) && valid_term(&f) && h != f).then_some((h, f, m.strong))
            })
            .collect();
        if candidates.is_empty() {
            return vec![];
        }
        let mut learned = Vec::new();
        self.mutate(|o| {
            let mut terms = terms_of(o);
            let mut aliases = aliases_of(o);
            let mut pending = pending_of(o);
            for (heard, fixed, strong) in &candidates {
                let mut added = false;
                if !terms.contains(fixed) && terms.len() < MAX_TERMS {
                    terms.push(fixed.clone());
                    added = true;
                }
                let key = format!("{heard}\t{fixed}");
                let n = pending.entry(key).or_insert(0);
                *n += 1;
                let alias = *strong || *n >= 2;
                if alias {
                    aliases.insert(heard.clone(), fixed.clone());
                }
                learned.push(Learned { heard: heard.clone(), canonical: fixed.clone(), alias_set: alias, added_term: added });
            }
            set_terms(o, terms);
            set_aliases(o, aliases);
            set_pending(o, pending);
            true
        });
        learned
    }

    /// Paare aus Auto-Lernen übernehmen (`glossary_learn.learn`): Markenartiges sofort Alias, Ähnlich-Klingendes beim 2. Mal
    pub fn learn(&self, pairs: &[(String, String)]) -> Vec<Learned> {
        let mappings: Vec<Mapping> = pairs
            .iter()
            .filter_map(|(heard, fixed)| {
                let f = crate::text_kit::trim_whitespace_newlines(fixed);
                learning::learn_strength(heard, f).map(|strong| Mapping { heard: heard.clone(), canonical: f.to_string(), strong })
            })
            .collect();
        self.apply(&mappings)
    }

    /// „Rückgängig“: Alias, Zähler und (nur wenn neu dazugekommen) Begriff wieder weg
    pub fn unlearn(&self, items: &[Learned]) {
        if items.is_empty() {
            return;
        }
        self.mutate(|o| {
            let mut terms = terms_of(o);
            let mut aliases = aliases_of(o);
            let mut pending = pending_of(o);
            for m in items {
                if aliases.get(&m.heard) == Some(&m.canonical) {
                    aliases.remove(&m.heard);
                }
                pending.remove(&format!("{}\t{}", m.heard, m.canonical));
                if m.added_term {
                    terms.retain(|t| t != &m.canonical);
                }
            }
            set_terms(o, terms);
            set_aliases(o, aliases);
            set_pending(o, pending);
            true
        });
    }

    /// Lernen aus einer Korrektur („Korrektur melden“, Auto-Lernen): Glossar + Aliase aktualisieren und die Korrektur für
    /// späteres Training in `corrections.jsonl` anhängen.
    pub fn learn_correction(&self, raw: &str, polished: &str, corrected: &str, only_user_changes: bool) -> Vec<Learned> {
        let mut found = learning::extract(raw, corrected);
        if only_user_changes {
            let changed = learning::changed_words(polished, corrected);
            found.retain(|m| {
                m.canonical
                    .split(|c: char| c == '-' || c.is_whitespace())
                    .filter(|p| !p.is_empty())
                    .any(|p| changed.contains(&crate::text_kit::casefold(p)))
            });
        }
        let learned = self.apply(&found);
        self.append_correction(raw, polished, corrected, &learned);
        learned
    }

    /// Korrektur nur festhalten (`auto-learn` aus): nichts am Glossar ändern
    pub fn record_correction(&self, raw: &str, polished: &str, corrected: &str) -> Vec<Learned> {
        self.append_correction(raw, polished, corrected, &[]);
        Vec::new()
    }

    fn append_correction(&self, raw: &str, polished: &str, corrected: &str, learned: &[Learned]) {
        use std::io::Write;
        let ts = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
        let row = serde_json::json!({
            "ts": ts, "raw": raw, "polished": polished, "clean": corrected, "mode": "default", "app": Value::Null,
            "glossary": self.load().terms,
            "learned": learned.iter().map(|l| serde_json::json!({"heard": l.heard, "canonical": l.canonical, "alias": l.alias_set})).collect::<Vec<_>>(),
        });
        let Ok(mut line) = serde_json::to_vec(&row) else { return };
        line.push(b'\n');
        let path = self.corrections_path();
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let existed = path.exists();
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
            if !existed {
                crate::fsutil::set_mode(&path, 0o600);
            }
            let _ = f.write_all(&line);
        }
    }

    // MARK: Export / Import

    /// Nur Begriffe + Korrekturen, lesbar und sortiert (Lernzähler bleiben auf dem Gerät, auf dem sie entstanden sind)
    pub fn export(g: &GlossaryData) -> Vec<u8> {
        let mut o = Map::new();
        set_terms(&mut o, g.terms.clone());
        set_aliases(&mut o, g.aliases.clone());
        swift_json::to_vec(&Value::Object(o)).unwrap_or_default()
    }

    /// Liest eine exportierte Datei (oder eine `glossary.json`). None = kein Glossar-JSON.
    pub fn parse(data: &[u8]) -> Option<GlossaryData> {
        let Value::Object(o) = serde_json::from_slice::<Value>(data).ok()? else { return None };
        if !(o.get("terms").map(Value::is_array).unwrap_or(false) || o.get("aliases").map(Value::is_object).unwrap_or(false)) {
            return None;
        }
        Some(data_of(&o))
    }

    /// Dazumischen: Bestehendes bleibt, Neues kommt dazu; bei gleicher „gehört“-Form gewinnt die importierte Schreibweise.
    pub fn merge(&self, incoming: &GlossaryData) -> MergeResult {
        let mut result = MergeResult::default();
        self.mutate(|o| {
            let mut terms = terms_of(o);
            let mut aliases = aliases_of(o);
            for t in &incoming.terms {
                if !terms.contains(t) && terms.len() < MAX_TERMS {
                    terms.push(t.clone());
                    result.terms += 1;
                }
            }
            for (heard, fixed) in &incoming.aliases {
                let h = heard_key(heard);
                if !valid_term(&h) || !valid_term(fixed) || &h == fixed || aliases.get(&h) == Some(fixed) {
                    continue;
                }
                aliases.insert(h, fixed.clone());
                result.aliases += 1;
                if !terms.contains(fixed) && terms.len() < MAX_TERMS {
                    terms.push(fixed.clone());
                }
            }
            if result.terms == 0 && result.aliases == 0 {
                return false;
            }
            set_terms(o, terms);
            set_aliases(o, aliases);
            true
        });
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn valid_terms() {
        assert!(valid_term("Supabase") && valid_term("Gemma 4"));
        assert!(!valid_term("") && !valid_term(" x") && !valid_term("a\nb") && !valid_term(&"x".repeat(65)));
    }
}
