//! Voice-Snippets: gesprochener Auslöser → fester Text. Datei, Regeln und Ersetzung wie Tell auf macOS
//! (`app/Sources/SuperWispr/Snippets.swift`): `{"format": "tell-snippets", "version": 1, "snippets": [...]}`, je Eintrag
//! stabile ID, logische Uhr `rev`, Geräte-ID, `updated` und Löschmarker `deleted`. 0600, atomar per `rename`.
//!
//! Angewendet werden Snippets wie in `DictationPipeline.swift`: nach der Nachbearbeitung, auf dem fertigen Text. Steht der
//! Auslöser allein, wird das ganze Diktat durch den Snippet-Text ersetzt.

use crate::fsutil::{uuid_v4, write_atomic};
use crate::swift_json;
use crate::text_kit::{is_alphanumeric_set, is_punctuation, is_whitespace_or_newline, trim_whitespace_newlines};
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

pub const FORMAT_NAME: &str = "tell-snippets";
pub const MAX_SNIPPETS: usize = 200;
pub const MAX_TRIGGER_WORDS: usize = 6;
pub const MAX_TEXT_LENGTH: usize = 4_000;

static LOCK: Mutex<()> = Mutex::new(());

/// Ein Snippet. Feldreihenfolge = alphabetisch, wie `JSONEncoder` mit `.sortedKeys` schreibt.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Snippet {
    #[serde(default)]
    pub deleted: bool,
    pub device: String,
    pub id: String,
    pub rev: i64,
    pub text: String,
    pub trigger: String,
    pub updated: f64,
}

/// Datei-Inhalt von `snippets.json`
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SnippetFile {
    pub format: String,
    pub snippets: Vec<Snippet>,
    pub version: i64,
}

impl Default for SnippetFile {
    fn default() -> Self {
        Self { format: FORMAT_NAME.into(), snippets: vec![], version: 1 }
    }
}

impl SnippetFile {
    /// sichtbare Snippets (ohne Löschmarker), nach Auslöser sortiert
    pub fn active(&self) -> Vec<Snippet> {
        let mut v: Vec<Snippet> = self.snippets.iter().filter(|s| !s.deleted).cloned().collect();
        v.sort_by_key(|s| s.trigger.to_lowercase());
        v
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum AddResult {
    Added(Snippet),
    Updated(Snippet),
    Invalid(String),
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MergeResult {
    pub added: usize,
    pub updated: usize,
    pub removed: usize,
}

impl MergeResult {
    pub fn is_empty(&self) -> bool {
        self.added == 0 && self.updated == 0 && self.removed == 0
    }
}

/// nil = keine Snippet-Datei (fremdes JSON, Glossar, kaputt)
pub fn parse(data: &[u8]) -> Option<SnippetFile> {
    let f: SnippetFile = serde_json::from_slice(data).ok()?;
    (f.format == FORMAT_NAME).then_some(f)
}

pub fn export(f: &SnippetFile) -> Vec<u8> {
    swift_json::to_vec(f).unwrap_or_default()
}

/// Reine Vereinigung: je ID gewinnt die höhere Version, Gleichstand nach Geräte-ID. Idempotent.
pub fn merge_files(mine: &SnippetFile, other: &SnippetFile) -> (SnippetFile, MergeResult) {
    let mut out = mine.clone();
    let mut r = MergeResult::default();
    for s in &other.snippets {
        if let Some(i) = out.snippets.iter().position(|x| x.id == s.id) {
            let cur = out.snippets[i].clone();
            if !(s.rev > cur.rev || (s.rev == cur.rev && s.device > cur.device && *s != cur)) {
                continue;
            }
            if s.deleted && !cur.deleted {
                r.removed += 1;
            } else if !s.deleted {
                r.updated += 1;
            }
            out.snippets[i] = s.clone();
        } else if let Some(i) = out.snippets.iter().position(|x| !x.deleted && !s.deleted && key(&x.trigger) == key(&s.trigger)) {
            // gleicher Auslöser, andere ID (auf zwei Geräten unabhängig angelegt): neuere Änderung gewinnt, alte wird Löschmarker
            if s.updated > out.snippets[i].updated {
                out.snippets[i].deleted = true;
                out.snippets[i].rev += 1;
                out.snippets.push(s.clone());
                r.updated += 1;
            }
        } else {
            out.snippets.push(s.clone());
            if !s.deleted {
                r.added += 1;
            }
        }
    }
    (out, r)
}

pub struct SnippetStore {
    path: PathBuf,
    device: String,
}

impl SnippetStore {
    pub fn new(path: impl Into<PathBuf>, device: impl Into<String>) -> Self {
        Self { path: path.into(), device: device.into() }
    }

    /// `<home>/data/snippets.json`; die Geräte-ID liegt in `<home>/device-id` (anonym, nur für die Konfliktauflösung)
    pub fn at_home(home: &Path) -> Self {
        Self::new(home.join("data").join("snippets.json"), local_device(home))
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Kaputte oder fremde Datei = leer (wie Tell macOS), `true` als zweiter Wert, wenn eine unlesbare Datei da liegt.
    fn read(&self) -> (SnippetFile, bool) {
        match std::fs::read(&self.path) {
            Ok(d) => match parse(&d) {
                Some(f) => (f, false),
                None => (SnippetFile::default(), true),
            },
            Err(_) => (SnippetFile::default(), false),
        }
    }

    fn write(&self, f: &SnippetFile, corrupt: bool) -> bool {
        if corrupt {
            // eine nicht lesbare Datei nie still überschreiben: Kopie daneben legen
            let ts = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
            let bak = self.path.with_extension(format!("json.unreadable-{ts}"));
            let _ = std::fs::copy(&self.path, bak);
        }
        write_atomic(&self.path, &export(f)).is_ok()
    }

    pub fn load(&self) -> SnippetFile {
        let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
        self.read().0
    }

    pub fn active(&self) -> Vec<Snippet> {
        self.load().active()
    }

    /// Neu anlegen oder (gleicher Auslöser) Text ersetzen.
    pub fn upsert(&self, trigger: &str, text: &str, now: f64) -> AddResult {
        let t = clean_trigger(trigger);
        let body = trim_whitespace_newlines(text).to_string();
        if let Some(problem) = problem(&t, &body) {
            return AddResult::Invalid(problem);
        }
        let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let (mut f, corrupt) = self.read();
        let k = key(&t);
        if let Some(i) = f.snippets.iter().position(|s| key(&s.trigger) == k) {
            let s = &mut f.snippets[i];
            s.trigger = t;
            s.text = body;
            s.rev += 1;
            s.device = self.device.clone();
            s.updated = now;
            let was_deleted = s.deleted;
            s.deleted = false;
            let s = s.clone();
            if !self.write(&f, corrupt) {
                return AddResult::Invalid("Ließ sich nicht speichern.".into());
            }
            return if was_deleted { AddResult::Added(s) } else { AddResult::Updated(s) };
        }
        if f.snippets.iter().filter(|s| !s.deleted).count() >= MAX_SNIPPETS {
            return AddResult::Invalid(format!("Höchstens {MAX_SNIPPETS} Snippets."));
        }
        let s = Snippet { deleted: false, device: self.device.clone(), id: uuid_v4(), rev: 1, text: body, trigger: t, updated: now };
        f.snippets.push(s.clone());
        if !self.write(&f, corrupt) {
            return AddResult::Invalid("Ließ sich nicht speichern.".into());
        }
        AddResult::Added(s)
    }

    /// Löschen = Löschmarker setzen (Version zählt hoch). true = es gab ihn.
    pub fn remove(&self, id: &str, now: f64) -> bool {
        let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let (mut f, corrupt) = self.read();
        let Some(i) = f.snippets.iter().position(|s| s.id == id && !s.deleted) else { return false };
        let s = &mut f.snippets[i];
        s.deleted = true;
        s.rev += 1;
        s.device = self.device.clone();
        s.updated = now;
        self.write(&f, corrupt)
    }

    pub fn merge(&self, other: &SnippetFile) -> MergeResult {
        let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let (mine, corrupt) = self.read();
        let (merged, r) = merge_files(&mine, other);
        if r.is_empty() {
            return r;
        }
        if self.write(&merged, corrupt) {
            r
        } else {
            MergeResult::default()
        }
    }
}

/// Stabile, anonyme Geräte-ID (nur für die Konfliktauflösung beim Abgleich, nie Hardware-Kennungen)
pub fn local_device(home: &Path) -> String {
    let path = home.join("device-id");
    if let Ok(s) = std::fs::read_to_string(&path) {
        let s = s.trim();
        if !s.is_empty() {
            return s.to_string();
        }
    }
    let id = uuid_v4();
    let _ = write_atomic(&path, id.as_bytes());
    id
}

// MARK: Engine

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Hit {
    pub trigger: String,
    /// gesprochene Wörter, die ersetzt wurden (für „Wörtlich“)
    pub spoken: String,
    pub alone: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Expansion {
    pub text: String,
    pub hits: Vec<Hit>,
}

impl Expansion {
    pub fn changed(&self) -> bool {
        !self.hits.is_empty()
    }
}

/// Normalform eines Auslösers (Vergleich, Doppelte erkennen)
pub fn key(trigger: &str) -> String {
    tokens(trigger).iter().map(|t| t.word.as_str()).collect::<Vec<_>>().join(" ")
}

pub fn clean_trigger(t: &str) -> String {
    let trimmed = t.trim_matches(|c: char| (is_whitespace_or_newline(c) || is_punctuation(c)) && c != '-');
    static WS: OnceLock<Regex> = OnceLock::new();
    WS.get_or_init(|| Regex::new(r"\s+").expect("Leerraum-Muster")).replace_all(trimmed, " ").into_owned()
}

/// Grund, warum ein Snippet nicht geht (None = ok)
pub fn problem(trigger: &str, text: &str) -> Option<String> {
    let words = tokens(trigger);
    if words.is_empty() {
        return Some("Der Auslöser fehlt.".into());
    }
    if words.len() > MAX_TRIGGER_WORDS {
        return Some(format!("Auslöser höchstens {MAX_TRIGGER_WORDS} Wörter."));
    }
    if text.is_empty() {
        return Some("Der Text fehlt.".into());
    }
    if text.chars().count() > MAX_TEXT_LENGTH {
        return Some(format!("Text höchstens {MAX_TEXT_LENGTH} Zeichen."));
    }
    // ein einzelnes Allerweltswort würde ständig zünden
    if words.len() == 1 && (words[0].word.chars().count() < 4 || COMMON_WORDS.contains(&words[0].word.as_str())) {
        return Some("Nimm ein eindeutigeres Wort.".into());
    }
    None
}

const COMMON_WORDS: &[&str] = &[
    "aber", "auch", "dann", "dass", "doch", "eine", "einen", "einem", "einer", "hallo", "heute", "jetzt", "mein", "meine", "nicht", "noch",
    "oder", "schon", "sehr", "wenn", "wird", "danke", "bitte", "gerne", "this", "that", "with", "have",
];

/// Wort mit Lage im Text (Byte-Bereich von Wortanfang bis Wortende) und ob davor ein Bindestrich stand
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Token {
    pub word: String,
    pub range: Range<usize>,
    pub hyphen_before: bool,
}

pub fn tokens(s: &str) -> Vec<Token> {
    let mut out: Vec<Token> = Vec::new();
    let mut start: Option<usize> = None;
    let mut pending_hyphen = false;
    let mut flush = |end: usize, start: &mut Option<usize>, pending: &mut bool| {
        if let Some(st) = *start {
            out.push(Token { word: s[st..end].to_lowercase(), range: st..end, hyphen_before: *pending });
            *pending = false;
            *start = None;
        }
    };
    for (idx, ch) in s.char_indices() {
        if is_alphanumeric_set(ch) || ch == '\'' {
            if start.is_none() {
                start = Some(idx);
            }
        } else {
            let after_word = start.is_some();
            flush(idx, &mut start, &mut pending_hyphen);
            // Bindestrich verbindet nur direkt zwischen zwei Wörtern („Kalender-Link“), nicht „Hallo - mein“
            pending_hyphen = (ch == '-' || ch == '‐') && after_word;
        }
    }
    flush(s.len(), &mut start, &mut pending_hyphen);
    out
}

/// Alle Schreibweisen eines Auslösers als Wortfolgen: Bindestrich-Gruppen getrennt oder zusammengeschrieben.
pub fn variants(trigger: &str) -> Vec<Vec<String>> {
    let t = tokens(trigger);
    if t.is_empty() {
        return vec![];
    }
    let mut groups: Vec<Vec<String>> = Vec::new();
    for tok in &t {
        if tok.hyphen_before && !groups.is_empty() {
            groups.last_mut().expect("nicht leer").push(tok.word.clone());
        } else {
            groups.push(vec![tok.word.clone()]);
        }
    }
    let mut out: Vec<Vec<String>> = vec![vec![]];
    for g in groups {
        if g.len() == 1 {
            out = out.into_iter().map(|mut o| { o.extend(g.clone()); o }).collect();
            continue;
        }
        out = out
            .into_iter()
            .flat_map(|o| {
                let mut a = o.clone();
                a.extend(g.clone());
                let mut b = o;
                b.push(g.concat());
                [a, b]
            })
            .collect();
    }
    out
}

/// Ersetzt jeden Auslöser (längste zuerst, nie überlappend). `fill` setzt Platzhalter wie `{datum}` ein.
pub fn expand(text: &str, snippets: &[Snippet], fill: &dyn Fn(&str) -> String) -> Expansion {
    let unchanged = || Expansion { text: text.to_string(), hits: vec![] };
    let live: Vec<&Snippet> = snippets.iter().filter(|s| !s.deleted).collect();
    if live.is_empty() || text.is_empty() {
        return unchanged();
    }
    let words = tokens(text);
    if words.is_empty() {
        return unchanged();
    }
    // (Snippet, Variante) nach Wortzahl absteigend: „mein Kalender-Link privat“ schlägt „mein Kalender-Link“
    let mut patterns: Vec<(&Snippet, Vec<String>)> = live.iter().flat_map(|s| variants(&s.trigger).into_iter().map(move |v| (*s, v))).collect();
    patterns.sort_by(|a, b| b.1.len().cmp(&a.1.len()));
    let mut matches: Vec<(Range<usize>, &Snippet)> = Vec::new();
    let mut used = vec![false; words.len()];
    let mut i = 0;
    while i < words.len() {
        let mut matched = false;
        for (s, p) in &patterns {
            if i + p.len() > words.len() || used[i..i + p.len()].iter().any(|u| *u) {
                continue;
            }
            // ganze Wörter: kein Treffer in „Signatur-Datei“ oder „Neu-Signatur“ (Bindestrich verbindet mit einem Wort außerhalb)
            let end = i + p.len();
            let joined_outside = (i > 0 && words[i].hyphen_before) || (end < words.len() && words[end].hyphen_before);
            if !joined_outside && words[i..end].iter().zip(p.iter()).all(|(w, v)| &w.word == v) {
                let first = &words[i].range;
                let last = &words[i + p.len() - 1].range;
                matches.push((first.start..last.end, s));
                for u in &mut used[i..end] {
                    *u = true;
                }
                i += p.len();
                matched = true;
                break;
            }
        }
        if !matched {
            i += 1;
        }
    }
    if matches.is_empty() {
        return unchanged();
    }
    // Allein = außer dem Auslöser nur Satzzeichen/Leerraum
    if matches.len() == 1 {
        let (r, s) = &matches[0];
        let rest = format!("{}{}", &text[..r.start], &text[r.end..]);
        if rest.chars().all(|c| is_whitespace_or_newline(c) || is_punctuation(c)) {
            return Expansion {
                text: fill(&s.text),
                hits: vec![Hit { trigger: s.trigger.clone(), spoken: text[r.clone()].to_string(), alone: true }],
            };
        }
    }
    let mut out = text.to_string();
    let mut hits: Vec<Hit> = Vec::new();
    for (r, s) in matches.iter().rev() {
        let spoken = text[r.clone()].to_string();
        out.replace_range(r.clone(), &fill(&s.text));
        hits.insert(0, Hit { trigger: s.trigger.clone(), spoken, alone: false });
    }
    Expansion { text: out, hits }
}

// MARK: Platzhalter

/// Werte für `{datum}`, `{uhrzeit}`, `{wochentag}`, `{zwischenablage}`, `{auswahl}`. `None` bei Datum/Uhrzeit/Wochentag lässt
/// den Platzhalter stehen; `None` bei Zwischenablage/Auswahl ergibt leeren Text, wie bei Tell macOS. Die Dienste nehmen
/// `PlaceholderValues::now()` (Ortszeit des Rechners).
#[derive(Debug, Clone, Default)]
pub struct PlaceholderValues {
    pub datum: Option<String>,
    pub uhrzeit: Option<String>,
    pub wochentag: Option<String>,
    pub zwischenablage: Option<String>,
    pub auswahl: Option<String>,
}

/// Ortszeit, nur die Felder, die Platzhalter brauchen
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LocalTime {
    pub year: i32,
    pub month: u32,
    pub day: u32,
    pub hour: u32,
    pub minute: u32,
    /// 0 = Sonntag … 6 = Samstag
    pub weekday: u32,
}

const WOCHENTAGE: [&str; 7] = ["Sonntag", "Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag"];

impl LocalTime {
    /// Jetzt in der Zeitzone des Rechners (unter Linux `TZ`/`/etc/localtime`, unter Windows die Systemeinstellung)
    #[cfg(unix)]
    pub fn now() -> Option<Self> {
        // SAFETY: `localtime_r` schreibt nur in das übergebene `tm` und ist threadsicher.
        unsafe {
            let t = libc::time(std::ptr::null_mut());
            let mut tm: libc::tm = std::mem::zeroed();
            if libc::localtime_r(&t, &mut tm).is_null() {
                return None;
            }
            Some(Self {
                year: tm.tm_year + 1900,
                month: (tm.tm_mon + 1) as u32,
                day: tm.tm_mday as u32,
                hour: tm.tm_hour as u32,
                minute: tm.tm_min as u32,
                weekday: tm.tm_wday as u32,
            })
        }
    }

    #[cfg(windows)]
    pub fn now() -> Option<Self> {
        use windows_sys::Win32::System::SystemInformation::GetLocalTime;
        // SAFETY: `GetLocalTime` füllt nur die übergebene Struktur.
        let st = unsafe {
            let mut st = std::mem::zeroed();
            GetLocalTime(&mut st);
            st
        };
        Some(Self { year: st.wYear as i32, month: st.wMonth as u32, day: st.wDay as u32, hour: st.wHour as u32, minute: st.wMinute as u32, weekday: st.wDayOfWeek as u32 })
    }

    #[cfg(not(any(unix, windows)))]
    pub fn now() -> Option<Self> {
        None
    }
}

impl PlaceholderValues {
    /// Datum `dd.MM.yyyy`, Uhrzeit `HH:mm`, Wochentag ausgeschrieben, wie Tell macOS (`de_DE`)
    pub fn at(t: LocalTime) -> Self {
        Self {
            datum: Some(format!("{:02}.{:02}.{:04}", t.day, t.month, t.year)),
            uhrzeit: Some(format!("{:02}:{:02}", t.hour, t.minute)),
            wochentag: WOCHENTAGE.get(t.weekday as usize).map(|w| w.to_string()),
            zwischenablage: None,
            auswahl: None,
        }
    }

    /// Mit der aktuellen Ortszeit; ist sie nicht lesbar, bleiben Datum/Uhrzeit/Wochentag als Platzhalter stehen
    pub fn now() -> Self {
        LocalTime::now().map(Self::at).unwrap_or_default()
    }
}

pub fn fill_placeholders(text: &str, v: &PlaceholderValues) -> String {
    if !text.contains('{') {
        return text.to_string();
    }
    let mut out = text.to_string();
    let table: [(&str, Option<&String>, bool); 5] = [
        ("{datum}", v.datum.as_ref(), true),
        ("{uhrzeit}", v.uhrzeit.as_ref(), true),
        ("{wochentag}", v.wochentag.as_ref(), true),
        ("{zwischenablage}", v.zwischenablage.as_ref(), false),
        ("{auswahl}", v.auswahl.as_ref(), false),
    ];
    for (key, value, keep_if_missing) in table {
        if value.is_none() && keep_if_missing {
            continue;
        }
        let replacement = value.map(String::as_str).unwrap_or("");
        let re = Regex::new(&format!("(?i){}", regex::escape(key))).expect("Platzhalter-Muster");
        out = re.replace_all(&out, regex::NoExpand(replacement)).into_owned();
    }
    out
}

// MARK: Anlegen per Stimme

/// „Speicher das als Snippet Kalender-Link“ (bei markiertem Text) → Auslöser „Kalender-Link“. None = kein Befehl.
pub fn save_command(spoken: &str) -> Option<String> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(
            r"(?i)^(?:bitte\s+)?(?:speicher(?:e|n)?|sicher(?:e|n)?|merk(?:e)?\s+dir|leg(?:e)?)\s+(?:das|dies(?:es)?|den\s+text|die\s+auswahl)?\s*(?:als|unter)\s+(?:ein(?:en)?\s+)?(?:snippet|schnipsel|textbaustein|kürzel)\s*[:,]?\s+(.+?)(?:\s+an)?[.!?]*$",
        )
        .expect("Befehls-Muster")
    });
    let s = trim_whitespace_newlines(spoken);
    let name = clean_trigger(re.captures(s)?.get(1)?.as_str());
    (!name.is_empty()).then_some(name)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn snip(trigger: &str, text: &str) -> Snippet {
        Snippet { deleted: false, device: "d".into(), id: trigger.into(), rev: 1, text: text.into(), trigger: trigger.into(), updated: 1.0 }
    }
    fn id(s: &str) -> String {
        s.to_string()
    }

    #[test]
    fn hyphen_variants_match() {
        let s = [snip("Kalender-Link", "https://cal.example/luca")];
        for spoken in ["kalender link", "Kalender-Link", "Kalenderlink"] {
            let e = expand(&format!("Schick ihm {spoken} bitte"), &s, &id);
            assert_eq!(e.text, "Schick ihm https://cal.example/luca bitte", "{spoken}");
        }
    }

    #[test]
    fn alone_replaces_whole_dictation() {
        let s = [snip("Kalender-Link", "https://cal.example/luca")];
        let e = expand("Kalender Link.", &s, &id);
        assert_eq!(e.text, "https://cal.example/luca");
        assert!(e.hits[0].alone);
    }

    #[test]
    fn no_match_inside_longer_hyphen_word() {
        let s = [snip("Signatur", "Viele Grüße")];
        assert!(!expand("die Signatur-Datei", &s, &id).changed());
        assert!(expand("meine Signatur", &s, &id).changed());
    }

    #[test]
    fn rejects_common_single_words() {
        assert!(problem("heute", "x").is_some());
        assert!(problem("abc", "x").is_some());
        assert!(problem("kalenderlink", "x").is_none());
        assert!(problem("mein Kalender", "x").is_none());
        assert!(problem("with", "x").is_some());
    }

    #[test]
    fn save_command_parses() {
        assert_eq!(save_command("Speicher das als Snippet Kalender-Link."), Some("Kalender-Link".into()));
        assert_eq!(save_command("Hallo Welt"), None);
    }

    #[test]
    fn placeholders() {
        let v = PlaceholderValues { datum: Some("29.11.2026".into()), ..Default::default() };
        assert_eq!(fill_placeholders("Am {Datum} um {uhrzeit} {auswahl}!", &v), "Am 29.11.2026 um {uhrzeit} !");
    }

    #[test]
    fn local_time_fills_date_time_and_weekday_like_macos() {
        let t = LocalTime { year: 2026, month: 3, day: 7, hour: 9, minute: 5, weekday: 6 };
        let v = PlaceholderValues::at(t);
        assert_eq!(fill_placeholders("{wochentag}, {datum} um {UHRZEIT} Uhr", &v), "Samstag, 07.03.2026 um 09:05 Uhr");
        let now = PlaceholderValues::now();
        let filled = fill_placeholders("{datum} {uhrzeit} {wochentag}", &now);
        assert!(!filled.contains('{'), "Dienste lassen keine Platzhalter stehen: {filled}");
        assert!(regex::Regex::new(r"^\d{2}\.\d{2}\.\d{4} \d{2}:\d{2} [A-Z][a-z]+tag|^\d{2}\.\d{2}\.\d{4} \d{2}:\d{2} Mittwoch").unwrap().is_match(&filled), "{filled}");
    }
}
